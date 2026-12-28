import Foundation
import AppKit

/// MCP tools for everything on this Mac: projects in full, agents and their
/// history, sessions, Git reads, GitHub, activity, notices, files, layouts and
/// This Mac. Gated by the general level; removals always ask.
@MainActor
extension MCPTools {
    static let workspaceTools: [MCPTool] = projectMoreTools + agentTools + historyTools + sessionMoreTools + gitReadTools
        + githubTools + activityTools + noticeTools + fileTools + layoutTools + macTools

    /// Text kept within what an AI app needs (and can read in one reply).
    static func clip(_ s: String, _ n: Int = 60_000) -> String { s.count > n ? String(s.prefix(n)) + "\n… (\(s.count - n) more characters)" : s }

    static func run(_ tool: String, _ args: [String], in dir: String? = nil, timeout: TimeInterval = 30) async throws -> String {
        let r = try await ProcessRunner.run(tool, args, cwd: dir.map { URL(fileURLWithPath: $0) }, timeout: timeout)
        guard r.ok else { throw MCPError(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).ifEmpty("\(tool) exited with \(r.status)")) }
        return r.stdout
    }

    /// A path inside the project: relative, no "..", nothing outside its folder.
    static func inside(_ p: Project, _ path: String) throws -> String {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !clean.split(separator: "/").contains("..") else { throw MCPError("Give a path inside \(p.name).") }
        // Compared after resolving symlinks on both sides (a link in the project
        // can't lead outside it; /tmp and /private/tmp are the same place).
        let root = p.url.resolvingSymlinksInPath().path
        var probe = p.url.appendingPathComponent(clean), rest: [String] = []
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            rest.insert(probe.lastPathComponent, at: 0)
            probe = probe.deletingLastPathComponent()
        }
        let full = rest.reduce(probe.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
        guard full == root || full.hasPrefix(root + "/") else { throw MCPError("Give a path inside \(p.name).") }
        return clean
    }

    /// Files that hold secrets (env files, keys, credentials): never handed to AI apps.
    static func secretFile(_ path: String) -> Bool {
        let n = (path as NSString).lastPathComponent.lowercased()
        return n.hasPrefix(".env") || n.hasPrefix("id_rsa") || n.hasPrefix("id_ed25519") || n.hasPrefix("id_ecdsa") || n == ".netrc" || n == ".pgpass" || n == ".npmrc"
            || ["pem", "key", "p12", "pfx", "keystore", "jks"].contains((n as NSString).pathExtension) || n.contains("credentials") || n.hasSuffix(".secret")
    }

    /// Files a tool, Git or a shell runs on its own (hooks, agent and editor settings, direnv):
    /// writing one is as serious as running a command.
    static func runsCode(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/").map(String.init)
        let n = parts.last ?? ""
        return parts.contains { [".git", ".claude", ".vscode", ".idea", ".husky", ".cursor", ".codex", ".gemini"].contains($0) }
            || path.lowercased().hasPrefix(".github/workflows") || [".envrc", ".mcp.json", "claude.md", "agents.md", ".npmrc", ".bashrc", ".zshrc", ".profile"].contains(n)
            // What run tasks and builds come from: a new one is a command waiting to run.
            || ["package.json", "makefile", "gnumakefile", "justfile", "composer.json", "brix.json", "rakefile", "gulpfile.js", "gruntfile.js", "build.gradle",
                "build.gradle.kts", "pom.xml", "cargo.toml", "build.rs", "pyproject.toml", "setup.py", "procfile", "dockerfile", "compose.yml", "compose.yaml",
                "docker-compose.yml", "docker-compose.yaml", "deno.json", "bunfig.toml"].contains(n) || n.hasPrefix("taskfile.")
            || ["command", "sh", "zsh", "bash", "plist"].contains((n as NSString).pathExtension)
    }

    /// Something is at `url` (a symlink counts, even a broken one).
    static func occupied(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    // MARK: Projects

    static let projectMoreTools: [MCPTool] = [
        MCPTool(name: "update_project_settings", summary: "Change any of a project's settings: colour, initials, icon, default layout, default agent, env var names, brix.json sync, GitHub repo and account, overview cards, folder.",
                params: [MCPParam(name: "project", about: "Project name or id"),
                         MCPParam(name: "changes", about: "key=value lines. Keys: colour (\(ProjectHue.allCases.map(\.rawValue).joined(separator: ", "))), initials, icon_symbol (an SF Symbol), icon_path, default_layout (code, agent), agent (agent id or empty), env_var_names (space separated), sync_brix_json (true/false), github_repo (owner/repo or empty), github_account, hidden_cards (\(OverviewCard.allCases.map(\.rawValue).joined(separator: " "))), path")]) { s, a in
            let p0 = try project(s, a)
            let lines = (a.raw["changes"] as? String ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { throw MCPError("Give changes as key=value lines.") }
            var p = p0
            for l in lines {
                guard let eq = l.firstIndex(of: "=") else { throw MCPError("“\(l)” isn't key=value.") }
                let k = l[..<eq].trimmingCharacters(in: .whitespaces).lowercased(), v = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                switch k {
                case "colour", "color", "hue": p.hue = try choice(v, ProjectHue.self)
                case "initials", "mark": p.mark = v.isEmpty ? nil : String(v.prefix(3))
                case "icon_symbol": p.iconSymbol = v.isEmpty ? nil : v
                case "icon_path": p.iconPath = v.isEmpty ? nil : v
                case "default_layout", "default_preset": p.defaultPreset = try choice(v, BuiltinPreset.self).rawValue
                case "agent":
                    guard v.isEmpty || s.settings.agents.contains(where: { $0.id == v }) else { throw MCPError("No agent “\(v)”.") }
                    p.agentID = v.isEmpty ? nil : v
                case "env_var_names":
                    let names = v.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
                    guard names.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } }) else { throw MCPError("Env var names use letters, digits and _ only.") }
                    p.envVarNames = names
                case "sync_brix_json": p.syncsSettingsFile = try flag(v)
                case "github_repo": p.githubRepo = v.isEmpty ? nil : v
                case "github_account": p.githubAccount = v.isEmpty ? nil : v
                case "hidden_cards": p.hiddenCards = try v.split(separator: " ").map { try choice(String($0), OverviewCard.self).rawValue }
                case "path":
                    let full = (v as NSString).expandingTildeInPath
                    var dir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: full, isDirectory: &dir), dir.boolValue else { throw MCPError("No folder at \(v).") }
                    p.path = v
                default: throw MCPError("No project setting “\(k)”.")
                }
            }
            // Moving the folder, the icon file or the GitHub repo changes what tools reach: asked.
            let serious = lines.contains { l in ["path", "icon_path", "github_repo", "github_account"].contains(l.split(separator: "=").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "") }
            try await gate(s, general(s), serious ? .destroy : .act, scope: generalScope, "change \(short(p0.name))'s settings", detail: lines.joined(separator: "\n"))
            guard s.project(p0.id) != nil else { throw MCPError("\(p0.name) is gone.") }
            s.updateProject(p)
            return "Updated \(p.name)."
        },
        MCPTool(name: "project_action", summary: "Project actions: close (its workspace), move (to a position in the sidebar), find_repositories (nested Git repos), reload_brix_json, write_brix_json, reset_layout, layout_as_default, create_claude_md, reveal (in Finder).",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "action", about: "close, move, find_repositories, reload_brix_json, write_brix_json, reset_layout, layout_as_default, create_claude_md, reveal"),
                         MCPParam(name: "position", about: "For move: 1 is the top", required: false)]) { s, a in
            let p = try project(s, a)
            let action = try a.need("action").lowercased()
            let op: Op = action == "reset_layout" ? .destroy : .act
            try await gate(s, general(s), op, scope: generalScope, "\(action.replacingOccurrences(of: "_", with: " ")) for \(short(p.name))")
            switch action {
            case "close":
                guard s.library.openProjects.contains(p.id) else { return "\(p.name)'s workspace wasn't open." }
                s.closeProject(p.id); return "Closed \(p.name)'s workspace."
            case "move":
                // Positions as the sidebar shows them.
                let order = s.sortedProjects
                guard let n = a.int("position"), let from = order.firstIndex(where: { $0.id == p.id }) else { throw MCPError("Give a position.") }
                s.moveProject(from: from, to: max(0, min(n - 1, order.count - 1)))
                let now = s.sortedProjects.firstIndex { $0.id == p.id }.map { $0 + 1 } ?? n
                return "Moved \(p.name) to position \(now)." + (now != n && !p.isPinned ? " Pinned projects stay above unpinned ones." : "")
            case "find_repositories": await s.discoverSubProjects(p.id); return list("Repositories in \(p.name)", s.children(of: p.id).map { line(s, $0) })
            case "reload_brix_json":
                guard s.loadProjectFile(p.id) else { return "No brix.json to load in \(p.name)." }
                return s.projectFilesAsking.contains(p.id) ? "Reloaded \(p.name)'s settings; its connections wait for the user to agree in Brix." : "Reloaded \(p.name) from brix.json."
            case "write_brix_json":
                guard p.keepsSettingsFile else { throw MCPError("\(p.name) doesn't keep a brix.json (sync_brix_json is off).") }
                s.writeProjectFiles(only: p.id)
                return s.projectFileErrors[p.id].map { "Couldn't write it: \($0)" } ?? "Wrote \(p.name)'s brix.json."
            case "reset_layout": s.workspace(for: p.id).apply(BuiltinPreset(rawValue: p.defaultPreset) ?? .code, fresh: true); return "Reset \(p.name)'s layout."
            case "layout_as_default": s.library.defaultLayout = s.workspace(for: p.id).layout; return "\(p.name)'s layout is the default for new projects."
            case "create_claude_md":
                let url = p.url.appendingPathComponent("CLAUDE.md")
                guard !FileManager.default.fileExists(atPath: url.path) else { throw MCPError("CLAUDE.md is there already.") }
                try "# \(p.name)\n\n".write(to: url, atomically: true, encoding: .utf8)
                return "Created CLAUDE.md in \(p.name)."
            case "reveal": NSWorkspace.shared.activateFileViewerSelecting([p.url]); return "Showing \(p.name) in Finder."  // gated above
            default: throw MCPError("Unknown action “\(action)”.")
            }
        },
        MCPTool(name: "create_project", summary: "Make a new folder (optionally a Git repository) and add it to Brix as a project.",
                params: [MCPParam(name: "path", about: "New folder path (~ allowed); it must not exist yet"), MCPParam(name: "git_init", about: "true (default) or false", required: false)]) { s, a in
            let url = URL(fileURLWithPath: (try a.need("path") as NSString).expandingTildeInPath, isDirectory: true)
            guard !FileManager.default.fileExists(atPath: url.path) else { throw MCPError("\(url.path) exists already. Use add_project.") }
            let git = a.bool("git_init") ?? true
            try await gate(s, general(s), .act, scope: generalScope, "create the folder \(short(url.path))\(git ? " with Git" : "") and add it")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            if git {
                do { _ = try await run("git", ["init"], in: url.path) } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
            }
            let p = s.addProject(AppStore.detect(url: url), pinned: false, preset: .code, hosts: [], databases: [], docker: [])
            return "Created \(p.name) [\(p.id)] at \(url.path)."
        },
    ]

    // MARK: Agents

    static let agentTools: [MCPTool] = [
        MCPTool(name: "list_agents", summary: "Coding agents set up in Brix: installed or not, enabled, the default, and plan usage.") { s, _ in
            try check(general(s), .read, scope: generalScope)
            await s.refreshAgentUsage()
            return list("Agents", s.settings.agents.map { ag in
                let usage = (s.agentUsage[ag.id] ?? []).map { "\($0.label) \(Int($0.percent))%" }.joined(separator: ", ")
                return "\(ag.name) [\(ag.id)] · \(s.isInstalled(ag) ? "installed" : "not installed") · \(ag.enabled ? "enabled" : "disabled")\(s.settings.defaultAgent == ag.id ? " · default" : "") · runs: \(ag.command.ifEmpty(ag.binary))\(usage.isEmpty ? "" : " · usage \(usage)")"
            })
        },
        MCPTool(name: "agent_details", summary: "One agent's version, instructions file, skills, subagents, commands, hooks and MCP servers.", params: [MCPParam(name: "agent", about: "Agent name or id")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let ag = try find(s.settings.agents, try a.need("agent"), id: \.id, name: \.name, what: "agent", hint: "list_agents")
            let o = await AgentOverview.load(ag, path: s.agentPaths[ag.id])
            return [
                "\(ag.name) \(o.version ?? "(version unknown)")",
                "Instructions: \(o.instructions?.path ?? "none")",
                list("Skills", o.skills.map { "\($0.name): \($0.detail)" }),
                list("Subagents", o.subagents.map { "\($0.name): \($0.detail)" }),
                list("Commands", o.commands.map { "\($0.name): \($0.detail)" }),
                list("Hooks", o.hookEvents),
                list("MCP servers", o.mcpServers.map { "\($0.name): \($0.detail)" }),
            ].joined(separator: "\n\n")
        },
        MCPTool(name: "agent_action", summary: "enable, disable, install (runs its install command in a terminal; asks) or remove (asks) a coding agent.",
                params: [MCPParam(name: "agent", about: "Agent name or id"), MCPParam(name: "action", about: "enable, disable, install, remove")]) { s, a in
            let ag = try find(s.settings.agents, try a.need("agent"), id: \.id, name: \.name, what: "agent", hint: "list_agents")
            let action = try a.need("action").lowercased()
            switch action {
            case "enable", "disable":
                try await gate(s, general(s), .act, scope: generalScope, "\(action) \(ag.name)")
                s.setAgentEnabled(ag.id, action == "enable")
                return "\(ag.name) \(action)d."
            case "install":
                // Runs a shell command: Brix's own install prompt (with the command) asks the user.
                guard !ag.installCommand.trimmingCharacters(in: .whitespaces).isEmpty else { throw MCPError("\(ag.name) has no install command.") }
                try check(general(s), .destroy, scope: generalScope)
                s.installAgent(ag)
                return "Asked the user in Brix to install \(ag.name); list_agents shows when it's installed."
            case "remove":
                try await gate(s, general(s), .destroy, scope: generalScope, "remove the agent \(ag.name) from Brix")
                s.removeAgent(ag.id)
                return "Removed \(ag.name)."
            default: throw MCPError("Unknown action “\(action)”.")
            }
        },
        MCPTool(name: "save_agent", summary: "Add a coding agent to Brix, or change one's name, launch command or install command. Always asks: it sets what Brix runs.",
                params: [MCPParam(name: "id", about: "Agent id (new or existing)"), MCPParam(name: "name", about: "Display name", required: false),
                         MCPParam(name: "command", about: "Command that starts it", required: false), MCPParam(name: "install_command", about: "Command that installs it", required: false)]) { s, a in
            let id = try a.need("id")
            guard id.count <= 40, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { throw MCPError("An agent id is letters, digits, - and _ (up to 40).") }
            guard (a.raw["command"] as? String ?? "").count <= 900, (a.raw["install_command"] as? String ?? "").count <= 900 else { throw MCPError("Keep each command under 900 characters.") }
            var ag = s.settings.agents.first { $0.id == id } ?? AgentConfig(id: id, name: a.str("name") ?? id, command: a.str("command") ?? id)
            if let v = a.str("name") { ag.name = v }
            if let v = a.raw["command"] as? String { ag.command = v }
            if let v = a.raw["install_command"] as? String { ag.installCommand = v }
            try await gate(s, general(s), .destroy, scope: generalScope, "save the agent \(short(ag.name))", detail: "Runs: \(ag.command)\nInstalls with: \(ag.installCommand)")
            s.saveAgent(ag)
            return "Saved \(ag.name) [\(ag.id)]."
        },
    ]

    // MARK: Agent history

    static func history(_ p: Project) async -> [AgentHistoryEntry] {
        let path = p.expandedPath
        return await Task.detached(priority: .userInitiated) {
            (AgentTranscripts.claudeSessions(projectPath: path) + AgentTranscripts.codexSessions(projectPath: path)).sorted { $0.lastActivity > $1.lastActivity }
        }.value
    }

    static let historyTools: [MCPTool] = [
        MCPTool(name: "list_agent_history", summary: "Past Claude Code and Codex conversations in a project, newest first.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "limit", about: "Default 30", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            let rows = await history(p).prefix(min(max(a.int("limit") ?? 30, 1), 200))
            return list("Agent conversations in \(p.name)", rows.map { e in
                "\(e.displayTitle.prefix(100)) [\(e.id)] · \(e.agent) · \(RelativeTime.ago(e.lastActivity))\(e.branch.map { " · \($0)" } ?? "")\(s.sessions.contains { $0.externalID == e.id && $0.isLive } ? " · open in Brix" : "")"
            })
        },
        MCPTool(name: "search_agent_history", summary: "Find past Claude Code and Codex conversations in a project by what was said in them.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "text", about: "Words to look for, as one phrase")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a), all = await history(p)
            let (found, cut) = try await TranscriptSearch.run(try a.need("text"), in: all)
            return (cut ? "Too many matches to read them all; some are missing. Search for something longer.\n\n" : "") + list("Conversations in \(p.name) that mention it", all.compactMap { e in
                found[e.id].map { "\(e.displayTitle.prefix(100)) [\(e.id)] · \(e.agent) · \(RelativeTime.ago(e.lastActivity)) · \($0.count) match\($0.count == 1 ? "" : "es")\n  \($0.mine ? "User" : "Agent"): \($0.text)" }
            })
        },
        MCPTool(name: "saved_prompts", summary: "The user's saved prompts, reusable in any project. Without action: list them. save adds one (or replaces the one with that name); delete removes one.",
                params: [MCPParam(name: "action", about: "save or delete; leave out to list", required: false), MCPParam(name: "name", about: "The prompt's name", required: false),
                         MCPParam(name: "text", about: "For save: the prompt", required: false)]) { s, a in
            guard let action = (a.raw["action"] as? String)?.lowercased(), !action.isEmpty else {
                try check(general(s), .read, scope: generalScope)
                return list("Saved prompts", s.library.prompts.map { "\($0.name): \($0.text)" })
            }
            let name = try a.need("name"), i = s.library.prompts.firstIndex { $0.name.lowercased() == name.lowercased() }
            switch action {
            case "save":
                let text = try a.need("text")
                try await gate(s, general(s), i == nil ? .act : .destroy, scope: generalScope, i == nil ? "save the prompt “\(short(name))”" : "replace the prompt “\(short(name))”", detail: text)
                if let i = s.library.prompts.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) { s.library.prompts[i].text = text } else { s.library.prompts.append(SavedPrompt(name: name, text: text)) }
                return "Saved."
            case "delete":
                guard let i else { throw MCPError("No saved prompt “\(name)”.") }
                let id = s.library.prompts[i].id
                try await gate(s, general(s), .destroy, scope: generalScope, "delete the prompt “\(short(name))”")
                s.library.prompts.removeAll { $0.id == id }
                return "Deleted."
            default: throw MCPError("action is save or delete.")
            }
        },
        MCPTool(name: "agent_history_action", summary: "With a past conversation: resume (continue it in Brix), fork (Claude: a new conversation from its history), plan (read its plan), delete (moves the transcript to the Trash; asks).",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "conversation", about: "Conversation id from list_agent_history"),
                         MCPParam(name: "action", about: "resume, fork, plan, delete")]) { s, a in
            let p = try project(s, a)
            let id = try a.need("conversation")
            guard let e = await history(p).first(where: { $0.id == id }) else { throw MCPError("No conversation \(id) in \(p.name).") }
            guard let ag = s.settings.agents.first(where: { $0.binary == e.agent }) else { throw MCPError("\(e.agent) isn't set up in Brix.") }
            switch try a.need("action").lowercased() {
            case "plan":
                try check(general(s), .read, scope: generalScope)
                guard let plan = AgentTranscripts.claudePlan(sessionID: e.id) else { return "No plan in that conversation." }
                return plan.items.map { "[\($0.done ? "x" : " ")] \($0.title)" }.joined(separator: "\n") + (plan.doc.isEmpty ? "" : "\n\n" + clip(plan.doc))
            case "resume":
                try await gate(s, general(s), .act, scope: generalScope, "resume “\(short(e.displayTitle))” in \(p.name)")
                s.openProject(p.id)
                guard let x = s.newAgentSession(project: p.id, agent: ag, resume: e.id) else { throw MCPError("Couldn't resume it.") }
                if let i = s.sessions.firstIndex(where: { $0.id == x.id }) { s.sessions[i].sessionName = e.title; s.sessions[i].task = e.firstPrompt ?? "" }
                return "Resumed. Session: \(x.id)."
            case "fork":
                guard e.agent == "claude", AgentConfig.isSafeID(e.id) else { throw MCPError("Only Claude Code conversations can be forked.") }
                try await gate(s, general(s), .act, scope: generalScope, "fork “\(short(e.displayTitle))” in \(p.name)")
                s.openProject(p.id)
                let x = s.newTerminal(project: p.id, title: "\(e.displayTitle) (fork)", kind: .agent, command: "\(ag.command.ifEmpty(ag.binary)) --resume \(e.id) --fork-session")
                if let i = s.sessions.firstIndex(where: { $0.id == x.id }) { s.sessions[i].agentID = ag.id }
                return "Forked. Session: \(x.id)."
            case "delete":
                guard !s.sessions.contains(where: { $0.externalID == e.id && $0.isLive }) else { throw MCPError("It's open in Brix; close it first.") }
                try await gate(s, general(s), .destroy, scope: generalScope, "move the conversation “\(short(e.displayTitle))” to the Trash")
                try FileManager.default.trashItem(at: e.file, resultingItemURL: nil)
                return "Moved to the Trash."
            default: throw MCPError("action is resume, fork, plan or delete.")
            }
        },
    ]

    // MARK: Sessions

    static let sessionMoreTools: [MCPTool] = [
        MCPTool(name: "session_details", summary: "An agent session's plan, plan document, files it touched and progress.", params: [MCPParam(name: "session", about: "Session id or title")]) { s, a in
            let x = try session(s, a)
            let (lvl, sc) = level(s, session: x)
            try check(lvl, .read, scope: sc)
            return [line(s, x),
                    x.externalID.map { "Conversation: \($0)" } ?? "",
                    list("Plan", x.plan.map { "[\($0.done ? "x" : " ")] \($0.title)" }),
                    x.planDoc.isEmpty ? "" : "Plan document:\n" + clip(x.planDoc, 20_000),
                    list("Files touched", x.touched.map { "\($0.path) +\($0.add) -\($0.del)" })].filter { !$0.isEmpty }.joined(separator: "\n\n")
        },
        MCPTool(name: "session_action", summary: "clear (a terminal's scrollback), show (bring it up in Brix), as_chat / as_terminal (switch a Claude session's view), mark_read, mark_unread.",
                params: [MCPParam(name: "session", about: "Session id or title"), MCPParam(name: "action", about: "clear, show, as_chat, as_terminal, mark_read, mark_unread")]) { s, a in
            let x = try session(s, a)
            let action = try a.need("action").lowercased()
            let (lvl, sc) = level(s, session: x)
            try await gate(s, lvl, action == "show" || action.hasPrefix("mark") ? .read : .act, scope: sc, "\(action.replacingOccurrences(of: "_", with: " ")) \(short(s.displayTitle(x)))")
            switch action {
            case "clear": s.clearSession(x.id)
            case "show": s.reveal(session: x.id)
            case "as_chat", "as_terminal": s.reopen(x.id, asChat: action == "as_chat")
            case "mark_read": s.markSeen(x.id); s.setUnread(x.id, false)
            case "mark_unread": s.setUnread(x.id, true)
            default: throw MCPError("Unknown action “\(action)”.")
            }
            return "Done."
        },
        MCPTool(name: "open_terminal_in", summary: "Open a terminal on this Mac in a project's subfolder (or any folder), optionally running a command.",
                params: [MCPParam(name: "folder", about: "Folder path (~ allowed)"), MCPParam(name: "project", about: "Attach it to this project", required: false),
                         MCPParam(name: "command", about: "Command to run", required: false)]) { s, a in
            let dir = (try a.need("folder") as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { throw MCPError("No folder \(dir).") }
            let p = a.str("project") == nil ? nil : try project(s, a)
            let cmd = (a.raw["command"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            // A command runs anything on this Mac: asked every time, shown in full.
            try await gate(s, general(s), cmd == nil ? .act : .destroy, scope: generalScope, "open a terminal in \(short((dir as NSString).abbreviatingWithTildeInPath))\(cmd == nil ? "" : " and run a command")", detail: cmd ?? "")
            let x = s.newTerminal(project: p?.id, command: cmd.map { "\($0); exec \"$SHELL\" -l" }, cwd: dir)
            if p == nil { s.route = .terminals; s.focusedSessionID = x.id }
            return "Opened terminal \(x.id)."
        },
    ]

    // MARK: Git reads

    static let gitReadTools: [MCPTool] = [
        MCPTool(name: "git_read", summary: "Read Git in a project: status, diff (of a changed file), log (paged), search (commits by message or author), commit (one commit's files), branches, stashes, conflicts, suggest_message (for what's staged).",
                params: [MCPParam(name: "project", about: "Project or repository name or id"), MCPParam(name: "what", about: "status, diff, log, search, commit, branches, stashes, conflicts, suggest_message"),
                         MCPParam(name: "path", about: "For diff", required: false), MCPParam(name: "skip", about: "For log: commits to skip", required: false),
                         MCPParam(name: "query", about: "For search", required: false), MCPParam(name: "hash", about: "For commit", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            let git = s.svc(p).git
            let st = try await git.status(p)
            s.setGit(p.id, st)
            switch try a.need("what").lowercased() {
            case "status":
                return "\(st.branch) ↑\(st.ahead) ↓\(st.behind)\n" + list("Changes", st.changes.map { "\($0.staged ? "staged" : "unstaged") \($0.status) \($0.path) +\($0.add) -\($0.del)" })
            case "diff":
                let path = try a.need("path")
                guard let c = st.changes.first(where: { $0.path == path && !$0.staged }) ?? st.changes.first(where: { $0.path == path }) else { throw MCPError("\(path) has no changes.") }
                let d = try await git.diff(p, change: c)
                return clip(d.lines.map { ($0.kind == .add ? "+" : $0.kind == .del ? "-" : $0.kind == .hunk ? "" : " ") + $0.text }.joined(separator: "\n"))
            case "log":
                let out = try await run("git", ["-C", p.expandedPath, "log", "--skip", "\(max(a.int("skip") ?? 0, 0))", "-n", "50", "--format=%H%x1f%an%x1f%at%x1f%s%x1e"], timeout: 15)
                return list("Commits", LiveGitService.parseLog(out).map { "\($0.short) \($0.message) · \($0.author) · \(RelativeTime.ago($0.date))" })
            case "search":
                let q = try a.need("query"), fmt = "--format=%H%x1f%an%x1f%at%x1f%s%x1e"
                async let m = run("git", ["-C", p.expandedPath, "log", "-i", "--fixed-strings", "--grep", q, "-n", "100", fmt], timeout: 15)
                async let w = run("git", ["-C", p.expandedPath, "log", "-i", "--fixed-strings", "--author", q, "-n", "100", fmt], timeout: 15)
                let found = (LiveGitService.parseLog(try await m) + LiveGitService.parseLog(try await w))
                var seen = Set<String>()
                return list("Commits matching “\(q)”", found.filter { seen.insert($0.hash).inserted }.sorted { $0.date > $1.date }.map { "\($0.short) \($0.message) · \($0.author)" })
            case "commit":
                let hash = try a.need("hash")
                guard hash.count >= 4, hash.count <= 64, hash.allSatisfy(\.isHexDigit) else { throw MCPError("A commit hash is 4 to 64 hex digits.") }
                let c = try await git.commitDetail(p, hash: hash)
                return "\(c.hash)\n\(c.author) · \(c.date)\n\n\(c.message)\n\n" + list("Files", c.files.map { "\($0.status) \($0.path) +\($0.add) -\($0.del)" })
            case "branches":
                return list("Branches", st.branches.map { "\($0.isCurrent ? "* " : "")\($0.name)\($0.isRemote ? " (remote)" : "")\($0.lastCommit.isEmpty ? "" : " · \($0.lastCommit)")" })
            case "stashes":
                return list("Stashes", st.stashes.map { "\($0.hash.prefix(10)) \($0.message) · \(RelativeTime.ago($0.date))" })
            case "conflicts":
                return (st.operation.map { "\($0.label).\n" } ?? "") + list("Files in conflict", st.changes.filter(\.conflict).map(\.path))
            case "suggest_message":
                return await git.suggestMessage(p, staged: st.staged)
            default: throw MCPError("what is status, diff, log, search, commit, branches, stashes, conflicts or suggest_message.")
            }
        },
        MCPTool(name: "git_merge", summary: "Merging, stashes and worktrees: merge a branch, resolve a conflicted file with one whole side, continue or abort a merge or rebase, stash changes, apply_stash, pop_stash, drop_stash, add_worktree (a folder with its own branch, added to Brix as a nested project) or remove_worktree. Aborting, resolving with one side, dropping and removing are confirmed by the user in Brix.",
                params: [MCPParam(name: "project", about: "Project or repository name or id"), MCPParam(name: "action", about: "merge, resolve, continue, abort, stash, apply_stash, pop_stash, drop_stash, add_worktree or remove_worktree (project is the worktree then)"),
                         MCPParam(name: "branch", about: "For merge and add_worktree", required: false), MCPParam(name: "path", about: "For resolve", required: false),
                         MCPParam(name: "side", about: "For resolve: current or incoming", required: false), MCPParam(name: "message", about: "For stash: its name", required: false),
                         MCPParam(name: "stash", about: "For the stash actions: its hash from git_read stashes", required: false)]) { s, a in
            let p = try project(s, a), git = s.svc(p).git, action = try a.need("action").lowercased(), lvl = general(s)
            func stash() async throws -> GitStash {
                let h = try a.need("stash")
                guard h.count >= 7, let x = try await git.status(p).stashes.first(where: { $0.hash.hasPrefix(h) }) else { throw MCPError("No stash \(h). Use git_read stashes.") }
                return x
            }
            let state: GitRepoState
            switch action {
            case "merge":
                let b = try a.need("branch")
                try await gate(s, lvl, .act, scope: generalScope, "merge \(b) in \(p.name)")
                state = try await git.merge(p, branch: b)
            case "resolve":
                let path = try a.need("path"), side = try a.need("side").lowercased()
                guard side == "current" || side == "incoming" else { throw MCPError("side is current or incoming.") }
                guard try await git.status(p).changes.contains(where: { $0.path == path && $0.conflict }) else { throw MCPError("\(path) isn't in conflict.") }
                try await gate(s, lvl, .destroy, scope: generalScope, "keep the \(side) side of \(path) in \(p.name)")
                state = try await git.resolve(p, path: path, side == "current" ? .current : .incoming)
            case "continue":
                try await gate(s, lvl, .act, scope: generalScope, "continue the merge or rebase in \(p.name)")
                state = try await git.continueOperation(p)
            case "abort":
                try await gate(s, lvl, .destroy, scope: generalScope, "stop the merge or rebase in \(p.name)")
                state = try await git.abortOperation(p)
            case "stash":
                try await gate(s, lvl, .act, scope: generalScope, "stash the changes in \(p.name)", detail: a.str("message") ?? "")
                state = try await git.stash(p, message: a.str("message") ?? "")
            case "apply_stash", "pop_stash":
                let x = try await stash()
                try await gate(s, lvl, .act, scope: generalScope, "bring back a stash in \(p.name)", detail: x.message)
                state = try await git.applyStash(p, x, drop: action == "pop_stash")
            case "drop_stash":
                let x = try await stash()
                try await gate(s, lvl, .destroy, scope: generalScope, "delete a stash in \(p.name)", detail: x.message)
                state = try await git.dropStash(p, x)
            case "add_worktree":
                let b = try a.need("branch")
                try await gate(s, lvl, .act, scope: generalScope, "make a worktree of \(p.name) for \(b)")
                let w = try await s.createWorktree(p, branch: b)
                return "Created \(w.name) [\(w.id)] at \(w.path). Start an agent there with this project id."
            case "remove_worktree":
                guard p.worktreeOf != nil else { throw MCPError("\(p.name) isn't a worktree made in Brix.") }
                try check(lvl, .destroy, scope: generalScope)
                try await s.askRemoveWorktree(p.id)
                return "Asked the user in Brix to confirm deleting the worktree \(p.name)."
            default: throw MCPError("Unknown action “\(action)”.")
            }
            s.setGit(p.id, state)
            let left = state.changes.filter(\.conflict).map(\.path)
            return left.isEmpty ? "Done. \(state.branch): \(state.changedFileCount) changed, \(state.stashes.count) stashed."
                : "Stopped on conflicts\(state.operation.map { " (\($0.label.lowercased()))" } ?? ""). " + list("Settle these, stage them, then continue", left)
        },
        MCPTool(name: "delete_branch", summary: "Delete a local Git branch. The user confirms in Brix.",
                params: [MCPParam(name: "project", about: "Project or repository name or id"), MCPParam(name: "branch", about: "Branch name")]) { s, a in
            let p = try project(s, a)
            let b = try a.need("branch")
            guard !b.hasPrefix("-") else { throw MCPError("A branch name can't start with -.") }
            try check(general(s), .destroy, scope: generalScope)
            s.requestDeleteBranch(p.id, name: b)
            return "Asked the user in Brix to confirm deleting \(b)."
        },
    ]

    // MARK: GitHub

    static let githubTools: [MCPTool] = [
        MCPTool(name: "pull_request", summary: "Change something on GitHub: create a pull request (pushes the branch first), read one (description and changed files), comment, approve, request_changes, merge, or rerun_failed CI jobs. Everything but read is confirmed by the user in Brix.",
                params: [MCPParam(name: "project", about: "Project or repository name or id"), MCPParam(name: "action", about: "create, read, comment, approve, request_changes, merge or rerun_failed"),
                         MCPParam(name: "number", about: "Pull request number; for rerun_failed the run id (the number at the end of its URL)", required: false),
                         MCPParam(name: "title", about: "For create", required: false), MCPParam(name: "text", about: "Description for create, comment for a review", required: false),
                         MCPParam(name: "base", about: "For create: branch to merge into (default: the default branch)", required: false), MCPParam(name: "draft", about: "For create: true or false", required: false),
                         MCPParam(name: "method", about: "For merge: squash (default), merge or rebase", required: false)]) { s, a in
            let what = try a.need("action").lowercased()
            try check(general(s), what == "read" ? .read : .destroy, scope: generalScope)
            if s.github[try project(s, a).id] == nil { await s.refreshGitHub(try project(s, a).id) }
            let p = try project(s, a), text = a.str("text") ?? ""
            func number() throws -> Int {
                guard let n = a.int("number"), n > 0 else { throw MCPError("Give the number.") }
                return n
            }
            let action: GitHubAction, title: String
            var detail = text
            switch what {
            case "read":
                let (d, files) = try await GitHub.detail(p, try number())
                return clip("Into \(d.baseRefName) · \(d.mergeable.lowercased())\n\n\(d.body)\n\n" + files.map { f in
                    "\(f.path) +\(f.add) -\(f.del)\n" + f.lines.map { ($0.kind == .add ? "+" : $0.kind == .del ? "-" : $0.kind == .hunk ? "" : " ") + $0.text }.joined(separator: "\n")
                }.joined(separator: "\n\n"))
            case "create":
                let st = try await s.svc(p).git.status(p)
                let name = try a.need("title"), base = a.str("base") ?? ""
                action = .create(head: st.branch, base: base, title: name, body: text, draft: a.bool("draft") ?? false)
                title = "push \(st.branch) and create a pull request in \(p.name)"
                detail = "\(name)\(base.isEmpty ? "" : "\nInto \(base)")\n\n\(text)"
            case "comment", "approve", "request_changes":
                let n = try number()
                if what != "approve", text.isEmpty { throw MCPError("Give the text.") }
                var sha: String?
                if what == "approve" {
                    let (d, files) = try await GitHub.detail(p, n)
                    sha = d.headRefOid
                    detail = "\(files.count) files, +\(d.additions) -\(d.deletions), at \(d.headRefOid.prefix(8))" + (text.isEmpty ? "" : "\n\n\(text)")
                }
                action = .review(n, what == "comment" ? .comment : what == "approve" ? .approve : .requestChanges, text, sha: sha)
                title = "\(what.replacingOccurrences(of: "_", with: " ")) on #\(n) in \(p.name)"
            case "merge":
                let n = try number()
                guard let m = GitHubAction.Method(rawValue: a.str("method")?.lowercased() ?? "squash") else { throw MCPError("method is squash, merge or rebase.") }
                let (d, files) = try await GitHub.detail(p, n)
                action = .merge(n, m, sha: d.headRefOid)
                title = "merge #\(n) into \(d.baseRefName) in \(p.name) (\(m.rawValue))"
                detail = "\(files.count) files, +\(d.additions) -\(d.deletions), at \(d.headRefOid.prefix(8))"
            case "rerun_failed":
                action = .rerunFailed(try number())
                title = "rerun the failed CI jobs of run \(try number()) in \(p.name)"
            default: throw MCPError("action is create, read, comment, approve, request_changes, merge or rerun_failed.")
            }
            try await gate(s, general(s), .destroy, scope: generalScope, title, detail: detail)
            defer { Task { await s.refreshGitHub(p.id) } }
            if case .create(let head, _, _, _, _) = action { try await s.pushForPullRequest(p, head: head) }
            let out = try await GitHub.act(p, action)
            return "\(action.done).\(out.isEmpty ? "" : "\n" + clip(out, 4000))"
        },
        MCPTool(name: "github", summary: "A project's GitHub pull requests and CI runs, read fresh through the GitHub CLI.", params: [MCPParam(name: "project", about: "Project name or id")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            await s.refreshGitHub(p.id)
            switch s.github[p.id] ?? .loading {
            case .ready(let repo, let prs, let runs):
                return "\(repo)\n\n" + list("Open pull requests", prs.map { "#\($0.number) \($0.title) · \($0.headRefName)\($0.isDraft ? " · draft" : "")\($0.reviewDecision.map { " · \($0)" } ?? "") · \($0.url)" })
                    + "\n\n" + list("CI runs", runs.prefix(20).map { "\($0.workflowName): \($0.displayTitle) · \($0.headBranch) · \($0.status)\($0.conclusion.map { " \($0)" } ?? "") · \($0.url)" })
            case .notInstalled: return "The GitHub CLI (gh) isn't installed."
            case .signedOut: return "Not signed in to the GitHub CLI (gh auth login)."
            case .noRepo: return "\(p.name) has no GitHub repository."
            case .failed(let why): throw MCPError(why)
            default: return "Still loading; try again in a moment."
            }
        },
    ]

    // MARK: Activity

    static let activityTools: [MCPTool] = [
        MCPTool(name: "activity", summary: "What happened recently: edits, commits, builds, tests, deploys and agent starts, plus today's numbers (commits, lines, agent time) and recent builds.",
                params: [MCPParam(name: "project", about: "Only this project", required: false), MCPParam(name: "limit", about: "Default 40", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = a.str("project") == nil ? nil : try project(s, a)
            var out = [list("Activity", s.events(project: p?.id, limit: min(max(a.int("limit") ?? 40, 1), 200)).map {
                "\(RelativeTime.ago($0.date)) · \($0.actor) \($0.text)\(s.project($0.projectID ?? "").map { " · \($0.name)" } ?? "")"
            })]
            out.append(list("Builds and tests", s.builds(p?.id).prefix(15).map { "\($0.task) \($0.ok ? "passed" : "failed") in \(AppStore.duration($0.duration)) · \(RelativeTime.ago($0.date))" }))
            out.append("Today: \(s.sessionsToday(p?.id)) agent session(s), \(Int(s.agentSecondsToday(p?.id) / 60)) min of agent time.")
            if let p, let d = await s.svc(p).activity.dayStats(p) { out.append("Today in \(p.name): \(d.commits) commit(s), \(d.files.count) file(s), +\(d.add) -\(d.del).") }
            return out.joined(separator: "\n\n")
        },
        MCPTool(name: "codebase", summary: "A project's size and languages: files, lines and each language's share.", params: [MCPParam(name: "project", about: "Project name or id")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            let c = await s.svc(p).activity.codebase(p)
            return "\(p.name): \(c.files) files, \(c.lines) lines\n" + c.langs.map { "\($0.name) \(Int($0.share * 100))%" }.joined(separator: ", ")
        },
    ]

    // MARK: Notices

    static let noticeTools: [MCPTool] = [
        MCPTool(name: "notices", summary: "Brix's notifications (agents finished or waiting): list, mark_read (all or one session's), delete one, clear all (asks).",
                params: [MCPParam(name: "action", about: "list, mark_read, delete, clear"), MCPParam(name: "session", about: "For mark_read: only this session's", required: false),
                         MCPParam(name: "notice", about: "For delete: notice id from list", required: false)]) { s, a in
            switch try a.need("action").lowercased() {
            case "list":
                try check(general(s), .read, scope: generalScope)
                return list("Notices", s.library.notices.prefix(100).map { "\($0.read ? "" : "• ")\($0.title): \($0.body) · \(RelativeTime.ago($0.date)) [\($0.id)]" })
            case "mark_read":
                try await gate(s, general(s), .act, scope: generalScope, "mark notices read")
                s.markNoticesRead(session: a.str("session"))
                return "Marked read."
            case "delete":
                let id = try a.need("notice")
                guard s.library.notices.contains(where: { $0.id == id }) else { throw MCPError("No notice \(id).") }
                try await gate(s, general(s), .act, scope: generalScope, "delete a notice")
                s.library.notices.removeAll { $0.id == id }
                return "Deleted."
            case "clear":
                try await gate(s, general(s), .destroy, scope: generalScope, "clear all \(s.library.notices.count) notices")
                s.library.notices.removeAll()
                return "Cleared."
            default: throw MCPError("action is list, mark_read, delete or clear.")
            }
        },
    ]

    // MARK: Files

    static func flat(_ nodes: [FileNode], depth: Int, max: Int, into out: inout [String]) {
        for n in nodes where out.count < 2000 {
            out.append(String(repeating: "  ", count: depth) + n.name + (n.isDirectory ? "/" : "") + (n.gitStatus.map { " [\($0)]" } ?? ""))
            if n.isDirectory, depth + 1 < max, let c = n.children { flat(c, depth: depth + 1, max: max, into: &out) }
        }
    }

    static let fileTools: [MCPTool] = [
        MCPTool(name: "search_text", summary: "Find text in every file of a project (files Git ignores are left out), with line numbers.",
                params: [MCPParam(name: "project", about: "Project or repository name or id"), MCPParam(name: "query", about: "Text to find"), MCPParam(name: "regex", about: "true for an extended regular expression", required: false),
                         MCPParam(name: "match_case", about: "true or false (default)", required: false), MCPParam(name: "whole_word", about: "true or false (default)", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            guard !p.isSample else { throw MCPError("Sample projects have no files on disk.") }
            let r = try await TextSearch.run(try a.need("query"), in: p.expandedPath, .init(matchCase: a.bool("match_case") ?? false, wholeWord: a.bool("whole_word") ?? false, regex: a.bool("regex") ?? false))
            return (r.cut ? "Only the first \(r.total) matches (at most \(TextSearch.perFile) per file); there are more. Search for something longer to see the rest.\n\n" : "") + clip(r.files.isEmpty ? "No matches." : r.files.map { f in "\(f.path)\n" + f.matches.map { "  \($0.line): \($0.text)" }.joined(separator: "\n") }.joined(separator: "\n"))
        },
        MCPTool(name: "list_files", summary: "A project's files and folders (Git status shown), from its root or a subfolder.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "folder", about: "Subfolder (default: the root)", required: false),
                         MCPParam(name: "depth", about: "Levels, default 3", required: false)]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            let sub = try inside(p, a.str("folder") ?? "")
            var nodes = try await s.svc(p).files.tree(p, open: sub.isEmpty ? [] : [sub])
            for part in sub.split(separator: "/") where !sub.isEmpty {
                guard let n = nodes.first(where: { $0.name == part && $0.isDirectory }) else { throw MCPError("No folder \(sub).") }
                nodes = n.children ?? []
            }
            var out: [String] = []
            flat(nodes, depth: 0, max: min(max(a.int("depth") ?? 3, 1), 8), into: &out)
            // Folders past Brix's size limit aren't read: said, not shown as empty.
            func unread(_ ns: [FileNode]) -> Bool { ns.contains { $0.isDirectory && ($0.children == nil || unread($0.children ?? [])) } }
            let note = (out.count >= 2000 ? "\n… (more; list a subfolder)" : "") + (unread(nodes) ? "\n(Some big folders weren't read; list them by name.)" : "")
            return (out.isEmpty ? "Empty." : out.joined(separator: "\n")) + note
        },
        MCPTool(name: "find_files", summary: "Find files in a project by name (fuzzy, like Go to File).",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "query", about: "Part of the name or path")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            let q = try a.need("query").lowercased()
            var all: [String] = []
            // Git knows every file (tracked or new) however big the repo; the tree is the fallback.
            if s.git[p.id]?.isRepo == true, let out = try? await run("git", ["-C", p.expandedPath, "ls-files", "-co", "--exclude-standard"], timeout: 20) {
                all = out.split(separator: "\n").map(String.init)
            } else {
                func walk(_ ns: [FileNode]) { for n in ns { if n.isDirectory { walk(n.children ?? []) } else { all.append(n.path) } } }
                walk(try await s.svc(p).files.tree(p, open: []))
            }
            let hits = all.filter { $0.lowercased().contains(q) }.sorted { $0.count < $1.count }
            return list("Files matching “\(q)”", Array(hits.prefix(100)))
        },
        MCPTool(name: "read_file", summary: "Read a text file in a project.", params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "path", about: "Path inside the project")]) { s, a in
            try check(general(s), .read, scope: generalScope)
            let p = try project(s, a)
            let path = try inside(p, try a.need("path"))
            if secretFile(path) { throw MCPError("\((path as NSString).lastPathComponent) looks like a secrets file; Brix doesn't hand those to AI apps.") }
            switch await s.svc(p).files.read(p, path: path) {
            case .text(let t): return clip(t, 200_000)
            case .missing: throw MCPError("No file \(path).")
            case .binary(let size): return "Binary file, \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))."
            case .image(_, let size): return "Image, \(Int(size.width))×\(Int(size.height)) px."
            case .pdf: return "PDF file."
            }
        },
        MCPTool(name: "write_file", summary: "Write a text file in a project (creates it or replaces it). Replacing an existing file asks the user.",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "path", about: "Path inside the project"), MCPParam(name: "content", about: "The whole new text")]) { s, a in
            let p = try project(s, a)
            let path = try inside(p, try a.need("path"))
            let text = a.raw["content"] as? String ?? ""
            let url = p.url.appendingPathComponent(path)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil { throw MCPError("\(path) is a link; Brix doesn't write through links.") }
            let exists = occupied(url)
            let root = p.url.resolvingSymlinksInPath().path
            let real = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
            let realRel = real.hasPrefix(root + "/") ? String(real.dropFirst(root.count + 1)) : path
            // Replacing a file, or writing one that runs code by itself, is asked every time.
            try await gate(s, general(s), exists || runsCode(path) || runsCode(realRel) ? .destroy : .act, scope: generalScope, "\(exists ? "replace" : "create") \(short(path)) in \(short(p.name))",
                           detail: path + "\n\n" + text, summarize: true)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            s.workspaces[p.id]?.reloadOpenFiles()
            return "Wrote \(path) (\(text.count) characters)."
        },
        MCPTool(name: "file_action", summary: "In a project: new_folder, rename (a file or folder, to a new name), trash (asks), open (in Brix's editor), reveal (in Finder).",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "path", about: "Path inside the project"),
                         MCPParam(name: "action", about: "new_folder, rename, trash, open, reveal"), MCPParam(name: "to", about: "For rename: the new name", required: false)]) { s, a in
            let p = try project(s, a)
            let path = try inside(p, try a.need("path"))
            let action = try a.need("action").lowercased()
            let files = s.svc(p).files
            switch action {
            case "new_folder":
                try await gate(s, general(s), .act, scope: generalScope, "create the folder \(short(path))")
                try await files.create(p, path: path, isDirectory: true)
                s.workspaces[p.id]?.loadTree()
                return "Created \(path)/."
            case "rename":
                let to = try a.need("to")
                guard !to.contains("/"), !to.contains("..") else { throw MCPError("Give the new name only.") }
                try await gate(s, general(s), .act, scope: generalScope, "rename \(short(path)) to \(short(to))")
                try await files.rename(p, from: path, to: to)
                let new = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(to)
                s.workspaces[p.id]?.renamed(from: path, to: new)
                return "Renamed to \(new)."
            case "trash":
                try await gate(s, general(s), .destroy, scope: generalScope, "move \(short(path)) to the Trash")
                try await files.trash(p, path: path)
                s.workspaces[p.id]?.removed(path)
                return "Moved \(path) to the Trash."
            case "open":
                try await gate(s, general(s), .read, scope: generalScope, "open \(short(path))")
                s.openProject(p.id)
                s.workspace(for: p.id).open(path)
                return "Opened \(path) in Brix."
            case "reveal":
                try check(general(s), .read, scope: generalScope)
                NSWorkspace.shared.activateFileViewerSelecting([p.url.appendingPathComponent(path)])
                return "Showing it in Finder."
            default: throw MCPError("action is new_folder, rename, trash, open or reveal.")
            }
        },
        MCPTool(name: "recent_files", summary: "Files opened recently in Brix, newest first; or clear the list (asks).",
                params: [MCPParam(name: "action", about: "list (default) or clear", required: false)]) { s, a in
            if a.str("action")?.lowercased() == "clear" {
                try await gate(s, general(s), .destroy, scope: generalScope, "clear the recent files list")
                s.library.recentFiles.removeAll()
                return "Cleared."
            }
            try check(general(s), .read, scope: generalScope)
            return list("Recent files", s.library.recentFiles.prefix(50).map { "\(s.project($0.project)?.name ?? $0.project)/\($0.path) · \(RelativeTime.ago($0.openedAt))" })
        },
    ]

    // MARK: Layout

    static let layoutTools: [MCPTool] = [
        MCPTool(name: "layout", summary: "A project workspace's layout: apply (a built-in layout code/agent or a saved one), save (current layout as a named layout), delete (a saved layout; asks), toggle_panel or add_panel (explorer, sourceControl, terminal, agent, inspector, connections, docker, notes, plan, agentFiles, api), list (saved layouts).",
                params: [MCPParam(name: "action", about: "apply, save, delete, toggle_panel, add_panel, list"), MCPParam(name: "project", about: "Project name or id (not for list or delete)", required: false),
                         MCPParam(name: "name", about: "Layout name, or the panel for toggle_panel and add_panel", required: false)]) { s, a in
            let action = try a.need("action").lowercased()
            if action == "list" {
                try check(general(s), .read, scope: generalScope)
                return "Built-in: \(BuiltinPreset.shown.map(\.rawValue).joined(separator: ", "))\n" + list("Saved", s.library.customPresets.map { "\($0.name) [\($0.id)]" })
            }
            if action == "delete" {
                let n = try a.need("name")
                let c = try find(s.library.customPresets, n, id: \.id, name: \.name, what: "saved layout", hint: "layout with action list")
                try await gate(s, general(s), .destroy, scope: generalScope, "delete the layout \(short(c.name))")
                s.library.customPresets.removeAll { $0.id == c.id }
                return "Deleted \(c.name)."
            }
            let p = try project(s, a)
            let ws = s.workspace(for: p.id)
            let name = a.str("name") ?? ""
            try await gate(s, general(s), .act, scope: generalScope, "\(action.replacingOccurrences(of: "_", with: " ")) \(short(name)) in \(short(p.name))")
            switch action {
            case "apply":
                s.openProject(p.id)
                if let b = BuiltinPreset(rawValue: name.lowercased()) { ws.apply(b) }
                else { ws.apply(custom: try find(s.library.customPresets, name, id: \.id, name: \.name, what: "layout", hint: "layout with action list")) }
                return "Applied \(name)."
            case "save":
                guard !name.isEmpty else { throw MCPError("Give the layout a name.") }
                ws.saveAsPreset(name: name)
                return "Saved \(name)."
            case "toggle_panel", "add_panel":
                let k = try choice(name, PanelKind.self)
                // Panels that connect somewhere (a server shell, a database) are opened with their own tools.
                guard [.explorer, .search, .sourceControl, .terminal, .agent, .inspector, .connections, .docker, .notes, .plan, .agentFiles, .api].contains(k) else {
                    throw MCPError("Open \(k.rawValue) with its own tool (open_server_shell, database_action, remote_files…).")
                }
                s.openProject(p.id)
                if action == "toggle_panel" { ws.layout.toggle(k) } else { _ = ws.layout.add(k) }
                return "Done."
            default: throw MCPError("Unknown action “\(action)”.")
            }
        },
    ]

    // MARK: This Mac

    static let macTools: [MCPTool] = [
        MCPTool(name: "this_mac", summary: "This Mac now: chip, CPU, memory, storage, battery, Brix's own CPU and memory, and the biggest folders that can be cleared.") { s, _ in
            try check(general(s), .read, scope: generalScope)
            let (st, hogs) = await Task.detached(priority: .utility) { () -> (MacStats, [(name: String, path: String, bytes: Int64)]) in
                let sampler = MacStats.Sampler()
                _ = sampler.read()
                Thread.sleep(forTimeInterval: 1)
                return (sampler.read(), MacStats.hogs())
            }.value
            let gb = { (b: Double) in String(format: "%.1f GB", b / 1_073_741_824) }
            return [
                "\(st.chip), \(st.cores) cores",
                "CPU \(Int((st.cpu ?? 0) * 100))%",
                "Memory \(gb(st.memoryUsed)) of \(gb(st.memoryTotal))",
                "Storage \(gb(st.diskFree)) free of \(gb(st.diskTotal))",
                st.battery.map { "Battery \($0)%\(st.charging ? ", charging" : "")" } ?? "",
                "Brix: \(ByteCountFormatter.string(fromByteCount: Int64(st.appMemory), countStyle: .memory)) memory, CPU \(String(format: "%.1f", (st.appCPU ?? 0) * 100))%",
                list("Biggest folders", hogs.prefix(8).map { "\($0.name): \(ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file)) · \($0.path)" }),
            ].filter { !$0.isEmpty }.joined(separator: "\n")
        },
        MCPTool(name: "clear_xcode_cache", summary: "Move Xcode's build cache (DerivedData) to the Trash; Xcode rebuilds it. Asks the user.") { s, _ in
            let path = NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData"
            guard FileManager.default.fileExists(atPath: path) else { return "There's no Xcode build cache." }
            try await gate(s, general(s), .destroy, scope: generalScope, "move Xcode's build cache to the Trash")
            try await Task.detached(priority: .userInitiated) { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }.value
            return "Moved DerivedData to the Trash."
        },
    ]
}
