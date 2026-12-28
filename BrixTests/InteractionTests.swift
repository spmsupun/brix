import XCTest
import SwiftUI
@testable import Brix

/// Mouse and keyboard, sent to real views in a window that never comes to the front.
@MainActor
final class InteractionTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws { windows.forEach { $0.close() }; windows = [] }

    private func window(_ v: NSView, _ size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = v
        w.orderBack(nil)
        windows.append(w)
        spin(0.2)
        return w
    }

    private func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    private final class Host<V: View>: NSHostingView<V> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private var pressed: NSView?

    /// To the view under the pointer, and to that same view until the button is up, as a
    /// window does. Not through the window: it keeps the first click for itself while
    /// the app is in the background.
    private func mouse(_ t: NSEvent.EventType, _ p: NSPoint, _ w: NSWindow) {
        let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        // SwiftUI's gestures only hear the window.
        if w.contentView is Host<Rows> { w.sendEvent(e); spin(0.02); return }
        switch t {
        case .leftMouseDown:
            pressed = w.contentView.flatMap { $0.hitTest($0.superview?.convert(p, from: nil) ?? p) }
            pressed?.mouseDown(with: e)
        case .leftMouseDragged: pressed?.mouseDragged(with: e)
        default: pressed?.mouseUp(with: e)
        }
        spin(0.02)
    }

    /// `y` from the top, as on screen.
    private func drag(_ w: NSWindow, x: CGFloat, from: CGFloat, to: CGFloat) {
        let h = w.contentView!.bounds.height
        mouse(.leftMouseDown, NSPoint(x: x, y: h - from), w)
        for i in 1...10 { mouse(.leftMouseDragged, NSPoint(x: x, y: h - (from + (to - from) * CGFloat(i) / 10)), w) }
        mouse(.leftMouseUp, NSPoint(x: x, y: h - to), w)
        spin(0.4)
    }

    // MARK: Sidebar order

    @Observable final class Lists {
        var projects = ["p1", "p2"]
        var sessions = ["a", "b", "c"]
        let drag = RowDragState()
    }

    /// The sidebar's shape: a project row holding session rows, both draggable.
    private struct Rows: View {
        let m: Lists
        var body: some View {
            VStack(spacing: 0) {
                ForEach(m.projects, id: \.self) { p in
                    VStack(spacing: 0) {
                        Color.gray.frame(height: 30)
                        if p == "p1" {
                            ForEach(m.sessions, id: \.self) { s in
                                Color.blue.frame(height: 30)
                                    .reorderableRow(s, list: "sessions", order: m.sessions, state: m.drag) { m.sessions.reorder(from: $0, onto: $1) }
                            }
                        }
                    }
                    .reorderableRow(p, list: "projects", order: m.projects, state: m.drag) { m.projects.reorder(from: $0, onto: $1) }
                }
            }
            .frame(width: 200, height: 150, alignment: .top).coordinateSpace(name: "sidebar")
        }
    }

    func testDraggingASessionMovesItAndNotItsProject() {
        let m = Lists()
        let w = window(Host(rootView: Rows(m: m)), NSSize(width: 200, height: 150))
        drag(w, x: 100, from: 45, to: 110)          // a, below c
        XCTAssertEqual(m.sessions, ["b", "c", "a"])
        XCTAssertEqual(m.projects, ["p1", "p2"])
        drag(w, x: 100, from: 135, to: 5)           // p2, above p1
        XCTAssertEqual(m.projects, ["p2", "p1"])
        XCTAssertEqual(m.sessions, ["b", "c", "a"])
    }

    // MARK: Diff gutter

    func testStageAndDiscardInTheDiffGutter() throws {
        let raw = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n a\n-b\n+B\n"
        let diff = LiveGitService.parseDiff(raw, path: "f")
        var got: [(Set<Int>, PatchAction)] = []
        let w = window(NSHostingView(rootView: UnifiedDiffView(diff: diff, act: { got.append(($0, $1)) }).frame(width: 500, height: 200)), NSSize(width: 500, height: 200))
        func find(_ v: NSView) -> DiffRuler? { (v as? DiffRuler) ?? v.subviews.lazy.compactMap(find).first }
        let ruler = try XCTUnwrap(find(w.contentView!))
        // The hunk header is the first line drawn, under the 8 pt inset.
        let y = ruler.convert(NSPoint(x: 0, y: 16), to: nil).y
        for x in [15.0, 65.0] { mouse(.leftMouseDown, NSPoint(x: ruler.convert(NSPoint(x: x, y: 0), to: nil).x, y: y), w) }
        XCTAssertEqual(got.map(\.1), [.stage, .discard])
        XCTAssertEqual(got.first?.0.isEmpty, false)
    }

    // MARK: Keyboard

    /// ⌃Return reaches the program as "send queued message now".
    func testControlReturnInATerminal() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("needs macOS 15") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("brix-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AppStore(persistence: Persistence(directory: dir), keychain: Keychain(service: "brix.tests.\(UUID().uuidString)"), loadFromDisk: false)
        let tv = BrixTerminalView(sessionID: "t", store: store, fontSize: 12)
        let w = window(tv, NSSize(width: 640, height: 360))
        w.makeFirstResponder(tv)
        let out = dir.appendingPathComponent("keys")
        // Asks for enhanced keys as Claude Code does, then writes down what it's sent.
        tv.startProcess(executable: "/bin/sh", args: ["-c", "stty raw -echo; printf '\\033[>1u'; head -c 7 > '\(out.path)'"])
        spin(0.8)
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        // Through the queue, so it's the app's current event, as a pressed key is.
        NSApp.postEvent(e, atStart: true)
        if let next = NSApp.nextEvent(matching: .keyDown, until: Date().addingTimeInterval(1), inMode: .default, dequeue: true) { w.sendEvent(next) }
        spin(0.5)
        XCTAssertEqual(try? String(contentsOf: out, encoding: .utf8), "\u{1B}[13;5u")
        tv.terminate()
    }

    /// Changing a shortcut changes the real menu, without a relaunch.
    func testAChangedShortcutReachesTheMenuBar() throws {
        func item(_ title: String, _ m: NSMenu?) -> NSMenuItem? {
            for i in m?.items ?? [] { if i.title == title { return i }; if let hit = item(title, i.submenu) { return hit } }
            return nil
        }
        let before = try XCTUnwrap(item("Go to File…", NSApp.mainMenu) ?? item("Go to File", NSApp.mainMenu))
        XCTAssertEqual(before.keyEquivalent, "p")
        let kept = UIScale.shared.keys
        defer { UIScale.shared.keys = kept; spin(0.3) }
        UIScale.shared.keys = ["goToFile": "⌃⌥P"]
        spin(0.5)
        // macOS asks menus to bring themselves up to date before matching a key.
        func refresh(_ m: NSMenu) { m.delegate?.menuNeedsUpdate?(m); m.update(); m.items.compactMap(\.submenu).forEach(refresh) }
        NSApp.mainMenu.map(refresh)
        spin(0.2)
        let after = try XCTUnwrap(item(before.title, NSApp.mainMenu))
        XCTAssertEqual(after.keyEquivalent, "p")
        XCTAssertEqual(after.keyEquivalentModifierMask.intersection([.command, .control, .option, .shift]), [.control, .option])
    }

    // MARK: New project

    func testANewProjectFolderGetsGit() async throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("brix-new-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: u) }
        let failure = await AddProjectSheet.gitInit(u)
        XCTAssertNil(failure)
        XCTAssertTrue(AppStore.detect(url: u).isGitRepo)
    }
}
