import Foundation

/// Brix's own settings over MCP: appearance, layout, terminals, notifications and
/// the default agent. AI control itself (MCP Server, Claude Code IDE) is left out on
/// purpose: an AI app must never raise its own permissions.
@MainActor
extension MCPTools {
    /// One setting: how it reads and how it's set from text.
    struct Setting {
        let key: String
        let about: String
        let get: (AppSettings) -> String
        let set: (inout AppSettings, String) throws -> Void
    }

    static func choice<E: RawRepresentable & CaseIterable>(_ v: String, _: E.Type) throws -> E where E.RawValue == String {
        guard let e = E(rawValue: v) ?? E.allCases.first(where: { $0.rawValue.lowercased() == v.lowercased() }) else {
            throw MCPError("“\(v)” isn't one of: \(E.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        return e
    }

    static func flag(_ v: String) throws -> Bool {
        switch v.lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: throw MCPError("“\(v)” isn't true or false.")
        }
    }

    static func number(_ v: String, _ range: ClosedRange<Double>) throws -> Double {
        guard let n = Double(v), range.contains(n) else { throw MCPError("“\(v)” isn't a number from \(range.lowerBound) to \(range.upperBound).") }
        return n
    }

    static let settings: [Setting] = [
        Setting(key: "accent", about: "Accent colour: \(AccentChoice.allCases.map(\.rawValue).joined(separator: ", "))",
                get: { $0.accent.rawValue }, set: { $0.accent = try choice($1, AccentChoice.self) }),
        Setting(key: "appearance", about: "system, dark or light", get: { $0.appearance.rawValue }, set: { $0.appearance = try choice($1, AppearanceMode.self) }),
        Setting(key: "density", about: "compact, comfortable or large", get: { $0.density.rawValue }, set: { $0.density = try choice($1, Density.self) }),
        Setting(key: "text_size", about: "standard, large or larger", get: { $0.textSize.rawValue }, set: { $0.textSize = try choice($1, TextSize.self) }),
        Setting(key: "spacing", about: "Panel spacing: seamless, islands or airy", get: { $0.spacing.rawValue }, set: { $0.spacing = try choice($1, IslandSpacing.self) }),
        Setting(key: "interface_font", about: "\(UIFontChoice.allCases.map(\.rawValue).joined(separator: ", "))", get: { $0.uiFont.rawValue }, set: { $0.uiFont = try choice($1, UIFontChoice.self) }),
        Setting(key: "code_font", about: "Font family for code, terminals and SQL; empty for SF Mono", get: { $0.codeFont }, set: { $0.codeFont = $1 }),
        Setting(key: "terminal_font_size", about: "9 to 24", get: { "\(Int($0.terminalFontSize))" }, set: { $0.terminalFontSize = CGFloat(try number($1, 9...24)) }),
        Setting(key: "sidebar_position", about: "left or right", get: { $0.sidebarPosition.rawValue }, set: { $0.sidebarPosition = try choice($1, SidebarPosition.self) }),
        Setting(key: "sidebar_style", about: "full or rail", get: { $0.sidebarStyle.rawValue }, set: { $0.sidebarStyle = try choice($1, SidebarStyle.self) }),
        Setting(key: "sidebar_hidden", about: "true or false", get: { "\($0.sidebarHidden)" }, set: { $0.sidebarHidden = try flag($1) }),
        Setting(key: "sidebar_width", about: "200 to 480", get: { "\(Int($0.sidebarWidth))" }, set: { $0.sidebarWidth = CGFloat(try number($1, 200...480)) }),
        Setting(key: "tool_strips", about: "Tool window bars on the workspace edges: true or false", get: { "\($0.showToolStrips)" }, set: { $0.showToolStrips = try flag($1) }),
        Setting(key: "agent_side_panel", about: "Plan and files column beside agent sessions: true or false", get: { "\($0.agentSidePanel)" }, set: { $0.agentSidePanel = try flag($1) }),
        Setting(key: "claude_chat_view", about: "New Claude Code sessions as a chat instead of a terminal: true or false", get: { "\($0.claudeNativeView)" }, set: { $0.claudeNativeView = try flag($1) }),
        Setting(key: "default_agent", about: "Agent id started without asking, or empty to ask every time", get: { $0.defaultAgent ?? "" },
                set: { s, v in
                    guard v.isEmpty || s.agents.contains(where: { $0.id == v }) else { throw MCPError("No agent “\(v)”. Agents: \(s.agents.map(\.id).joined(separator: ", ")).") }
                    s.defaultAgent = v.isEmpty ? nil : v
                }),
        Setting(key: "notify_finished", about: "Notify when an agent finishes: true or false", get: { "\($0.notifyFinished)" }, set: { $0.notifyFinished = try flag($1) }),
        Setting(key: "notify_needs_input", about: "Notify when a session waits for input: true or false", get: { "\($0.notifyNeedsInput)" }, set: { $0.notifyNeedsInput = try flag($1) }),
        Setting(key: "dock_badge", about: "Unread count on the Dock icon: true or false", get: { "\($0.badgeDock)" }, set: { $0.badgeDock = try flag($1) }),
        Setting(key: "notify_sound", about: "Play a sound with notifications: true or false", get: { "\($0.notifySound)" }, set: { $0.notifySound = try flag($1) }),
        Setting(key: "notify_sound_name", about: "One of: \(AgentNotifier.sounds.joined(separator: ", "))", get: { $0.notifySoundName },
                set: { s, v in
                    guard AgentNotifier.sounds.contains(v) else { throw MCPError("No sound “\(v)”.") }
                    s.notifySoundName = v
                }),
        Setting(key: "notify_volume", about: "0.05 to 1", get: { String(format: "%.2f", $0.notifyVolume) }, set: { $0.notifyVolume = try number($1, 0.05...1) }),
    ]

    static let settingsTools: [MCPTool] = [
        MCPTool(name: "get_settings", summary: "Brix's settings and what each can be set to: appearance, accent colour, density, fonts, sidebar, terminals, notifications, default agent.") { s, _ in
            try check(general(s), .read, scope: generalScope)
            return settings.map { "\($0.key) = \($0.get(s.settings))    (\($0.about))" }.joined(separator: "\n")
        },
        MCPTool(name: "update_settings", summary: "Change one or more Brix settings, e.g. accent=cyan, appearance=light. Call get_settings for the keys and allowed values. AI control settings can only be changed by the user.",
                params: [MCPParam(name: "changes", about: "key=value pairs, one per line (or separated by ;)")]) { s, a in
            let pairs = (a.raw["changes"] as? String ?? "").split(whereSeparator: { $0 == "\n" || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !pairs.isEmpty else { throw MCPError("Give changes as key=value.") }
            var next = s.settings
            var done: [String] = []
            for pair in pairs {
                guard let eq = pair.firstIndex(of: "=") else { throw MCPError("“\(pair)” isn't key=value.") }
                let key = pair[..<eq].trimmingCharacters(in: .whitespaces).lowercased(), value = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard let st = settings.first(where: { $0.key == key }) else {
                    if ["mcp", "claude_ide", "claudeide"].contains(where: key.hasPrefix) { throw MCPError("AI control settings can only be changed by the user in Brix.") }
                    throw MCPError("No setting “\(key)”. Call get_settings.")
                }
                try st.set(&next, value)
                done.append("\(key) = \(st.get(next))")
            }
            try await gate(s, general(s), .act, scope: generalScope, "change settings", detail: done.joined(separator: "\n"))
            // Onto the settings as they are now (the user may have changed others meanwhile).
            var now = s.settings
            for pair in pairs {
                let eq = pair.firstIndex(of: "=")!
                let key = pair[..<eq].trimmingCharacters(in: .whitespaces).lowercased(), value = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                try settings.first { $0.key == key }?.set(&now, value)
            }
            now.mcp = s.settings.mcp
            now.claudeIDE = s.settings.claudeIDE
            s.settings = now
            return "Changed:\n" + done.joined(separator: "\n")
        },
    ]
}
