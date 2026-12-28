import XCTest
@testable import Brix

@MainActor
final class LaunchGateTests: XCTestCase {
    func testSessionsStartOneAtATimeAndTheOneOnScreenFirst() async throws {
        let g = LaunchGate()
        g.gap = 30_000_000
        var started: [String] = []
        g.run("now") { started.append("now") }
        g.hold { for id in ["a", "b", "c", "d"] { g.run(id) { started.append(id) } } }
        XCTAssertEqual(started, ["now"], "held ones wait")
        g.startNow("c")
        g.drop("d")
        XCTAssertEqual(started, ["now", "c"])
        let end = Date().addingTimeInterval(3)
        while started.count < 4, Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(started, ["now", "c", "a", "b"], "a closed one never starts")
    }
}

final class PermissionPromptTests: XCTestCase {
    private let bash = """
    ⏺ I'll clean the build folder.
    ────────────────────────────────────────
     Bash command

       rm -rf build
       Remove build output

     Do you want to proceed?
     ❯ 1. Yes
       2. Yes, and don't ask again for rm commands
       3. No
    """.components(separatedBy: "\n")

    func testWholeRequestIsRead() {
        XCTAssertEqual(BrixTerminalView.permissionPrompt(bash), "Bash command\nrm -rf build\nRemove build output\nDo you want to proceed?")
    }

    func testBoxedPrompt() {
        let boxed = ["╭────────────╮", "│ Bash command │", "│   ls -la     │", "│ Do you want to proceed? │", "│ ❯ 1. Yes │", "│   2. No │", "╰────────────╯"]
        XCTAssertEqual(BrixTerminalView.permissionPrompt(boxed), "Bash command\nls -la\nDo you want to proceed?")
    }

    func testARuleInsideTheCommandIsNotTheTop() {
        var l = bash
        l.insert("       echo done", at: 5)
        l.insert("   ──────────", at: 5)
        XCTAssertEqual(BrixTerminalView.permissionPrompt(l), "Bash command\nrm -rf build\n──────────\necho done\nRemove build output\nDo you want to proceed?")
    }

    func testNotOfferedWhenYesIsNotTheHighlightedChoice() {
        XCTAssertNil(BrixTerminalView.permissionPrompt(bash.map { $0.replacingOccurrences(of: "❯ 1. Yes", with: "  1. Yes").replacingOccurrences(of: "  3. No", with: "❯ 3. No") }))
        XCTAssertNil(BrixTerminalView.permissionPrompt(bash.map { $0.replacingOccurrences(of: "1. Yes", with: "1. PostgreSQL") }), "a question's first answer isn't a permission")
    }

    func testNotOfferedWhenTheTopHasScrolledOff() {
        XCTAssertNil(BrixTerminalView.permissionPrompt(Array(bash.dropFirst(2))))
    }

    func testAllowNeedsRoomForTheWholeRequest() {
        XCTAssertTrue(AgentNotifier.fits("Bash command\nls"))
        XCTAssertFalse(AgentNotifier.fits(String(repeating: "x", count: 301)))
        XCTAssertFalse(AgentNotifier.fits(String(repeating: "a\n", count: 9)))
    }

    /// Runs a script as an agent and sends it a prompt of 3000 characters at once; returns what it read.
    @MainActor private func promptWhileStarting(_ script: String, answer: String? = nil) async throws -> String? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let st = AppStore(services: Services(mock: .mock(), live: .mock()), persistence: Persistence(directory: root),
                          keychain: Keychain(service: "com.brix.tests.\(UUID().uuidString)"), loadFromDisk: false)
        let s = st.newTerminal(project: nil, title: "Claude Code", kind: .agent, attach: false)
        defer { TerminalRegistry.shared.stop(s.id) }
        let got = root.appendingPathComponent("got").path, end = Date().addingTimeInterval(8)
        TerminalRegistry.shared.start(sessionID: s.id, argv: ["/bin/sh", "-c", script + "; echo READY; head -c 3000 > got; mv got done"],
                                      cwd: root.path, env: [:], fontSize: 12, store: st)
        TerminalRegistry.shared.type(s.id, text: String(repeating: "x", count: 3000), first: true)
        if let answer {
            while st.session(s.id)?.state != .needsInput, Date() < end { try await Task.sleep(nanoseconds: 50_000_000) }
            TerminalRegistry.shared.type(s.id, text: answer)
        }
        let done = root.appendingPathComponent("done").path
        while !FileManager.default.fileExists(atPath: done), Date() < end { try await Task.sleep(nanoseconds: 50_000_000) }
        return try? String(contentsOfFile: done, encoding: .utf8)
    }

    /// Something printed before the agent is up (a shell's greeting) doesn't let the prompt go early.
    @MainActor func testAPromptWaitsForTheAgentToStart() async throws {
        let got = try await promptWhileStarting("echo welcome; sleep 2; stty -icanon -echo")
        XCTAssertEqual(got, String(repeating: "x", count: 3000))
    }

    @MainActor func testAPromptIsNotTheAnswerToAStartingQuestion() async throws {
        let got = try await promptWhileStarting(#"stty -icanon -echo; printf 'Do you trust this folder?\n ❯ 1. Yes\n'; head -c 1 > /dev/null; printf '\033[2J\033[H'"#, answer: "1")
        XCTAssertEqual(got, String(repeating: "x", count: 3000), "the answer went to the question, the prompt after it")
    }

    @MainActor func testALateAnswerSendsNothing() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("la-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let st = AppStore(services: Services(mock: .mock(), live: .mock()), persistence: Persistence(directory: root),
                          keychain: Keychain(service: "com.brix.tests.\(UUID().uuidString)"), loadFromDisk: false)
        let s = st.newTerminal(project: nil, title: "Claude Code", kind: .agent, attach: false)
        st.setSessionState(s.id, .idle)
        XCTAssertFalse(st.answerPermission(s.id, key: "old", allow: true))
        XCTAssertFalse(AgentNotifier.shared.answer(s.id, "allow", ask: "old", typed: nil, store: st))
        XCTAssertFalse(AgentNotifier.shared.answer(s.id, "reply", ask: nil, typed: "  ", store: st))
    }

    func testNextWaitingWrapsAround() {
        XCTAssertEqual(AppStore.next(after: nil, in: ["a", "b"]), "a")
        XCTAssertEqual(AppStore.next(after: "a", in: ["a", "b"]), "b")
        XCTAssertEqual(AppStore.next(after: "b", in: ["a", "b"]), "a")
        XCTAssertNil(AppStore.next(after: "a", in: ["a"]), "already on the only one")
        XCTAssertNil(AppStore.next(after: "a", in: []))
    }
}

final class TextSearchTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "hello World\nsecond hello\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "x Hello(1)\nhellos\n".write(to: dir.appendingPathComponent("sub/b c.txt"), atomically: true, encoding: .utf8)
        try "hello\n".write(to: dir.appendingPathComponent("skip.log"), atomically: true, encoding: .utf8)
        try "*.log\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testFindsTextWithAndWithoutARepository() async throws {
        for repo in [false, true] {
            if repo { _ = try await ProcessRunner.check("git", ["-C", dir.path, "init", "-q"]) }
            let r = try await TextSearch.run("hello", in: dir.path, .init())
            XCTAssertEqual(r.files.map(\.path), ["a.txt", "sub/b c.txt"], "repo \(repo)")
            XCTAssertEqual(r.total, 4)
            XCTAssertEqual(r.files[0].matches[1].line, 2)
            let word = try await TextSearch.run("Hello", in: dir.path, .init(matchCase: true, wholeWord: true))
            XCTAssertEqual(word.files.map(\.path), ["sub/b c.txt"])
            // Plain text unless asked: "(" is not a pattern.
            let paren = try await TextSearch.run("Hello(", in: dir.path, .init())
            XCTAssertEqual(paren.total, 1)
            let none = try await TextSearch.run("-nothing", in: dir.path, .init())
            XCTAssertEqual(none.total, 0)
        }
    }

    func testABadPatternIsAnErrorNotAnEmptyResult() async {
        do { _ = try await TextSearch.run("(", in: dir.path, .init(regex: true)); XCTFail("should throw") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testCapsPerFileAndLongLines() {
        let many = (1...150).map { "big.js\0\($0)\01\0x" }.joined(separator: "\n") + "\nz.txt\01\01\0y\n"
        let r = TextSearch.parse(many)
        XCTAssertEqual(r.files.map(\.matches.count), [TextSearch.perFile, 1])
        XCTAssertTrue(r.cut)
        let long = String(repeating: "é", count: 5000) + "needle" + String(repeating: "b", count: 5000)
        let s = TextSearch.snippet(long, column: 10_001)
        XCTAssertTrue(s.contains("needle"))
        XCTAssertLessThan(s.count, 260)
    }

    @MainActor func testRangeOfLine() {
        let t = "one\ntwo\r\nthree" as NSString
        XCTAssertEqual(CodeView.range(ofLine: 1, in: t).map(t.substring), "one")
        XCTAssertEqual(CodeView.range(ofLine: 2, in: t).map(t.substring), "two")
        XCTAssertEqual(CodeView.range(ofLine: 3, in: t).map(t.substring), "three")
        XCTAssertNil(CodeView.range(ofLine: 4, in: t))
        XCTAssertNotNil(CodeView.range(ofLine: 2, in: "a\n"))
        XCTAssertNil(CodeView.range(ofLine: 2, in: ""))
    }
}
