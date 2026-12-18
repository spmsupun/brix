import Foundation

/// A coding agent CLI Brix can start in a project terminal.
struct AgentConfig: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    /// Launch command, run through a login shell in the project folder.
    var command: String
    /// Shell command that installs the CLI. Shown before it runs.
    var installCommand: String = ""
    var enabled = true
    var showUsage = false
    /// Image file for the agent's logo (PNG, PDF, SVG or ICNS); empty uses the built-in mark.
    var iconPath: String = ""

    var isBuiltin: Bool { Self.builtins.contains { $0.id == id } }
    /// The executable to look for on PATH, or its full path.
    var executable: String { command.split(separator: " ").first.map(String.init) ?? command }
    /// Its name, which Brix knows an agent by: "claude" for /opt/homebrew/bin/claude too.
    var binary: String { (executable as NSString).lastPathComponent }
    /// Only Claude Code accepts the linked-resources note as a system prompt.
    var acceptsSystemPrompt: Bool { binary == "claude" }

    static let builtins: [AgentConfig] = [
        AgentConfig(id: "claude", name: "Claude Code", command: "claude",
                    installCommand: "curl -fsSL https://claude.ai/install.sh | bash", enabled: true, showUsage: true),
        AgentConfig(id: "codex", name: "Codex", command: "codex",
                    installCommand: "npm install -g @openai/codex", enabled: true, showUsage: true),
        AgentConfig(id: "gemini", name: "Gemini CLI", command: "gemini",
                    installCommand: "npm install -g @google/gemini-cli", enabled: false),
        AgentConfig(id: "opencode", name: "OpenCode", command: "opencode",
                    installCommand: "npm install -g opencode-ai", enabled: false)
    ]

    /// Keeps the user's list and order, adding builtins introduced later.
    static func mergingBuiltins(_ saved: [AgentConfig]) -> [AgentConfig] {
        saved + builtins.filter { b in !saved.contains { $0.id == b.id } }
    }

    /// The command for a new session. Agents get resource names only, never secrets.
    /// `sessionID` names a new Claude Code conversation, or with `resume` continues one.
    /// `mcp`: the brix-mcp path, given while Brix's MCP server is on, so the agent
    /// gets Brix's tools without the user adding the server to it.
    func launchCommand(resourceNames: [String], sessionID: String? = nil, resume: Bool = false, databases: Bool = false, mcp: String? = nil) -> String {
        var base = command.trimmingCharacters(in: .whitespaces).isEmpty ? binary : command
        if let mcp { base += Self.mcpFlag(binary, mcp) }
        var out = base
        if resume, let id = sessionID, Self.isSafeID(id) {
            switch binary {
            // Claude keeps the linked-resources note below on a resume too.
            case "claude": out += " --resume " + id
            case "codex": return base + " resume " + id
            default: break
            }
        } else if binary == "claude", let id = sessionID, Self.isSafeID(id) {
            out += " --session-id " + id
        }
        guard acceptsSystemPrompt, !resourceNames.isEmpty else { return out }
        var note = "This project is managed in Brix. Linked resources (names only, no credentials): " + resourceNames.map(Self.promptSafe).joined(separator: ", ") + "."
        if databases {
            note += " To use its databases run `brix-db list`, `brix-db schema <name>` and `brix-db query <name> \"<sql>\"`; Brix applies each database's access rules and never gives you its password."
        }
        return out + " --append-system-prompt " + ProcessRunner.shellQuote(note)
    }

    /// Adds Brix's MCP server for this run only (nothing is written to the agent's
    /// own settings). Agents without a known flag get nothing.
    static func mcpFlag(_ binary: String, _ bridge: String) -> String {
        switch binary {
        case "claude":
            guard let json = BrixMCPServer.json(["mcpServers": ["brix": ["command": bridge]]]) else { return "" }
            return " --mcp-config " + ProcessRunner.shellQuote(String(decoding: json, as: UTF8.self))
        case "codex":
            let toml = bridge.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return " -c " + ProcessRunner.shellQuote("mcp_servers.brix.command=\"\(toml)\"")
        default: return ""
        }
    }

    /// Session ids go into a shell command line, so only UUID-like ids are used.
    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// A resource name as it goes into the system prompt: names can come from a
    /// cloned repo's brix.json, so line breaks and control characters become
    /// spaces and a long one is cut, leaving no room to smuggle in instructions.
    static func promptSafe(_ name: String) -> String {
        let flat = String(String.UnicodeScalarView(name.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0 }))
        let trimmed = flat.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 64 ? String(trimmed.prefix(64)) + "…" : trimmed
    }
}

extension AgentConfig {
    /// One agent saved with fewer fields still loads, with defaults for the rest.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? id
        command = (try? c.decodeIfPresent(String.self, forKey: .command)) ?? id
        installCommand = (try? c.decodeIfPresent(String.self, forKey: .installCommand)) ?? ""
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        showUsage = (try? c.decodeIfPresent(Bool.self, forKey: .showUsage)) ?? false
        iconPath = (try? c.decodeIfPresent(String.self, forKey: .iconPath)) ?? ""
    }
}

/// One rate-limit window, e.g. "5h 12%".
struct UsageWindow: Hashable {
    var label: String
    var percent: Double
    var resetsAt: Date?
}

/// Reads plan usage the agent CLIs already write to disk. Nothing is sent anywhere.
enum AgentUsageReader {
    static func read(_ agent: AgentConfig, home: String = NSHomeDirectory()) -> [UsageWindow] {
        switch agent.binary {
        case "claude": claude(home: home)
        case "codex": codex(home: home)
        default: []
        }
    }

    /// Claude Code passes rate limits to its status line; a status line script can
    /// cache them in ~/.claude/state/rate-limits.json, which is what this reads.
    static func claude(home: String) -> [UsageWindow] {
        let url = URL(fileURLWithPath: home + "/.claude/state/rate-limits.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return [("five_hour", "5h", 5 * 3600.0), ("seven_day", "7d", 7 * 86_400.0)].compactMap { key, label, length in
            guard let w = obj[key] as? [String: Any], let pct = (w["used_percentage"] as? NSNumber)?.doubleValue else { return nil }
            return window(label, pct, w["resets_at"], length: length)
        }
    }

    /// Codex logs `rate_limits` in its session files; the newest one wins.
    static func codex(home: String) -> [UsageWindow] {
        let root = URL(fileURLWithPath: home + "/.codex/sessions")
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        let cutoff = Date().addingTimeInterval(-8 * 86_400)
        var files: [(URL, Date)] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if d > cutoff { files.append((url, d)) }
        }
        for (url, _) in files.sorted(by: { $0.1 > $1.1 }).prefix(10) {
            if let w = codexLimits(in: url), !w.isEmpty { return w }
        }
        return []
    }

    static func codexLimits(in url: URL) -> [UsageWindow]? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 512_000 ? size - 512_000 : 0)
        guard let data = try? h.readToEnd() else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
        for line in lines where line.contains("\"rate_limits\":{") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let limits = (obj["payload"] as? [String: Any])?["rate_limits"] as? [String: Any] else { continue }
            return parseCodex(limits)
        }
        return nil
    }

    static func parseCodex(_ limits: [String: Any]) -> [UsageWindow] {
        ["primary", "secondary"].compactMap { key in
            guard let w = limits[key] as? [String: Any], let pct = (w["used_percent"] as? NSNumber)?.doubleValue else { return nil }
            let minutes = (w["window_minutes"] as? NSNumber)?.intValue ?? 0
            let label = minutes >= 1440 ? "\(minutes / 1440)d" : "\(max(minutes / 60, 1))h"
            return window(label, pct, w["resets_at"], length: Double(minutes) * 60)
        }
    }

    /// nil when the window reset more than a whole window ago with no newer figure: the
    /// plan has no such window (some have no 5h limit) or the agent stopped reporting it.
    private static func window(_ label: String, _ pct: Double, _ resets: Any?, length: TimeInterval) -> UsageWindow? {
        let date = (resets as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        if let date, length > 0, date.addingTimeInterval(length) < Date() { return nil }
        // A window that has already reset starts again from zero.
        let used = date.map { $0 < Date() } == true ? 0 : pct
        return UsageWindow(label: label, percent: used, resetsAt: date)
    }
}
