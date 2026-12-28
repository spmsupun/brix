import SwiftUI

/// A file with merge conflicts: both sides of each conflict and a button to keep one.
struct ConflictView: View {
    @Environment(AppStore.self) private var store
    let ws: WorkspaceStore
    let path: String
    /// Changes when the file does, to read it again.
    let version: String
    @State private var text: String?
    @State private var problem: String?

    var body: some View {
        let blocks = text.map(Conflicts.blocks) ?? []
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(problem ?? (blocks.isEmpty ? "No conflict markers in this file." : "\(blocks.count) conflict\(blocks.count == 1 ? "" : "s") to settle"))
                    .font(Typo.ui(12, .medium)).foregroundStyle(problem != nil || !blocks.isEmpty ? Theme.amber : Theme.text2)
                Spacer(minLength: 0)
                MenuButton(items: {
                    [MenuSpec(title: "Keep Current for the Whole File") { whole(.current) }, MenuSpec(title: "Keep Incoming for the Whole File") { whole(.incoming) }]
                }) { Text("Whole File ▾").font(Typo.ui(11.5)).foregroundStyle(Theme.text2) }
                SubtleButton(title: "Open in Editor", height: 26) { ws.open(path, line: blocks.first?.line ?? 1); ws.layout.centre = .editor }
                if text != nil, blocks.isEmpty { AccentButton(title: "Mark Resolved", height: 26) { store.stage(ws.projectID, [path], sure: true) } }
            }
            .padding(.horizontal, 14).frame(height: 40).hairlineBottom()
            if blocks.isEmpty {
                EmptyState(symbol: "arrow.triangle.merge", message: problem ?? "Mark it resolved as it is now, or keep one side for the whole file (one side may have deleted it).")
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) { ForEach(blocks) { card($0) } }.padding(12)
                }
            }
        }
        .task(id: version) { read() }
    }

    private func card(_ b: ConflictBlock) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Line \(b.line)").font(Typo.mono(11)).foregroundStyle(Theme.text3)
                Spacer(minLength: 0)
                SubtleButton(title: "Keep Current", height: 24) { settle(b, .current) }
                SubtleButton(title: "Keep Incoming", height: 24) { settle(b, .incoming) }
                SubtleButton(title: "Keep Both", height: 24) { settle(b, .both) }
            }
            .padding(.horizontal, 10).frame(height: 36).hairlineBottom()
            HStack(alignment: .top, spacing: 0) {
                side("Current", b.oursLabel, b.ours, Theme.green)
                Rectangle().fill(Theme.divider).frame(width: 1)
                side("Incoming", b.theirsLabel, b.theirs, Theme.violet)
            }
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.island))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.controlStroke))
    }

    private func side(_ name: String, _ label: String, _ text: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.isEmpty ? name : "\(name) · \(label)").font(Typo.ui(11, .semibold)).foregroundStyle(color).lineLimit(1)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text.isEmpty ? "(nothing)" : String(text.prefix(20_000))).font(Typo.mono(12)).foregroundStyle(text.isEmpty ? Theme.text3 : Theme.body)
                    .fixedSize().textSelection(.enabled)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var url: URL? { ws.project?.url.appendingPathComponent(path) }

    private func read() {
        problem = nil
        guard let url, FileManager.default.fileExists(atPath: url.path) else { text = nil; problem = "One side deleted this file."; return }
        do { text = try String(contentsOf: url, encoding: .utf8) } catch { text = nil; problem = "Not a text file: keep one side for the whole file." }
    }

    /// Unsaved edits in the editor would overwrite the answer (or be lost to it).
    private func clean() -> Bool {
        if ws.isDirty(path) { store.toast(.info, "Save \((path as NSString).lastPathComponent) first", detail: "It has unsaved edits in the editor."); return false }
        return true
    }

    private func settle(_ b: ConflictBlock, _ choice: Conflicts.Choice) {
        guard clean(), let url else { return }
        do {
            // The file as it is now, not as it was when shown.
            guard let done = Conflicts.resolve(try String(contentsOf: url, encoding: .utf8), b, choice) else {
                read()
                store.toast(.info, "The file changed", detail: "It's shown again as it is now.")
                return
            }
            try done.write(to: url, atomically: true, encoding: .utf8)
            read()
            ws.reloadOpenFiles()
            store.refreshGit(ws.projectID)
        } catch {
            store.toast(.error, "Couldn't change \(url.lastPathComponent)", detail: error.localizedDescription)
        }
    }

    private func whole(_ side: Conflicts.Choice) {
        guard clean() else { return }
        let name = side == .current ? "current" : "incoming"
        store.confirm("Keep the \(name) side of \((path as NSString).lastPathComponent)?", "The other side's changes to this file are dropped, and it's marked resolved. A side that deleted the file deletes it.", confirm: "Keep") {
            store.resolve(ws.projectID, path: path, side)
        }
    }
}

/// "Merging: 2 conflicts left" with Continue and Stop.
struct GitOperationBanner: View {
    @Environment(AppStore.self) private var store
    let projectID: ProjectID
    let git: GitRepoState
    var body: some View {
        if let op = git.operation {
            let left = git.changes.filter(\.conflict).count
            HStack(spacing: 6) {
                Text(left > 0 ? "\(left) conflict\(left == 1 ? "" : "s") left" : "\(op.label): ready")
                    .font(Typo.ui(11.5, .medium)).foregroundStyle(Theme.amber).lineLimit(1).help(op.label)
                Spacer(minLength: 0)
                SubtleButton(title: "Stop", height: 24) { store.requestAbortGitOperation(projectID) }
                AccentButton(title: "Continue", height: 24, isLoading: store.isGitBusy(projectID, "Continue")) { store.continueGitOperation(projectID) }.disabled(left > 0)
            }
            .padding(.leading, 9).padding(.trailing, 4).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.amber.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.amber.opacity(0.25)))
        }
    }
}

/// Stashed changes, newest first: bring back, copy or delete.
struct StashList: View {
    @Environment(AppStore.self) private var store
    let projectID: ProjectID
    let stashes: [GitStash]
    var body: some View {
        if !stashes.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Stashed · \(stashes.count)").font(Typo.ui(11, .semibold)).foregroundStyle(Theme.text3).padding(.horizontal, 12).frame(height: 28)
                ScrollView {
                    VStack(spacing: 0) { ForEach(stashes) { row($0) } }.padding(.horizontal, 6)
                }
                .frame(height: min(CGFloat(stashes.count) * 28, 112))
            }
            .padding(.bottom, 6).hairlineTop()
        }
    }

    private func row(_ s: GitStash) -> some View {
        HStack(spacing: 6) {
            Text(s.message).font(Typo.ui(12)).foregroundStyle(Theme.body).lineLimit(1).help(s.message)
            Spacer(minLength: 0)
            Text(RelativeTime.short(s.date)).font(Typo.ui(11)).foregroundStyle(Theme.meta)
            IconButton(symbol: "tray.and.arrow.up", label: "Bring back (pop)", size: 20, iconSize: 10) { store.applyStash(projectID, s, drop: true) }
            IconButton(symbol: "trash", label: "Delete stash", size: 20, iconSize: 10) { store.requestDropStash(projectID, s) }
        }
        .padding(.horizontal, 6).frame(height: 28)
        .contextMenu {
            Button("Bring Back (Pop)") { store.applyStash(projectID, s, drop: true) }
            Button("Apply and Keep the Stash") { store.applyStash(projectID, s, drop: false) }
            Divider()
            Button("Delete…", role: .destructive) { store.requestDropStash(projectID, s) }
        }
    }
}

struct StashSheet: View {
    @Environment(AppStore.self) private var store
    let projectID: ProjectID
    var body: some View {
        let n = store.git[projectID]?.changedFileCount ?? 0
        NameSheet(title: "Stash Changes", message: "Puts \(n) changed file\(n == 1 ? "" : "s") away, new ones included. Bring them back from Stashed in Source Control.",
                  label: "Name (optional)", confirm: "Stash", value: "", validate: { _ in nil }) { store.stash(projectID, message: $0) }
    }
}

struct NewWorktreeSheet: View {
    @Environment(AppStore.self) private var store
    let projectID: ProjectID
    var body: some View {
        NameSheet(title: "Agent on Its Own Branch",
                  message: "Makes a separate folder with a new branch from \(store.git[projectID]?.branch ?? "HEAD"), so the agent never touches the files you have open. Files Git ignores, such as .env and node_modules, aren't in it.",
                  label: "Branch name", confirm: "Create", value: "agent/",
                  validate: { v in
                      let t = v.trimmingCharacters(in: .whitespaces)
                      if t.isEmpty || t.hasSuffix("/") { return "Enter a branch name" }
                      if t.contains(" ") { return "Branch names can't contain spaces" }
                      if store.git[projectID]?.branches.contains(where: { $0.name == t && $0.isCurrent }) == true { return "That branch is already open here" }
                      return nil
                  }) { store.newWorktree(projectID, branch: $0, agent: true) }
    }
}

// MARK: - Pull requests

struct NewPullRequestSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let projectID: ProjectID
    @State private var title = ""
    @State private var text = ""
    @State private var base = ""
    @State private var draft = false
    @State private var busy = false

    var body: some View {
        let g = store.git[projectID], p = store.project(projectID)
        let left = g?.changedFileCount ?? 0
        VStack(alignment: .leading, spacing: 14) {
            Text("New Pull Request").font(Typo.pageTitle).foregroundStyle(Theme.text)
            Text("Pushes \(g?.branch ?? "this branch") to GitHub and opens the pull request" + ((p?.githubAccount ?? p?.githubAccountSeen).map { " as \($0)." } ?? "."))
                .font(Typo.ui(12)).foregroundStyle(Theme.text3)
            if left > 0 {
                Text("\(left) changed file\(left == 1 ? " isn't" : "s aren't") committed and won't be in it.").font(Typo.ui(12)).foregroundStyle(Theme.amber)
            }
            BXTextField(label: "Title", text: $title)
            VStack(alignment: .leading, spacing: 6) {
                Text("Description").font(Typo.ui(11.5, .medium)).foregroundStyle(Theme.text2)
                TextEditor(text: $text).font(Typo.ui(12.5)).scrollContentBackground(.hidden).padding(6).frame(height: 140)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.input))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.controlStroke))
            }
            BXTextField(label: "Into", text: $base, placeholder: "The default branch", mono: true)
            Toggle("Draft", isOn: $draft).toggleStyle(.bx).font(Typo.ui(12.5)).foregroundStyle(Theme.body)
            HStack {
                Spacer()
                SubtleButton(title: "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                AccentButton(title: "Push and Create", isLoading: busy) {
                    busy = true
                    store.onGitHub(projectID, .create(head: g?.branch ?? "", base: base.trimmingCharacters(in: .whitespaces), title: title, body: text, draft: draft)) { ok in
                        busy = false
                        if ok { dismiss() }
                    }
                }
                .disabled(busy || title.trimmingCharacters(in: .whitespaces).isEmpty || (g?.branch ?? "").isEmpty)
            }
        }
        .padding(22).frame(width: 520).background(Theme.sheet)
        .onAppear { if title.isEmpty { title = g?.commits.first?.message ?? "" } }
    }
}

/// One pull request: its description and changes, with review and merge.
struct PullRequestSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let projectID: ProjectID
    let pr: GitHubPR
    @State private var detail: GitHubPRDetail?
    @State private var files: [FileDiff] = []
    @State private var file: String?
    @State private var problem: String?
    @State private var comment = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("#\(pr.number)").font(Typo.mono(13)).foregroundStyle(Theme.text3)
                    Text(pr.title).font(Typo.ui(15, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Spacer(minLength: 0)
                    if let d = detail { AddDel(add: d.additions, del: d.deletions, size: 11.5) }
                    SubtleButton(title: "Open on GitHub", height: 26) { if let u = URL(string: pr.url), u.scheme == "https" { NSWorkspace.shared.open(u) } }
                    SubtleButton(title: "Close", height: 26) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                Text(facts).font(Typo.ui(11.5)).foregroundStyle(Theme.text3).lineLimit(1)
            }
            .padding(.horizontal, 16).padding(.vertical, 12).hairlineBottom()
            if let problem {
                EmptyState(symbol: "exclamationmark.triangle", message: problem, actionTitle: "Try Again") { Task { await load() } }
            } else if detail == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    fileList.frame(width: 260)
                    Rectangle().fill(Theme.divider).frame(width: 1)
                    if let d = files.first(where: { $0.path == file }) {
                        if d.lines.isEmpty { EmptyState(symbol: "doc", message: "No text changes (binary, renamed or mode only).") } else { UnifiedDiffView(diff: d) }
                    } else {
                        ScrollView {
                            Text(detail?.body.isEmpty == false ? detail!.body : "No description.").font(Typo.ui(13)).foregroundStyle(Theme.body)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        }
                    }
                }
            }
            actions
        }
        .frame(width: 1040, height: 680).background(Theme.sheet)
        .task { await load() }
    }

    private var facts: String {
        var out = ["\(pr.headRefName) into \(detail?.baseRefName ?? "…")"]
        if let a = pr.author?.login { out.append(a) }
        if pr.isDraft { out.append("draft") }
        switch pr.checks {
        case .passing: out.append("checks passing")
        case .failing: out.append("checks failing")
        case .pending: out.append("checks running")
        case .none: break
        }
        if detail?.mergeable == "CONFLICTING" { out.append("has conflicts") }
        return out.joined(separator: " · ")
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                row("Description", selected: file == nil) { file = nil }
                ForEach(files, id: \.path) { f in
                    row((f.path as NSString).lastPathComponent, sub: (f.path as NSString).deletingLastPathComponent, counts: (f.add, f.del), selected: file == f.path) { file = f.path }
                }
            }
            .padding(6)
        }
    }

    private func row(_ name: String, sub: String = "", counts: (Int, Int)? = nil, selected: Bool, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(spacing: 6) {
                Text(name).font(Typo.ui(12.5)).foregroundStyle(Theme.text).lineLimit(1).layoutPriority(1)
                Text(sub).font(Typo.ui(11)).foregroundStyle(Theme.meta).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
                if let c = counts { AddDel(add: c.0, del: c.1) }
            }
            .padding(.horizontal, 8).frame(height: 28).rowBackground(selected: selected, radius: 6)
        }
        .buttonStyle(.hand)
    }

    private var actions: some View {
        let empty = comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let p = store.project(projectID)
        return HStack(spacing: 8) {
            TextField("Comment" + ((p?.githubAccount ?? p?.githubAccountSeen).map { " as \($0)" } ?? ""), text: $comment, axis: .vertical).lineLimit(1...4)
                .textFieldStyle(.plain).font(Typo.ui(12.5)).padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.input))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.controlStroke))
            SubtleButton(title: "Comment") { review(.comment) }.disabled(empty || busy)
            SubtleButton(title: "Request Changes") { review(.requestChanges) }.disabled(empty || busy).help("Needs a comment saying what to change")
            SubtleButton(title: "Approve") { review(.approve) }.disabled(busy || detail == nil)
            MenuButton(items: {
                [MenuSpec(title: "Squash and Merge…") { merge(.squash) }, MenuSpec(title: "Create a Merge Commit…") { merge(.merge) }, MenuSpec(title: "Rebase and Merge…") { merge(.rebase) }]
            }) {
                Text("Merge ▾").font(Typo.ui(12.5, .semibold)).foregroundStyle(Theme.onAccent).padding(.horizontal, 12).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.green))
            }
            .disabled(busy || detail == nil || pr.isDraft)
        }
        .padding(12).hairlineTop()
    }

    private func load() async {
        guard let p = store.project(projectID) else { return }
        problem = nil
        do { (detail, files) = try await GitHub.detail(p, pr.number) } catch is CancellationError {} catch { problem = error.localizedDescription }
    }

    private func review(_ r: GitHubAction.Review) {
        run(.review(pr.number, r, comment.trimmingCharacters(in: .whitespacesAndNewlines), sha: r == .approve ? detail?.headRefOid : nil)) { comment = "" }
    }

    private func merge(_ m: GitHubAction.Method) {
        guard let d = detail else { return }
        let warn = pr.checks == .failing ? " Its checks are failing." : pr.checks == .pending ? " Its checks are still running." : ""
        store.confirm("Merge #\(pr.number) into \(d.baseRefName)?", "“\(pr.title)” is merged on GitHub (\(m == .merge ? "merge commit" : m.rawValue)).\(warn) If the branch got new commits since you opened this, GitHub refuses.",
                      confirm: "Merge", destructive: false) { run(.merge(pr.number, m, sha: d.headRefOid)) { dismiss() } }
    }

    private func run(_ a: GitHubAction, then: @escaping () -> Void) {
        busy = true
        store.onGitHub(projectID, a) { ok in
            busy = false
            // Refused because it changed on GitHub, say: show it as it is now.
            if ok { then() } else { Task { await load() } }
        }
    }
}
