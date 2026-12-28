import Foundation

/// Finds what was said in past conversations. Git finds the lines (transcripts can be
/// hundreds of MB), then only those lines are read and checked: most of a transcript is
/// tool output, which doesn't count.
enum TranscriptSearch {
    struct Match: Equatable {
        /// You said it, not the agent.
        var mine: Bool
        var text: String
        var count: Int
    }

    static let perFile = 5000

    /// `cut`: there was more than could be read, so matches may be missing.
    static func run(_ query: String, in entries: [AgentHistoryEntry]) async throws -> (found: [String: Match], cut: Bool) {
        // Text as it's written inside JSON: quotes, backslashes and line breaks escaped.
        guard let d = try? JSONSerialization.data(withJSONObject: query, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else { return ([:], false) }
        let needle = String(decoding: d, as: UTF8.self).dropFirst().dropLast()
        var out: [String: Match] = [:], cut = false
        // `git grep` reads only below its own folder.
        for (folder, group) in Dictionary(grouping: entries, by: { $0.file.deletingLastPathComponent().path }) {
            let byName = Dictionary(group.map { ($0.file.lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
            let r = try await ProcessRunner.run("git", ["-C", folder, "grep", "--no-index", "-nozaiF", "-m", "\(perFile)", "-e", String(needle), "--"] + byName.keys.map { ":(literal)" + $0 }, timeout: 60)
            guard r.status == 0 || r.status == 1 else { throw ServiceError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
            var lines: [String: Set<Int>] = [:]
            for l in GitPatch.lines(r.stdout) {
                let f = l.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
                if f.count == 3, let n = Int(f[1]) { lines[String(f[0]), default: []].insert(n) }
            }
            if r.cut || lines.values.contains(where: { $0.count >= perFile }) { cut = true }
            for (name, numbers) in lines {
                guard let e = byName[name] else { continue }
                out[e.id] = try await Task.detached(priority: .userInitiated) { try read(e.file, numbers, query) }.value
            }
        }
        return (out, cut)
    }

    /// The last thing said on those lines that holds the query, and how many do.
    static func read(_ url: URL, _ numbers: Set<Int>, _ query: String) throws -> Match? {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var best: Match?, count = 0
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var at = 0, line = 1, left = numbers.count
            while at < buf.count, left > 0 {
                let end = memchr(base + at, 10, buf.count - at).map { base.distance(to: UnsafeRawPointer($0)) } ?? buf.count
                if numbers.contains(line) {
                    left -= 1
                    autoreleasepool {
                        if let o = try? JSONSerialization.jsonObject(with: Data(bytes: base + at, count: end - at)) as? [String: Any],
                           let (mine, text) = said(o), let r = text.range(of: query, options: .caseInsensitive) {
                            count += 1
                            best = Match(mine: mine, text: snippet(text, r), count: 0)
                        }
                    }
                }
                at = end + 1
                line += 1
            }
        }
        best?.count = count
        return best
    }

    /// Who said what on a transcript line; nil for tool calls, their output and notes to the agent.
    static func said(_ o: [String: Any]) -> (Bool, String)? {
        if o["isMeta"] as? Bool == true || o["isCompactSummary"] as? Bool == true { return nil }
        // Codex wraps its messages in a payload; Claude Code in "message".
        guard let m = (o["type"] as? String == "response_item" ? o["payload"] : o["message"]) as? [String: Any], let role = m["role"] as? String, role == "user" || role == "assistant" else { return nil }
        let text = (m["content"] as? String) ?? ((m["content"] as? [[String: Any]]) ?? []).filter { ["text", "input_text", "output_text"].contains($0["type"] as? String) }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        guard !text.isEmpty, !text.hasPrefix("<") else { return nil }
        return (role == "user", text)
    }

    private static func snippet(_ s: String, _ r: Range<String.Index>) -> String {
        let from = s.index(r.lowerBound, offsetBy: -50, limitedBy: s.startIndex) ?? s.startIndex
        let part = s[from...].prefix(220).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (from > s.startIndex ? "…" : "") + part
    }
}
