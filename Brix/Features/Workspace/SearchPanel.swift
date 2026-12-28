import SwiftUI

/// Text search across the project (⇧⌘F). A click opens the file at that line.
struct SearchPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accent) private var accent
    let ws: WorkspaceStore
    @State private var folded: Set<String> = []
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var ws = ws
        let r = ws.search.results
        PanelChrome(title: "Search", count: r.map { $0.total > 0 ? "\($0.total)\($0.cut ? "+" : "")" : nil } ?? nil) {
            Spacer(minLength: 0)
            toggle("Aa", "Match case", $ws.search.options.matchCase)
            toggle("ab|", "Whole word", $ws.search.options.wholeWord)
            toggle(".*", "Regular expression", $ws.search.options.regex)
        } content: {
            VStack(spacing: 0) {
                SearchField(placeholder: "Search in \(ws.project?.name ?? "project")", text: $ws.search.query, shortcut: "⇧⌘F", focus: $focused)
                    .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 6)
                    .onSubmit { Task { await ws.runSearch() } }
                results
            }
        }
        // Typing settles first; a newer query cancels the older search.
        .task(id: ws.search.key) {
            guard ws.search.key != ws.search.ranKey else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await ws.runSearch()
        }
        // Files changed: look again, at most every 5 s while an agent keeps writing.
        .task {
            while !Task.isCancelled {
                if ws.search.changes != ws.search.ranChanges, ws.search.results != nil, ws.search.key == ws.search.ranKey { await ws.runSearch() }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .onAppear { focused = true }
        .onChange(of: ws.search.focus) { _, _ in focused = true }
    }

    @ViewBuilder private var results: some View {
        let s = ws.search
        if ws.project?.isSample == true {
            EmptyState(symbol: "magnifyingglass", message: "Sample projects have no files to search.")
        } else if let e = s.error {
            EmptyState(symbol: "exclamationmark.triangle", message: e)
        } else if s.query.count < 2 {
            EmptyState(symbol: "magnifyingglass", message: "Type at least two characters. Ignored and binary files are skipped.")
        } else if let r = s.results, r.files.isEmpty {
            EmptyState(symbol: "magnifyingglass", message: "Nothing matches “\(s.query)”.")
        } else if let r = s.results {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(r.files, id: \.path) { f in
                        file(f.path, f.matches.count)
                        if !folded.contains(f.path) { ForEach(f.matches) { row($0) } }
                    }
                    if r.cut {
                        Text("Showing the first \(r.total) matches. Search for something longer to see the rest.")
                            .font(Typo.ui(11.5)).foregroundStyle(Theme.text3).padding(10)
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 8)
            }
            .opacity(s.running ? 0.5 : 1)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func file(_ path: String, _ n: Int) -> some View {
        Button { if folded.remove(path) == nil { folded.insert(path) } } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(folded.contains(path) ? -90 : 0))
                Text((path as NSString).lastPathComponent).font(Typo.ui(12, .semibold)).foregroundStyle(Theme.text).lineLimit(1).layoutPriority(1)
                Text((path as NSString).deletingLastPathComponent).font(Typo.ui(11)).foregroundStyle(Theme.meta).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
                Text("\(n)").font(Typo.ui(11)).foregroundStyle(Theme.text3)
            }
            .foregroundStyle(Theme.text3)
            .padding(.horizontal, 6).frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hand)
        .help(path)
    }

    private func row(_ m: TextMatch) -> some View {
        Button { ws.open(m.path, line: m.line) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(m.line)").font(Typo.mono(11)).foregroundStyle(Theme.lineNumber).frame(minWidth: 30, alignment: .trailing)
                Text(marked(m.text)).font(Typo.mono(11.5)).foregroundStyle(Theme.body).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hand)
        .help("\(m.path):\(m.line)")
        .accessibilityLabel("Line \(m.line): \(m.text)")
    }

    private func marked(_ text: String) -> AttributedString {
        var a = AttributedString(text)
        var how: String.CompareOptions = ws.search.options.regex ? .regularExpression : []
        if !ws.search.options.matchCase { how.insert(.caseInsensitive) }
        if let r = text.range(of: ws.search.query, options: how), let b = Range(r, in: a) {
            a[b].foregroundColor = accent
            a[b].font = Typo.mono(11.5, .semibold)
        }
        return a
    }

    private func toggle(_ glyph: String, _ label: String, _ on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            Text(glyph).font(Typo.mono(11, .semibold)).foregroundStyle(on.wrappedValue ? accent : Theme.text3)
                .frame(width: 24, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(on.wrappedValue ? Color.white(0.08) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hand).tip(label)
        .accessibilityLabel(label).accessibilityAddTraits(on.wrappedValue ? .isSelected : [])
    }
}

/// A project's search, kept while Brix runs so closing the panel doesn't lose it.
struct ProjectSearch {
    var query = ""
    var options = TextSearch.Options()
    var results: TextSearch.Results?
    var error: String?
    var running = false
    /// Bumped to put the caret back in the field.
    var focus = 0
    /// What the results are for.
    var ranKey = ""
    /// Counts changes to the project's files, and how many the results have seen.
    var changes = 0
    var ranChanges = 0
    var key: String { "\(options.matchCase)\(options.wholeWord)\(options.regex) \(query)" }
}

extension WorkspaceStore {
    func showSearch() {
        app.openProject(projectID)
        if !state.panes.allTabs.contains(GridItemID.panel(.search)) {
            if let p = layout.allPanels.first(where: { $0.kind == .search }) {
                if let side = layout.side(of: p.id), layout.collapsed.contains(side) { layout.toggleCollapsed(side) }
            } else {
                layout.add(.search)
            }
        }
        search.focus += 1
    }

    func runSearch() async {
        guard let p = project, !p.isSample else { return }
        let key = search.key, changes = search.changes
        guard search.query.count >= 2 else { search.results = nil; search.error = nil; search.ranKey = key; return }
        // Looking again for the same thing keeps the results as they are until it's done.
        search.running = key != search.ranKey
        do {
            let r = try await TextSearch.run(search.query, in: p.expandedPath, search.options)
            // Something newer was typed meanwhile; its own search is on the way.
            guard key == search.key else { return }
            search.results = r
            search.error = nil
        } catch is CancellationError {
            return
        } catch {
            guard key == search.key else { return }
            search.results = nil
            search.error = error.localizedDescription
        }
        search.running = false
        search.ranKey = key
        search.ranChanges = changes
    }
}
