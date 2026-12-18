import XCTest
@testable import Brix

@MainActor
final class IDETests: XCTestCase {
    /// Lines and characters are 0-based, characters UTF-16, as Claude Code reads them.
    func testPositions() {
        let ns = "ab\ncdé\n\nx" as NSString
        XCTAssertEqual(BrixIDEServer.position(ns, 0).line, 0)
        XCTAssertEqual(BrixIDEServer.position(ns, 2).character, 2)
        XCTAssertEqual(BrixIDEServer.position(ns, 3).line, 1)
        XCTAssertEqual(BrixIDEServer.position(ns, 3).character, 0)
        XCTAssertEqual(BrixIDEServer.position(ns, 6).character, 3)
        XCTAssertEqual(BrixIDEServer.position(ns, ns.length).line, 3)
        XCTAssertEqual(BrixIDEServer.position(ns, 999).line, 3)
    }

    /// The answers Claude Code checks for: FILE_SAVED then the text, or DIFF_REJECTED.
    /// Never TAB_CLOSED for a pending diff: Claude reads that as accepted.
    func testAnswerShape() {
        let r = BrixIDEServer.text(["FILE_SAVED", "new text"])
        let parts = r["content"] as? [[String: String]]
        XCTAssertEqual(parts?.map { $0["type"] }, ["text", "text"])
        XCTAssertEqual(parts?.first?["text"], "FILE_SAVED")
        XCTAssertEqual(parts?.last?["text"], "new text")
        let names = BrixIDEServer.tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names), ["openDiff", "close_tab", "closeAllDiffTabs", "getDiagnostics"])
    }

    func testSettingDefaultsOn() throws {
        XCTAssertTrue(AppSettings().claudeIDE)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).claudeIDE)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data(#"{"claudeIDE":false}"#.utf8)).claudeIDE)
    }
}

@MainActor
final class IDEServerLogicTests: XCTestCase {
    /// New file, real text, and files Brix can't show are told apart (a binary file isn't "new").
    func testReadOld() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = BrixIDEServer.readOld(dir.appendingPathComponent("nope.txt").path)
        XCTAssertTrue(missing.isNew); XCTAssertNil(missing.problem)
        try "hi\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let text = BrixIDEServer.readOld(dir.appendingPathComponent("a.txt").path)
        XCTAssertEqual(text.text, "hi\n"); XCTAssertFalse(text.isNew); XCTAssertNil(text.problem)
        try Data([0xff, 0xfe, 0x00, 0xd8]).write(to: dir.appendingPathComponent("b.bin"))
        let bin = BrixIDEServer.readOld(dir.appendingPathComponent("b.bin").path)
        XCTAssertFalse(bin.isNew); XCTAssertNotNil(bin.problem)
        XCTAssertNotNil(BrixIDEServer.readOld(dir.path).problem)
    }

    /// No path in the server answers a pending diff with TAB_CLOSED (only close_tab's own reply).
    func testNeverAnswersTabClosed() throws {
        let src = try String(contentsOfFile: #filePath.replacingOccurrences(of: "BrixTests/IDETests.swift", with: "Brix/Services/BrixIDE.swift"), encoding: .utf8)
        let uses = src.components(separatedBy: "\n").filter { $0.contains("\"TAB_CLOSED\"") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        XCTAssertEqual(uses.count, 1, uses.joined(separator: "\n"))
        XCTAssertTrue(uses.first?.contains("reply[\"result\"] = Self.text([\"TAB_CLOSED\"])") == true)
    }

    /// Only Brix lock files whose process is gone are removed.
    func testSweep() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func lock(_ name: String, _ o: [String: Any]) throws { try JSONSerialization.data(withJSONObject: o).write(to: dir.appendingPathComponent(name)) }
        try lock("1.lock", ["ideName": "Brix", "pid": 999_999])
        try lock("2.lock", ["ideName": "Brix", "pid": Int(getpid())])
        try lock("3.lock", ["ideName": "Visual Studio Code", "pid": 999_999])
        BrixIDEServer.sweep(in: dir)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(left, ["2.lock", "3.lock"])
    }

    /// A selection goes to the project holding the file, the deepest when folders nest.
    func testOwner() {
        let folders: [(ProjectID, String)] = [("a", "/p/app"), ("b", "/p/app/web"), ("c", "/p/apple")]
        XCTAssertEqual(BrixIDEServer.owner(of: "/p/app/main.swift", in: folders), "a")
        XCTAssertEqual(BrixIDEServer.owner(of: "/p/app/web/x.ts", in: folders), "b")
        XCTAssertEqual(BrixIDEServer.owner(of: "/p/apple/y", in: folders), "c")
        XCTAssertNil(BrixIDEServer.owner(of: "/q/z", in: folders))
    }

    func testRequestIDs() {
        XCTAssertTrue(BrixIDEServer.sameID(NSNumber(value: 7), NSNumber(value: 7)))
        XCTAssertTrue(BrixIDEServer.sameID("x", "x"))
        XCTAssertFalse(BrixIDEServer.sameID(NSNumber(value: 7), "7"))
    }
}
