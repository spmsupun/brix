import SwiftUI

/// Claude Code's proposed edit, shown in Brix (Brix acting as its IDE): Accept
/// lets Claude make the edit, Reject stops it. One at a time, oldest first.
/// ⌘↩ and Esc work only once the card has focus (clicked), so typing elsewhere
/// (a terminal, a query) never answers it.
struct IDEDiffOverlay: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accent) private var accent
    @FocusState private var focused: Bool
    private var ide: BrixIDEServer { BrixIDEServer.shared }

    var body: some View {
        if let d = ide.diffs.first {
            // As tall as the diff, up to 460 pt; long lines wrap.
            let height = min(CGFloat(max(d.lines.count, 1)) * 15 + 24, 460)
            ZStack {
                Color.black.opacity(0.35).ignoresSafeArea()
                VStack(alignment: .leading, spacing: 0) {
                    header(d)
                    if let why = d.unreviewable {
                        Text("\(why) Answer it in Claude's terminal instead.")
                            .font(Typo.ui(12.5)).foregroundStyle(Theme.amber).padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ScrollView {
                            DiffBlock(diff: ClaudeChat.Diff(old: d.old, new: d.new), maxLines: BrixIDEServer.maxReviewLines, precomputed: d.lines).padding(12)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        .frame(height: height)
                    }
                    if let draft = unsavedDraft(d) {
                        Text("You have unsaved changes to \(draft) in Brix. Claude edits the file on disk; your unsaved changes aren't in this diff.")
                            .font(Typo.ui(11.5)).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14).padding(.bottom, 10)
                    }
                    footer(d)
                }
                .frame(width: 720)
                .popoverSurface(Theme.popover, radius: 12)
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onTapGesture { focused = true }
                .onKeyPress(.escape) { ide.reject(d.id); return .handled }
                .onKeyPress(keys: [.return], phases: .down) { press in
                    guard press.modifiers.contains(.command), d.unreviewable == nil else { return .ignored }
                    ide.accept(d.id)
                    return .handled
                }
            }
            .id(d.id)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Claude's proposed edit to \(shortPath(d.path))")
        }
    }

    private func header(_ d: IDEDiff) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.agentText)
                .frame(width: 24, height: 24).background(RoundedRectangle(cornerRadius: 6).fill(Theme.violet.opacity(0.16)))
            VStack(alignment: .leading, spacing: 2) {
                Text(d.isNew ? "Claude wants to create a file" : "Claude wants to edit a file").font(Typo.ui(13, .semibold)).foregroundStyle(Theme.text)
                Text(shortPath(d.path)).font(Typo.mono(11.5)).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if ide.diffs.count > 1 { Text("1 of \(ide.diffs.count)").font(Typo.ui(11.5)).foregroundStyle(Theme.text3) }
        }
        .padding(14)
        .hairlineBottom()
    }

    private func footer(_ d: IDEDiff) -> some View {
        HStack(spacing: 10) {
            Text(focused ? "⌘↩ Accept · Esc Reject" : "Accept lets Claude make this edit; Reject tells it no.")
                .font(Typo.ui(11.5)).foregroundStyle(Theme.text3)
            Spacer()
            if d.unreviewable != nil {
                SubtleButton(title: "Answer in Terminal", height: 28) { ide.answerInTerminal(d.id) }
                    .help("Hide this here and answer in Claude's own prompt")
            }
            SubtleButton(title: "Reject", height: 28) { ide.reject(d.id) }
            if d.unreviewable == nil {
                Button { ide.accept(d.id) } label: {
                    Text("Accept").font(Typo.ui(12.5, .semibold)).foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 14).frame(height: 28).background(RoundedRectangle(cornerRadius: 8).fill(accent))
                }
                .buttonStyle(.hand)
            }
        }
        .padding(14)
        .hairlineTop()
    }

    /// The file's name when Brix's editor holds unsaved changes to it.
    private func unsavedDraft(_ d: IDEDiff) -> String? {
        for p in store.library.projects where d.path.hasPrefix(p.expandedPath + "/") {
            let rel = String(d.path.dropFirst(p.expandedPath.count + 1))
            if store.workspaces[p.id]?.drafts[rel] != nil { return (rel as NSString).lastPathComponent }
        }
        return nil
    }

    /// Relative to its project when it's in one.
    private func shortPath(_ path: String) -> String {
        if let p = store.library.projects.filter({ path.hasPrefix($0.expandedPath + "/") }).max(by: { $0.expandedPath.count < $1.expandedPath.count }) {
            return p.name + "/" + path.dropFirst(p.expandedPath.count + 1)
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}
