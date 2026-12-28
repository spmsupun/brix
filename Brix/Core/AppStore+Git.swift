import SwiftUI

extension AppStore {
    /// One read per project at a time: a request while one runs makes it run
    /// once more, so an older result never lands after a newer one. Returns the
    /// read it started, if it started one.
    @discardableResult
    func refreshGit(_ id: ProjectID) -> Task<Void, Never>? {
        guard let p = project(id) else { return nil }
        guard gitRefreshing.insert(id).inserted else { gitRefreshAgain.insert(id); return nil }
        return Task {
            let result: Result<GitRepoState, Error>
            do { result = .success(try await svc(p).git.status(p)) } catch { result = .failure(error) }
            gitRefreshing.remove(id)
            // Asked again meanwhile (files changed, a git action finished): this may be stale.
            if gitRefreshAgain.remove(id) != nil { refreshGit(id); return }
            switch result {
            case .success(let new):
                let old = git[id]
                git[id] = new
                gitErrors[id] = nil
                gitChanged(id, from: old, to: new)
            case .failure(let error):
                // Keep the last good status (a hiccup isn't "not a repository").
                if git[id] == nil { git[id] = .empty }
                gitErrors[id] = error.localizedDescription
            }
        }
    }

    /// Every project's status, three at a time: all of them at once is over a hundred
    /// git processes at launch, right when the saved sessions start too.
    func refreshAllGit() {
        let open = Set(library.openProjects)
        let ids = library.projects.map(\.id).filter(open.contains) + library.projects.map(\.id).filter { !open.contains($0) }
        for lane in 0..<3 {
            Task { [weak self] in
                for i in stride(from: lane, to: ids.count, by: 3) { await self?.refreshGit(ids[i])?.value }
            }
        }
    }

    /// A git action's own result; a read already running is then out of date.
    func setGit(_ id: ProjectID, _ s: GitRepoState) {
        git[id] = s
        if gitRefreshing.contains(id) { gitRefreshAgain.insert(id) }
    }

    /// Runs a git operation with busy state and an error toast.
    /// `mayConflict`: stopping on conflicts isn't a failure; it says what's left to do.
    /// `failed` may take care of a failure itself (true) instead of the toast.
    private func gitOp(_ id: ProjectID, _ label: String, success: String? = nil, progress: Bool = false, mayConflict: Bool = false,
                       failed: ((Error) async -> Bool)? = nil,
                       _ op: @escaping (GitService, Project) async throws -> GitRepoState) {
        guard let p = project(id) else { return }
        gitBusy.insert("\(id):\(label)")
        let t = progress ? toast(.progress, "\(label)…") : nil
        Task {
            do {
                let s = try await op(svc(p).git, p)
                setGit(id, s)
                let stuck = mayConflict ? s.changes.filter(\.conflict).count : 0
                if stuck > 0 {
                    if let t { dismissToast(t) }
                    toast(.info, "\(label) stopped on conflicts", detail: "Open \(stuck == 1 ? "the file" : "each of the \(stuck) files") marked Conflict under Changes to settle it.")
                } else if let t { finish(t, .success, success ?? label) } else if let success { toast(.success, success) }
            } catch {
                if let t { dismissToast(t) }
                if await failed?(error) != true { toast(.error, "\(label) failed", detail: error.localizedDescription) }
                refreshGit(id)
            }
            gitBusy.remove("\(id):\(label)")
        }
    }

    func isGitBusy(_ id: ProjectID, _ label: String) -> Bool { gitBusy.contains("\(id):\(label)") }

    /// Staging a file with merge conflicts marks it resolved, so that asks first.
    /// `sure`: the user just said it's resolved.
    func stage(_ id: ProjectID, _ paths: [String], sure: Bool = false) {
        let run: () -> Void = { [weak self] in self?.gitOp(id, "Stage") { try await $0.stage($1, paths: paths) } }
        let conflicted = git[id]?.unstaged.filter { c in c.conflict && paths.contains { $0 == "." || $0 == c.path } }.map(\.name) ?? []
        if sure || conflicted.isEmpty { run(); return }
        let what = conflicted.count == 1 ? conflicted[0] : "\(conflicted.count) files"
        confirm("Mark \(what) as resolved?", "Staging tells Git the merge conflicts are fixed. Make sure no conflict markers are left.", confirm: "Stage", destructive: false, action: run)
    }

    /// A staged rename unstages with its source path, or the deletion stays staged.
    func unstage(_ id: ProjectID, _ paths: [String]) {
        let sources = git[id]?.staged.filter { paths.contains($0.path) }.compactMap(\.origPath) ?? []
        gitOp(id, "Unstage") { try await $0.unstage($1, paths: paths + sources) }
    }

    func stageAll(_ id: ProjectID) {
        let paths = git[id]?.unstaged.map(\.path) ?? []
        guard !paths.isEmpty else { return }
        // One pathspec for the whole project folder rather than every path on the command line.
        stage(id, project(id)?.isSample == true ? paths : ["."])
    }

    func unstageAll(_ id: ProjectID) {
        let paths = git[id]?.staged.map(\.path) ?? []
        guard !paths.isEmpty else { return }
        unstage(id, paths)
    }

    func requestDiscard(_ id: ProjectID, _ paths: [String]) {
        guard !paths.isEmpty else { return }
        let what = paths.count == 1 ? (paths[0] as NSString).lastPathComponent : "\(paths.count) files"
        confirm("Discard changes to \(what)?", "This can't be undone. Untracked files are deleted.", confirm: "Discard") { [weak self] in
            self?.gitOp(id, "Discard", success: "Discarded \(what)") { try await $0.discard($1, paths: paths) }
        }
    }

    func commit(_ id: ProjectID, message: String, then: @escaping (Bool) -> Void = { _ in }) {
        guard let p = project(id) else { return }
        let count = git[id]?.staged.count ?? 0
        gitBusy.insert("\(id):Commit")
        Task {
            do {
                setGit(id, try await svc(p).git.commit(p, message: message))
                toast(.success, "Committed \(count) file\(count == 1 ? "" : "s")", detail: message.components(separatedBy: "\n").first)
                then(true)
            } catch {
                toast(.error, "Commit failed", detail: error.localizedDescription)
                then(false)
            }
            gitBusy.remove("\(id):Commit")
        }
    }

    func fetch(_ id: ProjectID) { gitOp(id, "Fetch", success: "Fetched", progress: true) { try await $0.fetch($1) } }

    /// Fast-forward when possible; with new commits on both sides it asks before merging them.
    func pull(_ id: ProjectID) {
        gitOp(id, "Pull", success: "Pulled", progress: true, failed: { [weak self] _ in
            guard let self, let p = project(id), let s = try? await svc(p).git.status(p), s.operation == nil, s.ahead > 0, s.behind > 0 else { return false }
            setGit(id, s)
            confirm("Merge \(s.behind) commit\(s.behind == 1 ? "" : "s") from \(s.remote)?", "\(s.branch) also has \(s.ahead) commit\(s.ahead == 1 ? "" : "s") that aren't pushed, so pulling needs a merge commit.",
                    confirm: "Merge", destructive: false) { [weak self] in
                self?.gitOp(id, "Pull", success: "Pulled and merged", progress: true, mayConflict: true) { try await $0.pullMerging($1) }
            }
            return true
        }) { try await $0.pull($1) }
    }

    func push(_ id: ProjectID) {
        let n = git[id]?.ahead ?? 0
        gitOp(id, "Push", success: "Pushed \(n) commit\(n == 1 ? "" : "s")", progress: true) { try await $0.push($1) }
    }

    func switchBranch(_ id: ProjectID, to name: String) {
        let doSwitch: () -> Void = { [weak self] in
            self?.gitOp(id, "Switch branch", success: "Switched to \(name)") { try await $0.switchBranch($1, to: name) }
        }
        if let s = git[id], !s.isClean {
            confirm("Switch to \(name) with uncommitted changes?", "\(s.changedFileCount) changed file\(s.changedFileCount == 1 ? "" : "s") will be carried over, or Git will refuse if they conflict.", confirm: "Switch", destructive: false, action: doSwitch)
        } else {
            doSwitch()
        }
    }

    func createBranch(_ id: ProjectID, name: String) {
        gitOp(id, "Create branch", success: "Created \(name)") { try await $0.createBranch($1, name: name) }
    }

    func requestDeleteBranch(_ id: ProjectID, name: String) {
        confirm("Delete branch \(name)?", "Unmerged work on this branch may be lost.", confirm: "Delete") { [weak self] in
            self?.gitOp(id, "Delete branch", success: "Deleted \(name)") { try await $0.deleteBranch($1, name: name) }
        }
    }

    // MARK: Some lines of a file

    /// Stages, unstages or (after asking) discards some lines of a diff, numbered as it lists them.
    func applyLines(_ id: ProjectID, _ diff: FileDiff, _ lines: Set<Int>, _ action: PatchAction) {
        let n = lines.filter { diff.lines.indices.contains($0) && [.add, .del].contains(diff.lines[$0].kind) }.count
        guard n > 0, let patch = GitPatch.partial(diff.raw, lines, reverse: action != .stage) else {
            toast(.info, "No changed lines selected")
            return
        }
        let label = action == .stage ? "Stage" : action == .unstage ? "Unstage" : "Discard"
        let run: () -> Void = { [weak self] in self?.gitOp(id, label) { try await $0.apply($1, patch: patch, action) } }
        guard action == .discard else { run(); return }
        confirm("Discard \(n) changed line\(n == 1 ? "" : "s") in \((diff.path as NSString).lastPathComponent)?", "This can't be undone.", confirm: "Discard", action: run)
    }

    // MARK: Stash

    func stash(_ id: ProjectID, message: String) { gitOp(id, "Stash", success: "Stashed your changes") { try await $0.stash($1, message: message) } }

    func applyStash(_ id: ProjectID, _ s: GitStash, drop: Bool) {
        gitOp(id, drop ? "Pop stash" : "Apply stash", success: drop ? "Brought the stash back" : "Applied the stash", mayConflict: true) { try await $0.applyStash($1, s, drop: drop) }
    }

    func requestDropStash(_ id: ProjectID, _ s: GitStash) {
        confirm("Delete this stash?", "“\(s.message)” and the changes in it are lost.", confirm: "Delete") { [weak self] in
            self?.gitOp(id, "Delete stash", success: "Deleted the stash") { try await $0.dropStash($1, s) }
        }
    }

    // MARK: Merging

    func resolve(_ id: ProjectID, path: String, _ side: Conflicts.Choice) { gitOp(id, "Resolve") { try await $0.resolve($1, path: path, side) } }

    func requestMerge(_ id: ProjectID, branch: String) {
        let into = git[id]?.branch ?? "the current branch"
        // Work not committed in that branch's own worktree isn't part of the merge.
        let left = library.projects.first { ($0.worktreeOf == id || $0.id == project(id)?.worktreeOf) && git[$0.id]?.branch == branch }.map { changeCount($0.id) } ?? 0
        confirm("Merge \(branch) into \(into)?", "Brings \(branch)'s commits into \(into) in \(project(id)?.name ?? "this project")." + (left > 0 ? " \(left) changed file\(left == 1 ? " there isn't" : "s there aren't") committed and won't come along." : ""),
                confirm: "Merge", destructive: false) { [weak self] in
            self?.gitOp(id, "Merge", success: "Merged \(branch) into \(into)", progress: true, mayConflict: true) { try await $0.merge($1, branch: branch) }
        }
    }

    func continueGitOperation(_ id: ProjectID) { gitOp(id, "Continue", success: "Finished", mayConflict: true) { try await $0.continueOperation($1) } }

    func requestAbortGitOperation(_ id: ProjectID) {
        guard let op = git[id]?.operation else { return }
        confirm("Stop \(op.label.lowercased())?", "Goes back to how things were before it started. Conflicts you already settled are lost.", confirm: "Stop") { [weak self] in
            self?.gitOp(id, "Stop", success: "Stopped") { try await $0.abortOperation($1) }
        }
    }

    // MARK: Worktrees

    /// The same repository on another branch in its own folder, so an agent there never
    /// touches the files here. Nested under the project like its repositories.
    func newWorktree(_ id: ProjectID, branch: String, agent: Bool) {
        guard let p = project(id) else { return }
        let t = toast(.progress, "Creating \(branch)…")
        Task {
            do {
                let w = try await createWorktree(p, branch: branch)
                finish(t, .success, "Created \(branch)", detail: (w.path as NSString).abbreviatingWithTildeInPath)
                if agent { startAgent(project: w.id) } else { openProject(w.id) }
            } catch {
                dismissToast(t)
                toast(.error, "Couldn't create \(branch)", detail: error.localizedDescription)
            }
        }
    }

    func createWorktree(_ p: Project, branch: String) async throws -> Project {
        let parent = p.parentID.flatMap(project)
        let path = try await svc(p).git.addWorktree(p, branch: branch, beside: parent?.expandedPath)
        var w = p
        w.id = Project.makeID(branch, prefix: "\(p.id)-") { self.project($0) != nil }
        (w.name, w.path, w.parentID, w.worktreeOf) = (branch, path, parent?.id ?? p.id, p.worktreeOf ?? p.id)
        (w.isPinned, w.lastOpened, w.syncsSettingsFile, w.notes) = (false, Date(), false, "")
        library.projects.append(w)
        linkedHosts(p.id).forEach { library.links.link(w.id, $0.id, kind: .host) }
        linkedDatabases(p.id).forEach { library.links.link(w.id, $0.id, kind: .database) }
        refreshGit(w.id)
        refreshGit(p.id)
        return w
    }

    func requestRemoveWorktree(_ id: ProjectID) {
        Task {
            do { try await askRemoveWorktree(id) } catch { toast(.error, "Couldn't read \(project(id)?.name ?? "the worktree")", detail: error.localizedDescription) }
        }
    }

    /// Returns once the question is on screen.
    func askRemoveWorktree(_ id: ProjectID) async throws {
        guard let w = project(id), let p = w.worktreeOf.flatMap(project) else { throw ServiceError("That isn't a worktree made in Brix") }
        guard FileManager.default.fileExists(atPath: w.expandedPath) else { requestRemoveProject(id); return }
        // Read now: an old count could hide work about to be deleted.
        let lost = try await svc(w).git.worktreeChanges(path: w.expandedPath), branch = try await svc(w).git.status(w).branch
        let n = lost.count, live = sessions.filter { $0.projectID == id && $0.isLive }.count
        confirm("Delete the worktree \(w.name)?",
                "Deletes the folder \((w.path as NSString).abbreviatingWithTildeInPath), files Git ignores included. The branch \(branch) and its commits stay."
                    + (n > 0 ? "\n\n\(n) changed file\(n == 1 ? " isn't" : "s aren't") committed and will be lost." : "") + (live > 0 ? "\n\nIts \(live == 1 ? "session is" : "\(live) sessions are") closed." : ""),
                confirm: "Delete Worktree") { [weak self] in
            guard let self else { return }
            Task {
                do {
                    // Its agents may have written more meanwhile: checked before they're closed, and again by the removal.
                    let now = try await self.svc(p).git.worktreeChanges(path: w.expandedPath)
                    if Set(now).isSubset(of: lost) { for x in self.sessions where x.projectID == id { self.closeSession(x.id, confirmRunning: false) } }
                    try await self.svc(p).git.removeWorktree(p, path: w.expandedPath, losing: lost)
                    self.removeProject(id, withParent: true)
                    self.refreshGit(p.id)
                } catch {
                    self.toast(.error, "Couldn't delete the worktree", detail: error.localizedDescription)
                }
            }
        }
    }

    var totalUncommitted: Int { library.projects.reduce(0) { $0 + changeCount($1.id) } }
    var totalUnpushed: Int { library.projects.reduce(0) { $0 + (git[$1.id]?.ahead ?? 0) } }
}
