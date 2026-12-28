import SwiftUI
import SwiftTerm

/// Menu bar commands. Every shortcut in the app is listed here.
struct BrixCommands: Commands {
    let store: AppStore

    private var ws: WorkspaceStore? { store.currentWorkspace }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { AppUpdater.shared.check() }
                .disabled(!AppUpdater.shared.enabled)
            Button("Install “brix” Command…") { store.installCommand() }
        }

        CommandGroup(replacing: .newItem) {
            Button("New Terminal") { newTerminal() }.keys("newTerminal")
            Button("New Agent Session…") { newAgent() }.keys("newAgent")
            Button("Reopen Closed Tab") { ws?.reopenClosedTab() }.keys("reopenTab")
                .disabled(ws?.closedTabs.isEmpty ?? true)
            // On the Databases screen ⌘O goes to a table or console instead.
            Button("New Project…") { store.sheet = .newProject }.keys("newProject")
            Button("Open Project…") { if store.route == .databases { store.dataWorkspace.goTo = true } else { store.sheet = .addProject } }
                .keys("openProject")
            Button("Connect to Server…") { store.route = .ssh }.keys("connectServer")
            Divider()
            Button("Add SSH Host…") { store.sheet = .editHost(nil) }
            Button("Add Database…") { store.sheet = .editDatabase(nil) }
            Button("Add Docker Target…") { store.sheet = .addDocker }
            Divider()
            Button("Save") { if let ws, let f = ws.activeEditedFile { ws.save(f) } }.keys("save")
                .disabled(!(ws.flatMap { w in w.activeEditedFile.map(w.isDirty) } ?? false))
            Button("Save All") { ws?.saveAll() }.keys("saveAll")
            Divider()
            Button("Close Tab") { closeTab() }.keys("closeTab")
                .disabled(!canCloseTab)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find…") { find(.showFindInterface) }.keys("find")
            Button("Find Next") { find(.nextMatch) }.keys("findNext")
            Button("Find Previous") { find(.previousMatch) }.keys("findPrevious")
            Button("Find in Project…") { ws?.showSearch() }.keys("findInProject").disabled(ws == nil)
        }

        CommandGroup(after: .sidebar) {
            Button("Command Palette") { store.paletteOpen.toggle() }.keys("palette")
            Button("Go to File…") { goToFile() }.keys("goToFile")
            Divider()
            Button("Toggle Sidebar") { store.settings.sidebarHidden.toggle() }.keys("sidebar")
            Button("Toggle Inspector") { toggle(.inspector) }.keys("inspector")
            Divider()
            Button("Explorer") { toggle(.explorer) }.keys("explorer")
            Button("Source Control") { toggle(.sourceControl) }.keys("sourceControl")
            Button("Terminal") { toggle(.terminal) }.keys("terminal")
            Button("Inspector Panel") { toggle(.inspector) }.keys("inspectorPanel")
            Button("Connections") { toggle(.connections) }.keys("connections")
            Divider()
            Button("Split Right") { split(vertical: false) }.keys("splitRight")
            Button("Split Down") { split(vertical: true) }.keys("splitDown")
        }

        CommandMenu("Panes") {
            Button("Split into 2 × 2") { split2x2() }
            Button("Move Tab to New Pane") { tiled { $0.moveActiveTabToNewPane() } }.keys("tabToPane")
            Button("Equalize Sizes") { tiled { $0.state.panes.equalize() } }.keys("equalize")
            Button("Maximize Pane") { tiled { $0.toggleMaximizePane() } }.keys("maximize")
            Button("Close Pane") { tiled { $0.closeFocusedPane() } }.keys("closePane")
            Divider()
            // Disabled without a pane that way, so the keys reach the terminal or editor.
            Button("Focus Pane Left") { tiled { $0.focusPane(.left) } }.keys("focusLeft").disabled(!hasNeighbour(.left))
            Button("Focus Pane Right") { tiled { $0.focusPane(.right) } }.keys("focusRight").disabled(!hasNeighbour(.right))
            Button("Focus Pane Above") { tiled { $0.focusPane(.top) } }.keys("focusUp").disabled(!hasNeighbour(.top))
            Button("Focus Pane Below") { tiled { $0.focusPane(.bottom) } }.keys("focusDown").disabled(!hasNeighbour(.bottom))
            Divider()
            Button("Move Tab Left") { tiled { $0.moveTabToNeighbour(.left) } }.keys("tabLeft").disabled(!hasNeighbour(.left))
            Button("Move Tab Right") { tiled { $0.moveTabToNeighbour(.right) } }.keys("tabRight").disabled(!hasNeighbour(.right))
            Button("Move Tab Up") { tiled { $0.moveTabToNeighbour(.top) } }.keys("tabUp").disabled(!hasNeighbour(.top))
            Button("Move Tab Down") { tiled { $0.moveTabToNeighbour(.bottom) } }.keys("tabDown").disabled(!hasNeighbour(.bottom))
            Button("Next Tab") { ws?.cycleTab(1) }.keys("nextTab")
            Button("Previous Tab") { ws?.cycleTab(-1) }.keys("previousTab")
        }

        CommandMenu("Layout") {
            ForEach(Array(BuiltinPreset.shown.enumerated()), id: \.element) { i, p in
                Button("\(p.label) Layout") { ws?.apply(p) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.control, .command])
            }
            Divider()
            Button("Save Layout as Preset…") { if let id = store.currentProjectID { store.sheet = .savePreset(id) } }
            Divider()
            Button("Move Panel Left") { movePanel(.left) }.keys("panelLeft")
            Button("Move Panel Right") { movePanel(.right) }.keys("panelRight")
            Button("Move Panel to Bottom") { movePanel(.bottom) }.keys("panelBottom")
            Button("Float Panel") { floatPanel() }.keys("panelFloat")
            Divider()
            Button("Move Sidebar to \(store.settings.sidebarPosition == .left ? "Right" : "Left")") {
                store.settings.sidebarPosition = store.settings.sidebarPosition == .left ? .right : .left
            }
            Button("Sidebar Style: \(store.settings.sidebarStyle == .full ? "Rail" : "Full")") {
                store.settings.sidebarStyle = store.settings.sidebarStyle == .full ? .rail : .full
            }
        }

        CommandMenu("Go") {
            Button("Next Waiting Agent") { store.revealNextWaiting() }.keys("nextWaiting")
            Divider()
            Button("Back") { store.goBack() }.keys("back").disabled(store.nav.back.isEmpty)
            Button("Forward") { store.goForward() }.keys("forward").disabled(store.nav.forward.isEmpty)
            Divider()
            ForEach(Array(Route.numbered.enumerated()), id: \.offset) { i, r in
                Button(r.title) { store.go(r) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
            Divider()
            Button("Recent Files") { store.go(.recentFiles) }
            Button("Database Connections") { store.go(.dbConnections) }
            Button("Saved Prompts…") { store.sheet = .prompts(nil) }
            Divider()
            Button("Previous Project") { store.switchProject(-1) }.keys("previousProject")
            Button("Next Project") { store.switchProject(1) }.keys("nextProject")
        }

        CommandGroup(replacing: .help) {
            Button("Show Guide") { store.sheet = nil; store.guideStep = 0 }
            Button("Performance Log") {
                try? FileManager.default.createDirectory(at: PerfMonitor.directory, withIntermediateDirectories: true)
                NSWorkspace.shared.open(PerfMonitor.directory)
            }
            Divider()
            Button("Load Sample Workspace") { store.loadSampleWorkspace() }
                .disabled(store.library.projects.contains(where: \.isSample))
            Button("Remove Sample Workspace") { store.removeSampleWorkspace() }
                .disabled(!store.library.projects.contains(where: \.isSample))
        }
    }

    private func newTerminal() {
        if let id = store.currentProjectID {
            store.newTerminal(project: id)
        } else {
            let p = store.sortedProjects.first
            store.newTerminal(project: p?.id, attach: false)
            store.route = .terminals
        }
    }

    private func newAgent() {
        store.startAgent(project: nil)
    }

    /// ⌘W is disabled when there's no tab it would close, rather than swallowed.
    private var canCloseTab: Bool {
        if store.route == .databases { return store.dataWorkspace.active != nil }
        guard let ws else { return false }
        return ws.state.layout.centre == .agents && !ws.state.panes.isEmpty
    }

    /// The tiled centre is showing and the focused pane has a neighbour that way.
    private func hasNeighbour(_ edge: PaneEdge) -> Bool {
        guard let ws, ws.layout.centre == .agents, !ws.state.panes.isEmpty,
              let g = ws.state.panes.focusedGroup.flatMap({ ws.state.panes.group($0)?.id }) ?? ws.state.panes.groups.first?.id else { return false }
        return ws.state.panes.neighbour(of: g, edge) != nil
    }

    private func closeTab() {
        if store.route == .databases, let id = store.dataWorkspace.active {
            store.closeDataTab(id)
            return
        }
        guard let ws else { return }
        if ws.state.layout.centre == .agents { ws.closeActiveTab() }
    }

    /// The find bar of the editor or terminal with the keyboard, else the last terminal used.
    private func find(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        if let r = NSApp.keyWindow?.firstResponder as? NSTextView, !r.isFieldEditor { r.performTextFinderAction(sender); return }
        if NSApp.keyWindow?.firstResponder is TerminalView { NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender); return }
        if let v = store.focusedSessionID.flatMap(TerminalRegistry.shared.view), v.window != nil { v.performTextFinderAction(sender) }
    }

    private func goToFile() {
        store.paletteScopeToProject = true
        store.paletteOpen = true
    }

    private func toggle(_ kind: PanelKind) {
        guard let ws else {
            if kind == .inspector { store.toast(.info, "Open a project to use the inspector") }
            return
        }
        ws.layout.toggle(kind)
    }

    private func split(vertical: Bool) {
        guard let ws else { return }
        ws.splitActivePane(vertical: vertical)
    }

    /// Runs a pane action when a project's tiled centre is showing.
    private func tiled(_ action: (WorkspaceStore) -> Void) {
        guard let ws, ws.layout.centre == .agents, !ws.state.panes.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.18)) { action(ws) }
    }

    private func split2x2() {
        tiled { ws in
            guard let g = ws.state.panes.focusedGroup ?? ws.state.panes.groups.first?.id else { return }
            let new = (0..<3).map { _ in store.newTerminal(project: ws.projectID, attach: false).id }
            ws.state.panes.split2x2(g, with: new)
        }
    }

    private func movePanel(_ side: DockSide) {
        guard let ws, let id = ws.panelSelection ?? ws.layout.allPanels.first?.id else { return }
        ws.layout.move(id, to: side)
    }

    private func floatPanel() {
        guard let ws, let id = ws.panelSelection ?? ws.layout.allPanels.first?.id else { return }
        ws.layout.float(id)
    }
}
