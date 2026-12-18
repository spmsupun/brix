import XCTest
@testable import Brix

@MainActor
final class MCPTests: XCTestCase {
    /// Servers and databases start Off everywhere; saved choices win; a value this
    /// build can't read turns that map back to Off.
    func testSettingsDefaultsAndDecoding() throws {
        let d = MCPSettings()
        XCTAssertFalse(d.enabled)
        XCTAssertEqual(d.general, .ask)
        for t in EnvTag.allCases {
            XCTAssertEqual(d.access(.servers, t), .off)
            XCTAssertEqual(d.access(.databases, t), .off)
        }
        let s = try JSONDecoder().decode(MCPSettings.self, from: Data(#"{"enabled":true,"servers":{"dev":"allow"},"databases":{"dev":"read","prod":"bogus"}}"#.utf8))
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.access(.servers, .dev), .allow)
        XCTAssertEqual(s.access(.servers, .prod), .off)
        XCTAssertEqual(s.access(.databases, .dev), .off, "a bad value drops the whole map")
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).mcp.enabled)
        XCTAssertEqual(min(MCPAccess.allow, .read), .read)
    }

    func testAccessLevels() {
        XCTAssertThrowsError(try MCPTools.check(.off, .read, scope: "x"))
        XCTAssertNoThrow(try MCPTools.check(.read, .read, scope: "x"))
        XCTAssertThrowsError(try MCPTools.check(.read, .act, scope: "x"))
        XCTAssertThrowsError(try MCPTools.check(.read, .destroy, scope: "x"))
        XCTAssertNoThrow(try MCPTools.check(.ask, .destroy, scope: "x"))
        XCTAssertNoThrow(try MCPTools.check(.allow, .act, scope: "x"))
    }

    /// A database's own Agent access applies on top of the environment level.
    func testDatabaseAgentAccess() throws {
        var d = DatabaseConnection(id: "d", name: "app", kind: .postgres, tag: .dev)
        d.agentAccess = .none
        XCTAssertThrowsError(try MCPTools.dbOp(d, sql: nil))
        d.agentAccess = .schema
        XCTAssertEqual(try MCPTools.dbOp(d, sql: nil), .read)
        XCTAssertThrowsError(try MCPTools.dbOp(d, sql: "select 1"))
        d.agentAccess = .read
        XCTAssertEqual(try MCPTools.dbOp(d, sql: "select * from users"), .read)
        XCTAssertThrowsError(try MCPTools.dbOp(d, sql: "delete from users"))
        d.agentAccess = .write
        XCTAssertEqual(try MCPTools.dbOp(d, sql: "delete from users where id = 1"), .act)
        XCTAssertThrowsError(try MCPTools.dbOp(d, sql: "select pg_read_file('/etc/passwd')"))
        d.readOnly = true
        XCTAssertThrowsError(try MCPTools.dbOp(d, sql: "delete from users where id = 1"))
    }

    /// Names in prompt titles stay on one short line; two items with one name is an error, not a guess.
    func testShortNamesAndAmbiguity() throws {
        XCTAssertEqual(MCPTools.short("a\nb"), "a b")
        XCTAssertEqual(MCPTools.short(String(repeating: "x", count: 100)).count, 60)
        let items = ["a", "b"]
        XCTAssertNil(try MCPTools.lookup(items, "c", id: { $0 }, name: { _ in "same" }, what: "thing"))
        XCTAssertThrowsError(try MCPTools.lookup(items, "same", id: { $0 }, name: { _ in "same" }, what: "thing"))
    }

    /// Agents Brix starts get its MCP server for that run, and only while it's on.
    func testAgentLaunchAddsMCPServer() {
        let path = "/Users/x/Library/Application Support/Brix/bin/brix-mcp"
        let claude = AgentConfig.builtins.first { $0.binary == "claude" }!
        let codex = AgentConfig.builtins.first { $0.binary == "codex" }!
        XCTAssertFalse(claude.launchCommand(resourceNames: []).contains("--mcp-config"))
        let c = claude.launchCommand(resourceNames: [], sessionID: "abc-123", mcp: path)
        XCTAssertTrue(c.contains(#"--mcp-config '{"mcpServers":{"brix":{"command":"/Users/x/Library/Application Support/Brix/bin/brix-mcp"}}}'"#), c)
        XCTAssertTrue(c.contains("--session-id abc-123"))
        let x = codex.launchCommand(resourceNames: [], sessionID: "abc-123", resume: true, mcp: path)
        XCTAssertTrue(x.hasSuffix(" resume abc-123"), x)
        XCTAssertTrue(x.contains(#"-c 'mcp_servers.brix.command="/Users/x/Library/Application Support/Brix/bin/brix-mcp"'"#), x)
    }

    /// Paths stay inside the project, whether or not they exist yet, through /tmp's symlink too.
    func testInsideProject() throws {
        let dir = URL(fileURLWithPath: "/tmp/mcp-inside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("out").path, withDestinationPath: "/etc")
        let p = Project(id: "p", name: "p", path: "/private" + dir.path, language: "", framework: "", hue: .violet, isPinned: false, lastOpened: Date())
        XCTAssertEqual(try MCPTools.inside(p, ""), "")
        XCTAssertEqual(try MCPTools.inside(p, "src/new/a.txt"), "src/new/a.txt")
        try "x".write(to: dir.appendingPathComponent("src/a.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try MCPTools.inside(p, "/src/a.txt"), "src/a.txt")
        XCTAssertThrowsError(try MCPTools.inside(p, "../../etc/passwd"))
        XCTAssertThrowsError(try MCPTools.inside(p, "out/passwd"))
    }

    /// Always Allow answers are kept (and decode from older settings as none).
    func testAlwaysAllowedDecodes() throws {
        XCTAssertTrue(MCPSettings().alwaysAllowed.isEmpty)
        let s = try JSONDecoder().decode(MCPSettings.self, from: Data(#"{"alwaysAllowed":{"write_file/|P":"write file · P"}}"#.utf8))
        XCTAssertEqual(s.alwaysAllowed["write_file/|P"], "write file · P")
    }

    /// Secrets files are never read; files that run by themselves count as serious writes.
    func testSensitiveFiles() {
        for f in [".env", "app/.env.production", "id_ed25519", "certs/server.pem", "aws/credentials", ".netrc"] { XCTAssertTrue(MCPTools.secretFile(f), f) }
        for f in ["src/env.ts", "README.md", "keys.txt"] { XCTAssertFalse(MCPTools.secretFile(f), f) }
        for f in [".git/hooks/pre-commit", ".claude/settings.json", ".vscode/tasks.json", ".envrc", ".mcp.json", "CLAUDE.md", "scripts/run.sh", ".github/workflows/ci.yml"] { XCTAssertTrue(MCPTools.runsCode(f), f) }
        for f in ["package.json", "Makefile", "Taskfile.yml", "brix.json"] { XCTAssertTrue(MCPTools.runsCode(f), f) }
        for f in ["src/app.ts", "docs/guide.md", "src/data.json"] { XCTAssertFalse(MCPTools.runsCode(f), f) }
    }

    /// Secret values and credential headers never come back in a reply.
    func testRedact() {
        let curl = "curl -X GET 'https://api.x.io/v1?key=s3cr3tvalue' -H 'Authorization: Bearer tok_123456' -H 'Accept: json'"
        let r = MCPTools.redact(curl, ["s3cr3tvalue"])
        XCTAssertFalse(r.contains("s3cr3tvalue"))
        XCTAssertFalse(r.contains("tok_123456"))
        XCTAssertTrue(r.contains("Accept: json"))
        XCTAssertEqual(MCPTools.redact("Cookie: a=b\nX-Other: 1", []), "Cookie: ••••\nX-Other: 1")
    }

    func testToolNamesAreUniqueAndDescribed() {
        let names = MCPTools.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        for t in MCPTools.all {
            let schema = t.descriptor["inputSchema"] as? [String: Any]
            XCTAssertEqual(schema?["type"] as? String, "object", t.name)
            XCTAssertFalse(t.summary.isEmpty, t.name)
        }
    }

    /// The key is checked, notifications get no reply, and bad input gets JSON-RPC errors.
    func testRequestHandling() async throws {
        let server = BrixMCPServer.shared
        let saved = server.token
        defer { server.token = saved }
        server.token = String(repeating: "k", count: 40)
        func req(_ body: String, key: String? = nil) -> AgentDBGateway.Request {
            AgentDBGateway.Request(path: "/mcp", headers: ["authorization": "Bearer \(key ?? server.token)"], body: Data(body.utf8))
        }
        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let denied = await server.handle(req(ping, key: "wrong"))
        XCTAssertEqual(denied.0, 401)
        let ok = await server.handle(req(ping))
        XCTAssertEqual(ok.0, 200)
        let note = await server.handle(req(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertEqual(note.0, 202)
        let badReply = await server.handle(req("not json"))
        let bad = try XCTUnwrap(badReply.1)
        XCTAssertEqual(((try JSONSerialization.jsonObject(with: bad) as? [String: Any])?["error"] as? [String: Any])?["code"] as? Int, -32700)
        let unknownReply = await server.handle(req(#"{"jsonrpc":"2.0","id":"x","method":"tools/call","params":{"name":"nope"}}"#))
        let unknown = try XCTUnwrap(unknownReply.1)
        let u = try JSONSerialization.jsonObject(with: unknown) as? [String: Any]
        XCTAssertEqual(u?["id"] as? String, "x")
        XCTAssertNotNil(u?["error"])
        XCTAssertTrue(BrixMCPServer.same("abc", "abc"))
        XCTAssertFalse(BrixMCPServer.same("abc", "abd"))
    }

    /// With Brix not running, the bridge answers each request with a valid error
    /// for its own id (escaped), and stays quiet for notifications.
    func testBridgeWithoutBrix() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try BrixMCPServer.installBridge(in: dir)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [dir.appendingPathComponent("brix-mcp").path]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        try p.run()
        let lines = [#"{"jsonrpc":"2.0","method":"notifications/initialized","params":{"id":3}}"#,
                     #"{"jsonrpc":"2.0","params":{"id":9},"id":"a\"b,}","method":"ping"}"#,
                     #"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#]
        input.fileHandleForWriting.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(out.count, 2)
        let ids = try out.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])["id"] }
        XCTAssertEqual(ids.first as? String, "a\"b,}")
        XCTAssertEqual(ids.last as? Int, 7)
    }
}
