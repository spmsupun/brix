import XCTest
@testable import Brix

/// Against real repositories in a temporary folder.
final class GitToolsTests: XCTestCase {
    private var root: URL!
    private var p: Project!
    private let g = LiveGitService()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gt-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        p = Project(id: "p", name: "repo", path: repo.path, language: "", framework: "", hue: .violet, isPinned: false, lastOpened: Date())
        try await git("init", "-q", "-b", "main")
        for (k, v) in ["user.name": "t", "user.email": "t@example.com", "commit.gpgsign": "false", "core.autocrlf": "false"] { try await git("config", k, v) }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    @discardableResult private func git(_ a: String...) async throws -> String { try await ProcessRunner.check("git", ["-C", p.path] + a) }
    private func write(_ name: String, _ s: String) throws { try s.write(toFile: p.path + "/" + name, atomically: true, encoding: .utf8) }
    private func read(_ name: String) throws -> String { try String(contentsOfFile: p.path + "/" + name, encoding: .utf8) }
    private func commit(_ m: String) async throws { try await git("add", "-A"); try await git("commit", "-q", "-m", m) }

    private func diff(_ path: String, staged: Bool = false) async throws -> FileDiff {
        let c = try await g.status(p).changes.first { $0.path == path && $0.staged == staged }
        return try await g.diff(p, change: try XCTUnwrap(c))
    }
    /// Line numbers of the diff whose text is one of these.
    private func pick(_ d: FileDiff, _ texts: String...) -> Set<Int> {
        Set(d.lines.indices.filter { d.lines[$0].kind != .context && texts.contains(d.lines[$0].text.trimmingCharacters(in: .newlines)) })
    }

    func testStageUnstageAndDiscardSingleLines() async throws {
        let base = (1...30).map { "line \($0)" }
        try write("a.txt", base.joined(separator: "\n") + "\n")
        try await commit("base")
        var now = base
        now[1] = "TWO"; now[27] = "TWENTY-EIGHT"; now.insert("extra", at: 10)
        try write("a.txt", now.joined(separator: "\n") + "\n")

        var d = try await diff("a.txt")
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, pick(d, "extra", "line 28", "TWENTY-EIGHT"), reverse: false)), .stage)
        var want = base; want[27] = "TWENTY-EIGHT"; want.insert("extra", at: 10)
        var index = try await git("show", ":a.txt")
        XCTAssertEqual(index, want.joined(separator: "\n") + "\n", "only the chosen lines are staged")

        d = try await diff("a.txt", staged: true)
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, pick(d, "line 28", "TWENTY-EIGHT"), reverse: true)), .unstage)
        want[28] = "line 28"
        index = try await git("show", ":a.txt")
        XCTAssertEqual(index, want.joined(separator: "\n") + "\n")

        d = try await diff("a.txt")
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, pick(d, "line 2", "TWO"), reverse: true)), .discard)
        now[1] = "line 2"
        XCTAssertEqual(try read("a.txt"), now.joined(separator: "\n") + "\n", "the rest of the file keeps its edits")
        XCTAssertNil(GitPatch.partial(d.raw, [0], reverse: false), "a header alone is nothing to apply")
    }

    func testWindowsLineEndingsAndNoFinalNewline() async throws {
        try write("w.txt", "one\r\ntwo\r\nthree")
        try await commit("base")
        try write("w.txt", "ONE\r\ntwo\r\nTHREE")
        let d = try await diff("w.txt")
        XCTAssertEqual(d.lines.filter { $0.kind == .add }.count, 2)
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, pick(d, "one", "ONE"), reverse: false)), .stage)
        let index = try await git("show", ":w.txt")
        XCTAssertEqual(index, "ONE\r\ntwo\r\nthree")
        let found = try await TextSearch.run("t", in: p.path, .init())
        XCTAssertEqual(found.files.first?.matches.map(\.line), [2, 3])
    }

    func testPartOfADeletedAndOfANewFile() async throws {
        try write("gone file.txt", "a\nb\nc\n")
        try await commit("base")
        try FileManager.default.removeItem(atPath: p.path + "/gone file.txt")
        var d = try await diff("gone file.txt")
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, pick(d, "b"), reverse: false)), .stage)
        var index = try await git("show", ":gone file.txt")
        XCTAssertEqual(index, "a\nc\n")
        d = try await diff("gone file.txt")
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, Set(d.lines.indices), reverse: false)), .stage)
        let files = try await git("ls-files")
        XCTAssertEqual(files, "", "every line chosen deletes the file")

        try write("new.txt", "x\ny\n")
        try await git("add", "new.txt")
        d = try await diff("new.txt", staged: true)
        _ = try await g.apply(p, patch: try XCTUnwrap(GitPatch.partial(d.raw, pick(d, "y"), reverse: true)), .unstage)
        index = try await git("show", ":new.txt")
        XCTAssertEqual(index, "x\n")
    }

    func testStashByIdentityNotPosition() async throws {
        try write("a.txt", "a\n")
        try await commit("base")
        try write("a.txt", "first\n")
        var s = try await g.stash(p, message: "first")
        XCTAssertTrue(s.isClean)
        let first = try XCTUnwrap(s.stashes.first)
        try write("b.txt", "new file\n")
        s = try await g.stash(p, message: "")
        XCTAssertEqual(s.stashes.count, 2, "untracked files are stashed too")
        s = try await g.applyStash(p, first, drop: true)
        XCTAssertEqual(try read("a.txt"), "first\n", "the older one, though it moved down the list")
        XCTAssertEqual(s.stashes.count, 1)
        s = try await g.dropStash(p, try XCTUnwrap(s.stashes.first))
        XCTAssertTrue(s.stashes.isEmpty)
        do { _ = try await g.dropStash(p, first); XCTFail("gone") } catch {}
    }

    /// Stashing a project that's a folder in the repository leaves the rest of it alone.
    func testStashInASubfolderKeepsWorkOutsideIt() async throws {
        for d in ["web", "other"] { try FileManager.default.createDirectory(atPath: p.path + "/" + d, withIntermediateDirectories: true); try write(d + "/a.txt", "1\n") }
        try await commit("base")
        for d in ["web", "other"] { try write(d + "/a.txt", "2\n"); try write(d + "/new.txt", "new\n") }
        var web = p!
        web.path += "/web"
        let s = try await g.stash(web, message: "s")
        XCTAssertTrue(s.isClean)
        XCTAssertEqual(try read("web/a.txt"), "1\n")
        XCTAssertEqual(try read("other/a.txt"), "2\n")
        XCTAssertEqual(try read("other/new.txt"), "new\n")
        _ = try await g.applyStash(web, try XCTUnwrap(s.stashes.first), drop: true)
        XCTAssertEqual(try read("web/a.txt") + read("web/new.txt"), "2\nnew\n")
    }

    private func conflicted() async throws -> GitRepoState {
        try write("c.txt", "top\nmid\nend\n"); try write("d.txt", "keep\n")
        try await commit("base")
        try await git("switch", "-q", "-c", "other")
        try write("c.txt", "top\ntheirs\nend\n"); try FileManager.default.removeItem(atPath: p.path + "/d.txt")
        try await commit("theirs")
        try await git("switch", "-q", "main")
        try write("c.txt", "top\nours\nend\n"); try write("d.txt", "keep, edited\n")
        try await commit("ours")
        return try await g.merge(p, branch: "other")
    }

    func testMergeConflictsResolveAndContinue() async throws {
        var s = try await conflicted()
        XCTAssertEqual(s.operation, .merge)
        XCTAssertEqual(s.changes.filter(\.conflict).count, 2)
        do { _ = try await g.continueOperation(p); XCTFail("conflicts are left") } catch {}
        let text = try read("c.txt"), block = try XCTUnwrap(Conflicts.blocks(text).first)
        XCTAssertEqual([block.ours, block.theirs], ["ours\n", "theirs\n"])
        try write("c.txt", try XCTUnwrap(Conflicts.resolve(text, block, .both)))
        XCTAssertEqual(try read("c.txt"), "top\nours\ntheirs\nend\n")
        _ = try await g.stage(p, paths: ["c.txt"])
        s = try await g.resolve(p, path: "d.txt", .incoming)
        XCTAssertFalse(FileManager.default.fileExists(atPath: p.path + "/d.txt"), "the incoming side deleted it")
        s = try await g.continueOperation(p)
        XCTAssertNil(s.operation)
        XCTAssertTrue(s.isClean)
    }

    func testAbortPutsEverythingBack() async throws {
        _ = try await conflicted()
        let s = try await g.abortOperation(p)
        XCTAssertNil(s.operation)
        XCTAssertEqual(try read("c.txt"), "top\nours\nend\n")
    }

    func testConflictTextIsOnlyChangedWhereChosen() {
        let a = "<<<<<<< HEAD\r\na\r\n||||||| base\r\nz\r\n=======\r\nb\r\n>>>>>>> x\r\n"
        let b = "<<<<<<< HEAD\nsame\n=======\n>>>>>>> x"
        let text = "one\r\n" + a + "=======\nnot a conflict\n" + b
        let found = Conflicts.blocks(text)
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found[0].base, "z\r\n")
        XCTAssertEqual(Conflicts.resolve(text, found[0], .incoming), "one\r\nb\r\n=======\nnot a conflict\n" + b)
        XCTAssertEqual(Conflicts.resolve(text, found[1], .current), "one\r\n" + a + "=======\nnot a conflict\nsame\n")
        XCTAssertNil(Conflicts.resolve("changed meanwhile", found[0], .current))
        XCTAssertTrue(Conflicts.blocks("<<<<<<< HEAD\nnever closed\n").isEmpty)
    }

    func testWorktreeAddAndRemove() async throws {
        try write("a.txt", "a\n")
        try await commit("base")
        let path = try await g.addWorktree(p, branch: "agent/fix-login", beside: nil)
        XCTAssertTrue(path.hasSuffix("/repo.worktrees/agent-fix-login"), path)
        var w = p!
        w.path = path
        let s = try await g.status(w)
        XCTAssertEqual(s.branch, "agent/fix-login")
        do { _ = try await g.addWorktree(p, branch: "-bad", beside: nil); XCTFail("not a branch name") } catch {}
        try "x".write(toFile: path + "/new.txt", atomically: true, encoding: .utf8)
        do { try await g.removeWorktree(p, path: path, losing: []); XCTFail("it has changes") } catch {}
        let lost = try await g.worktreeChanges(path: path)
        XCTAssertEqual(lost, ["?? new.txt"])
        try "y".write(toFile: path + "/later.txt", atomically: true, encoding: .utf8)
        do { try await g.removeWorktree(p, path: path, losing: lost); XCTFail("written after the count") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/new.txt"))
        try await g.removeWorktree(p, path: path, losing: g.worktreeChanges(path: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    /// A project that's a folder in the repository: work elsewhere in its worktree counts too.
    func testWorktreeOfASubfolderCountsEverything() async throws {
        try FileManager.default.createDirectory(atPath: p.path + "/web", withIntermediateDirectories: true)
        try write("a.txt", "a\n"); try write("web/b.txt", "b\n")
        try await commit("base")
        var web = p!
        web.path += "/web"
        let path = try await g.addWorktree(web, branch: "agent/y", beside: nil)
        XCTAssertTrue(path.hasSuffix("/agent-y/web"), path)
        try "work".write(toFile: path + "/../outside.txt", atomically: true, encoding: .utf8)
        var w = web
        w.path = path
        let seen = try await g.status(w).changedFileCount
        XCTAssertEqual(seen, 0, "the project itself has no changes")
        let all = try await g.worktreeChanges(path: path)
        XCTAssertEqual(all, ["?? outside.txt"])
        do { try await g.removeWorktree(web, path: path, losing: []); XCTFail("work outside the folder") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/../outside.txt"))
    }

    /// The branch is checked out from the remote with its commits, not made new from here.
    func testWorktreeOfARemoteBranch() async throws {
        try write("a.txt", "a\n")
        try await commit("base")
        try await git("switch", "-q", "-c", "agent/far")
        try write("far.txt", "far\n")
        try await commit("far")
        try await git("switch", "-q", "main")
        let copy = root.appendingPathComponent("copy").path
        _ = try await ProcessRunner.check("git", ["clone", "-q", p.path, copy])
        var c = p!
        c.path = copy
        let path = try await g.addWorktree(c, branch: "agent/far", beside: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/far.txt"))
    }

    func testAFileNoLongerInConflictIsLeftAlone() async throws {
        _ = try await conflicted()
        try write("c.txt", "settled by hand\n")
        try await git("add", "c.txt")
        for side in [Conflicts.Choice.current, .incoming] {
            do { _ = try await g.resolve(p, path: "c.txt", side); XCTFail("not in conflict") } catch {}
        }
        XCTAssertEqual(try read("c.txt"), "settled by hand\n")
    }

    func testRefusedByOlderConflictsIsAFailure() async throws {
        try write("e.txt", "e\n")
        try await commit("first")
        try write("e.txt", "stashed\n")
        let stashed = try await g.stash(p, message: "s"), stash = try XCTUnwrap(stashed.stashes.first)
        _ = try await conflicted()
        do { _ = try await g.applyStash(p, stash, drop: true); XCTFail("Git refused") } catch {}
        do { _ = try await g.merge(p, branch: "other"); XCTFail("Git refused") } catch {}
        let kept = try await g.status(p).stashes.count
        XCTAssertEqual(kept, 1)
    }

    /// "[id]" is a folder's name, not a pattern that also matches "i".
    func testBracketsInNamesAreNotPatterns() async throws {
        for d in ["[id]", "i"] { try FileManager.default.createDirectory(atPath: p.path + "/" + d, withIntermediateDirectories: true); try write(d + "/p.txt", "1\n") }
        try await commit("base")
        for d in ["[id]", "i"] { try write(d + "/p.txt", "2\n") }
        _ = try await g.discard(p, paths: ["[id]/p.txt"])
        XCTAssertEqual(try read("[id]/p.txt"), "1\n")
        XCTAssertEqual(try read("i/p.txt"), "2\n", "not asked for")
        try write("[id]/p.txt", "2\n")
        let s = try await g.stage(p, paths: ["[id]/p.txt"])
        XCTAssertEqual(s.staged.map(\.path), ["[id]/p.txt"])
    }

    /// A worktree shows under its project, shares its servers, and isn't counted as another repository.
    @MainActor func testWorktreeInTheLibrary() async throws {
        try write("a.txt", "a\n")
        try await commit("base")
        let st = AppStore(persistence: Persistence(directory: root.appendingPathComponent("support")), keychain: Keychain(service: "com.brix.tests.\(UUID().uuidString)"), loadFromDisk: false)
        st.library.projects = [p]
        st.library.hosts = [SSHHost(id: "h", name: "box", host: "example.com", user: "u", tag: .dev)]
        st.library.links.link("p", "h", kind: .host)
        let w = try await st.createWorktree(p, branch: "agent/x")
        XCTAssertEqual(st.children(of: "p").map(\.id), [w.id])
        XCTAssertTrue(st.repositories(of: "p").isEmpty)
        XCTAssertEqual(st.linkedHosts(w.id).map(\.id), ["h"])
        XCTAssertEqual(BrixIDEServer.root(w), w.id, "Claude there is told about its own folder")
        let again = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(w))
        XCTAssertEqual(again.worktreeOf, "p")
        st.removeProject("p")
        XCTAssertTrue(st.library.projects.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: w.path), "forgetting a project deletes nothing")
    }

    func testPullRequestCommandsAndDiff() {
        let merge = GitHubAction.merge(7, .squash, sha: "abc")
        XCTAssertEqual(merge.args, ["pr", "merge", "7", "--squash", "--match-head-commit=abc"])
        let new = GitHubAction.create(head: "x", base: "", title: "--web", body: "B", draft: true)
        XCTAssertEqual(new.args, ["pr", "create", "--head=x", "--title=--web", "--body-file=-", "--draft"], "a title is never read as an option")
        XCTAssertEqual(new.input, "B")
        XCTAssertEqual(GitHubAction.review(3, .approve, "", sha: "abc").args, ["pr", "review", "3", "--approve"])
        XCTAssertEqual(GitHubAction.review(3, .requestChanges, "no").args, ["pr", "review", "3", "--request-changes", "--body-file=-"])
        let files = GitHub.files(inDiff: """
        diff --git a/a b.txt b/a b.txt
        index 1..2 100644
        --- a/a b.txt
        +++ b/a b.txt
        @@ -1,2 +1,2 @@
         diff --git a/no b/no
        --- gone
        +++ here
        diff --git a/old.png b/old.png
        deleted file mode 100644
        Binary files a/old.png and /dev/null differ
        diff --git a/x b/y
        similarity index 100%
        rename from x
        rename to y

        """)
        XCTAssertEqual(files.map(\.path), ["a b.txt", "old.png", "y"])
        XCTAssertEqual(files.map(\.add), [1, 0, 0])
        XCTAssertEqual(files[0].hunk(at: 2), [0, 1, 2, 3])
    }
}
