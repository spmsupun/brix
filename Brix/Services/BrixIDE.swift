import Foundation
import Network
import AppKit

/// An edit Claude Code wants to make, shown in Brix for Accept or Reject.
struct IDEDiff: Identifiable, Equatable {
    let id = UUID()
    /// Claude's name for the diff; it closes it by this name.
    var tab: String
    /// Absolute path.
    var path: String
    var old: String
    var new: String
    /// No file there yet (not merely empty or unreadable).
    var isNew = false
    /// Why Brix can't show it for review (unreadable, not text, too big); nil when it can.
    var unreviewable: String? = nil
    /// The diff's lines, worked out once off the main thread.
    var lines: [(String, String)] = []
    static func == (a: IDEDiff, b: IDEDiff) -> Bool { a.id == b.id }
}

/// Brix as Claude Code's IDE, the way the VS Code extension is: a WebSocket MCP
/// server on 127.0.0.1 announced in `~/.claude/ide/<port>.lock`. One per top-level
/// project, so a Claude session only hears about selections in its own project.
/// Claude Code shows its edits here as diffs to accept or reject. Claude sessions
/// in Brix terminals connect on their own (CLAUDE_CODE_SSE_PORT); others connect
/// with /ide from a project folder.
///
/// ponytail: the protocol is Claude Code's own and undocumented (read from Claude
/// Code 2.1.330). If it changes, Claude falls back to asking in its terminal.
@MainActor @Observable
final class BrixIDEServer {
    static let shared = BrixIDEServer()

    /// A listener for one project.
    private final class Endpoint {
        let project: ProjectID
        var folder: String
        let listener: NWListener
        var port: UInt16?
        init(project: ProjectID, folder: String, listener: NWListener) { self.project = project; self.folder = folder; self.listener = listener }
    }

    @ObservationIgnored private var endpoints: [ProjectID: Endpoint] = [:]
    @ObservationIgnored private var token = ""
    @ObservationIgnored private weak var store: AppStore?
    /// Connected Claude Code sessions and the project each came in through.
    @ObservationIgnored private var clients: [ObjectIdentifier: (connection: NWConnection, project: ProjectID)] = [:]
    /// openDiff calls waiting for the user, by diff id.
    @ObservationIgnored private var waiting: [UUID: (connection: NWConnection, request: Any, timer: Task<Void, Never>?)] = [:]
    @ObservationIgnored private var pendingSelection: Task<Void, Never>?
    /// Projects whose listener failed: not retried until the setting is turned off and on.
    @ObservationIgnored private var failed: Set<ProjectID> = []
    /// Claude Code sessions connected now.
    private(set) var connected = 0
    /// Diffs waiting for Accept or Reject, oldest first.
    private(set) var diffs: [IDEDiff] = []
    /// The editor's last selection: absolute path and 0-based lines.
    @ObservationIgnored private(set) var selection: (path: String, start: Int, end: Int)?

    /// Longest Claude may wait on a diff before Brix says no for the user (seconds).
    static let answerTimeout: UInt64 = 30 * 60
    /// Largest message taken, and largest selection sent.
    nonisolated static let maxMessage = 8 << 20
    static let maxSelection = 100_000
    /// Most diff lines shown for review; a bigger edit is answered in Claude's terminal.
    static let maxReviewLines = 2000

    nonisolated static var lockDir: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/ide") }

    /// The port Claude sessions in this project (or one of its repositories) use.
    func port(for project: ProjectID?) -> UInt16? {
        guard let store, let p = project.flatMap(store.project) else { return nil }
        return endpoints[Self.root(p)]?.port
    }

    /// The project whose folder Claude is told about: a repository's parent, but a worktree itself.
    nonisolated static func root(_ p: Project) -> ProjectID { p.worktreeOf != nil ? p.id : p.parentID ?? p.id }

    /// Starts, stops or updates listeners to match the setting and the projects.
    func sync(store: AppStore) {
        self.store = store
        guard store.settings.claudeIDE else { stopAll(); failed = []; return }
        if endpoints.isEmpty { token = UUID().uuidString.lowercased(); Self.sweep() }
        let wanted = Dictionary(store.library.projects.filter { Self.root($0) == $0.id && !$0.isSample }.map { ($0.id, $0.expandedPath) }, uniquingKeysWith: { a, _ in a })
        for id in endpoints.keys where wanted[id] == nil { stop(id) }
        for (id, folder) in wanted where !failed.contains(id) {
            if let e = endpoints[id] {
                if e.folder != folder { e.folder = folder; writeLock(e) }
            } else {
                start(id, folder)
            }
        }
    }

    func shutdown() { stopAll() }

    private func start(_ project: ProjectID, _ folder: String) {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = Self.maxMessage
        // Only Claude Code, holding the key from the lock file (readable by this user only).
        ws.setClientRequestHandler(.main) { [token] _, headers in
            let ok = headers.contains { $0.name.lowercased() == "x-claude-code-ide-authorization" && BrixMCPServer.same($0.value, token) }
            return NWProtocolWebSocket.Response(status: ok ? .accept : .reject, subprotocol: ok ? "mcp" : nil)
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        do {
            let l = try NWListener(using: params)
            let e = Endpoint(project: project, folder: folder, listener: l)
            l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c, project) } }
            l.stateUpdateHandler = { [weak self, weak e] state in
                Task { @MainActor in
                    guard let self, let e, self.endpoints[project] === e else { return }
                    switch state {
                    case .ready: e.port = l.port?.rawValue; self.writeLock(e)
                    case .failed(let err):
                        self.stop(project)
                        self.failed.insert(project)
                        self.store?.toast(.error, "Claude Code can't use Brix as its IDE here", detail: err.localizedDescription)
                    default: break
                    }
                }
            }
            endpoints[project] = e
            l.start(queue: .main)
        } catch {
            store?.toast(.error, "Claude Code can't use Brix as its IDE", detail: error.localizedDescription)
        }
    }

    private func stop(_ project: ProjectID) {
        guard let e = endpoints.removeValue(forKey: project) else { return }
        e.listener.cancel()
        if let p = e.port { try? FileManager.default.removeItem(at: Self.lockDir.appendingPathComponent("\(p).lock")) }
        for (id, c) in clients where c.project == project { c.connection.cancel(); clients[id] = nil }
        connected = clients.count
    }

    private func stopAll() {
        // Said no for the user first: a "tab closed" answer would read as accepted.
        for d in diffs { finish(d.id, ["DIFF_REJECTED", d.tab]) }
        for id in Array(endpoints.keys) { stop(id) }
        selection = nil
    }

    /// Lock files a Brix that's no longer running left behind (a crash, a forced stop).
    nonisolated static func sweep(in dir: URL = lockDir) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "lock" {
            guard let d = try? Data(contentsOf: f), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  o["ideName"] as? String == "Brix", let pid = (o["pid"] as? NSNumber)?.int32Value else { continue }
            if kill(pid, 0) != 0, errno == ESRCH { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// The lock file Claude Code looks for, naming this project's folder.
    private func writeLock(_ e: Endpoint) {
        guard let port = e.port else { return }
        let file = Self.lockDir.appendingPathComponent("\(port).lock")
        let body: [String: Any] = ["pid": Int(getpid()), "workspaceFolders": [e.folder], "ideName": "Brix", "transport": "ws",
                                   "runningInWindows": false, "authToken": token]
        do {
            try FileManager.default.createDirectory(at: Self.lockDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? FileManager.default.removeItem(at: file)
            guard let data = BrixMCPServer.json(body) else { throw MCPError("Couldn't write \(file.path)") }
            // Created private (0600) in one step, so the key is never readable by others.
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw MCPError("Couldn't write \(file.path): \(String(cString: strerror(errno)))") }
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try h.write(contentsOf: data)
        } catch {
            store?.toast(.error, "Claude Code can't find Brix as its IDE", detail: error.localizedDescription)
        }
    }

    // MARK: Connections

    private func accept(_ c: NWConnection, _ project: ProjectID) {
        let id = ObjectIdentifier(c)
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    // Stopped meanwhile: not a client of anything.
                    guard self.endpoints[project] != nil else { c.cancel(); return }
                    self.clients[id] = (c, project)
                    self.connected = self.clients.count
                    #if DEBUG
                    if let dir = DebugSnapshot.directory { try? "\(self.connected)".write(toFile: "\(dir)/ide-connected.txt", atomically: true, encoding: .utf8) }
                    #endif
                case .failed, .cancelled:
                    self.clients[id] = nil
                    self.connected = self.clients.count
                    if !self.clients.values.contains(where: { $0.project == project }), let sel = self.selection,
                       Self.owner(of: sel.path, in: self.endpoints.values.map { ($0.project, $0.folder) }) == project { self.selection = nil }
                    // Claude left: its diffs have nobody to answer.
                    for (d, w) in self.waiting where w.connection === c { self.drop(d) }
                default: break
                }
            }
        }
        c.start(queue: .main)
        // A handshake that never finishes doesn't hold the connection.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if self?.clients[id] == nil, c.state != .ready { c.cancel() }
        }
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if meta?.opcode == .close || error != nil || (isComplete && data == nil) { c.cancel(); return }
                if let data, !data.isEmpty, meta?.opcode != .binary { await self.handle(data, from: c) }
                self.receive(c)
            }
        }
    }

    private func send(_ c: NWConnection, _ msg: [String: Any]) {
        guard let data = BrixMCPServer.json(msg) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        c.send(content: data, contentContext: NWConnection.ContentContext(identifier: "mcp", metadata: [meta]), isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                c.cancel()
                self?.store?.toast(.error, "Lost the connection to Claude Code", detail: "Your answer may not have reached it: \(error.localizedDescription). Check Claude's terminal.")
            }
        })
    }

    // MARK: MCP

    static let tools: [[String: Any]] = [
        tool("openDiff", "Show a proposed edit to the user in Brix and wait for Accept or Reject.", ["old_file_path", "new_file_path", "new_file_contents", "tab_name"]),
        tool("close_tab", "Close a diff shown in Brix.", ["tab_name"]),
        tool("closeAllDiffTabs", "Close every diff shown in Brix.", []),
        tool("getDiagnostics", "Errors and warnings Brix knows of for a file (none: Brix's editor doesn't check code).", []),
    ]

    static func tool(_ name: String, _ about: String, _ required: [String]) -> [String: Any] {
        var props: [String: Any] = [:]
        for r in required { props[r] = ["type": "string"] }
        return ["name": name, "description": about, "inputSchema": ["type": "object", "properties": props, "required": required] as [String: Any]]
    }

    /// Two JSON-RPC ids are the same request.
    nonisolated static func sameID(_ a: Any, _ b: Any) -> Bool { (a as AnyObject).isEqual(b) }

    private func handle(_ data: Data, from c: NWConnection) async {
        guard let any = try? JSONSerialization.jsonObject(with: data) else {
            send(c, ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
            return
        }
        // Replies and batches: Claude doesn't send these to an IDE; nothing to answer.
        guard let msg = any as? [String: Any], let method = msg["method"] as? String else { return }
        let params = msg["params"] as? [String: Any] ?? [:]
        guard let id = msg["id"] else {
            // Claude gave up on a request (interrupted, or answered in its terminal).
            if method == "notifications/cancelled", let rid = params["requestId"] {
                for (d, w) in waiting where w.connection === c && Self.sameID(w.request, rid) { drop(d) }
            }
            return
        }
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            reply["result"] = ["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                               "capabilities": ["tools": [String: Any]()],
                               "serverInfo": ["name": "Brix", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"]] as [String: Any]
        case "ping": reply["result"] = [String: Any]()
        case "tools/list": reply["result"] = ["tools": Self.tools]
        case "tools/call":
            let args = params["arguments"] as? [String: Any] ?? [:]
            switch params["name"] as? String ?? "" {
            case "openDiff":
                guard let path = args["new_file_path"] as? String ?? args["old_file_path"] as? String,
                      let new = args["new_file_contents"] as? String, let tab = args["tab_name"] as? String else {
                    reply["error"] = ["code": -32602, "message": "openDiff needs new_file_path, new_file_contents and tab_name"]
                    break
                }
                await openDiff(path: path, oldPath: args["old_file_path"] as? String ?? path, new: new, tab: tab, from: c, request: id)
                return  // answered when the user decides
            case "close_tab":
                // Claude has its answer already (from its terminal): only this session's diff goes.
                for d in diffs where d.tab == args["tab_name"] as? String && waiting[d.id]?.connection === c { finish(d.id, ["DIFF_REJECTED", d.tab]) }
                reply["result"] = Self.text(["TAB_CLOSED"])
            case "closeAllDiffTabs":
                let mine = diffs.filter { waiting[$0.id]?.connection === c }
                for d in mine { finish(d.id, ["DIFF_REJECTED", d.tab]) }
                reply["result"] = Self.text(["CLOSED_\(mine.count)_DIFF_TABS"])
            case "getDiagnostics":
                reply["result"] = Self.text(["[]"])
            default:
                reply["error"] = ["code": -32601, "message": "Unknown tool"]
            }
        default:
            reply["error"] = ["code": -32601, "message": "Method not found: \(method)"]
        }
        send(c, reply)
    }

    /// What's on disk now, for the diff: new (nothing there), the text, or why it can't be shown.
    nonisolated static func readOld(_ path: String) -> (text: String, isNew: Bool, problem: String?) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return ("", true, nil) }
        if isDir.boolValue { return ("", false, "It's a folder.") }
        guard let d = FileManager.default.contents(atPath: path) else { return ("", false, "Brix can't read the file as it is now.") }
        if d.count > maxMessage { return ("", false, "The file is too big to show here.") }
        guard let s = String(data: d, encoding: .utf8) else { return ("", false, "The file isn't UTF-8 text, so Brix can't show what changes.") }
        return (s, false, nil)
    }

    private func openDiff(path: String, oldPath: String, new: String, tab: String, from c: NWConnection, request: Any) async {
        let (old, isNew, problem) = await Task.detached(priority: .userInitiated) { Self.readOld(oldPath) }.value
        let lines = problem != nil ? [] : await Task.detached(priority: .userInitiated) { DiffBlock.lines(ClaudeChat.Diff(old: old, new: new)) }.value
        var d = IDEDiff(tab: tab, path: path, old: old, new: new, isNew: isNew, lines: lines)
        d.unreviewable = problem ?? (lines.count > Self.maxReviewLines ? "This edit is \(lines.count) lines, too long to review here." : nil)
        guard c.state == .ready else { return }
        // Nobody answers forever: past the timeout Brix says no for the user.
        let did = d.id
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.answerTimeout * 1_000_000_000)
            guard !Task.isCancelled, let self, self.waiting[did] != nil else { return }
            let shown = self.diffs.contains { $0.id == did }
            self.finish(did, ["DIFF_REJECTED", tab])
            guard shown else { return }  // answered in Claude's terminal
            self.store?.toast(.info, "Claude's edit was turned down", detail: "Nobody answered it in Brix for \(Self.answerTimeout / 60) minutes: \((path as NSString).lastPathComponent)")
        }
        waiting[d.id] = (c, request, timer)
        diffs.append(d)
        tell(d)
        #if DEBUG
        // Live tests: accept (or reject) on their own, and note what was shown.
        if let mode = ProcessInfo.processInfo.environment["BRIX_TEST_IDE_ANSWER"], let dir = DebugSnapshot.directory {
            try? "\(d.path)\n\(d.new)".write(toFile: "\(dir)/ide-diff.txt", atomically: true, encoding: .utf8)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if mode == "reject" { self.reject(d.id) } else { self.accept(d.id) }
            }
        }
        #endif
    }

    /// A diff waits for the user: make sure they know, even with Brix hidden or in the back.
    private func tell(_ d: IDEDiff) {
        guard let store, DebugSnapshot.directory == nil else { return }
        if !NSApp.isActive || !NSApp.windows.contains(where: { $0.canBecomeMain && $0.isVisible }) {
            NSApp.requestUserAttention(.criticalRequest)
            AgentNotifier.shared.notify(title: "Claude wants to \(d.isNew ? "create" : "edit") \((d.path as NSString).lastPathComponent)",
                                        body: "Review it in Brix: Accept or Reject.", sessionID: "ide-diff", sound: store.settings.notifySound, store: store)
        }
    }

    static func text(_ parts: [String]) -> [String: Any] { ["content": parts.map { ["type": "text", "text": $0] }] }

    // MARK: From the UI

    /// Shows a diff without a Claude session behind it (screenshots and tests).
    func showForTest(_ d: IDEDiff) { diffs.append(d) }

    /// Accept writes nothing: Claude Code makes the edit itself once told.
    func accept(_ id: UUID) {
        guard let d = diffs.first(where: { $0.id == id }), d.unreviewable == nil else { return }
        finish(id, ["FILE_SAVED", d.new])
    }

    func reject(_ id: UUID) {
        guard let d = diffs.first(where: { $0.id == id }) else { return }
        finish(id, ["DIFF_REJECTED", d.tab])
    }

    /// Hides a diff the user will answer in Claude's terminal instead; Claude
    /// closes it (or cancels) once they have, and the timeout still applies.
    func answerInTerminal(_ id: UUID) {
        diffs.removeAll { $0.id == id }
    }

    private func finish(_ id: UUID, _ parts: [String]) {
        diffs.removeAll { $0.id == id }
        guard let w = waiting.removeValue(forKey: id) else { return }
        w.timer?.cancel()
        send(w.connection, ["jsonrpc": "2.0", "id": w.request, "result": Self.text(parts)])
    }

    private func drop(_ id: UUID) {
        waiting.removeValue(forKey: id)?.timer?.cancel()
        diffs.removeAll { $0.id == id }
    }

    // MARK: Editor

    /// The editor's selection moved: Claude Code shows "N lines selected" and uses
    /// them. Only sessions in the file's project hear it, at most every 150 ms.
    func selectionChanged(path: String, text: String, range: NSRange) {
        guard connected > 0 else { return }
        pendingSelection?.cancel()
        pendingSelection = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            let ns = text as NSString
            guard range.location + range.length <= ns.length else { return }
            let a = Self.position(ns, range.location), b = Self.position(ns, range.location + range.length)
            self.selection = range.length > 0 ? (path, a.line, b.character == 0 && b.line > a.line ? b.line - 1 : b.line) : nil
            let picked = range.length > 0 && range.length <= Self.maxSelection ? ns.substring(with: range) : ""
            self.notify(path: path, "selection_changed", [
                "text": picked, "filePath": path, "fileUrl": URL(fileURLWithPath: path).absoluteString,
                "selection": ["start": ["line": a.line, "character": a.character], "end": ["line": b.line, "character": b.character],
                              "isEmpty": range.length == 0] as [String: Any],
            ])
        }
    }

    /// Sends the selected lines (or the file) to Claude Code as @file#Lx-y.
    func mention(path: String) {
        var params: [String: Any] = ["filePath": path]
        if let s = selection, s.path == path { params["lineStart"] = s.start; params["lineEnd"] = s.end }
        notify(path: path, "at_mentioned", params)
    }

    /// Sessions connected for the project holding `path`.
    private func notify(path: String, _ method: String, _ params: [String: Any]) {
        guard let owner = Self.owner(of: path, in: endpoints.values.map { ($0.project, $0.folder) }) else { return }
        for c in clients.values where c.project == owner { send(c.connection, ["jsonrpc": "2.0", "method": method, "params": params]) }
    }

    /// The project whose folder holds `path` (the deepest, if folders nest).
    nonisolated static func owner(of path: String, in folders: [(ProjectID, String)]) -> ProjectID? {
        folders.filter { path.hasPrefix($0.1 + "/") }.max { $0.1.count < $1.1.count }?.0
    }

    /// A Claude session is connected for this project (or its parent folder).
    func connected(in project: ProjectID?) -> Bool {
        guard connected > 0, let store, let p = project.flatMap(store.project) else { return false }
        let top = Self.root(p)
        return clients.values.contains { $0.project == top }
    }

    /// 0-based line and UTF-16 character of an offset, as Claude Code reads them.
    nonisolated static func position(_ ns: NSString, _ loc: Int) -> (line: Int, character: Int) {
        let prefix = ns.substring(to: min(max(loc, 0), ns.length))
        let line = prefix.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        let start = (prefix as NSString).range(of: "\n", options: .backwards)
        return (line, (prefix as NSString).length - (start.location == NSNotFound ? 0 : start.location + 1))
    }
}
