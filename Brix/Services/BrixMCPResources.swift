import Foundation
import AppKit

/// MCP tools for servers (in full, with their files), databases (in full),
/// Docker (in full), the API panel and navigation. Servers and containers follow
/// the server level of their environment, databases the database level, and the
/// API panel the general level; removals and overwrites always ask.
@MainActor
extension MCPTools {
    static let resourceTools: [MCPTool] = serverMoreTools + remoteFileTools + databaseMoreTools + dockerMoreTools + apiTools + navigationTools

    static func env(_ v: String) throws -> EnvTag { try choice(v.lowercased(), EnvTag.self) }

    // MARK: Servers

    static let serverMoreTools: [MCPTool] = [
        MCPTool(name: "update_server", summary: "Change a saved server: name, host, user, port, auth (key, agent, password), key_path, password (to the Keychain), environment, notes, ssh_config_alias. Moving it to another environment needs both environments' permission.",
                params: [MCPParam(name: "server", about: "Server name or id"), MCPParam(name: "changes", about: "key=value lines")]) { s, a in
            let h0 = try host(s, a)
            var h = h0
            var password: String?
            let lines = (a.raw["changes"] as? String ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { throw MCPError("Give changes as key=value lines.") }
            var shown: [String] = []
            for l in lines {
                guard let eq = l.firstIndex(of: "=") else { throw MCPError("“\(l)” isn't key=value.") }
                let k = l[..<eq].trimmingCharacters(in: .whitespaces).lowercased(), v = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                switch k {
                case "name": h.name = v
                case "host":
                    guard !SSHCommand.invalidPart(v), !v.contains("@") else { throw MCPError("host can't start with - or contain spaces or @.") }
                    h.host = v
                case "user":
                    guard !SSHCommand.invalidPart(v), !v.contains("@") else { throw MCPError("user can't start with - or contain spaces or @.") }
                    h.user = v
                case "port":
                    guard let n = Int(v), (1...65535).contains(n) else { throw MCPError("port is 1 to 65535.") }
                    h.port = n
                case "auth": h.auth = try choice(v, SSHAuth.self)
                case "key_path": h.keyPath = v
                case "password": password = v; shown.append("password = (hidden)"); continue
                case "environment", "tag": h.tag = try env(v)
                case "notes": h.notes = v
                case "ssh_config_alias", "alias": h.alias = v.isEmpty ? nil : v
                default: throw MCPError("No server setting “\(k)”.")
                }
                shown.append(l)
            }
            // Both the old and the new environment must allow it: no moving prod to dev to get round its limits.
            let lvl = min(level(s, .servers, h0.tag), level(s, .servers, h.tag))
            // Only the name and notes are harmless; anything else changes where or how Brix connects.
            let harmless = lines.allSatisfy { ["name", "notes"].contains($0.split(separator: "=").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "") }
            try await gate(s, lvl, harmless ? .act : .destroy, scope: scope(.servers, h0.tag),
                           "change the \(h0.tag.label) server \(short(h0.name))", detail: shown.joined(separator: "\n"))
            s.saveHost(h, password: password)
            return "Saved \(h.name)."
        },
        MCPTool(name: "server_action", summary: "test (log in and report), ping (network round trip), check_all (health of every server), duplicate, system_log (follow it in a terminal), tail (follow a log file in a terminal), shell_in (open a shell in a folder).",
                params: [MCPParam(name: "action", about: "test, ping, check_all, duplicate, system_log, tail, shell_in"), MCPParam(name: "server", about: "Server name or id (not for check_all)", required: false),
                         MCPParam(name: "path", about: "For tail: the log file; for shell_in: the folder", required: false)]) { s, a in
            let action = try a.need("action").lowercased()
            if action == "check_all" {
                try check(general(s), .read, scope: generalScope)
                let ids = s.library.hosts.filter { visible(s, $0) && level(s, .servers, $0.tag) >= .read }.map(\.id)
                s.checkHealth(ids)
                return "Checking \(ids.count) server(s); read the results with list_servers in a moment."
            }
            let h = try host(s, a)
            let lvl = level(s, .servers, h.tag), sc = scope(.servers, h.tag)
            switch action {
            case "test":
                try check(lvl, .read, scope: sc)
                return try await s.svc(h).ssh.test(h, password: s.hostPassword(h))
            case "ping":
                try check(lvl, .read, scope: sc)
                let r = await HostPing.ping(h)
                s.hostPing[h.id] = r
                return r.ms.map { String(format: "%@ answered in %.0f ms.", h.name, $0) } ?? "\(h.name) didn't answer: \(r.error ?? "no reply")."
            case "duplicate":
                try await gate(s, min(general(s), lvl), .act, scope: sc, "duplicate the server \(short(h.name))")
                s.duplicateHost(h.id)
                return "Duplicated \(h.name)."
            case "system_log", "tail":
                let path = action == "tail" ? try a.need("path") : nil
                try await gate(s, lvl, .act, scope: sc, "follow \(path.map(short) ?? "the system log") on \(short(h.name)) (\(h.tag.label))")
                let cmd = path.map { "tail -n 200 -F \(RemoteFiles.q($0))" } ?? "sudo -n tail -n 200 -F /var/log/syslog 2>/dev/null || tail -n 200 -F /var/log/messages"
                let x = s.newTerminal(project: nil, host: h.id, title: "\(h.name) logs", kind: .logs, command: cmd, attach: false)
                s.route = .terminals; s.focusedSessionID = x.id
                return "Following it in session \(x.id) (read it with read_session)."
            case "shell_in":
                let path = try a.need("path")
                try await gate(s, lvl, .act, scope: sc, "open a shell in \(short(path)) on \(short(h.name)) (\(h.tag.label))")
                let before = Set(s.sessions.map(\.id))
                s.openServerShell(h.id, cwd: path)
                guard let x = s.sessions.first(where: { !before.contains($0.id) }) else { return "Waiting for you to confirm the connection in Brix; list_sessions shows it once open." }
                return "Opened. Session: \(x.id)."
            default: throw MCPError("Unknown action “\(action)”.")
            }
        },
        MCPTool(name: "import_connections", summary: "Find servers and databases in ~/.ssh/config, JetBrains and VS Code settings and .env files that aren't in Brix yet; with import=true, add them (asks).",
                params: [MCPParam(name: "import", about: "true to add them; default just lists", required: false),
                         MCPParam(name: "environment", about: "Environment for what's added (default dev)", required: false)]) { s, a in
            let folders = s.library.projects.filter { !$0.isSample }.map(\.url)
            let scan = { await Task.detached(priority: .userInitiated) { ConfigImporter.scan(projectFolders: folders) }.value.filter { !s.alreadyImported($0) } }
            let found = await scan()
            // Names only: their addresses aren't in Brix, so no environment's setting covers them yet.
            let names = found.map { c -> String in
                switch c.item {
                case .host(let h): return "server \(h.name) from \(c.source)"
                case .database(let d, _, _): return "database \(d.name) from \(c.source)"
                }
            }
            guard a.bool("import") == true else {
                try check(general(s), .read, scope: generalScope)
                return list("Not in Brix yet", names)
            }
            guard !found.isEmpty else { return "Nothing new to import." }
            // The environment is the AI's guess about real servers: the user confirms it, always.
            guard let e = a.str("environment") else { throw MCPError("Say which environment they are (prod, stage, dev, personal or local).") }
            let tag = try env(e)
            try await gate(s, min(general(s), level(s, .servers, tag), level(s, .databases, tag)), .destroy, scope: "Adding \(tag.name) servers and databases",
                           "add \(found.count) connection(s) labelled \(tag.label)", detail: names.prefix(10).joined(separator: "\n") + (names.count > 10 ? "\n… and \(names.count - 10) more" : ""))
            let now = await scan()
            s.importConnections(now, tags: Dictionary(uniqueKeysWithValues: now.map { ($0.id, tag) }), all: now)
            // Imported databases start with no agent access; the user opens them up in Brix.
            for c in now { if case .database(let d, _, _) = c.item, let i = s.library.databases.firstIndex(where: { $0.kind == d.kind && $0.endpoint == d.endpoint && $0.user == d.user }) { s.library.databases[i].agentAccess = .none } }
            return "Imported \(now.count). Their databases start with agent access off."
        },
    ]

    // MARK: Remote files

    static let remoteFileTools: [MCPTool] = [
        MCPTool(name: "remote_files", summary: "Files on a server over SSH: list, read, write (replace a text file; asks), mkdir, rename, copy, delete (asks), download (to this Mac), upload (from this Mac).",
                params: [MCPParam(name: "server", about: "Server name or id"), MCPParam(name: "action", about: "list, read, write, mkdir, rename, copy, delete, download, upload"),
                         MCPParam(name: "path", about: "Remote path (for upload: the remote folder)"), MCPParam(name: "to", about: "For rename/copy: the new remote path; for download: the local path", required: false),
                         MCPParam(name: "local", about: "For upload: the local file or folder", required: false), MCPParam(name: "content", about: "For write: the whole new text", required: false)]) { s, a in
            let h = try host(s, a)
            guard !h.isSample else { throw MCPError("\(h.name) is a sample server.") }
            let action = try a.need("action").lowercased(), path = try a.need("path")
            let lvl = level(s, .servers, h.tag), sc = scope(.servers, h.tag), pw = s.hostPassword(h)
            let what = "\(action) a file on \(short(h.name)) (\(h.tag.label))"
            let exists = { (p: String) async -> Bool in ((try? await SSHCommand.run(h, password: pw, remote: "test -e \(RemoteFiles.q(p))", timeout: 20))?.ok) ?? true }
            switch action {
            case "list":
                try check(lvl, .read, scope: sc)
                let r = try await RemoteFiles.list(h, password: pw, path: path)
                return "\(r.path)\n" + r.entries.map { "\($0.isDirectory ? "d" : "-") \($0.mode) \(ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file)) \($0.name)\($0.isDirectory ? "/" : "")" }.joined(separator: "\n")
            case "read":
                try check(lvl, .read, scope: sc)
                if secretFile(path) { throw MCPError("\((path as NSString).lastPathComponent) looks like a secrets file; Brix doesn't hand those to AI apps.") }
                return clip(try await RemoteFiles.readText(h, password: pw, path).text, 200_000)
            case "write":
                let text = a.raw["content"] as? String ?? ""
                try await gate(s, lvl, .destroy, scope: sc, what, detail: path + "\n\n" + text, summarize: true)
                let stamp = (try? await RemoteFiles.readText(h, password: pw, path).stamp) ?? ""
                _ = try await RemoteFiles.writeText(h, password: pw, path, text: text, stamp: stamp)
                return "Wrote \(path)."
            case "mkdir":
                try await gate(s, lvl, .act, scope: sc, what, detail: path)
                try await RemoteFiles.mkdir(h, password: pw, path)
                return "Created \(path)."
            case "rename", "copy":
                let to = try a.need("to")
                // Replacing what's there already is an overwrite.
                try await gate(s, lvl, await exists(to) ? .destroy : .act, scope: sc, what, detail: "\(path)\n→ \(to)")
                if action == "rename" { try await RemoteFiles.rename(h, password: pw, from: path, to: to) } else { try await RemoteFiles.copy(h, password: pw, from: path, to: to) }
                return "Done."
            case "delete":
                try await gate(s, lvl, .destroy, scope: sc, what, detail: path)
                try await RemoteFiles.delete(h, password: pw, path)
                return "Deleted \(path)."
            case "download":
                let local = URL(fileURLWithPath: (try a.need("to") as NSString).expandingTildeInPath).standardizedFileURL
                // Only into Downloads or a project: never where macOS or a shell would run it.
                let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath().path
                let parent = local.deletingLastPathComponent().resolvingSymlinksInPath().path
                let into = s.library.projects.first(where: { !$0.isSample && (parent + "/").hasPrefix($0.url.resolvingSymlinksInPath().path + "/") })
                guard parent == downloads || parent.hasPrefix(downloads + "/") || into != nil else {
                    throw MCPError("Downloads go into your Downloads folder or a project folder.")
                }
                if secretFile(path) { throw MCPError("\((path as NSString).lastPathComponent) looks like a secrets file; Brix doesn't hand those to AI apps.") }
                let rel = into.map { String((parent + "/" + local.lastPathComponent).dropFirst($0.url.resolvingSymlinksInPath().path.count + 1)) } ?? ""
                try await gate(s, min(lvl, general(s)), occupied(local) || runsCode(rel) ? .destroy : .act, scope: sc, what, detail: "\(path)\n→ \((local.path as NSString).abbreviatingWithTildeInPath) on this Mac")
                try await RemoteFiles.download(h, password: pw, remote: path, to: local, recursive: true)
                return "Downloaded to \(local.path)."
            case "upload":
                let local = URL(fileURLWithPath: (try a.need("local") as NSString).expandingTildeInPath)
                guard FileManager.default.fileExists(atPath: local.path) else { throw MCPError("No \(local.path) on this Mac.") }
                try await gate(s, min(lvl, general(s)), .destroy, scope: sc, "upload to \(short(h.name)) (\(h.tag.label))", detail: "\((local.path as NSString).abbreviatingWithTildeInPath)\n→ \(path)")
                try await RemoteFiles.upload(h, password: pw, local: local, toDirectory: path)
                return "Uploaded."
            default: throw MCPError("Unknown action “\(action)”.")
            }
        },
    ]

    // MARK: Databases

    static let databaseMoreTools: [MCPTool] = [
        MCPTool(name: "update_database", summary: "Change a saved database connection: name, host, port, database, user, password (to the Keychain), file, flavor, ssl (disable, prefer, require), route (direct, ssh, docker), ssh_server, docker_container, environment, notes, connect_timeout, query_timeout, startup_sql, colour, agent_access (none, schema, read, write). Raising agent access, or moving environments, always asks.",
                params: [MCPParam(name: "database", about: "Database name or id"), MCPParam(name: "changes", about: "key=value lines")]) { s, a in
            let d0 = try database(s, a)
            var d = d0
            var password: String?
            let lines = (a.raw["changes"] as? String ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { throw MCPError("Give changes as key=value lines.") }
            var shown: [String] = []
            for l in lines {
                guard let eq = l.firstIndex(of: "=") else { throw MCPError("“\(l)” isn't key=value.") }
                let k = l[..<eq].trimmingCharacters(in: .whitespaces).lowercased(), v = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                switch k {
                case "name": d.name = v
                case "host": d.host = v
                case "port":
                    guard let n = Int(v), (1...65535).contains(n) else { throw MCPError("port is 1 to 65535.") }
                    d.port = n
                case "database": d.database = v
                case "user": d.user = v
                case "password": password = v; shown.append("password = (hidden)"); continue
                case "file": d.filePath = (v as NSString).expandingTildeInPath
                case "flavor": d.flavor = try choice(v, DBFlavor.self)
                case "ssl": d.sslMode = try choice(v, SSLMode.self)
                case "route": d.route = try choice(v, DBRoute.self)
                case "ssh_server": d.tunnelHostID = v.isEmpty ? nil : try find(s.library.hosts.filter { visible(s, $0) }, v, id: \.id, name: \.name, what: "server", hint: "list_servers").id
                case "docker_container": d.dockerContainer = v.isEmpty ? nil : v
                case "environment", "tag": d.tag = try env(v)
                case "notes": d.notes = v
                case "connect_timeout": d.connectTimeout = v.isEmpty ? nil : Int(try number(v, 1...600))
                case "query_timeout": d.queryTimeout = v.isEmpty ? nil : Int(try number(v, 1...86_400))
                case "startup_sql": d.startupSQL = v
                case "colour", "color": d.colour = v.isEmpty ? nil : try choice(v, ProjectHue.self)
                case "agent_access": d.agentAccess = try choice(v, AgentDBAccess.self)
                default: throw MCPError("No database setting “\(k)”.")
                }
                shown.append(l)
            }
            let lvl = min(level(s, .databases, d0.tag), level(s, .databases, d.tag))
            // Only labels and timeouts are harmless; anything else changes where, how or as whom Brix connects.
            let harmless = lines.allSatisfy { ["name", "notes", "colour", "color", "connect_timeout", "query_timeout"].contains($0.split(separator: "=").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "") }
            try await gate(s, lvl, harmless ? .act : .destroy, scope: scope(.databases, d0.tag), "change the \(d0.tag.label) database \(short(d0.name))", detail: shown.joined(separator: "\n"))
            s.saveDatabase(d, password: password)
            return "Saved \(d.name)."
        },
        MCPTool(name: "database_action", summary: "test (connect and report version and latency), list_databases (on its server), tables (count), table_details (columns, indexes, size of one table), duplicate, connection_url (without password), open_cli (psql/mysql/sqlite3 in a terminal), explore (show it in Brix), history (recent queries).",
                params: [MCPParam(name: "database", about: "Database name or id"), MCPParam(name: "action", about: "test, list_databases, tables, table_details, duplicate, connection_url, open_cli, explore, history"),
                         MCPParam(name: "table", about: "For table_details: schema.table or table", required: false)]) { s, a in
            let d = try database(s, a)
            let lvl = level(s, .databases, d.tag), sc = scope(.databases, d.tag), pw = s.dbPassword(d)
            switch try a.need("action").lowercased() {
            case "test":
                try check(lvl, .read, scope: sc)
                switch await s.testDatabase(d, password: pw) {
                case .success(let r): return "\(d.name): \(r.version), \(Int(r.latencyMs)) ms."
                case .failure(let e): throw MCPError(e.message)
                }
            case "list_databases":
                try check(lvl, .read, scope: sc)
                return list("Databases on \(d.name)'s server", await s.listDatabases(d, password: pw))
            case "tables":
                try check(lvl, .read, scope: sc)
                return "\(await s.tableCount(d, password: pw).map(String.init) ?? "unknown") tables."
            case "table_details":
                _ = try dbOp(d, sql: nil)
                try check(lvl, .read, scope: sc)
                let t = try a.need("table")
                let tree = try await s.svc(d).db.schema(AgentDBGateway.agentConnection(d), password: pw)
                let objs = tree.schemas.flatMap { $0.value }
                guard let o = objs.first(where: { "\($0.schema).\($0.name)" == t }) ?? objs.first(where: { $0.name == t }) else { throw MCPError("No table \(t).") }
                let det = try await s.svc(d).db.tableDetail(AgentDBGateway.agentConnection(d), object: o, password: pw)
                return "\(o.schema).\(o.name): about \(det.rowEstimate) rows, \(det.size)\n"
                    + list("Columns", det.columns.map { "\($0.name) \($0.type)\($0.isPK ? " primary key" : "")\($0.nullable ? "" : " not null")" })
                    + "\n" + list("Indexes", det.indexes.map { "\($0.name)" })
            case "duplicate":
                try await gate(s, min(general(s), lvl), .act, scope: sc, "duplicate the database connection \(short(d.name))")
                s.duplicateDatabase(d.id)
                return "Duplicated \(d.name)."
            case "connection_url":
                try check(lvl, .read, scope: sc)
                return s.connectionURL(d)
            case "open_cli":
                // A command line takes any SQL, past Brix's checks: only with full agent access, and asked.
                guard d.agentAccess == .write else { throw MCPError("\(d.name): its command line needs Agent access set to read and write in Brix.") }
                guard !d.isSample, d.tunnelHostID == nil, ProcessRunner.which(AppStore.clientTool(d.kind, dump: false)) != nil else {
                    throw MCPError("\(d.name) has no command line here (a sample, tunnelled, or \(AppStore.clientTool(d.kind, dump: false)) isn't installed).")
                }
                try await gate(s, lvl, .destroy, scope: sc, "open \(short(d.name))'s command line (\(d.tag.label)), where any SQL can be typed")
                guard let x = s.openDatabaseCLI(d) else { throw MCPError("Brix didn't open it.") }
                return "Opened. Session: \(x.id). It follows \(d.tag.name) databases' setting."
            case "explore":
                try check(lvl, .read, scope: sc)
                s.explore(d)
                return "Showing \(d.name) in Brix."
            case "history":
                guard d.agentAccess >= .read else { throw MCPError("\(d.name): its queries can hold data, and agents may read its schema only.") }
                try check(lvl, .read, scope: sc)
                return list("Recent queries on \(d.name)", s.library.queryHistory.filter { $0.connectionID == d.id }.prefix(30).map {
                    "\(RelativeTime.ago($0.ranAt)) · \($0.error == nil ? "\($0.rows) rows" : "failed") · \(String($0.sql.prefix(200)))"
                })
            default: throw MCPError("Unknown action.")
            }
        },
        MCPTool(name: "dump_database", summary: "Dump a database to a file on this Mac (pg_dump, mysqldump or sqlite3).",
                params: [MCPParam(name: "database", about: "Database name or id"), MCPParam(name: "to", about: "File path on this Mac; .sql for plain SQL, else PostgreSQL custom format")]) { s, a in
            let d = try database(s, a)
            // A dump holds every column, secrets included: full agent access only, into Downloads, asked.
            guard d.agentAccess == .write else { throw MCPError("\(d.name): a dump holds every value, so it needs Agent access set to read and write in Brix.") }
            let url = URL(fileURLWithPath: (try a.need("to") as NSString).expandingTildeInPath).standardizedFileURL
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath().path
            let dumpDir = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard dumpDir == downloads || dumpDir.hasPrefix(downloads + "/") else { throw MCPError("Dumps go in your Downloads folder.") }
            guard !d.isSample, !(d.kind == .mysql && d.database.trimmingCharacters(in: .whitespaces).isEmpty),
                  ProcessRunner.which(AppStore.clientTool(d.kind, dump: true)) != nil else {
                throw MCPError("\(d.name) can't be dumped here (a sample, no database name, or \(AppStore.clientTool(d.kind, dump: true)) isn't installed).")
            }
            try await gate(s, min(level(s, .databases, d.tag), general(s)), .destroy, scope: scope(.databases, d.tag), "dump \(short(d.name)) (\(d.tag.label)) to \((url.path as NSString).abbreviatingWithTildeInPath)")
            s.dumpDatabase(d, to: url)
            return "Dumping \(d.name) to \(url.path); Brix shows when it's done."
        },
        MCPTool(name: "restore_database", summary: "Restore a dump file into a database. Replaces data: Brix always asks (twice for production).",
                params: [MCPParam(name: "database", about: "Database name or id"), MCPParam(name: "from", about: "Dump file on this Mac")]) { s, a in
            let d = try database(s, a)
            guard d.agentAccess == .write else { throw MCPError("\(d.name): agents may not write to it (its Agent access setting in Brix).") }
            let url = URL(fileURLWithPath: (try a.need("from") as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else { throw MCPError("No file \(url.path).") }
            guard !d.isSample, !d.readOnly, !(d.kind == .mysql && d.database.trimmingCharacters(in: .whitespaces).isEmpty) else {
                throw MCPError("\(d.name) can't take a restore (a sample, read only, or no database name).")
            }
            let custom = d.kind == .postgres && url.pathExtension != "sql"
            guard ProcessRunner.which(AppStore.clientTool(d.kind, dump: false, custom: custom)) != nil else { throw MCPError("\(AppStore.clientTool(d.kind, dump: false, custom: custom)) isn't installed.") }
            try check(min(level(s, .databases, d.tag), general(s)), .destroy, scope: scope(.databases, d.tag))
            s.restoreDatabase(d, from: url)
            return "Asked the user in Brix to confirm restoring \(url.lastPathComponent) into \(d.name)."
        },
        MCPTool(name: "copy_tables", summary: "Copy tables (structure, data or both) from one database to another. Writes to the target: asks.",
                params: [MCPParam(name: "from", about: "Source database name or id"), MCPParam(name: "to", about: "Target database name or id"),
                         MCPParam(name: "tables", about: "Tables, space separated (schema.table or table)"), MCPParam(name: "mode", about: "all (default), structure or data", required: false),
                         MCPParam(name: "target_schema", about: "Default public (Postgres) or the target database", required: false)]) { s, a in
            let src = try database(s, a, "from"), dst = try database(s, a, "to")
            guard src.agentAccess >= .read else { throw MCPError("\(src.name): agents may not read its rows.") }
            guard dst.agentAccess == .write, !dst.readOnly else { throw MCPError("\(dst.name): agents may not write to it.") }
            try check(level(s, .databases, src.tag), .read, scope: scope(.databases, src.tag))
            let names = (a.raw["tables"] as? String ?? "").split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
            let tree = try await s.svc(src).db.schema(src, password: s.dbPassword(src))
            let objs = tree.schemas.flatMap { $0.value }
            let picked = try names.map { n in
                guard let o = objs.first(where: { "\($0.schema).\($0.name)" == n }) ?? objs.first(where: { $0.name == n }) else { throw MCPError("No table \(n) in \(src.name).") }
                return o
            }
            guard !picked.isEmpty else { throw MCPError("Name the tables.") }
            let mode = try choice(a.str("mode") ?? "all", DBCopy.Mode.self)
            let schema = a.str("target_schema") ?? (dst.kind == .mysql ? dst.database : "public")
            let plan = try await DBCopy.plan(source: src, sourcePassword: s.dbPassword(src), objects: picked, target: dst, targetPassword: s.dbPassword(dst),
                                             targetSchema: schema, mode: mode, service: s.svc(dst).db)
            let clash = plan.tables.filter(\.exists).map(\.source.name)
            try await gate(s, level(s, .databases, dst.tag), .destroy, scope: scope(.databases, dst.tag),
                           "copy \(picked.count) table(s) from \(short(src.name)) into \(short(dst.name)) (\(dst.tag.label))",
                           detail: picked.map { "\($0.schema).\($0.name)" }.joined(separator: "\n") + (clash.isEmpty ? "" : "\nAlready there (skipped): \(clash.joined(separator: ", "))"), summarize: true)
            let out = await DBCopy.run(plan, sourcePassword: s.dbPassword(src), targetPassword: s.dbPassword(dst), service: s.svc(dst).db) { _, _ in }
            return list("Copied", out.map { "\($0.table): \($0.rows) rows · \($0.state)\($0.error.map { " · \($0)" } ?? "")" })
        },
        MCPTool(name: "discover_databases", summary: "Databases Brix can find in your projects (.env files, SQLite files), local ports and Docker that aren't saved yet.") { s, _ in
            try check(general(s), .read, scope: generalScope)
            let found = await DBDiscovery.scan(projects: s.library.projects.filter { !$0.isSample })
            return list("Found", found.map { "\($0.name) · \($0.flavor.rawValue) · \($0.host)\($0.port.map { ":\($0)" } ?? "") \($0.database) · from \($0.source.rawValue) \($0.sub)" })
        },
    ]

    // MARK: Docker

    static func dockerRun(_ s: AppStore, _ args: [String], host: SSHHost?, sample: Bool) async throws -> String {
        try await docker(s, sample: sample).run(args, host: host, timeout: 120)
    }

    static let dockerMoreTools: [MCPTool] = [
        MCPTool(name: "docker_action", summary: "More for a container: pause, unpause, kill (asks), remove (asks), inspect, stats, follow_logs (in a terminal), add (keep it in Brix's list, linked to a project).",
                params: [MCPParam(name: "container", about: "Container name or id"), MCPParam(name: "action", about: "pause, unpause, kill, remove, inspect, stats, follow_logs, add"),
                         MCPParam(name: "project", about: "For add: link it to this project", required: false)]) { s, a in
            let c = try container(s, a)
            let t = tag(s, docker: c.hostID), lvl = level(s, .servers, t), sc = scope(.servers, t), h = c.hostID.flatMap(s.host)
            let action = try a.need("action").lowercased()
            switch action {
            case "inspect":
                try check(lvl, .read, scope: sc)
                let raw = try await dockerRun(s, ["inspect", c.name], host: h, sample: c.isSample)
                // Environment variables carry passwords and tokens: left out.
                guard var objs = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [[String: Any]] else { throw MCPError("Docker's answer didn't read.") }
                for i in objs.indices { if var cfg = objs[i]["Config"] as? [String: Any] { cfg["Env"] = ["(hidden by Brix)"]; objs[i]["Config"] = cfg } }
                let out = (try? JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? ""
                return clip(out)
            case "stats":
                try check(lvl, .read, scope: sc)
                return try await dockerRun(s, ["stats", "--no-stream", "--format", "{{.Name}}: CPU {{.CPUPerc}}, memory {{.MemUsage}} ({{.MemPerc}}), net {{.NetIO}}, disk {{.BlockIO}}", c.name], host: h, sample: c.isSample)
            case "pause", "unpause":
                try await gate(s, lvl, .act, scope: sc, "\(action) \(short(c.name)) (\(t.label))")
                _ = try await dockerRun(s, [action, c.name], host: h, sample: c.isSample)
                await s.refreshDocker()
                return "\(action.capitalized)d \(c.name)."
            case "kill", "remove":
                try await gate(s, lvl, .destroy, scope: sc, "\(action) the container \(short(c.name)) (\(t.label))")
                _ = try await dockerRun(s, action == "kill" ? ["kill", c.name] : ["rm", "-f", c.name], host: h, sample: c.isSample)
                await s.refreshDocker()
                return "\(action == "kill" ? "Killed" : "Removed") \(c.name)."
            case "follow_logs":
                try await gate(s, lvl, .read, scope: sc, "follow \(short(c.name))'s logs")
                s.openDockerLogs(c.id)
                return "Following \(c.name)'s logs in Brix."
            case "add":
                let p = a.str("project") == nil ? nil : try project(s, a)
                try await gate(s, min(general(s), lvl), .act, scope: sc, "keep \(short(c.name)) in Brix\(p.map { " for \(short($0.name))" } ?? "")")
                s.addDockerTarget(c, project: p?.id)
                return "Added \(c.name)."
            default: throw MCPError("Unknown action “\(action)”.")
            }
        },
        MCPTool(name: "docker_inventory", summary: "Images, volumes and networks on this Mac's Docker and on servers; remove_image, remove_volume (deletes its data), remove_network and pull_image all change Docker (removals ask).",
                params: [MCPParam(name: "action", about: "list (default), pull_image, remove_image, remove_volume, remove_network", required: false),
                         MCPParam(name: "name", about: "Image, volume or network name (or image id)", required: false),
                         MCPParam(name: "server", about: "On this server (default: this Mac)", required: false)]) { s, a in
            let action = a.str("action")?.lowercased() ?? "list"
            let h = a.str("server") == nil ? nil : try host(s, a)
            let t = h?.tag ?? .local, lvl = level(s, .servers, t), sc = scope(.servers, t)
            if action == "list" {
                try check(lvl, .read, scope: sc)
                await s.refreshDockerInventory()
                guard let inv = s.dockerInventory[h?.id ?? "local"] else { return s.dockerInventoryError ?? "Docker didn't answer." }
                return [list("Images", inv.images.map { "\($0.repository):\($0.tag) · \($0.size) [\($0.id)]" }),
                        list("Volumes", inv.volumes.map { "\($0.name) · \($0.driver)\($0.composeProject.isEmpty ? "" : " · \($0.composeProject)")" }),
                        list("Networks", inv.networks.map { "\($0.name) · \($0.driver) · \($0.scope)" })].joined(separator: "\n\n")
            }
            let name = try a.need("name")
            guard !name.hasPrefix("-") else { throw MCPError("A name can't start with -.") }
            let args: [String]
            switch action {
            case "pull_image": args = ["pull", "--", name]
            case "remove_image": args = ["image", "rm", name]
            case "remove_volume": args = ["volume", "rm", name]
            case "remove_network": args = ["network", "rm", name]
            default: throw MCPError("Unknown action “\(action)”.")
            }
            try await gate(s, lvl, action == "pull_image" ? .act : .destroy, scope: sc, "\(action.replacingOccurrences(of: "_", with: " ")) \(short(name)) on \(h.map { short($0.name) } ?? "this Mac") (\(t.label))")
            let out = try await docker(s, sample: h?.isSample ?? false).run(args, host: h, timeout: 600)
            await s.refreshDockerInventory()
            return clip(out.ifEmpty("Done."), 4000)
        },
        MCPTool(name: "compose_logs", summary: "Follow a compose stack's logs in a Brix terminal.", params: [MCPParam(name: "stack", about: "Stack name or id")]) { s, a in
            let st = try stack(s, a)
            let t = tag(s, docker: st.hostID)
            try check(level(s, .servers, t), .read, scope: scope(.servers, t))
            s.openComposeLogs(st)
            return "Following \(st.name)'s logs in Brix."
        },
    ]

    // MARK: API panel

    static func apiItem(_ api: APIWorkspace, _ v: String) throws -> APIRequest {
        try find(api.requests, v, id: \.id, name: \.name, what: "request", hint: "api with action list")
    }

    /// Values that must never leave Brix in a reply or a prompt: locked variables
    /// (from the Keychain) and the request's own credentials.
    static func apiSecrets(_ s: AppStore, _ api: APIWorkspace, _ r: APIRequest) -> [String] {
        var out: [String] = []
        if let c = api.collection(of: r.id) {
            for v in c.variables where c.secrets.contains(v.id) { if let x = try? s.keychain.get(c.secretAccount(v)) { out.append(x) } }
        }
        if let env = api.environment {
            for v in env.vars where env.secrets.contains(v.id) { if let x = try? s.keychain.get(env.secretAccount(v)) { out.append(x) } }
        }
        let auth = api.auth(for: r).auth
        out += [auth.token, auth.password, auth.value].filter { !$0.isEmpty }
        return out.filter { $0.count >= 3 }.sorted { $0.count > $1.count }
    }

    /// `text` with secrets replaced, and credential headers' values hidden.
    static func redact(_ text: String, _ secrets: [String]) -> String {
        var t = text
        for x in secrets { t = t.replacingOccurrences(of: x, with: "••••") }
        // Anywhere a credential header appears (a header line, or inside a one-line curl).
        return t.replacingOccurrences(of: #"(?i)\b((?:proxy-)?authorization|set-cookie|cookie|x-api-key|api-key)(\s*:\s*)[^'"\n]*"#,
                                      with: "$1$2••••", options: .regularExpression)
    }

    /// Uses a locked variable or credentials, so sending it can carry a secret.
    static func carriesSecret(_ api: APIWorkspace, _ r: APIRequest) -> Bool {
        let locked = (api.collection(of: r.id).map { c in c.variables.filter { c.secrets.contains($0.id) }.map(\.key) } ?? [])
            + (api.environment.map { e in e.vars.filter { e.secrets.contains($0.id) }.map(\.key) } ?? [])
        let all = ([r.url, r.body] + r.headers.flatMap { [$0.key, $0.value] } + r.params.flatMap { [$0.key, $0.value] }).joined(separator: "\n")
        return api.auth(for: r).auth.kind != .none || locked.contains { all.contains("{{\($0)}}") }
    }

    static let apiTools: [MCPTool] = [
        MCPTool(name: "api", summary: "A project's API panel (saved HTTP requests): list, show (one request), send (sends it and returns the response; asks), save (create or change a request), delete (asks), environment (pick the active one), curl (the request as a curl command).",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "action", about: "list, show, send, save, delete, environment, curl"),
                         MCPParam(name: "request", about: "Request name or id (show, send, save to change, delete, curl)", required: false),
                         MCPParam(name: "changes", about: "For save: key=value lines: name, method, url, body, body_kind (none, json, text, form, multipart), header (Name: value, repeatable), collection (name, for a new request)", required: false),
                         MCPParam(name: "environment", about: "For environment: its name", required: false)]) { s, a in
            let p = try project(s, a)
            let ws = s.workspace(for: p.id)
            switch try a.need("action").lowercased() {
            case "list":
                try check(general(s), .read, scope: generalScope)
                let api = ws.api
                return api.collections.map { c in
                    "\(c.name):\n" + api.requests.filter { api.collection(of: $0.id)?.id == c.id }.map { "  \($0.method) \($0.name) · \(redact($0.url, apiSecrets(s, api, $0))) [\($0.id)]" }.joined(separator: "\n")
                }.joined(separator: "\n") + "\nEnvironments: \(api.environments.map { $0.name + ($0.id == api.environmentID ? " (active)" : "") }.joined(separator: ", "))"
            case "show":
                try check(general(s), .read, scope: generalScope)
                let r = try apiItem(ws.api, try a.need("request"))
                return redact("\(r.method) \(r.url)\n" + r.headers.filter(\.on).map { "\($0.key): \($0.value)" }.joined(separator: "\n") + (r.body.isEmpty ? "" : "\n\n" + clip(r.body, 20_000)), apiSecrets(s, ws.api, r))
            case "curl":
                try check(general(s), .read, scope: generalScope)
                let r = try apiItem(ws.api, try a.need("request"))
                let curl = APIExport.curl(r, sent: try APISender.build(r, vars: try s.apiVariables(ws.api, for: r), auth: ws.api.auth(for: r).auth))
                return redact(curl, apiSecrets(s, ws.api, r))
            case "send":
                let r = try apiItem(ws.api, try a.need("request"))
                let req = try APISender.build(r, vars: try s.apiVariables(ws.api, for: r), auth: ws.api.auth(for: r).auth)
                // What's sent, as saved (variables unresolved, so no secret shows), in full.
                let shown = (["\(r.method) \(r.url)"] + r.headers.filter(\.on).map { "\($0.key): \($0.value)" } + (r.body.isEmpty ? [] : ["", r.body])).joined(separator: "\n")
                let risky = !(r.method == "GET" || r.method == "HEAD") || carriesSecret(ws.api, r)
                try await gate(s, general(s), risky ? .destroy : .act, scope: generalScope, "send the API request \(short(r.name))", detail: redact(shown, apiSecrets(s, ws.api, r)), rememberable: false)
                let res = try await APISender.send(req)
                ws.api.record(r, status: res.status, ms: res.ms)
                // ponytail: headers that carry credentials aren't echoed back.
                let heads = res.headers.filter { !["set-cookie", "authorization"].contains($0.0.lowercased()) }.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
                return redact("HTTP \(res.status) in \(res.ms) ms\n\(heads)\n\n" + clip(res.text, 100_000), apiSecrets(s, ws.api, r))
            case "save":
                let lines = (a.raw["changes"] as? String ?? "").split(whereSeparator: \.isNewline).map(String.init)
                var r: APIRequest
                let replacing = a.str("request") != nil
                if let v = a.str("request") { r = try apiItem(ws.api, v) } else {
                    r = APIRequest()
                    let col = lines.first { $0.hasPrefix("collection=") }.map { String($0.dropFirst(11)) }
                    guard let c = col.flatMap({ n in ws.api.collections.first { $0.name.caseInsensitiveCompare(n) == .orderedSame } }) ?? ws.api.collections.first else {
                        throw MCPError("\(p.name) has no API collection yet; make one in Brix's API panel.")
                    }
                    r.parentID = c.id
                }
                var headers: [APIField] = []
                for l in lines where !l.trimmingCharacters(in: .whitespaces).isEmpty {
                    guard let eq = l.firstIndex(of: "=") else { throw MCPError("“\(l)” isn't key=value.") }
                    let k = l[..<eq].trimmingCharacters(in: .whitespaces).lowercased(), v = String(l[l.index(after: eq)...])
                    switch k {
                    case "name": r.name = v
                    case "method": r.method = v.uppercased()
                    case "url": r.url = v
                    case "body": r.body = v.replacingOccurrences(of: "\\n", with: "\n")
                    case "body_kind": r.bodyKind = try choice(v, APIBodyKind.self)
                    case "header":
                        guard let c = v.firstIndex(of: ":") else { throw MCPError("header is Name: value.") }
                        headers.append(APIField(key: v[..<c].trimmingCharacters(in: .whitespaces), value: v[v.index(after: c)...].trimmingCharacters(in: .whitespaces)))
                    case "collection": continue
                    default: throw MCPError("No request setting “\(k)”.")
                    }
                }
                if !headers.isEmpty { r.headers = headers }
                try await gate(s, general(s), replacing ? .destroy : .act, scope: generalScope, "\(replacing ? "change" : "add") the API request \(short(r.name)) in \(short(p.name))",
                               detail: redact((["\(r.method) \(r.url)"] + r.headers.map { "\($0.key): \($0.value)" } + (r.body.isEmpty ? [] : ["", r.body])).joined(separator: "\n"), apiSecrets(s, ws.api, r)), summarize: true, rememberable: false)
                if let i = ws.api.requests.firstIndex(where: { $0.id == r.id }) { ws.api.requests[i] = r } else { ws.api.requests.append(r) }
                return "Saved \(r.name) [\(r.id)]."
            case "delete":
                let r = try apiItem(ws.api, try a.need("request"))
                try await gate(s, general(s), .destroy, scope: generalScope, "delete the API request \(short(r.name))")
                _ = ws.api.delete(r.id)
                return "Deleted \(r.name)."
            case "environment":
                let e = try find(ws.api.environments, try a.need("environment"), id: \.id, name: \.name, what: "environment", hint: "api with action list")
                try await gate(s, general(s), .act, scope: generalScope, "use the \(short(e.name)) API environment in \(short(p.name))")
                ws.api.environmentID = e.id
                return "Using \(e.name)."
            default: throw MCPError("Unknown action.")
            }
        },
    ]

    // MARK: Navigation

    static let navigationTools: [MCPTool] = [
        MCPTool(name: "navigate", summary: "Move around Brix: back, forward, project_settings, recent_files, server_health, database_connections, remote_files (a server's files), server, database or container (their page).",
                params: [MCPParam(name: "to", about: "back, forward, project_settings, recent_files, server_health, database_connections, remote_files, server, database, container"),
                         MCPParam(name: "name", about: "The project, server, database or container", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let to = try a.need("to").lowercased()
            switch to {
            case "back": _ = s.goBack()
            case "forward": _ = s.goForward()
            case "recent_files": s.go(.recentFiles)
            case "server_health": s.go(.servers)
            case "database_connections": s.go(.dbConnections)
            case "project_settings": s.route = .projectSettings(try project(s, a, "name").id)
            case "remote_files":
                let h = try host(s, a, "name")
                try check(level(s, .servers, h.tag), .read, scope: scope(.servers, h.tag))
                s.go(.remoteFiles(h.id))
            case "server": s.showHost(try host(s, a, "name").id)
            case "database": s.showDatabase(try database(s, a, "name").id)
            case "container":
                guard let v = a.str("name") else { throw MCPError("Give the container.") }
                s.showContainer(try container(s, MCPArgs(raw: ["container": v])).id)
            default: throw MCPError("Unknown place “\(to)”.")
            }
            return "Done."
        },
        MCPTool(name: "brix_action", summary: "Brix itself: load_samples (the sample workspace), remove_samples (asks), check_for_updates, test_notification, pending_diffs (Claude Code edits waiting in Brix; read only).",
                params: [MCPParam(name: "action", about: "load_samples, remove_samples, check_for_updates, test_notification, pending_diffs")]) { s, a in
            switch try a.need("action").lowercased() {
            case "load_samples":
                try await gate(s, general(s), .act, scope: generalScope, "load the sample workspace")
                s.loadSampleWorkspace(); return "Loaded."
            case "remove_samples":
                try await gate(s, general(s), .destroy, scope: generalScope, "remove the sample workspace")
                s.removeSampleWorkspace(); return "Removed."
            case "check_for_updates":
                try await gate(s, general(s), .act, scope: generalScope, "check for Brix updates")
                AppUpdater.shared.check(); return "Checking; Brix shows what it finds."
            case "test_notification":
                try check(general(s), .read, scope: generalScope)
                AgentNotifier.shared.test(store: s); return "Sent."
            case "pending_diffs":
                try check(general(s), .read, scope: generalScope)
                return list("Edits waiting for the user", BrixIDEServer.shared.diffs.map { "\($0.isNew ? "create" : "edit") \($0.path)" })
            default: throw MCPError("Unknown action.")
            }
        },
    ]
}
