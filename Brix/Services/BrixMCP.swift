import Foundation
import Network

// MARK: - Settings

/// What AI apps may do through Brix's MCP server, for one area.
enum MCPAccess: String, Codable, CaseIterable, Identifiable, Comparable {
    case off, read, ask, allow
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .read: "Read only"
        case .ask: "Ask me"
        case .allow: "Allow"
        }
    }
    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    static func < (a: MCPAccess, b: MCPAccess) -> Bool { a.rank < b.rank }
}

/// Servers (SSH, and the containers on them) or databases.
enum MCPArea: String { case servers, databases }

struct MCPSettings: Codable, Equatable {
    /// The local MCP endpoint runs only while this is on.
    var enabled = false
    /// Projects, sessions, agents, Git and Brix itself (local terminals included).
    var general: MCPAccess = .ask
    /// Per environment tag (EnvTag raw value). Off until the user turns one on.
    var servers: [String: MCPAccess] = [:]
    var databases: [String: MCPAccess] = [:]
    /// "Always Allow" answers: what an AI app may do without asking again (key: label).
    var alwaysAllowed: [String: String] = [:]

    func access(_ area: MCPArea, _ tag: EnvTag) -> MCPAccess {
        (area == .servers ? servers : databases)[tag.rawValue] ?? .off
    }

    mutating func set(_ area: MCPArea, _ tag: EnvTag, _ v: MCPAccess) {
        if area == .servers { servers[tag.rawValue] = v } else { databases[tag.rawValue] = v }
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        general = (try? c.decode(MCPAccess.self, forKey: .general)) ?? .ask
        // A value this build can't read turns the whole map back to Off, never up.
        servers = (try? c.decode([String: MCPAccess].self, forKey: .servers)) ?? [:]
        databases = (try? c.decode([String: MCPAccess].self, forKey: .databases)) ?? [:]
        alwaysAllowed = (try? c.decode([String: String].self, forKey: .alwaysAllowed)) ?? [:]
    }
}

struct MCPError: Error { let message: String; init(_ m: String) { message = m } }

// MARK: - Server

/// Brix's MCP server: JSON-RPC over HTTP on 127.0.0.1, reached by AI apps through
/// the `brix-mcp` stdio bridge. Every request carries the key in `mcp.token`
/// (readable by this user only), so web pages and other users can't call it.
@MainActor
final class BrixMCPServer {
    static let shared = BrixMCPServer()
    private var listener: NWListener?
    /// Internal so tests can set it.
    var token = ""
    private var awaiting: Set<ObjectIdentifier> = []
    private(set) weak var store: AppStore?
    private(set) var port: UInt16?
    /// The request being handled, so an approval prompt can be withdrawn when its
    /// AI app goes away.
    @TaskLocal static var connection: NWConnection?
    /// The tool being run and its action argument, for "Always Allow".
    @TaskLocal static var call: (tool: String, action: String?)?

    static var portFile: URL { AgentDBGateway.binDir.appendingPathComponent("mcp.port") }
    static var tokenFile: URL { AgentDBGateway.binDir.appendingPathComponent("mcp.token") }
    static var bridge: URL { AgentDBGateway.binDir.appendingPathComponent("brix-mcp") }

    /// Starts or stops the endpoint to match the setting.
    func sync(store: AppStore) {
        self.store = store
        if store.settings.mcp.enabled { start() } else { stop() }
    }

    /// Brix is quitting: the port stops answering, so the bridge must not find it.
    func shutdown() { stop() }

    /// A new key; AI apps keep working (the bridge reads it each time), but
    /// anything that copied the old one is cut off.
    func resetKey() {
        try? FileManager.default.removeItem(at: Self.tokenFile)
        do { token = try Self.loadToken(); store?.toast(.success, "New MCP server key made") } catch { fail("Couldn't make a new key", error.localizedDescription) }
    }

    private func start() {
        guard listener == nil else { return }
        publish(nil)  // left by a run that crashed
        do {
            try Self.installBridge()
            token = try Self.loadToken()
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in Task { @MainActor in self?.serve(conn) } }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.listener === l else { return }
                    switch state {
                    case .ready: self.publish(l.port?.rawValue)
                    case .failed(let e): self.fail("Brix MCP server stopped", e.localizedDescription)
                    default: break
                    }
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            fail("Brix MCP server couldn't start", error.localizedDescription)
        }
    }

    /// Stops and turns the setting off, so Settings never says On for a server that isn't there.
    private func fail(_ title: String, _ why: String) {
        stop()
        store?.settings.mcp.enabled = false
        store?.toast(.error, title, detail: why + " The MCP server is off; turn it on again in Settings › MCP Server.")
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        publish(nil)
    }

    /// "port pid": the bridge sends the key only to a port this running Brix opened.
    private func publish(_ p: UInt16?) {
        port = p
        guard let p else { try? FileManager.default.removeItem(at: Self.portFile); return }
        do {
            try "\(p) \(getpid())".write(to: Self.portFile, atomically: true, encoding: .utf8)
        } catch {
            fail("Brix MCP server couldn't start", "Couldn't write \(Self.portFile.path): \(error.localizedDescription)")
        }
    }

    /// The key from last time, so AI apps keep working across launches; a new one otherwise.
    static func loadToken() throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: AgentDBGateway.binDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: tokenFile.path) {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
            if let t = try? String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 32 { return t }
            try fm.removeItem(at: tokenFile)
        }
        let t = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        guard fm.createFile(atPath: tokenFile.path, contents: Data(t.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw MCPError("Couldn't write \(tokenFile.path)")
        }
        return t
    }

    /// `brix-mcp`: reads one JSON-RPC message per line on stdin, posts it to Brix and
    /// prints the reply. The key goes to curl on a file descriptor, not its command line.
    static func installBridge() throws { try installBridge(in: AgentDBGateway.binDir) }

    static func installBridge(in dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        # brix-mcp: lets an AI app (Claude Code, Codex, Claude Desktop...) control Brix over MCP.
        # Brix must be open, with Settings › MCP Server turned on.
        dir=$(cd "$(dirname "$0")" && pwd)
        # An error reply for a request (a notification, with no id, gets none).
        fail() {
          type=$(printf '%s' "$1" | /usr/bin/plutil -type id - 2>/dev/null) || return 0
          raw=$(printf '%s' "$1" | /usr/bin/plutil -extract id raw -o - - 2>/dev/null) || return 0
          case "$type" in
            string) id="\"$(printf '%s' "$raw" | /usr/bin/sed 's/\\/\\\\/g; s/"/\\"/g')\"" ;;
            integer|float) id=$raw ;;
            *) return 0 ;;
          esac
          printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"%s"}}\n' "$id" "$2"
        }
        while IFS= read -r line || [ -n "$line" ]; do
          [ -n "$line" ] || continue
          set -- $(/bin/cat "$dir/mcp.port" 2>/dev/null); port=$1; pid=$2
          key=$(/bin/cat "$dir/mcp.token" 2>/dev/null)
          # Only a port the running Brix opened gets the key.
          if [ -z "$port" ] || [ -z "$key" ] || ! /bin/ps -p "${pid:-0}" -o comm= 2>/dev/null | /usr/bin/grep -q Brix; then
            fail "$line" "Brix isn't open, or its MCP server is off (Brix Settings › MCP Server)."; continue
          fi
          out=$(printf '%s' "$line" | /usr/bin/curl -sS --max-time 600 -X POST "http://127.0.0.1:$port/mcp" \
            -H 'Content-Type: application/json' -H @/dev/fd/3 --data-binary @- -w '\n%{http_code}' 3<<BRIX_AUTH 2>/dev/null
        Authorization: Bearer $key
        BRIX_AUTH
          ) || { fail "$line" "Brix didn't answer. Is it open with its MCP server on?"; continue; }
          code=$(printf '%s' "$out" | /usr/bin/tail -n1); body=$(printf '%s' "$out" | /usr/bin/sed '$d')
          case "$code" in
            200) [ -z "$body" ] || printf '%s\n' "$body" ;;
            202) ;;
            401) fail "$line" "Brix's MCP server key doesn't match. Restart the AI app." ;;
            *) fail "$line" "Brix answered HTTP $code." ;;
          esac
        done
        exit 0
        """#
        let url = dir.appendingPathComponent("brix-mcp")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    // MARK: HTTP

    private func serve(_ conn: NWConnection) {
        conn.start(queue: .main)
        let id = ObjectIdentifier(conn)
        awaiting.insert(id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if self?.awaiting.remove(id) != nil { conn.cancel() }
        }
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { conn.cancel(); return }
                var buf = buffer
                if let data { buf.append(data) }
                if let req = AgentDBGateway.parse(buf) {
                    self.awaiting.remove(ObjectIdentifier(conn))
                    let (code, body) = req.path.isEmpty ? (400, nil) : await Self.$connection.withValue(conn) { await self.handle(req) }
                    Self.respond(conn, code: code, body: body)
                } else if done || error != nil || buf.count > AgentDBGateway.maxBody + (64 << 10) {
                    self.awaiting.remove(ObjectIdentifier(conn))
                    Self.respond(conn, code: 400, body: nil)
                } else {
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    nonisolated private static func respond(_ conn: NWConnection, code: Int, body: Data?) {
        let b = body ?? Data()
        let head = "HTTP/1.1 \(code) \(code < 300 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + b, completion: .contentProcessed { _ in conn.cancel() })
    }

    func handle(_ req: AgentDBGateway.Request) async -> (Int, Data?) {
        guard req.path == "/mcp" else { return (404, nil) }
        guard !token.isEmpty, Self.same(req.headers["authorization"] ?? "", "Bearer \(token)") else { return (401, nil) }
        guard let msg = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any], let method = msg["method"] as? String else {
            return (200, Self.json(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]))
        }
        // A notification (no id) gets no reply.
        guard let id = msg["id"] else { return (202, nil) }
        let params = msg["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            reply["result"] = [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "brix", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"],
                "instructions": "Brix is the user's developer workspace: projects, terminals, coding agents, Git, SSH servers, databases and Docker. Start with `overview`. Names or ids work wherever a project, session, server, database or container is asked for. The user decides in Brix Settings what you may do in each environment; some actions wait for them to click Allow in Brix, and resources that are off for AI apps don't show at all."
            ] as [String: Any]
        case "ping":
            reply["result"] = [String: Any]()
        case "tools/list":
            reply["result"] = ["tools": MCPTools.all.map(\.descriptor)]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard let store, let tool = MCPTools.all.first(where: { $0.name == name }) else {
                reply["error"] = ["code": -32602, "message": "Unknown tool: \(name)"]
                break
            }
            do {
                let args = params["arguments"] as? [String: Any] ?? [:]
                let action = (args["action"] as? String ?? args["what"] as? String)?.lowercased()
                let text = try await Self.$call.withValue((name, action)) { try await tool.run(store, MCPArgs(raw: args)) }
                reply["result"] = ["content": [["type": "text", "text": text]]]
            } catch {
                let text = (error as? MCPError)?.message ?? (error as? ServiceError)?.message ?? error.localizedDescription
                reply["result"] = ["content": [["type": "text", "text": text]], "isError": true] as [String: Any]
            }
        default:
            reply["error"] = ["code": -32601, "message": "Method not found: \(method)"]
        }
        return (200, Self.json(reply))
    }

    /// Compares every byte, so timing doesn't tell how much of a key was right.
    nonisolated static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    nonisolated static func json(_ o: Any) -> Data? { try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]) }
}

// MARK: - Tools

struct MCPArgs {
    let raw: [String: Any]
    func str(_ k: String) -> String? {
        if let s = raw[k] as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
        if let n = raw[k] as? NSNumber { return n.stringValue }
        return nil
    }
    /// Text kept as sent (a prompt, a command, SQL), only required to be there.
    func text(_ k: String) throws -> String {
        guard let s = raw[k] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MCPError("Missing \(k).") }
        return s
    }
    func need(_ k: String) throws -> String {
        guard let v = str(k) else { throw MCPError("Missing \(k).") }
        return v
    }
    func int(_ k: String) -> Int? { str(k).flatMap { Int($0) } }
    func bool(_ k: String) -> Bool? {
        if let b = raw[k] as? Bool { return b }
        return str(k).map { ["true", "yes", "1", "on"].contains($0.lowercased()) }
    }
    /// One per line in a string, or a JSON array of strings.
    func list(_ k: String) -> [String] {
        let items = (raw[k] as? [Any])?.compactMap { $0 as? String } ?? (raw[k] as? String)?.split(whereSeparator: \.isNewline).map(String.init) ?? []
        return items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

struct MCPParam {
    let name: String
    let about: String
    var required = true
}

struct MCPTool {
    let name: String
    let summary: String
    var params: [MCPParam] = []
    let run: @MainActor (AppStore, MCPArgs) async throws -> String

    var descriptor: [String: Any] {
        var props: [String: Any] = [:]
        for p in params { props[p.name] = ["type": "string", "description": p.about] }
        return ["name": name, "description": summary,
                "inputSchema": ["type": "object", "properties": props, "required": params.filter(\.required).map(\.name)] as [String: Any]]
    }
}

@MainActor
enum MCPTools {
    enum Op { case read, act, destroy }

    /// The longest text a user is asked to approve; all of it is shown.
    static let reviewLimit = 2000

    // MARK: Access

    /// Throws unless `level` lets an AI app do `op`. A destroy always needs the
    /// user's yes, which the removal itself asks for in Brix.
    static func check(_ level: MCPAccess, _ op: Op, scope: String) throws {
        switch (level, op) {
        case (.off, _): throw MCPError("\(scope): off for AI apps (Brix Settings › MCP Server).")
        case (.read, .act), (.read, .destroy): throw MCPError("\(scope): read only for AI apps (Brix Settings › MCP Server).")
        default: return
        }
    }

    /// Checks the level, then asks the user in Brix when it says Ask (or always,
    /// for a destroy). An allowed action shows a toast, so nothing happens unseen.
    /// `summarize`: a long `detail` (file content, a list) is shown in part with its size,
    /// instead of refusing; commands and SQL never set it, so all of what runs is shown.
    /// `rememberable: false` for actions whose content is arbitrary (a command, SQL, a
    /// prompt, a request): one Always Allow would cover anything later, so it's never offered.
    static func gate(_ s: AppStore, _ level: MCPAccess, _ op: Op, scope: String, _ what: String, detail: String = "", summarize: Bool = false, rememberable: Bool = true) async throws {
        try check(level, op, scope: scope)
        if op == .read { return }
        let remember = rememberable ? rememberKey(scope: scope) : nil
        if op == .act, level == .allow || remember.map({ s.settings.mcp.alwaysAllowed[$0.key] != nil }) == true {
            s.toast(.info, "AI app: \(what)", detail: detail.isEmpty ? nil : String(detail.prefix(200)))
            return
        }
        // Removals and overwrites are never remembered: those always ask.
        let shown = summarize && detail.count > reviewLimit
            ? String(detail.prefix(1500)) + "\n… and \(detail.count - 1500) more characters (\(detail.split(whereSeparator: \.isNewline).count) lines in all)" : detail
        guard try await ask(s, what, shown, remember: op == .act ? remember : nil) else { throw MCPError("The user declined: \(what).") }
    }

    /// Asks in Brix. The whole of `detail` is shown, so nothing runs that the user
    /// didn't see; the prompt goes away if the AI app leaves or after 280 s.
    /// What "Always Allow" remembers: this tool (and its action) in this area.
    static func rememberKey(scope: String) -> (key: String, label: String)? {
        guard let c = BrixMCPServer.call else { return nil }
        let name = c.tool.replacingOccurrences(of: "_", with: " ") + (c.action.map { ": " + $0.replacingOccurrences(of: "_", with: " ") } ?? "")
        return ("\(c.tool)/\(c.action ?? "")|\(scope)", "\(name) · \(scope)")
    }

    static func ask(_ s: AppStore, _ what: String, _ detail: String, remember: (key: String, label: String)? = nil) async throws -> Bool {
        guard detail.count <= reviewLimit else {
            throw MCPError("Too long to approve: the user reads all of it in Brix, so keep it under \(reviewLimit) characters (this is \(detail.count)).")
        }
        let conn = BrixMCPServer.connection
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            var timer: Task<Void, Never>?
            let c = Confirmation(title: "An AI app wants to \(what)",
                                 message: (detail.isEmpty ? "" : detail + "\n\n") + "Asked through Brix's MCP server." + (remember.map { "\n\nAlways Allow lets AI apps do this kind of action again without asking, on anything in that area: \($0.label). Undo it in Settings › MCP Server." } ?? " Change what AI apps may do in Settings › MCP Server."),
                                 confirmTitle: "Allow Once", destructive: false,
                                 action: { timer?.cancel(); cont.resume(returning: true) },
                                 onCancel: { timer?.cancel(); cont.resume(returning: false) },
                                 alwaysTitle: remember == nil ? nil : "Always Allow",
                                 always: remember.map { r in { [weak s] in
                                     timer?.cancel()
                                     s?.settings.mcp.alwaysAllowed[r.key] = r.label
                                     cont.resume(returning: true)
                                 } })
            s.confirmation = c
            // The bridge waits 600 s; withdraw the prompt well before, so a late
            // Allow never runs something nobody waits for.
            timer = Task { @MainActor [weak s] in
                try? await Task.sleep(nanoseconds: 280_000_000_000)
                if !Task.isCancelled { s?.answerConfirmation(c.id, confirmed: false) }
            }
            // The AI app hung up (its connection ended): nobody waits for the answer.
            conn?.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in
                if done || error != nil { Task { @MainActor [weak s] in s?.answerConfirmation(c.id, confirmed: false) } }
            }
        }
    }

    static func general(_ s: AppStore) -> MCPAccess { s.settings.mcp.general }
    static func level(_ s: AppStore, _ area: MCPArea, _ tag: EnvTag) -> MCPAccess { s.settings.mcp.access(area, tag) }
    static func scope(_ area: MCPArea, _ tag: EnvTag) -> String { "\(tag.name) \(area.rawValue)" }
    static let generalScope = "Projects, sessions and Git"

    static func visible(_ s: AppStore, _ h: SSHHost) -> Bool { level(s, .servers, h.tag) != .off }
    static func visible(_ s: AppStore, _ d: DatabaseConnection) -> Bool { level(s, .databases, d.tag) != .off && d.agentAccess != .none }
    static func visible(_ s: AppStore, _ c: DockerTarget) -> Bool { level(s, .servers, tag(s, docker: c.hostID)) != .off }
    static func visible(_ s: AppStore, _ st: ComposeStack) -> Bool { level(s, .servers, tag(s, docker: st.hostID)) != .off }

    /// What a database lets agents do with this SQL (nil: the schema), on top of
    /// the environment's level: its own Agent access setting, and Brix's SQL rules.
    static func dbOp(_ d: DatabaseConnection, sql: String?) throws -> Op {
        switch d.agentAccess {
        case .none: throw MCPError("\(d.name): agents have no access (its Agent access setting in Brix).")
        case .schema:
            if sql != nil { throw MCPError("\(d.name): agents may read its schema only (its Agent access setting in Brix). Use database_schema.") }
            return .read
        case .read, .write: break
        }
        guard let sql else { return .read }
        switch AgentDBPolicy.check(d.agentAccess, sql: sql, production: false, kind: d.kind) {
        case .deny(let why): throw MCPError("\(d.name): \(why)")
        case .allow: return .read
        case .ask:
            if d.readOnly { throw MCPError("\(d.name) is read only in Brix.") }
            return .act
        }
    }

    // MARK: Lookup

    /// The item with this id, or the one with this name; nil when none. Two with
    /// the name is an error, never a guess.
    static func lookup<T>(_ items: [T], _ v: String, id: (T) -> String, name: (T) -> String, what: String) throws -> T? {
        if let x = items.first(where: { id($0) == v }) { return x }
        let named = items.filter { name($0).caseInsensitiveCompare(v) == .orderedSame }
        if named.count > 1 { throw MCPError("More than one \(what) is called “\(short(v))”. Use its id (\(named.map(id).joined(separator: ", "))).") }
        return named.first
    }

    static func find<T>(_ items: [T], _ v: String, id: (T) -> String, name: (T) -> String, what: String, hint: String) throws -> T {
        guard let x = try lookup(items, v, id: id, name: name, what: what) else { throw MCPError("No \(what) “\(short(v))”. Call \(hint).") }
        return x
    }

    /// AI-supplied text in a prompt title: one line, short, so the environment stays in view.
    static func short(_ v: String) -> String {
        let one = v.split(whereSeparator: \.isNewline).joined(separator: " ")
        return one.count > 60 ? String(one.prefix(59)) + "…" : one
    }

    /// Sessions AI apps may see: not on a server or container that's off for them.
    /// Old container shells (from before sessions kept their environment) count as Production.
    static func visibleSessions(_ s: AppStore) -> [TerminalSession] { s.sessions.filter { level(s, session: $0).0 != .off } }

    static func project(_ s: AppStore, _ a: MCPArgs, _ k: String = "project") throws -> Project {
        let v = try a.need(k)
        if let p = s.library.projects.first(where: { s.fullName($0).caseInsensitiveCompare(v) == .orderedSame }) { return p }
        return try find(s.library.projects, v, id: \.id, name: \.name, what: "project", hint: "list_projects")
    }
    /// Resources that are off for AI apps aren't found at all.
    static func host(_ s: AppStore, _ a: MCPArgs, _ k: String = "server") throws -> SSHHost {
        try find(s.library.hosts.filter { visible(s, $0) }, try a.need(k), id: \.id, name: \.name, what: "server", hint: "list_servers")
    }
    static func database(_ s: AppStore, _ a: MCPArgs, _ k: String = "database") throws -> DatabaseConnection {
        try find(s.library.databases.filter { visible(s, $0) }, try a.need(k), id: \.id, name: \.name, what: "database", hint: "list_databases")
    }
    static func container(_ s: AppStore, _ a: MCPArgs) throws -> DockerTarget {
        try find(s.allDocker.filter { visible(s, $0) }, try a.need("container"), id: \.id, name: \.name, what: "container", hint: "list_containers")
    }
    static func stack(_ s: AppStore, _ a: MCPArgs) throws -> ComposeStack {
        try find(s.allStacks.filter { visible(s, $0) }, try a.need("stack"), id: \.id, name: \.name, what: "compose stack", hint: "list_containers")
    }
    static func session(_ s: AppStore, _ a: MCPArgs) throws -> TerminalSession {
        try find(visibleSessions(s), try a.need("session"), id: \.id, name: { s.displayTitle($0) }, what: "session", hint: "list_sessions")
    }
    static func tag(_ s: AppStore, docker hostID: ResourceID?) -> EnvTag { hostID.flatMap(s.host)?.tag ?? .local }

    /// The access for what a session runs on: its server's environment, a
    /// container's environment, else the general level.
    static func level(_ s: AppStore, session x: TerminalSession) -> (MCPAccess, String) {
        if let h = x.hostID.flatMap(s.host) { return (level(s, .servers, h.tag), scope(.servers, h.tag)) }
        if let t = x.envTag { return x.envDatabases ? (level(s, .databases, t), scope(.databases, t)) : (level(s, .servers, t), scope(.servers, t)) }
        // A container shell or log tail from before sessions kept their environment:
        // where it runs isn't known, so it gets the strictest.
        if x.process.contains("docker ") { return (level(s, .servers, .prod), scope(.servers, .prod)) }
        return (general(s), generalScope)
    }

    // MARK: Text

    static func line(_ s: AppStore, _ p: Project) -> String {
        var parts = ["\(s.fullName(p)) [\(p.id)]", (p.path as NSString).abbreviatingWithTildeInPath]
        if let g = s.git[p.id], g.isRepo { parts.append("\(g.branch), \(g.changedFileCount) changed, ↑\(g.ahead) ↓\(g.behind)") }
        let n = visibleSessions(s).filter { $0.projectID == p.id }.count
        if n > 0 { parts.append("\(n) session\(n == 1 ? "" : "s")") }
        let ci = s.runningPipelines(p.id)
        if ci > 0 { parts.append("CI running (\(ci))") }
        return parts.joined(separator: " · ")
    }

    static func line(_ s: AppStore, _ x: TerminalSession) -> String {
        var parts = ["\(s.displayTitle(x)) [\(x.id)]", "\(x.kind)", "\(x.state)"]
        if let p = x.projectID.flatMap(s.project) { parts.append("project \(p.name)") }
        if let h = x.hostID.flatMap(s.host) { parts.append("on \(h.name)") }
        if !x.task.isEmpty { parts.append("task: \(x.task.prefix(80))") }
        return parts.joined(separator: " · ")
    }

    static func line(_ s: AppStore, _ h: SSHHost) -> String {
        var parts = ["\(h.name) [\(h.id)]", h.address, h.tag.name, (s.hostStatus[h.id] ?? .disconnected).label, "AI: \(level(s, .servers, h.tag).label)"]
        if let m = s.hostMetrics[h.id] { parts.append("CPU \(Int(m.cpu * 100))%, memory \(Int(m.memory * 100))%, disk \(Int(m.disk * 100))%") }
        return parts.joined(separator: " · ")
    }

    static func line(_ s: AppStore, _ d: DatabaseConnection) -> String {
        let place = d.kind == .sqlite ? d.filePath : "\(d.host):\(d.port)/\(d.database)"
        var parts = ["\(d.name) [\(d.id)]", d.kind.label, place, d.tag.name, (s.dbStatus[d.id] ?? .disconnected).label,
                     "agents: \(d.agentAccess.label)", "AI: \(level(s, .databases, d.tag).label)"]
        if d.readOnly { parts.append("read only") }
        return parts.joined(separator: " · ")
    }

    static func line(_ s: AppStore, _ c: DockerTarget) -> String {
        ["\(c.name) [\(c.id)]", c.image, "\(c.state)", c.uptimeText, c.hostID.flatMap(s.host).map { "on \($0.name)" } ?? "local",
         c.composeProject.isEmpty ? "" : "stack \(c.composeProject)", c.ports].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func list(_ title: String, _ rows: [String]) -> String {
        rows.isEmpty ? "\(title): none." : "\(title) (\(rows.count)):\n" + rows.map { "- " + $0 }.joined(separator: "\n")
    }

    static func tasks(_ s: AppStore, _ p: Project) async -> [RunTask] {
        await Task.detached(priority: .userInitiated) { [svc = s.svc(p).activity] in svc.runTasks(p) }.value
    }

    // MARK: The tools

    static let all: [MCPTool] = brixTools + projectTools + sessionTools + gitTools + serverTools + databaseTools + dockerTools + settingsTools + workspaceTools + resourceTools + chatTools

    static let brixTools: [MCPTool] = [
        MCPTool(name: "overview", summary: "Everything in Brix at a glance: projects, sessions waiting for the user, and the servers, databases and containers AI apps may use.") { s, _ in
            try check(general(s), .read, scope: generalScope)
            let shown = visibleSessions(s)
            let waiting = shown.filter { $0.kind == .agent && $0.state == .needsInput }
            let hosts = s.library.hosts.filter { visible(s, $0) }
            let online = hosts.filter { s.hostStatus[$0.id]?.isLive == true }.count
            let cs = s.allDocker.filter { visible(s, $0) }
            return [
                list("Projects", s.library.projects.map { line(s, $0) }),
                list("Agent sessions waiting for the user", waiting.map { line(s, $0) }),
                "Sessions: \(shown.count). Servers: \(online) of \(hosts.count) connected. Databases: \(s.library.databases.filter { visible(s, $0) }.count). Containers running: \(cs.filter { $0.state == .running }.count) of \(cs.count). (Only what AI apps may use is counted.)",
            ].joined(separator: "\n\n")
        },
        MCPTool(name: "show", summary: "Show a screen in Brix: overview, projects, terminals, git, databases, docker, servers or settings; or a project's home or workspace.",
                params: [MCPParam(name: "screen", about: "overview, projects, terminals, git, databases, docker, servers, settings, project or workspace"),
                         MCPParam(name: "project", about: "For project or workspace: name or id", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let screen = try a.need("screen").lowercased()
            switch screen {
            case "overview": s.go(.overview)
            case "projects": s.go(.projects)
            case "terminals": s.go(.terminals)
            case "git": s.go(.git)
            case "databases": s.go(.databases)
            case "docker": s.go(.docker)
            case "servers", "ssh": s.go(.ssh)
            case "settings": s.go(.customize)
            case "project": s.route = .projectHome(try project(s, a).id)
            case "workspace": s.openProject(try project(s, a).id)
            default: throw MCPError("Unknown screen “\(screen)”.")
            }
            return "Showing \(screen)."
        },
    ]

    static let projectTools: [MCPTool] = [
        MCPTool(name: "list_projects", summary: "Projects in Brix with their path, Git branch and state, sessions and running CI.") { s, _ in
            try check(general(s), .read, scope: generalScope)
            return list("Projects", s.library.projects.map { line(s, $0) })
        },
        MCPTool(name: "project_details", summary: "One project: Git changes, linked servers, databases and containers, run tasks, sessions, pull requests and CI runs, notes.",
                params: [MCPParam(name: "project", about: "Project name or id")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            var out = [line(s, p)]
            if !p.notes.isEmpty { out.append("Notes: \(p.notes)") }
            let kids = s.children(of: p.id)
            if !kids.isEmpty { out.append(list("Repositories", kids.map { line(s, $0) })) }
            if let g = s.git[p.id], g.isRepo {
                out.append(list("Changed files", g.changes.prefix(100).map { "\($0.staged ? "staged" : "unstaged") \($0.status) \($0.path) +\($0.add) -\($0.del)" }))
            }
            out.append(list("Run tasks", await tasks(s, p).map { "\($0.name): \($0.command)" }))
            out.append(list("Linked servers", s.linkedHosts(p.id).filter { visible(s, $0) }.map { line(s, $0) }))
            out.append(list("Linked databases", s.linkedDatabases(p.id).filter { visible(s, $0) }.map { line(s, $0) }))
            out.append(list("Linked containers", s.linkedDocker(p.id).filter { visible(s, $0) }.map { line(s, $0) }))
            out.append(list("Sessions", visibleSessions(s).filter { $0.projectID == p.id }.map { line(s, $0) }))
            if case .ready(let repo, let prs, let runs) = s.github[p.id] ?? .loading {
                out.append(list("Open pull requests on \(repo)", prs.prefix(15).map { "#\($0.number) \($0.title) (\($0.headRefName))\($0.isDraft ? " draft" : "") \($0.url)" }))
                out.append(list("CI runs", runs.prefix(10).map { "\($0.workflowName): \($0.displayTitle) · \($0.headBranch) · \($0.status)\($0.conclusion.map { " \($0)" } ?? "") \($0.url)" }))
            }
            return out.joined(separator: "\n\n")
        },
        MCPTool(name: "open_project", summary: "Open a project's workspace in Brix.", params: [MCPParam(name: "project", about: "Project name or id")]) { s, a in
            let p = try project(s, a)
            try await gate(s, general(s), .act, scope: generalScope, "open \(p.name)")
            s.openProject(p.id)
            return "Opened \(p.name)."
        },
        MCPTool(name: "add_project", summary: "Add a folder on this Mac to Brix as a project.", params: [MCPParam(name: "path", about: "Absolute folder path (~ allowed)")]) { s, a in
            let url = URL(fileURLWithPath: (try a.need("path") as NSString).expandingTildeInPath, isDirectory: true)
            if let e = s.validateNewProject(url: url) { throw MCPError(e.localizedDescription) }
            try await gate(s, general(s), .act, scope: generalScope, "add \(url.path) as a project")
            if let e = s.validateNewProject(url: url) { throw MCPError(e.localizedDescription) }
            let p = s.addProject(AppStore.detect(url: url), pinned: false, preset: .code, hosts: [], databases: [], docker: [])
            return "Added \(p.name) [\(p.id)]."
        },
        MCPTool(name: "update_project", summary: "Change a project's name, notes or pin.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "name", about: "New name", required: false),
                         MCPParam(name: "notes", about: "New notes (replaces them)", required: false), MCPParam(name: "pinned", about: "true or false", required: false)]) { s, a in
            let p0 = try project(s, a)
            let changes = [a.str("name").map { "name: \($0)" }, (a.raw["notes"] as? String).map { "notes: \($0)" }, a.bool("pinned").map { "pinned: \($0)" }].compactMap { $0 }
            guard !changes.isEmpty else { throw MCPError("Nothing to change: give name, notes or pinned.") }
            try await gate(s, general(s), .act, scope: generalScope, "change \(p0.name)'s settings", detail: changes.joined(separator: "\n"))
            guard var p = s.project(p0.id) else { throw MCPError("\(p0.name) is gone.") }
            if let n = a.str("name") { p.name = n }
            if let n = a.raw["notes"] as? String { p.notes = n }
            if let b = a.bool("pinned") { p.isPinned = b }
            s.updateProject(p)
            return "Updated \(p.name)."
        },
        MCPTool(name: "remove_project", summary: "Remove a project from Brix (files on disk stay). The user confirms in Brix.", params: [MCPParam(name: "project", about: "Project name or id")]) { s, a in
            let p = try project(s, a)
            try check(general(s), .destroy, scope: generalScope)
            s.requestRemoveProject(p.id)
            return "Asked the user in Brix to confirm removing \(p.name). Check list_projects for the result."
        },
        MCPTool(name: "run_task", summary: "Run one of a project's run tasks (build, test, dev server...) in a Brix terminal.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "task", about: "Task name from project_details")]) { s, a in
            let p = try project(s, a)
            let name = try a.need("task")
            let pick = { (ts: [RunTask]) throws -> RunTask in
                guard let t = ts.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                    throw MCPError("No task “\(name)” in \(p.name). Tasks: \(ts.map(\.name).joined(separator: ", ")).")
                }
                return t
            }
            let t = try pick(await tasks(s, p))
            try await gate(s, general(s), .act, scope: generalScope, "run \(t.name) in \(p.name)", detail: t.command, rememberable: false)
            // The folder may have changed while the user decided: run only what they saw.
            guard try pick(await tasks(s, p)).command == t.command else { throw MCPError("\(t.name) changed while waiting; ask again.") }
            let before = Set(s.sessions.map(\.id))
            s.run(t, in: p.id)
            guard let x = s.sessions.first(where: { !before.contains($0.id) }) else { throw MCPError("Brix didn't start \(t.name).") }
            return "Started \(t.name) (\(t.command)). Session: \(x.id) (read it with read_session)."
        },
        MCPTool(name: "link_resource", summary: "Link or unlink a server, database, container or compose stack to a project.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "resource", about: "Server, database, container or stack name or id"),
                         MCPParam(name: "linked", about: "true to link (default), false to unlink", required: false)]) { s, a in
            let p = try project(s, a)
            let v = try a.need("resource"), on = a.bool("linked") ?? true
            let target: () -> Void
            if let h = try lookup(s.library.hosts.filter { visible(s, $0) }, v, id: \.id, name: \.name, what: "server") { target = { s.setLink(p.id, h.id, kind: .host, linked: on) } }
            else if let d = try lookup(s.library.databases.filter { visible(s, $0) }, v, id: \.id, name: \.name, what: "database") { target = { s.setLink(p.id, d.id, kind: .database, linked: on) } }
            else if let c = try lookup(s.allDocker.filter { visible(s, $0) }, v, id: \.id, name: \.name, what: "container") { target = { s.setLink(p.id, c.id, kind: .docker, linked: on) } }
            else if let st = try lookup(s.allStacks.filter { visible(s, $0) }, v, id: \.id, name: \.name, what: "compose stack") { target = { s.setStackLink(p.id, st, linked: on) } }
            else { throw MCPError("No server, database, container or stack “\(v)” that AI apps may use.") }
            try await gate(s, general(s), .act, scope: generalScope, "\(on ? "link" : "unlink") \(short(v)) \(on ? "to" : "from") \(p.name)")
            target()
            return "\(on ? "Linked" : "Unlinked") \(v)."
        },
    ]

    static let sessionTools: [MCPTool] = [
        MCPTool(name: "list_sessions", summary: "Terminal, agent and server sessions in Brix, with their state (running, needsInput, idle...).",
                params: [MCPParam(name: "project", about: "Only this project's sessions", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = a.str("project") == nil ? nil : try project(s, a)
            // Sessions on servers or containers that are off for AI apps don't show.
            return list("Sessions", visibleSessions(s).filter { p == nil || $0.projectID == p?.id }.map { line(s, $0) })
        },
        MCPTool(name: "read_session", summary: "The last lines a session printed (terminal output, or an agent's screen).",
                params: [MCPParam(name: "session", about: "Session id or title"), MCPParam(name: "lines", about: "How many lines, up to 60 (default 40)", required: false)]) { s, a in
            let x = try session(s, a)
            let (lvl, sc) = level(s, session: x)
            try check(lvl, .read, scope: sc)
            let n = min(max(a.int("lines") ?? 40, 1), 60)
            var rows = TerminalRegistry.shared.view(x.id)?.recentLines ?? []
            if rows.isEmpty { rows = x.lines.map(\.plain) }
            if rows.isEmpty, !x.lastOutput.isEmpty { rows = x.lastOutput.components(separatedBy: "\n") }
            return line(s, x) + "\n\n" + (rows.isEmpty ? "(no output yet)" : rows.suffix(n).joined(separator: "\n"))
        },
        MCPTool(name: "new_terminal", summary: "Open a terminal on this Mac in Brix, in a project's folder or the home folder, optionally running a command.",
                params: [MCPParam(name: "project", about: "Project name or id", required: false), MCPParam(name: "command", about: "Command to run", required: false),
                         MCPParam(name: "title", about: "Tab title", required: false)]) { s, a in
            let p = a.str("project") == nil ? nil : try project(s, a)
            let cmd = (a.raw["command"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            // A command runs anything on this Mac: asked every time, shown in full.
            try await gate(s, general(s), cmd == nil ? .act : .destroy, scope: generalScope, "open a terminal\(p.map { " in \($0.name)" } ?? "")\(cmd == nil ? "" : " and run a command")", detail: cmd ?? "")
            if let p { s.openProject(p.id) }
            let x = s.newTerminal(project: p?.id, title: a.str("title"), command: cmd.map { "\($0); exec \"$SHELL\" -l" })
            if p == nil { s.route = .terminals; s.focusedSessionID = x.id }
            return "Opened terminal \(x.id)\(cmd == nil ? "" : ", running the command"). Read its output with read_session."
        },
        MCPTool(name: "send_to_session", summary: "Type text into a session and press Return: a command in a terminal or server shell, or a message to an agent.",
                params: [MCPParam(name: "session", about: "Session id or title"), MCPParam(name: "text", about: "What to type")]) { s, a in
            let x = try session(s, a)
            let text = try a.text("text")
            let (lvl, sc) = level(s, session: x)
            // Into an agent it's a message; into a shell or command line it's a command: asked every time.
            try await gate(s, lvl, x.kind == .agent ? .act : .destroy, scope: sc, "type into \(short(s.displayTitle(x)))", detail: text, rememberable: false)
            guard s.session(x.id) != nil else { throw MCPError("That session closed.") }
            guard !TerminalRegistry.shared.ended(x.id) else { throw MCPError("The program in that session has stopped, so nothing was sent.") }
            s.sendInput(x.id, text)
            return "Sent. Read the result with read_session."
        },
        MCPTool(name: "start_agent", summary: "Start a coding agent session (Claude Code, Codex...) in a project, with a prompt.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "prompt", about: "What the agent should do"),
                         MCPParam(name: "agent", about: "Agent name or id; default is the user's default agent", required: false)]) { s, a in
            let p = try project(s, a)
            let prompt = try a.text("prompt")
            let agents = s.enabledAgents
            let ag: AgentConfig
            if let v = a.str("agent") {
                ag = try find(agents, v, id: \.id, name: \.name, what: "agent", hint: "start_agent with one of: \(agents.map(\.name).joined(separator: ", "))")
            } else {
                guard let d = s.agent(s.settings.defaultAgent).flatMap({ d in agents.first { $0.id == d.id } }) ?? agents.first(where: s.isInstalled) else {
                    throw MCPError("No coding agent is set up in Brix.")
                }
                ag = d
            }
            guard s.isInstalled(ag) || p.isSample else { throw MCPError("\(ag.name) isn't installed.") }
            try await gate(s, general(s), .act, scope: generalScope, "start \(ag.name) in \(p.name)", detail: prompt, rememberable: false)
            s.openProject(p.id)
            guard let x = s.newAgentSession(project: p.id, agent: ag) else { throw MCPError("Couldn't start \(ag.name).") }
            s.workspace(for: p.id).focus(session: x.id)
            if x.isLive { try? await Task.sleep(nanoseconds: 2_500_000_000) }
            s.sendInput(x.id, prompt, first: true)
            return "Started \(ag.name) in \(p.name). Session: \(x.id). Follow it with read_session or list_sessions."
        },
        MCPTool(name: "interrupt_session", summary: "Stop what a session is doing (Ctrl-C, or Esc for an agent).", params: [MCPParam(name: "session", about: "Session id or title")]) { s, a in
            let x = try session(s, a)
            let (lvl, sc) = level(s, session: x)
            try await gate(s, lvl, .act, scope: sc, "interrupt \(s.displayTitle(x))")
            s.interruptSession(x.id)
            return "Interrupted."
        },
        MCPTool(name: "close_session", summary: "Close a session. One with an agent or a process still running asks the user first.", params: [MCPParam(name: "session", about: "Session id or title")]) { s, a in
            let x = try session(s, a)
            let (lvl, sc) = level(s, session: x)
            let busy = x.isLive && (x.kind == .agent || AppStore.isBusy(x))
            try await gate(s, lvl, busy ? .destroy : .act, scope: sc, "close \(s.displayTitle(x))\(busy ? ", stopping what runs in it" : "")")
            s.closeSession(x.id, confirmRunning: false)
            return "Closed."
        },
        MCPTool(name: "rename_session", summary: "Rename a session's tab.", params: [MCPParam(name: "session", about: "Session id or title"), MCPParam(name: "title", about: "New title")]) { s, a in
            let x = try session(s, a)
            let t = try a.need("title")
            try await gate(s, general(s), .act, scope: generalScope, "rename \(short(s.displayTitle(x))) to \(short(t))")
            s.renameSession(x.id, to: t)
            return "Renamed."
        },
    ]

    static let gitTools: [MCPTool] = [
        MCPTool(name: "git", summary: "Git in a project: stage, unstage, stage_all, unstage_all, commit, fetch, pull, push, switch_branch, create_branch or discard (the user confirms discards).",
                params: [MCPParam(name: "project", about: "Project or repository name or id"), MCPParam(name: "action", about: "stage, unstage, stage_all, unstage_all, commit, fetch, pull, push, switch_branch, create_branch, discard"),
                         MCPParam(name: "paths", about: "For stage, unstage and discard: paths, one per line", required: false),
                         MCPParam(name: "message", about: "For commit", required: false), MCPParam(name: "branch", about: "For switch_branch and create_branch", required: false)]) { s, a in
            let p = try project(s, a)
            let action = try a.need("action").lowercased()
            var paths = a.list("paths")
            let git = s.svc(p).git
            if ["stage", "unstage", "discard"].contains(action), paths.isEmpty { throw MCPError("Name the paths to \(action).") }
            if let b = a.str("branch"), b.hasPrefix("-") { throw MCPError("A branch name can't start with -.") }
            if action == "discard" {
                try check(general(s), .destroy, scope: generalScope)
                s.requestDiscard(p.id, paths)
                return "Asked the user in Brix to confirm discarding \(paths.count) file\(paths.count == 1 ? "" : "s")."
            }
            guard ["stage", "unstage", "stage_all", "unstage_all", "commit", "fetch", "pull", "push", "switch_branch", "create_branch"].contains(action) else {
                throw MCPError("Unknown Git action “\(action)”.")
            }
            if action == "commit" { _ = try a.text("message") }
            if action == "switch_branch" || action == "create_branch" { _ = try a.need("branch") }
            if action == "stage_all" || action == "unstage_all" {
                let now = try await git.status(p)
                paths = (action == "stage_all" ? now.unstaged : now.staged).map(\.path)
                if paths.isEmpty { return "Nothing to \(action == "stage_all" ? "stage" : "unstage")." }
            }
            let detail = [a.str("message"), a.str("branch"), paths.isEmpty ? nil : paths.joined(separator: "\n")].compactMap { $0 }.joined(separator: "\n")
            try await gate(s, general(s), .act, scope: generalScope, "\(action.replacingOccurrences(of: "_", with: " ")) in \(p.name)", detail: detail)
            let state: GitRepoState
            switch action {
            case "stage", "stage_all": state = try await git.stage(p, paths: paths)
            case "unstage", "unstage_all": state = try await git.unstage(p, paths: paths)
            case "commit": state = try await git.commit(p, message: try a.text("message"))
            case "fetch": state = try await git.fetch(p)
            case "pull": state = try await git.pull(p)
            case "push": state = try await git.push(p)
            case "switch_branch": state = try await git.switchBranch(p, to: try a.need("branch"))
            default: state = try await git.createBranch(p, name: try a.need("branch"))
            }
            s.setGit(p.id, state)
            return "Done. \(state.branch): \(state.changedFileCount) changed (\(state.staged.count) staged), ↑\(state.ahead) ↓\(state.behind)."
        },
    ]

    static let serverTools: [MCPTool] = [
        MCPTool(name: "list_servers", summary: "SSH servers AI apps may use, with environment, connection and last health reading.") { s, _ in
            list("Servers", s.library.hosts.filter { visible(s, $0) }.map { line(s, $0) })
        },
        MCPTool(name: "server_health", summary: "Read a server's CPU, memory, disk, load, uptime and OS now.", params: [MCPParam(name: "server", about: "Server name or id")]) { s, a in
            let h = try host(s, a)
            try check(level(s, .servers, h.tag), .read, scope: scope(.servers, h.tag))
            let m = try await s.svc(h).metrics.metrics(h)
            s.hostMetrics[h.id] = m
            let mem = m.memoryBytes.map { " (\(HostDetail.sizes($0)))" } ?? ""
            let disk = m.diskBytes.map { " (\(HostDetail.sizes($0)))" } ?? ""
            return "\(h.name): CPU \(Int(m.cpu * 100))%, memory \(Int(m.memory * 100))%\(mem), disk \(Int(m.disk * 100))%\(disk), load \(m.load), up \(m.uptime), \(m.os)"
        },
        MCPTool(name: "run_on_server", summary: "Run a shell command on a server over SSH and return its output (up to 2 minutes).",
                params: [MCPParam(name: "server", about: "Server name or id"), MCPParam(name: "command", about: "Shell command")]) { s, a in
            let h = try host(s, a)
            let cmd = try a.text("command")
            guard !h.isSample else { throw MCPError("\(h.name) is a sample server.") }
            try await gate(s, level(s, .servers, h.tag), .act, scope: scope(.servers, h.tag), "run a command on \(h.name) (\(h.tag.label))", detail: cmd, rememberable: false)
            let r = try await SSHCommand.run(h, password: s.hostPassword(h), remote: cmd, timeout: 120)
            let out = (r.stdout + (r.stderr.isEmpty ? "" : "\n[stderr]\n" + r.stderr))
            return "exit \(r.status)\n" + String(out.suffix(30_000))
        },
        MCPTool(name: "open_server_shell", summary: "Open a server's shell in Brix, for the user to see. Type into it with send_to_session.",
                params: [MCPParam(name: "server", about: "Server name or id"), MCPParam(name: "project", about: "Open it in this project's workspace", required: false)]) { s, a in
            let h = try host(s, a)
            let p = a.str("project") == nil ? nil : try project(s, a)
            try await gate(s, level(s, .servers, h.tag), .act, scope: scope(.servers, h.tag), "open a shell on \(h.name) (\(h.tag.label))")
            let before = Set(s.sessions.map(\.id))
            s.openServerShell(h.id, project: p?.id)
            guard let x = s.sessions.first(where: { !before.contains($0.id) && $0.hostID == h.id }) else { throw MCPError("Brix didn't open a shell on \(h.name).") }
            return "Opened a shell on \(h.name). Session: \(x.id) (read it with read_session)."
        },
        MCPTool(name: "connect_server", summary: "Connect Brix to a server (checks the login and reads its health).", params: [MCPParam(name: "server", about: "Server name or id")]) { s, a in
            let h = try host(s, a)
            try await gate(s, level(s, .servers, h.tag), .act, scope: scope(.servers, h.tag), "connect to \(h.name) (\(h.tag.label))")
            s.performConnect(h, openShell: false, project: nil)
            return "Connecting to \(h.name). Check list_servers for the result."
        },
        MCPTool(name: "disconnect_server", summary: "Disconnect a server and close its sessions.", params: [MCPParam(name: "server", about: "Server name or id")]) { s, a in
            let h = try host(s, a)
            let open = s.sessions.filter { $0.hostID == h.id }.count
            try await gate(s, level(s, .servers, h.tag), open > 0 ? .destroy : .act, scope: scope(.servers, h.tag),
                           "disconnect \(h.name)\(open > 0 ? " and close its \(open) session\(open == 1 ? "" : "s")" : "")")
            s.disconnect(h.id)
            return "Disconnected \(h.name)."
        },
        MCPTool(name: "add_server", summary: "Save a new SSH server in Brix. Needs the general level and the chosen environment's server level.",
                params: [MCPParam(name: "name", about: "Display name"), MCPParam(name: "host", about: "Host name or IP"), MCPParam(name: "user", about: "SSH user"),
                         MCPParam(name: "environment", about: "prod, stage, dev, personal or local"),
                         MCPParam(name: "port", about: "Default 22", required: false), MCPParam(name: "key_path", about: "Private key path; default ~/.ssh/id_ed25519", required: false)]) { s, a in
            guard let tag = EnvTag(rawValue: try a.need("environment").lowercased()) else { throw MCPError("environment is prod, stage, dev, personal or local.") }
            var h = SSHHost(id: "h-\(UUID().uuidString.prefix(8).lowercased())", name: try a.need("name"), host: try a.need("host"), user: try a.need("user"), tag: tag)
            if SSHCommand.invalidPart(h.host) || SSHCommand.invalidPart(h.user) || h.host.contains("@") || h.user.contains("@") {
                throw MCPError("host and user can't start with - or contain spaces or @.")
            }
            if let v = a.str("port") {
                guard let n = Int(v), (1...65535).contains(n) else { throw MCPError("port is 1 to 65535.") }
                h.port = n
            }
            if let k = a.str("key_path") { h.keyPath = k }
            // Saved already (under any tag): adding it again under a looser one would get round its limits.
            let saved = { s.library.hosts.first(where: { $0.host.caseInsensitiveCompare(h.host) == .orderedSame && $0.port == h.port }) }
            if let old = saved() { throw MCPError("\(h.host):\(h.port) is saved already as \(old.name).") }
            try await gate(s, min(general(s), level(s, .servers, tag)), .act, scope: "Adding \(tag.name) servers",
                           "add a \(tag.label) server: \(short(h.name)) (\(short(h.address)))")
            if let old = saved() { throw MCPError("\(h.host):\(h.port) is saved already as \(old.name).") }
            s.saveHost(h, password: nil)
            return "Added \(h.name) [\(h.id)]."
        },
        MCPTool(name: "remove_server", summary: "Remove a saved server from Brix. The user confirms in Brix.", params: [MCPParam(name: "server", about: "Server name or id")]) { s, a in
            let h = try host(s, a)
            try check(level(s, .servers, h.tag), .destroy, scope: scope(.servers, h.tag))
            s.requestRemoveHost(h.id)
            return "Asked the user in Brix to confirm removing \(h.name). Check list_servers for the result."
        },
    ]

    static let databaseTools: [MCPTool] = [
        MCPTool(name: "list_databases", summary: "Database connections AI apps may use, with environment, agent access and status.") { s, _ in
            list("Databases", s.library.databases.filter { visible(s, $0) }.map { line(s, $0) })
        },
        MCPTool(name: "database_schema", summary: "Tables and columns of a database.", params: [MCPParam(name: "database", about: "Database name or id")]) { s, a in
            let d = try database(s, a)
            _ = try dbOp(d, sql: nil)
            try check(level(s, .databases, d.tag), .read, scope: scope(.databases, d.tag))
            let (code, text) = await AgentDBGateway.shared.schema(d, store: s)
            if code != 200 { throw MCPError(text) }
            return text
        },
        MCPTool(name: "query_database", summary: "Run one SQL statement. Follows the database's Agent access in Brix and the environment's setting. Reads run in a read-only transaction; secret-looking columns come back hidden.",
                params: [MCPParam(name: "database", about: "Database name or id"), MCPParam(name: "sql", about: "One SQL statement")]) { s, a in
            let d = try database(s, a)
            let sql = try a.text("sql")
            var op = try dbOp(d, sql: sql)
            if op == .act, SQLText.variants(sql, d.kind).contains(where: { $0.range(of: #"^\s*(insert|update)\b"#, options: [.regularExpression, .caseInsensitive]) == nil }) { op = .destroy }
            try await gate(s, level(s, .databases, d.tag), op, scope: scope(.databases, d.tag), "write to \(d.name) (\(d.tag.label))", detail: sql, rememberable: false)
            let (code, text) = await AgentDBGateway.shared.run(sql, on: d, unlock: op == .act, store: s)
            if code != 200 { throw MCPError(text) }
            return text
        },
        MCPTool(name: "set_database_read_only", summary: "Turn a database connection's read-only lock on or off. Turning it off always asks the user.",
                params: [MCPParam(name: "database", about: "Database name or id"), MCPParam(name: "read_only", about: "true or false")]) { s, a in
            let d = try database(s, a)
            guard let on = a.bool("read_only") else { throw MCPError("Give read_only: true or false.") }
            try await gate(s, level(s, .databases, d.tag), on ? .act : .destroy, scope: scope(.databases, d.tag), "\(on ? "lock" : "unlock") \(d.name) (\(d.tag.label))")
            s.setReadOnly(d, on)
            return "\(d.name) is \(on ? "read only" : "writable") now."
        },
        MCPTool(name: "add_database", summary: "Save a new database connection in Brix (PostgreSQL, MySQL or SQLite). The password goes to the Keychain. Needs the general level and the chosen environment's database level.",
                params: [MCPParam(name: "name", about: "Display name"), MCPParam(name: "kind", about: "postgres, mysql or sqlite"),
                         MCPParam(name: "environment", about: "prod, stage, dev, personal or local"),
                         MCPParam(name: "host", about: "Default localhost", required: false), MCPParam(name: "port", about: "Default for the kind", required: false),
                         MCPParam(name: "database", about: "Database name", required: false), MCPParam(name: "user", about: "User", required: false),
                         MCPParam(name: "password", about: "Password", required: false), MCPParam(name: "file", about: "SQLite file path", required: false)]) { s, a in
            guard let kind = DBKind(rawValue: try a.need("kind").lowercased()) else { throw MCPError("kind is postgres, mysql or sqlite.") }
            guard let tag = EnvTag(rawValue: try a.need("environment").lowercased()) else { throw MCPError("environment is prod, stage, dev, personal or local.") }
            var d = DatabaseConnection(id: "db-\(UUID().uuidString.prefix(8).lowercased())", name: try a.need("name"), kind: kind, tag: tag)
            d.host = a.str("host") ?? "localhost"
            d.port = kind == .mysql ? 3306 : 5432
            if let v = a.str("port") {
                guard let n = Int(v), (1...65535).contains(n) else { throw MCPError("port is 1 to 65535.") }
                d.port = n
            }
            d.database = a.str("database") ?? ""
            d.user = a.str("user") ?? ""
            d.filePath = a.str("file").map { ($0 as NSString).expandingTildeInPath } ?? ""
            let same = { (o: DatabaseConnection) in
                o.kind == d.kind && (d.kind == .sqlite ? o.filePath == d.filePath
                    : o.host.caseInsensitiveCompare(d.host) == .orderedSame && o.port == d.port && o.database == d.database)
            }
            if let old = s.library.databases.first(where: same) { throw MCPError("That database is saved already as \(old.name).") }
            try await gate(s, min(general(s), level(s, .databases, tag)), .act, scope: "Adding \(tag.name) databases",
                           "add a \(tag.label) database: \(short(d.name)) (\(kind.label))", detail: d.kind == .sqlite ? d.filePath : "\(d.user)@\(d.host):\(d.port)/\(d.database)")
            if let old = s.library.databases.first(where: same) { throw MCPError("That database is saved already as \(old.name).") }
            s.saveDatabase(d, password: a.raw["password"] as? String)
            return "Added \(d.name) [\(d.id)]. Agents get schema access only until the user changes its Agent access in Brix."
        },
        MCPTool(name: "remove_database", summary: "Remove a saved database connection (the database itself isn't touched). The user confirms in Brix.",
                params: [MCPParam(name: "database", about: "Database name or id")]) { s, a in
            let d = try database(s, a)
            try check(level(s, .databases, d.tag), .destroy, scope: scope(.databases, d.tag))
            s.requestRemoveDatabase(d.id)
            return "Asked the user in Brix to confirm removing \(d.name). Check list_databases for the result."
        },
    ]

    static func docker(_ s: AppStore, sample: Bool) -> DockerService { sample ? s.services.mock.docker : s.services.live.docker }

    static let dockerTools: [MCPTool] = [
        MCPTool(name: "list_containers", summary: "Docker containers and compose stacks AI apps may use, local and on servers, as Brix last read them.") { s, _ in
            let cs = s.allDocker.filter { visible(s, $0) }
            let st = s.allStacks.filter { visible(s, $0) }
            return list("Containers", cs.map { line(s, $0) }) + "\n\n"
                + list("Compose stacks", st.map { "\($0.name) [\($0.id)] · \($0.status) · \($0.hostID.flatMap(s.host).map { "on \($0.name)" } ?? "local")" })
        },
        MCPTool(name: "container_logs", summary: "A container's recent log lines.",
                params: [MCPParam(name: "container", about: "Container name or id"), MCPParam(name: "lines", about: "Default 100, up to 1000", required: false)]) { s, a in
            let c = try container(s, a)
            let t = tag(s, docker: c.hostID)
            try check(level(s, .servers, t), .read, scope: scope(.servers, t))
            let rows = try await docker(s, sample: c.isSample).logs(c, host: c.hostID.flatMap(s.host))
            return rows.suffix(min(max(a.int("lines") ?? 100, 1), 1000)).joined(separator: "\n")
        },
        MCPTool(name: "container_action", summary: "Start, stop or restart a container, and wait for Docker's answer.",
                params: [MCPParam(name: "container", about: "Container name or id"), MCPParam(name: "action", about: "start, stop or restart")]) { s, a in
            let c = try container(s, a)
            guard let act = DockerAction(rawValue: try a.need("action").lowercased()) else { throw MCPError("action is start, stop or restart.") }
            let t = tag(s, docker: c.hostID)
            try await gate(s, level(s, .servers, t), .act, scope: scope(.servers, t), "\(act.rawValue) the container \(c.name) (\(t.label))")
            let updated = try await docker(s, sample: c.isSample).perform(act, on: c, host: c.hostID.flatMap(s.host))
            await s.refreshDocker()
            return "\(c.name) is \(updated.state) now."
        },
        MCPTool(name: "container_shell", summary: "Open a shell inside a running container in Brix. Type into it with send_to_session.",
                params: [MCPParam(name: "container", about: "Container name or id"), MCPParam(name: "project", about: "Open it in this project's workspace", required: false)]) { s, a in
            let c = try container(s, a)
            guard c.state == .running else { throw MCPError("\(c.name) isn't running. Start it with container_action.") }
            let p = a.str("project") == nil ? nil : try project(s, a)
            let t = tag(s, docker: c.hostID)
            try await gate(s, level(s, .servers, t), .act, scope: scope(.servers, t), "open a shell in \(c.name) (\(t.label))")
            guard s.allDocker.first(where: { $0.id == c.id })?.state == .running else { throw MCPError("\(c.name) stopped while waiting.") }
            let target = p?.id ?? s.currentProjectID
            let cmd = docker(s, sample: c.isSample).shellCommand(c, host: c.hostID.flatMap(s.host))
            let x = s.newTerminal(project: target, title: "\(c.name) shell", kind: .shell, command: cmd, attach: target != nil)
            if let i = s.sessions.firstIndex(where: { $0.id == x.id }) { s.sessions[i].envTag = t }
            if target == nil { s.route = .terminals; s.focusedSessionID = x.id }
            return "Opened a shell in \(c.name). Session: \(x.id) (read it with read_session)."
        },
        MCPTool(name: "compose", summary: "Run docker compose up, down, restart, stop or pull on a stack, and wait for it. down asks the user.",
                params: [MCPParam(name: "stack", about: "Stack name or id"), MCPParam(name: "action", about: "up, down, restart, stop or pull")]) { s, a in
            let st = try stack(s, a)
            guard let act = ComposeAction(rawValue: try a.need("action").lowercased()) else { throw MCPError("action is up, down, restart, stop or pull.") }
            let t = tag(s, docker: st.hostID)
            try await gate(s, level(s, .servers, t), act == .down ? .destroy : .act, scope: scope(.servers, t), "compose \(act.rawValue) \(st.name) (\(t.label))")
            try await docker(s, sample: st.isSample).compose(act, st, host: st.hostID.flatMap(s.host))
            await s.refreshDocker()
            return "compose \(act.rawValue) finished on \(st.name)."
        },
    ]
}
