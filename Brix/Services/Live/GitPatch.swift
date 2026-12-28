import Foundation

/// What to do with some lines of a diff.
enum PatchAction { case stage, unstage, discard }

enum GitPatch {
    /// Lines split at LF only. Swift reads "\r\n" as one character, so splitting a
    /// String at "\n" never splits a CRLF file.
    static func lines(_ s: String) -> [String] {
        s.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A patch with only the chosen lines of a one-file diff, numbered as
    /// `LiveGitService.parseDiff` lists them. `reverse`: it will be applied backwards
    /// (unstage, discard). nil when none of them is an added or removed line.
    static func partial(_ raw: String, _ chosen: Set<Int>, reverse: Bool) -> String? {
        var head: [String] = [], hunks: [String] = [], hunk: [String] = []
        var index = 0, inHunk = false, changed = false, keptLast = false, everyLine = true
        var old = 0, new = 0, olds = 0, news = 0, shift = 0, tail = ""
        func flush() {
            defer { hunk = []; olds = 0; news = 0; changed = false }
            guard changed else { return }
            // The side that's there now keeps its position; the other moves by what earlier hunks add.
            var o = old, n = new
            if reverse { o = new - shift + (news == 0 ? 1 : 0) - (olds == 0 ? 1 : 0) } else { n = old + shift + (olds == 0 ? 1 : 0) - (news == 0 ? 1 : 0) }
            hunks.append("@@ -\(max(o, 0)),\(olds) +\(max(n, 0)),\(news) @@\(tail)")
            hunks += hunk
            shift += news - olds
        }
        let all = lines(raw)
        for (i, l) in all.enumerated() {
            if l.hasPrefix("@@ ") {
                flush()
                inHunk = true
                let f = l.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
                guard f.count >= 4, let a = Int(f[1].dropFirst().split(separator: ",")[0]), let b = Int(f[2].dropFirst().split(separator: ",")[0]) else { return nil }
                (old, new, tail) = (a, b, f.count > 4 ? " " + f[4] : "")
                index += 1
                continue
            }
            guard inHunk else { head.append(l); continue }
            if i == all.count - 1, l.isEmpty { continue }
            switch l.first {
            case "\\": if keptLast { hunk.append(l) }
            case "+", "-":
                let add = l.first == "+", on = chosen.contains(index)
                index += 1
                if !on { everyLine = false }
                // An unchosen line stays as it is on the side being patched: there already
                // (context), or not there at all (dropped).
                keptLast = on || add == reverse
                if on { hunk.append(l); changed = true } else if keptLast { hunk.append(" " + l.dropFirst()) }
                if keptLast, !on || !add { olds += 1 }
                if keptLast, !on || add { news += 1 }
            default:
                index += 1
                hunk.append(l); olds += 1; news += 1; keptLast = true
            }
        }
        flush()
        guard !hunks.isEmpty else { return nil }
        // A whole new or deleted file keeps its header. Otherwise it's an edit of the file
        // under its present name: no rename, mode change or deletion comes along.
        let created = head.contains { $0.hasPrefix("new file mode") }, deleted = head.contains { $0.hasPrefix("deleted file mode") }
        if !(everyLine && (created || deleted)) {
            guard let from = head.last(where: { $0.hasPrefix("--- ") }), let to = head.last(where: { $0.hasPrefix("+++ ") }) else { return nil }
            var name = String((to == "+++ /dev/null" ? from : to).dropFirst(4))
            let quote = name.hasPrefix("\"") ? "\"" : ""
            name = String(name.dropFirst(quote.count + 2))
            head = ["--- \(quote)a/\(name)", "+++ \(quote)b/\(name)"]
        }
        return (head + hunks).joined(separator: "\n") + "\n"
    }
}

/// One conflict in a file: what each side has between the markers.
struct ConflictBlock: Equatable, Identifiable {
    var ours: String
    var base: String?
    var theirs: String
    var oursLabel: String
    var theirsLabel: String
    /// 1-based line of its "<<<<<<<".
    var line: Int
    var id: Int { line }
}

enum Conflicts {
    enum Part: Equatable { case text(String), conflict(ConflictBlock) }
    enum Choice { case current, incoming, both }

    static func parse(_ s: String) -> [Part] {
        var out: [Part] = [], text = "", block: ConflictBlock?, side = 0, raw = ""
        // Each line with its own line ending, so choosing a side changes nothing else.
        var lines = GitPatch.lines(s).map { $0 + "\n" }
        if let last = lines.popLast(), last != "\n" { lines.append(String(last.unicodeScalars.dropLast())) }
        func label(_ l: String) -> String { l.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines) }
        func marks(_ l: String, _ m: String) -> Bool {
            l.hasPrefix(m) && (l.unicodeScalars.dropFirst(7).first.map { " \r\n".unicodeScalars.contains($0) } ?? true)
        }
        for (i, l) in lines.enumerated() {
            if marks(l, "<<<<<<<") {
                // A second start before an end: the first one wasn't a conflict.
                text += raw
                (block, side, raw) = (ConflictBlock(ours: "", theirs: "", oursLabel: label(l), theirsLabel: "", line: i + 1), 1, l)
                continue
            }
            guard var b = block else { text += l; continue }
            raw += l
            if side == 1, marks(l, "|||||||") { b.base = ""; side = 2 }
            else if side < 3, marks(l, "=======") { side = 3 }
            else if side == 3, marks(l, ">>>>>>>") {
                b.theirsLabel = label(l)
                if !text.isEmpty { out.append(.text(text)); text = "" }
                out.append(.conflict(b))
                (block, side, raw) = (nil, 0, "")
                continue
            }
            else if side == 1 { b.ours += l } else if side == 2 { b.base! += l } else { b.theirs += l }
            block = b
        }
        text += raw
        if !text.isEmpty { out.append(.text(text)) }
        return out
    }

    static func blocks(_ s: String) -> [ConflictBlock] {
        parse(s).compactMap { if case .conflict(let b) = $0 { b } else { nil } }
    }

    /// The text with one conflict settled. nil when that conflict isn't in it any more,
    /// so a file changed meanwhile is never overwritten with a guess.
    static func resolve(_ s: String, _ block: ConflictBlock, _ choice: Choice) -> String? {
        let same = { (b: ConflictBlock) in b.ours == block.ours && b.theirs == block.theirs && b.base == block.base }
        guard let at = blocks(s).filter(same).min(by: { abs($0.line - block.line) < abs($1.line - block.line) })?.line else { return nil }
        return parse(s).map { p in
            switch p {
            case .text(let t): return t
            case .conflict(let b) where b.line == at:
                return choice == .current ? b.ours : choice == .incoming ? b.theirs : b.ours + b.theirs
            case .conflict(let b):
                return raw(b, in: s)
            }
        }.joined()
    }

    /// A conflict exactly as it's written in the file.
    private static func raw(_ b: ConflictBlock, in s: String) -> String {
        let lines = GitPatch.lines(s).map { $0 + "\n" }
        let n = 3 + (b.base == nil ? 0 : 1) + [b.ours, b.base ?? "", b.theirs].reduce(0) { $0 + $1.utf8.filter { $0 == 10 }.count }
        let part = lines[(b.line - 1)..<min(b.line - 1 + n, lines.count)].joined()
        // The file's last line has no line break of its own.
        return b.line - 1 + n >= lines.count ? String(part.unicodeScalars.dropLast()) : part
    }
}
