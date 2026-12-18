import SwiftUI

/// Settings › MCP Server: Brix's MCP server, how to connect an AI app, and what
/// AI apps may do in each environment.
struct MCPSettingsView: View {
    @Environment(AppStore.self) private var store

    private var bridge: String { BrixMCPServer.bridge.path }

    var body: some View {
        @Bindable var store = store
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                card {
                    Toggle(isOn: $store.settings.mcp.enabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Brix MCP Server").font(Typo.ui(14, .semibold)).foregroundStyle(Theme.text)
                            Text(store.settings.mcp.enabled ? "On: AI apps you add it to can manage Brix. Only apps on this Mac, signed in as you, can reach it." : "Off. Turn on to let AI apps (Claude Code, Codex, Claude Desktop, Cursor...) manage your projects, sessions, servers, databases and Docker in Brix.")
                                .font(Typo.ui(12)).foregroundStyle(store.settings.mcp.enabled ? Theme.green : Theme.text3)
                        }
                    }
                    .toggleStyle(.bx)
                    Text("MCP (Model Context Protocol) is how AI apps use tools. Brix runs a local MCP server; you add it to your AI app once, then ask the AI things like “open a terminal in atlas-web and run the tests” or “show the health of my dev server”.")
                        .font(Typo.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
                card {
                    Text("Add it to your AI app as an MCP server").font(Typo.ui(13, .semibold)).foregroundStyle(Theme.text)
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(Theme.green)
                        Text("Claude Code and Codex sessions you start in Brix get it automatically while it's on: nothing to add. Sessions already open get it when restarted. The steps below are for AI apps outside Brix.")
                            .font(Typo.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                    }
                    if !store.settings.mcp.enabled {
                        Text("Turn on Brix MCP Server above first: it installs the brix-mcp command these use.")
                            .font(Typo.ui(12)).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                    }
                    command("Claude Code: run in Terminal", "claude mcp add brix -s user -- \"\(bridge)\"")
                    command("Codex: run in Terminal", "codex mcp add brix -- \"\(bridge)\"")
                    command("Claude Desktop: add to ~/Library/Application Support/Claude/claude_desktop_config.json, then quit and reopen Claude",
                            "{ \"mcpServers\": { \"brix\": { \"command\": \"\(bridge)\" } } }")
                    command("Cursor and other MCP apps: a local (stdio) server with this command, no arguments", bridge)
                    HStack(spacing: 10) {
                        Text("Brix must be open for the AI app to reach it. After adding, restart the AI app and check it lists “brix” (in Claude Code: /mcp).")
                            .font(Typo.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        SubtleButton(title: "Reset Key", height: 24) { BrixMCPServer.shared.resetKey() }
                            .disabled(!store.settings.mcp.enabled)
                            .help("Make a new access key. Apps using brix-mcp keep working; anything that copied the old key is cut off.")
                    }
                }
                card {
                    Toggle(isOn: $store.settings.claudeIDE) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Brix as Claude Code's IDE").font(Typo.ui(13, .semibold)).foregroundStyle(Theme.text)
                            Text(BrixIDEServer.shared.connected > 0 ? "\(BrixIDEServer.shared.connected) Claude Code session\(BrixIDEServer.shared.connected == 1 ? "" : "s") connected"
                                 : "Like /ide with VS Code: Claude's edits open here as diffs to Accept or Reject, and Claude sees the lines you select in Brix's editor.")
                                .font(Typo.ui(12)).foregroundStyle(BrixIDEServer.shared.connected > 0 ? Theme.green : Theme.text3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.bx)
                    Text("Claude Code started in a Brix terminal connects on its own; one started elsewhere connects with /ide (pick Brix) from a project folder. ⌥⌘K in the editor sends the selected lines to Claude. Separate from the MCP server above: this needs no setup.")
                        .font(Typo.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
                card {
                    Text("What AI apps may do").font(Typo.ui(13, .semibold)).foregroundStyle(Theme.text)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Projects, sessions, agents and Git").font(Typo.ui(12.5, .medium)).foregroundStyle(Theme.text)
                            Text("Includes local terminals, so it can run any command on this Mac").font(Typo.ui(11.5)).foregroundStyle(Theme.amber)
                        }
                        Spacer(minLength: 8)
                        picker("Projects, sessions, agents and Git", $store.settings.mcp.general)
                    }
                    Divider().overlay(Theme.border)
                    HStack(spacing: 12) {
                        Text("Environment").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Servers and containers").frame(width: 150, alignment: .leading)
                        Text("Databases").frame(width: 150, alignment: .leading)
                    }
                    .font(Typo.ui(11.5, .medium)).foregroundStyle(Theme.text3)
                    ForEach(EnvTag.allCases) { t in
                        HStack(spacing: 12) {
                            HStack(spacing: 6) {
                                Circle().fill(t.color).frame(width: 7, height: 7)
                                Text(t.name).font(Typo.ui(12.5, .medium)).foregroundStyle(Theme.text)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            picker("\(t.name) servers", binding(.servers, t)).frame(width: 150, alignment: .leading)
                            picker("\(t.name) databases", binding(.databases, t)).frame(width: 150, alignment: .leading)
                        }
                    }
                    if !store.settings.mcp.alwaysAllowed.isEmpty {
                        Divider().overlay(Theme.border)
                        HStack {
                            Text("Always allowed").font(Typo.ui(12.5, .medium)).foregroundStyle(Theme.text)
                            Spacer()
                            SubtleButton(title: "Forget All", height: 24) { store.settings.mcp.alwaysAllowed = [:] }
                        }
                        ForEach(store.settings.mcp.alwaysAllowed.sorted { $0.value < $1.value }, id: \.key) { k, label in
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle").font(.system(size: 11)).foregroundStyle(Theme.green)
                                Text(label).font(Typo.ui(12)).foregroundStyle(Theme.body).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                IconButton(symbol: "xmark", label: "Forget \(label)", size: 20, iconSize: 9) { store.settings.mcp.alwaysAllowed[k] = nil }
                            }
                        }
                        Text("Picked with Always Allow on a prompt. These run without asking (with a notice), as long as their area isn't Off or Read only.")
                            .font(Typo.ui(11.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Servers and databases are Off until you choose: AI apps don't see them at all. Read only lets them look. Ask me shows each action in Brix for you to allow once, with everything it will run. Removing anything, closing busy sessions, discarding changes, compose down and unlocking a database always ask. Each database's own Agent access setting applies too. Actions that run without asking show a notice.")
                        .font(Typo.ui(12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
        }
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
    }

    private func command(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Typo.ui(11.5, .medium)).foregroundStyle(Theme.text2)
            HStack(spacing: 8) {
                Text(text).font(Typo.mono(11.5)).foregroundStyle(Theme.text).textSelection(.enabled)
                    .lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                SubtleButton(title: "Copy", height: 24) { store.copyToPasteboard(text, label: "\(title) command") }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white(0.04)))
        }
    }

    private func binding(_ area: MCPArea, _ t: EnvTag) -> Binding<MCPAccess> {
        Binding(get: { store.settings.mcp.access(area, t) }, set: { store.settings.mcp.set(area, t, $0) })
    }

    private func picker(_ label: String, _ value: Binding<MCPAccess>) -> some View {
        Picker(label, selection: value) {
            ForEach(MCPAccess.allCases) { Text($0.label).tag($0) }
        }
        .labelsHidden().frame(width: 130)
    }
}
