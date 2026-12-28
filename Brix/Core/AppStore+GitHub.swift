import SwiftUI

/// GitHub for every project, kept in one place: the project overview shows it,
/// and a running pipeline shows on the sidebar, Home and the overview.
extension AppStore {
    /// Projects whose GitHub state is loaded and refreshed.
    var githubProjects: [Project] {
        library.projects.filter { $0.worktreeOf == nil && (!$0.isSample || $0.id == "atlas-web") }.filter { git[$0.id]?.isRepo == true || $0.isSample }
    }

    func refreshGitHub(_ id: ProjectID, auth: GitHubAuth = GitHubAuth()) async {
        guard let p = project(id) else { return }
        if p.isSample { github[id] = GitHub.sample(p); return }
        if github[id] == nil { github[id] = .loading }
        let (result, account) = await GitHub.load(p, prefer: p.githubAccountSeen, auth: auth)
        // A cancelled refresh (the view went away, a newer one started) says nothing.
        guard !Task.isCancelled else { return }
        // A failed refresh keeps the last good data on screen, marked stale
        // (githubErrors) until a refresh succeeds.
        if case .failed = result, case .ready = github[id] ?? .loading {
            githubErrors[id] = result
        } else {
            github[id] = result
            githubErrors[id] = nil
        }
        if let account, account != project(id)?.githubAccountSeen, var q = project(id) {
            q.githubAccountSeen = account
            updateProject(q)
        }
    }

    /// Every minute; a repo with a pipeline running every 15 seconds. Only while
    /// a Brix window is visible, and only for projects with a GitHub remote.
    /// gh's accounts and tokens are read once per round, not per repo.
    func startGitHubPolling() {
        githubTask?.cancel()
        githubTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var lastFull = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                if self.windowVisible, GitHub.installed {
                    let full = Date().timeIntervalSince(lastFull) >= 55
                    let auth = GitHubAuth()
                    for p in self.githubProjects {
                        if !full, !self.ownRunning(p.id) { continue }
                        if case .noRepo = self.github[p.id] ?? .loading, self.githubChecked[p.id].map({ Date().timeIntervalSince($0) < 600 }) == true { continue }
                        await self.refreshGitHub(p.id, auth: auth)
                        guard !Task.isCancelled else { return }
                        self.githubChecked[p.id] = Date()
                    }
                    if full { lastFull = Date() }
                }
                let running = self.library.projects.contains { self.runningPipelines($0.id) > 0 }
                try? await Task.sleep(nanoseconds: running ? 15_000_000_000 : 60_000_000_000)
            }
        }
    }

    /// Does one thing on GitHub as the account that reads this repository, then reads it again.
    func onGitHub(_ id: ProjectID, _ action: GitHubAction, then: @escaping (Bool) -> Void = { _ in }) {
        guard let p = project(id) else { then(false); return }
        let t = toast(.progress, action.doing)
        Task {
            do {
                if case .create(let head, _, _, _, _) = action { try await pushForPullRequest(p, head: head) }
                let out = try await GitHub.act(project(id) ?? p, action)
                finish(t, .success, action.done, detail: out.split(separator: "\n").last.map(String.init))
                then(true)
                await refreshGitHub(id)
            } catch {
                dismissToast(t)
                toast(.error, "\(action.doing.dropLast()) failed", detail: error.localizedDescription)
                then(false)
                // It may have got part of the way, or been refused because something changed there.
                await refreshGitHub(id)
            }
        }
    }

    /// The branch has to be on GitHub, with everything committed on it. `head`: the branch
    /// the user was shown; another one may be checked out by now.
    func pushForPullRequest(_ p: Project, head: String) async throws {
        let now = try await svc(p).git.status(p).branch
        guard now == head else { throw ServiceError("\(p.name) is on \(now) now, not \(head). Nothing was pushed.") }
        setGit(p.id, try await svc(p).git.push(p))
    }

    /// This repository itself has a workflow run going.
    private func ownRunning(_ id: ProjectID) -> Bool {
        guard githubErrors[id] == nil, case .ready(_, _, let runs) = github[id] ?? .loading else { return false }
        return runs.contains { $0.result == .running }
    }

    /// Workflow runs in progress for a project (and its nested repositories).
    func runningPipelines(_ id: ProjectID) -> Int {
        let ids = [id] + repositories(of: id).map(\.id)
        return ids.reduce(0) { n, i in
            // Stale data can't say a run is still going.
            guard githubErrors[i] == nil, case .ready(_, _, let runs) = github[i] ?? .loading else { return n }
            return n + runs.filter { $0.result == .running }.count
        }
    }

    /// The newest run per workflow that failed and hasn't passed since.
    func failedPipelines(_ id: ProjectID) -> [GitHubRun] {
        guard githubErrors[id] == nil, case .ready(_, _, let runs) = github[id] ?? .loading else { return [] }
        var seen = Set<String>()
        return runs.filter { r in
            guard r.result != .running, seen.insert(r.workflowName + "|" + r.headBranch).inserted else { return false }
            return r.result == .failed
        }
    }
}
