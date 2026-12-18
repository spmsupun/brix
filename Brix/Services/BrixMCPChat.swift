import Foundation

/// MCP tools for Claude chat sessions (Claude Code shown as a chat in Brix) and
/// a workspace's panes. A chat's permission prompts are never answered over MCP:
/// that stays the user's.
@MainActor
extension MCPTools {
    static let chatTools: [MCPTool] = [
        MCPTool(name: "chat_session", summary: "A Claude chat session in Brix: status (model, effort, permission mode, context use), set_model, set_effort, set_mode (default, acceptEdits, plan, auto; anything looser than default asks), compact, export (the conversation as text).",
                params: [MCPParam(name: "session", about: "Session id or title"), MCPParam(name: "action", about: "status, set_model, set_effort, set_mode, compact, export"),
                         MCPParam(name: "value", about: "For set_model, set_effort and set_mode", required: false)]) { s, a in
            let x = try session(s, a)
            guard let chat = ClaudeChatRegistry.shared.chat(x.id) else { throw MCPError("\(s.displayTitle(x)) isn't a Claude chat session (it's a terminal: use send_to_session).") }
            let (lvl, sc) = level(s, session: x)
            let action = try a.need("action").lowercased()
            switch action {
            case "status":
                try check(lvl, .read, scope: sc)
                await chat.refreshContext()
                let c = chat.context.map { "context \($0.percent)% (\($0.used) of \($0.max) tokens)" } ?? "context unknown"
                return "model \(chat.model.ifEmpty("default")) · effort \(chat.effort.ifEmpty("default")) · mode \(chat.permissionMode.ifEmpty("default")) · \(c)"
            case "set_model", "set_effort":
                let v = try a.need("value")
                if action == "set_model", !chat.models.isEmpty, !chat.models.contains(where: { $0.value == v }) {
                    throw MCPError("Models: \(chat.models.map(\.value).joined(separator: ", ")).")
                }
                if action == "set_effort", !["low", "medium", "high", "xhigh", "max", "auto"].contains(v) { throw MCPError("Effort is low, medium, high, xhigh, max or auto.") }
                try await gate(s, lvl, .act, scope: sc, "\(action == "set_model" ? "switch the model" : "set the effort") to \(short(v)) in \(short(s.displayTitle(x)))")
                if action == "set_model" { chat.setModel(v) } else { chat.setEffort(v) }
                return "Done."
            case "set_mode":
                let v = try a.need("value")
                guard ClaudeChat.modes.contains(where: { $0.id == v }) else { throw MCPError("mode is \(ClaudeChat.modes.map(\.id).joined(separator: ", ")).") }
                // Fewer prompts is less oversight: the user decides.
                try await gate(s, lvl, ["default", "plan"].contains(v) ? .act : .destroy, scope: sc, "switch \(short(s.displayTitle(x))) to \(v) mode")
                chat.setMode(v)
                return "Mode is \(v) now."
            case "compact":
                try await gate(s, lvl, .act, scope: sc, "compact \(short(s.displayTitle(x)))'s conversation")
                chat.compact()
                return "Compacting."
            case "export":
                try check(lvl, .read, scope: sc)
                guard let e = await chat.export() else { throw MCPError("Nothing to export yet.") }
                return clip(e.text, 200_000)
            default: throw MCPError("Unknown action.")
            }
        },
        MCPTool(name: "panes", summary: "A project workspace's tiled panes: split_right, split_down, close (the focused pane), maximize (toggle), agent_grid (arrange agent sessions in a grid).",
                params: [MCPParam(name: "project", about: "Project name or id"), MCPParam(name: "action", about: "split_right, split_down, close, maximize, agent_grid")]) { s, a in
            let p = try project(s, a)
            let action = try a.need("action").lowercased()
            // Closing a pane ends the sessions in it.
            try await gate(s, general(s), action == "close" ? .destroy : .act, scope: generalScope, "\(action.replacingOccurrences(of: "_", with: " ")) in \(short(p.name))")
            s.openProject(p.id)
            let ws = s.workspace(for: p.id)
            switch action {
            case "split_right": ws.splitActivePane(vertical: false)
            case "split_down": ws.splitActivePane(vertical: true)
            case "close": ws.closeFocusedPane()
            case "maximize": ws.toggleMaximizePane()
            case "agent_grid": ws.arrangeAgentGrid()
            default: throw MCPError("Unknown action.")
            }
            return "Done."
        },
    ]
}
