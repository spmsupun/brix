import SwiftUI
import AppKit

@main
struct BrixApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// One store for the app's lifetime. SwiftUI can create the App value more
    /// than once, so the store lives in a static instead of being built per init.
    @MainActor private static let sharedStore = AppStore()
    @State private var store = BrixApp.sharedStore

    init() {
        // macOS's own window restore can hold the window back for good (after a crash, or
        // a quit with the window closed), and saved sessions only return once it shows.
        // Brix restores its sessions and layout itself; the window's size is kept apart.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
    }

    var body: some Scene {
        // One window only: terminals and agents are single views that live in one
        // place at a time, so a second window (a WindowGroup opens one on Dock
        // clicks and reopen) took them over and left the first one black.
        Window("Brix", id: "main") {
            RootView()
                .environment(store)
                .environment(\.services, store.services)
                .frame(minWidth: Metrics.minWindow.width, minHeight: Metrics.minWindow.height)
                .onAppear {
                    delegate.store = store
                    store.installNavigationMonitor()
                    AgentNotifier.shared.install(store: store)
                    store.applyAppearance()
                    // The store is made before NSApp exists, so its own badge at launch is lost.
                    store.updateDockBadge()
                    store.restoreSessionsAtLaunch()
                    AppDelegate.waiting.forEach(store.openFromOutside)
                    AppDelegate.waiting = []
                    DebugSnapshot.run(store: store)
                    AppUpdater.shared.start(store: store)
                    // Launch timing: writes the time the first window appeared, then quits.
                    if let mark = ProcessInfo.processInfo.environment["BRIX_LAUNCH_MARK"] {
                        try? "\(Date().timeIntervalSince1970)".write(toFile: mark, atomically: true, encoding: .utf8)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
                    }
                }
        }
        .shownAtLaunch()
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1480, height: 920)
        .commands { BrixCommands(store: store) }

        Settings {
            CustomizeView(inSettingsWindow: true)
                .environment(store)
                .environment(\.services, store.services)
                .frame(width: 980, height: 720)
                .themed(store.settings)
        }
    }
}

private extension Scene {
    /// Quitting with the window closed made macOS start Brix without one next time,
    /// and saved sessions only come back once it appears.
    func shownAtLaunch() -> some Scene {
        if #available(macOS 15.0, *) { return defaultLaunchBehavior(.presented).restorationBehavior(.disabled) } else { return self }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: AppStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A tool that exits before reading its stdin would otherwise kill Brix with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        AgentNotifier.shared.install()
        PerfMonitor.shared.start()
    }

    /// The close button hides the window; terminals and agents keep running and
    /// clicking the Dock icon brings it back. ⌘Q quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Folders and files opened before the window was up.
    @MainActor static var waiting: [URL] = []

    /// `brix .` in a terminal, a folder dropped on the Dock icon, or Open With.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            guard let store else { Self.waiting += urls; return }
            urls.forEach(store.openFromOutside)
        }
    }

    /// Shows the main window even when its close button hid it, and activates Brix.
    @MainActor
    static func bringToFront() {
        NSApp.unhide(nil)
        if let w = NSApp.windows.first(where: { $0.canBecomeMain }) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
        // activate() only asks; from a notification click Brix should come forward regardless.
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { store?.markWatchedSeen() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let w = NSApp.windows.first(where: { $0.canBecomeMain }) {
            w.makeKeyAndOrderFront(nil)
            return false
        }
        return true
    }

    /// ⌘Q, logging out, or Sparkle quitting Brix to install an update: quitting
    /// stops every agent and terminal, so ask first while one is at work.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // Timing and snapshot runs quit by themselves.
            guard let store, ProcessInfo.processInfo.environment["BRIX_LAUNCH_MARK"] == nil, DebugSnapshot.directory == nil else { return .terminateNow }
            // The library isn't being saved: this session's changes to it go with Brix.
            if store.saveBlocked {
                Self.bringToFront()
                let alert = NSAlert()
                alert.messageText = "Quit without saving your library?"
                alert.informativeText = "\(store.saveBlockedReason) Projects, servers and databases changed this session are lost when Brix quits."
                alert.addButton(withTitle: "Quit Without Saving")
                alert.addButton(withTitle: "Cancel")
                if store.canUnblockSave { alert.addButton(withTitle: "Save Over It and Quit") }
                switch alert.runModal() {
                case .alertFirstButtonReturn: break
                case .alertThirdButtonReturn: store.unblockSave()   // saved by applicationWillTerminate
                default: return .terminateCancel
                }
            }
            let busy = store.sessions.filter { s in
                !s.isSampleSession && s.isLive && (s.kind == .agent ? s.state == .running || s.state == .needsInput : AppStore.isBusy(s))
            }
            guard !busy.isEmpty else { return .terminateNow }
            let agents = busy.filter { $0.kind == .agent }.count, others = busy.count - agents
            let what = [agents > 0 ? "\(agents) agent\(agents == 1 ? " is" : "s are") working or waiting for you" : nil,
                        others > 0 ? "\(others) terminal\(others == 1 ? " is" : "s are") running a command" : nil].compactMap { $0 }.joined(separator: " and ")
            Self.bringToFront()
            let alert = NSAlert()
            alert.messageText = "Quit Brix?"
            alert.informativeText = "\(what.prefix(1).uppercased() + what.dropFirst()). Quitting stops them; agent conversations can be resumed later."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            store?.saveNow()
            BrixMCPServer.shared.shutdown()
            BrixIDEServer.shared.shutdown()
            TerminalRegistry.shared.stopAll()
            ClaudeChatRegistry.shared.stopAll()
        }
    }
}

/// Puts the traffic lights in the middle of the 52pt toolbar, matching the design.
struct WindowChrome: NSViewRepresentable {
    /// The main window, the only one Back and Forward act in.
    static weak var main: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let v = ChromeView()
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ChromeView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            WindowChrome.main = window
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = false
            window.backgroundColor = NSColor(Theme.base)
            window.minSize = NSSize(width: Metrics.minWindow.width, height: Metrics.minWindow.height)
            if let close = window.standardWindowButton(.closeButton) {
                close.target = self
                close.action = #selector(hideWindow)
            }
            let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                                              NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
                                              NSWindow.didResignKeyNotification]
            for n in names {
                observers.append(NotificationCenter.default.addObserver(forName: n, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.layoutButtons() }
                })
            }
            DispatchQueue.main.async { self.layoutButtons() }
        }

        /// Switching dark and light rebuilds the title bar, which puts the
        /// traffic lights back at the top; move them again once it has.
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            DispatchQueue.main.async { self.layoutButtons() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.layoutButtons() }
        }

        @objc func hideWindow() {
            (NSApp.delegate as? AppDelegate)?.store?.saveNow()
            window?.orderOut(nil)
        }

        func layoutButtons() {
            guard let window, !window.styleMask.contains(.fullScreen),
                  let close = window.standardWindowButton(.closeButton),
                  let container = close.superview?.superview else { return }
            let height = Metrics.toolbar
            var f = container.frame
            f.size.height = height
            f.origin.y = window.frame.height - height
            container.frame = f
            let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            for (i, t) in types.enumerated() {
                guard let b = window.standardWindowButton(t) else { continue }
                b.setFrameOrigin(NSPoint(x: 17 + CGFloat(i) * 20, y: (height - b.frame.height) / 2))
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
