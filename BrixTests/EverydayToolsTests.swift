import XCTest
import SwiftUI
@testable import Brix

/// Shortcuts, conversation search, SQL completion, the preview's addresses, saved prompts and `brix .`.
@MainActor
final class EverydayToolsTests: XCTestCase {
    private func store(_ dir: URL) -> AppStore {
        AppStore(persistence: Persistence(directory: dir), keychain: Keychain(service: "brix.tests.\(UUID().uuidString)"), loadFromDisk: false)
    }

    private func folder() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("brix-everyday-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    // MARK: Shortcuts

    func testEveryDefaultShortcutIsValidAndUnique() {
        UIScale.shared.keys = [:]
        for c in Keys.all {
            XCTAssertNotNil(Keys.parse(c.keys), c.title)
            XCTAssertNil(Keys.problem(c.keys, for: c.id), c.title)
        }
        XCTAssertEqual(Set(Keys.all.map(\.keys)).count, Keys.all.count)
        XCTAssertEqual(Set(Keys.all.map(\.id)).count, Keys.all.count)
    }

    func testChangedShortcutShowsEverywhereAndClashesAreRefused() {
        defer { UIScale.shared.keys = [:] }
        UIScale.shared.keys = ["newTerminal": "⌃⌥T", "nextWaiting": ""]
        XCTAssertEqual(Keys.shown("⌘T"), "⌃⌥T")
        XCTAssertEqual(Keys.shown("⌘J"), "")
        XCTAssertEqual(Keys.shown("⌘S"), "⌘S")
        XCTAssertNil(Keys.shortcut("nextWaiting"))
        XCTAssertNil(Keys.problem("⌘T", for: "save"), "free once New Terminal moved off it")
        XCTAssertNotNil(Keys.problem("⌃⌥T", for: "save"))
        XCTAssertNotNil(Keys.problem("⌘Q", for: "save"))
        XCTAssertNotNil(Keys.problem("⇧A", for: "save"))
        XCTAssertNotNil(Keys.problem("⌘3", for: "save"))
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "F", charactersIgnoringModifiers: "F", isARepeat: false, keyCode: 3)!
        XCTAssertEqual(Keys.label(e), "⇧⌘F")
    }

    func testShortcutsTextSizeAndPromptsSurviveSaving() throws {
        var s = AppSettings()
        s.shortcuts = ["save": "⌃⌘S"]; s.textSize = .large
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.shortcuts, s.shortcuts)
        XCTAssertEqual(back.textSize, .large)
        var l = Library()
        l.prompts = [SavedPrompt(name: "Review", text: "Review my changes")]
        XCTAssertEqual(try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(l)).prompts, l.prompts)
        XCTAssertEqual(try JSONDecoder().decode(Library.self, from: Data(#"{"projects":[]}"#.utf8)).prompts, [], "a library from before prompts")
    }

    // MARK: Conversations

    func testFindsWhatWasSaidButNotToolOutput() async throws {
        let dir = try folder()
        func entry(_ id: String, _ lines: [String]) throws -> AgentHistoryEntry {
            let f = dir.appendingPathComponent("\(id).jsonl")
            try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
            return AgentHistoryEntry(id: id, agent: "claude", cwd: "/x", lastActivity: Date(), bytes: 0, file: f)
        }
        let a = try entry("a", [#"{"type":"user","message":{"role":"user","content":"Fix the \"Login\" page"}}"#,
                                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"The \"login\" page is fixed."}]}}"#])
        let b = try entry("b", [#"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"a \"login\" in a file"}]}}"#])
        let c = try entry("-c", [#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"the \"LOGIN\" form"}]}}"#])
        let (found, cut) = try await TranscriptSearch.run(#""login""#, in: [a, b, c])
        XCTAssertFalse(cut)
        XCTAssertEqual(found["a"], .init(mine: false, text: #"The "login" page is fixed."#, count: 2))
        XCTAssertNil(found["b"])
        XCTAssertEqual(found["-c"]?.mine, true)
    }

    // MARK: SQL

    func testSuggestsTablesThenTheirColumns() {
        let objects = [DBObject(schema: "public", name: "users", kind: .table, rowEstimate: nil), DBObject(schema: "public", name: "Orders", kind: .table, rowEstimate: nil),
                       DBObject(schema: "audit", name: "log", kind: .table, rowEstimate: nil)]
        func ask(_ s: String) -> [String] {
            let at = (s as NSString).range(of: "|").location
            return SQLComplete.suggest(s.replacingOccurrences(of: "|", with: ""), at, objects: objects, schema: "public", kind: .postgres) { o in
                o.name == "users" ? [DBColumn(name: "id", type: "int"), DBColumn(name: "email", type: "text")] : [DBColumn(name: "total", type: "int")]
            }?.items.map(\.insert) ?? []
        }
        XCTAssertEqual(ask("select * from us|"), ["users"])
        XCTAssertEqual(ask("select * from or|"), ["\"Orders\""], "mixed case needs its quotes in PostgreSQL")
        XCTAssertEqual(ask("select u.| from users u"), ["id", "email"])
        XCTAssertEqual(ask("select u.em| from users as u where u.id = 1"), ["email"])
        XCTAssertEqual(ask("select * from audit.|"), ["log"])
        XCTAssertEqual(ask("select * from users where em|").first, "email")
        XCTAssertEqual(ask("select * from users join \"Orders\" o on o.to|"), ["total"])
        XCTAssertEqual(ask("select u.email\nfrom users u\nwhere u.em|"), ["email"], "over several lines")
        XCTAssertEqual(ask("select 'us|"), [], "inside a string")
        XCTAssertEqual(ask("-- us|"), [], "inside a comment")
        XCTAssertEqual(ask("select 12|"), [])
        XCTAssertTrue(ask("sel|").contains("select"))
    }

    func testTabTakesASuggestionInTheEditor() {
        let tv = CodeTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let w = NSWindow(contentRect: tv.frame, styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = tv
        w.makeFirstResponder(tv)
        tv.completions = { s, at in (NSRange(location: 0, length: at), ["users", "user_roles"].map { Completion(insert: $0, kind: .table) }) }
        func key(_ code: UInt16, _ c: String) { tv.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!) }
        tv.insertText("us", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNotNil(tv.popup)
        key(125, "\u{F701}"); key(48, "\t")
        XCTAssertEqual(tv.string, "user_roles")
        XCTAssertNil(tv.popup)
        tv.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        key(53, "\u{1B}")
        XCTAssertNil(tv.popup)
        XCTAssertEqual(tv.string, "user_rolesx")
        w.close()
    }

    /// The real console view: typing "u.em" lists the table's columns.
    func testTheConsoleOffersColumns() async throws {
        let s = store(try folder())
        s.loadSampleWorkspace()
        let d = try XCTUnwrap(s.database("atlas_dev"))
        let id = try XCTUnwrap(s.newConsole(d, sql: "select * from users u where u."))
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        w.contentView = NSHostingView(rootView: DWConsolePane(tabID: id).environment(s).frame(width: 900, height: 600))
        w.orderBack(nil)
        func wait(_ what: String, _ ok: () -> Bool) async throws {
            for _ in 0..<150 { if ok() { return }; try await Task.sleep(for: .milliseconds(20)) }
            XCTFail("waited 3 s for \(what)")
        }
        func find(_ v: NSView) -> CodeTextView? { (v as? CodeTextView) ?? v.subviews.lazy.compactMap(find).first }
        try await wait("the editor") { w.contentView.flatMap(find)?.completions != nil }
        let tv = try XCTUnwrap(w.contentView.flatMap(find))
        w.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        // The first letter reads the tables, the next their columns.
        tv.insertText("e", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("the tables") { s.schemaCache[d.id] != nil }
        tv.suggest()
        try await wait("the columns") { !(s.completionColumns.values.first?.isEmpty ?? true) }
        tv.insertText("m", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(tv.popup?.items.map(\.insert), ["email"])
        // Still there once the colours are redone.
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(tv.popup)
        XCTAssertEqual(tv.popup?.superview, tv)
        // Drawn, and on screen: the list's own background is under its first letter.
        let popup = try XCTUnwrap(tv.popup)
        XCTAssertTrue(tv.visibleRect.contains(popup.frame), "\(popup.frame) outside \(tv.visibleRect)")
        if let out = ProcessInfo.processInfo.environment["BRIX_TEST_PICTURE"], let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
    }

    // MARK: Preview

    func testAddresses() {
        XCTAssertEqual(WebPreview.url("localhost:3000")?.absoluteString, "http://localhost:3000")
        XCTAssertEqual(WebPreview.url("example.com/a")?.absoluteString, "https://example.com/a")
        for bad in ["", "file:///etc/passwd", "javascript:alert(1)", "two words"] { XCTAssertNil(WebPreview.url(bad), bad) }
        XCTAssertEqual(WebPreview.servers(in: "Local: \u{1B}[36mhttp://localhost:\u{1B}[1m5173\u{1B}[22m/\u{1B}[39m\nhttp://0.0.0.0:8000 ready\nhttps://example.com:8080/"), ["http://localhost:8000", "http://localhost:5173/"])
    }

    // MARK: brix .

    func testOpensAFolderOnceAndFilesInTheirProject() throws {
        let dir = try folder(), s = store(try folder())
        let site = dir.appendingPathComponent("it's a site")
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try "hi".write(to: site.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        s.openFromOutside(site)
        s.openFromOutside(site)
        XCTAssertEqual(s.library.projects.map(\.name), ["it's a site"])
        s.openFromOutside(site.appendingPathComponent("a.txt"))
        XCTAssertEqual(s.workspace(for: s.library.projects[0].id).state.openFiles, ["a.txt"])
        s.openFromOutside(dir.appendingPathComponent("gone"))
        s.openFromOutside(URL(fileURLWithPath: NSHomeDirectory()))
        XCTAssertEqual(s.library.projects.count, 1)
    }

    func testCommandScriptIsValidShell() throws {
        let f = try folder().appendingPathComponent("brix")
        try AppStore.commandScript(app: "/Applications/It's Brix.app").write(to: f, atomically: true, encoding: .utf8)
        let p = Process()
        (p.executableURL, p.arguments) = (URL(fileURLWithPath: "/bin/sh"), ["-n", f.path])
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }
}
