import AppKit

/// What could come next in a SQL console: tables after FROM and JOIN, columns of the
/// tables in the statement, keywords.
enum SQLComplete {
    static let keywords = ["SELECT", "FROM", "WHERE", "JOIN", "LEFT JOIN", "INNER JOIN", "ON", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "OFFSET", "AND", "OR", "NOT", "IN", "IS NULL", "IS NOT NULL", "LIKE", "BETWEEN",
                           "DISTINCT", "AS", "CASE", "WHEN", "THEN", "ELSE", "END", "UNION", "WITH", "INSERT INTO", "VALUES", "UPDATE", "SET", "DELETE FROM", "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "ASC", "DESC", "EXISTS"]

    struct Use: Equatable {
        var schema: String?
        var table: String
        var alias: String?
    }

    /// Tables named in the statement round the caret, with what they're called there.
    static func uses(_ sql: String, _ caret: Int) -> [Use] {
        // The caret at a statement's very end still belongs to it.
        guard let r = SQLText.statement(at: caret, in: sql) ?? SQLText.statement(at: max(caret - 1, 0), in: sql) else { return [] }
        let s = (sql as NSString).substring(with: r)
        let name = #"(?:["`]?(\w+)["`]?\.)?["`]?(\w+)["`]?"#
        // A keyword after the table isn't its alias, and may start the next table.
        let stop = "where|on|join|left|right|inner|outer|full|cross|natural|set|group|order|limit|having|union|values|using|select|as|offset"
        guard let re = try? NSRegularExpression(pattern: #"(?i)(?:\bfrom|\bjoin|\bupdate|\binto|,)\s+"# + name + #"(?:\s+(?:as\s+)?(?!(?:\#(stop))\b)(\w+))?"#) else { return [] }
        return re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).map { m in
            func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : (s as NSString).substring(with: m.range(at: i)) }
            return Use(schema: g(1), table: g(2) ?? "", alias: g(3))
        }
    }

    static func suggest(_ sql: String, _ caret: Int, objects: [DBObject], schema: String, kind: DBKind, columns: (DBObject) -> [DBColumn]) -> (range: NSRange, items: [Completion])? {
        let ns = sql as NSString
        guard caret <= ns.length else { return nil }
        func isWord(_ i: Int) -> Bool { i >= 0 && i < ns.length && (UnicodeScalar(ns.character(at: i)).map { CharacterSet.alphanumerics.contains($0) || $0 == "_" } ?? false) }
        var start = caret
        while isWord(start - 1) { start -= 1 }
        let typed = ns.substring(with: NSRange(location: start, length: caret - start)), dotted = start > 0 && ns.character(at: start - 1) == 46
        // In the middle of a word, a number, a string or a comment nothing is offered.
        guard !isWord(caret), dotted || typed.first?.isLetter == true || typed.first == "_", !inQuotes(ns.substring(to: start)) else { return nil }
        let tables = objects.filter { $0.kind != .function }
        func find(_ u: Use) -> DBObject? {
            let hits = tables.filter { $0.name.caseInsensitiveCompare(u.table) == .orderedSame && (u.schema == nil || $0.schema.caseInsensitiveCompare(u.schema!) == .orderedSame) }
            return hits.first { $0.schema == schema } ?? hits.first
        }
        func table(_ o: DBObject) -> Completion { Completion(insert: quoted(o.name, kind), kind: .table, note: o.schema == schema ? "" : o.schema) }
        func column(_ c: DBColumn) -> Completion { Completion(insert: quoted(c.name, kind), kind: .column, note: c.type) }
        var items: [Completion] = []
        if dotted {
            var q = start - 1
            if q > 0, ns.character(at: q - 1) == 34 || ns.character(at: q - 1) == 96 { q -= 1 }
            var b = q
            while isWord(b - 1) { b -= 1 }
            let owner = ns.substring(with: NSRange(location: b, length: q - b))
            guard !owner.isEmpty else { return nil }
            if let u = uses(sql, caret).first(where: { ($0.alias ?? $0.table).caseInsensitiveCompare(owner) == .orderedSame || $0.table.caseInsensitiveCompare(owner) == .orderedSame }), let o = find(u) {
                items = columns(o).map(column)
            } else {
                items = tables.filter { $0.schema.caseInsensitiveCompare(owner) == .orderedSame }.map { Completion(insert: quoted($0.name, kind), kind: .table) }
            }
        } else {
            let before = ns.substring(to: start).split(whereSeparator: { $0.isWhitespace || $0 == "(" }).last?.lowercased() ?? ""
            let here = tables.sorted { ($0.schema == schema ? 0 : 1, $0.name) < ($1.schema == schema ? 0 : 1, $1.name) }.map(table)
            if ["from", "join", "into", "update", "table", "describe"].contains(before) {
                items = here + Set(tables.map(\.schema)).filter { !$0.isEmpty && $0 != schema }.sorted().map { Completion(insert: quoted($0, kind), kind: .schema) }
            } else {
                items = uses(sql, caret).filter { $0.table.caseInsensitiveCompare(typed) != .orderedSame }.compactMap(find).flatMap(columns).map(column)
                    + keywords.map { Completion(insert: typed.first?.isUppercase == true ? $0 : $0.lowercased(), kind: .keyword) } + here
            }
        }
        var seen = Set<String>()
        items = items.filter { seen.insert($0.insert.lowercased()).inserted }
        let t = typed.lowercased()
        func bare(_ c: Completion) -> String { c.insert.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"`")) }
        // A word already typed in full needs no list.
        if items.contains(where: { bare($0) == t }), !t.isEmpty { return nil }
        items = items.filter { bare($0).hasPrefix(t) } + (t.count > 1 ? items.filter { !bare($0).hasPrefix(t) && $0.kind != .keyword && bare($0).contains(t) } : [])
        return (NSRange(location: start, length: caret - start), Array(items.prefix(60)))
    }

    /// PostgreSQL folds unquoted names to lower case, so a mixed-case one needs its quotes.
    static func quoted(_ name: String, _ kind: DBKind) -> String {
        let plain = kind == .postgres ? "^[a-z_][a-z0-9_]*$" : "^[A-Za-z_][A-Za-z0-9_]*$"
        return name.range(of: plain, options: .regularExpression) != nil ? name : LiveDatabaseService.quote(name, kind)
    }

    /// Inside a string or a comment, reading from the start.
    static func inQuotes(_ s: String) -> Bool {
        var state: Character?, prev: Character = " "
        for c in s {
            switch state {
            case nil:
                if c == "'" { state = "'" } else if c == "-", prev == "-" { state = "-" } else if c == "*", prev == "/" { state = "*" }
            case "'"?: if c == "'" { state = nil }
            case "-"?: if c.isNewline { state = nil }
            default: if c == "/", prev == "*" { state = nil }
            }
            prev = c
        }
        return state != nil
    }
}

@MainActor
extension AppStore {
    func sqlCompletions(_ sql: String, _ caret: Int, connection d: DatabaseConnection, schema: String) -> (range: NSRange, items: [Completion])? {
        guard let tree = schemaCache[d.id] else { loadTree(d); return nil }
        return SQLComplete.suggest(sql, caret, objects: tree.schemas.values.flatMap { $0 }, schema: schema, kind: d.kind) { o in
            let key = "\(d.id)|\(o.id)"
            if let c = completionColumns[key] { return c }
            // Read once, then offered; a failure is only a shorter list, and
            // running the statement shows the real error. Asked again after a refresh.
            completionColumns[key] = []
            Task {
                do { completionColumns[key] = try await svc(d).db.tableDetail(d, object: o, password: dbPassword(d)).columns } catch { completionColumns[key] = nil; return }
                (NSApp.keyWindow?.firstResponder as? CodeTextView)?.suggest()
            }
            return []
        }
    }
}
