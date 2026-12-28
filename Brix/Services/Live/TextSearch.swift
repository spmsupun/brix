import Foundation

struct TextMatch: Identifiable, Hashable {
    var path: String
    var line: Int
    /// 1-based, in bytes, as Git counts it.
    var column: Int
    var text: String
    var id: String { "\(path):\(line)" }
}

/// Text search across a project with `git grep`: it comes with Git, skips binary
/// and ignored files, and reads folders that aren't repositories too.
enum TextSearch {
    struct Options: Equatable {
        var matchCase = false
        var wholeWord = false
        var regex = false
    }

    struct Results: Equatable {
        var files: [(path: String, matches: [TextMatch])] = []
        var total = 0
        /// More was found than is listed.
        var cut = false
        static func == (a: Results, b: Results) -> Bool { a.total == b.total && a.cut == b.cut && a.files.map(\.matches) == b.files.map(\.matches) }
    }

    static let perFile = 100, limit = 2000

    static func run(_ query: String, in folder: String, _ o: Options) async throws -> Results {
        let repo = try await ProcessRunner.run("git", ["-C", folder, "rev-parse", "--is-inside-work-tree"], timeout: 10).ok
        var args = ["-C", folder, "grep", "-nIz", "--no-color", "--column", "-m", "\(perFile + 1)", o.regex ? "-E" : "-F"]
        args += repo ? ["--untracked"] : ["--no-index", "--exclude-standard"]
        if !o.matchCase { args.append("-i") }
        if o.wholeWord { args.append("-w") }
        args += ["-e", query, "--", "."]
        if !repo { args.append(":(exclude,glob)**/node_modules/**") }
        let r = try await ProcessRunner.run("git", args, env: ["GIT_OPTIONAL_LOCKS": "0"], timeout: 30)
        // 1 means nothing matched; anything above is an error (a bad regular expression, say).
        guard r.status == 0 || r.status == 1 else {
            throw ServiceError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "fatal: ", with: ""))
        }
        var found = parse(r.stdout)
        if r.cut { found.cut = true }
        return found
    }

    /// `path NUL line NUL column NUL text`, one match per line, files in order.
    static func parse(_ out: String) -> Results {
        var r = Results()
        for l in GitPatch.lines(out) {
            let f = l.split(separator: "\0", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4, let line = Int(f[1]), let col = Int(f[2]) else { continue }
            if r.total == limit { r.cut = true; break }
            let path = String(f[0])
            if r.files.last?.path != path { r.files.append((path, [])) }
            if r.files[r.files.count - 1].matches.count == perFile { r.cut = true; continue }
            r.files[r.files.count - 1].matches.append(TextMatch(path: path, line: line, column: col, text: snippet(String(f[3]), column: col)))
            r.total += 1
        }
        return r
    }

    /// The part of a line around its match: minified files have lines of megabytes.
    static func snippet(_ s: String, column: Int) -> String {
        let bytes = s.utf8
        var from = s.startIndex
        if column > 60 {
            var i = bytes.index(bytes.startIndex, offsetBy: min(column - 41, bytes.count))
            while i > s.startIndex, i.samePosition(in: s) == nil { i = bytes.index(before: i) }
            from = i
        }
        let part = String(s[from...].prefix(240)).trimmingCharacters(in: .whitespaces)
        return (from > s.startIndex ? "…" : "") + part
    }
}
