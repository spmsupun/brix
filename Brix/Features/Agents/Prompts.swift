import SwiftUI

/// Saved prompts, in the chat box and the project's ask box.
struct PromptMenu: View {
    @Environment(AppStore.self) private var store
    let draft: String
    let use: (String) -> Void

    var body: some View {
        MenuButton(items: items) {
            Image(systemName: "bookmark").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text3).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .help("Saved prompts").accessibilityLabel("Saved prompts")
    }

    private func items() -> [MenuSpec] {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = store.library.prompts.map { p in MenuSpec(title: p.name) { use(p.text) } }
        if out.isEmpty { out = [MenuSpec(title: "No saved prompts yet", enabled: false) {}] }
        out.append(.separator)
        if !text.isEmpty { out.append(MenuSpec(title: "Save This Prompt…") { store.sheet = .prompts(text) }) }
        out.append(MenuSpec(title: "Edit Saved Prompts…") { store.sheet = .prompts(nil) })
        return out
    }
}

struct PromptsSheet: View {
    @Environment(AppStore.self) private var store
    let start: String?
    @State private var id: String?
    @State private var name = ""
    @State private var text = ""
    @FocusState private var naming: Bool

    private var changed: Bool {
        guard let p = store.library.prompts.first(where: { $0.id == id }) else { return !name.isEmpty || !text.isEmpty }
        return p.name != name || p.text != text
    }
    private var ready: Bool { ![name, text].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Saved prompts").font(Typo.ui(16, .bold)).foregroundStyle(Theme.text)
                Text("Kept for every project. Use them from the bookmark button in a chat, or from ⌘K.").font(Typo.ui(12)).foregroundStyle(Theme.text3)
            }
            HStack(alignment: .top, spacing: 14) {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(store.library.prompts) { p in
                            Button { show(p) } label: {
                                Text(p.name).font(Typo.row).foregroundStyle(Theme.text).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).frame(height: 28).background(RoundedRectangle(cornerRadius: 6).fill(p.id == id ? Color.white(0.08) : .clear)).contentShape(Rectangle())
                            }
                            .buttonStyle(.hand)
                        }
                        Button { show(nil) } label: {
                            Label("New Prompt", systemImage: "plus").font(Typo.row).foregroundStyle(Theme.text2).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).frame(height: 28).background(RoundedRectangle(cornerRadius: 6).fill(id == nil ? Color.white(0.08) : .clear)).contentShape(Rectangle())
                        }
                        .buttonStyle(.hand)
                    }
                }
                .frame(width: 180)
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Name, e.g. Review my changes", text: $name).textFieldStyle(.plain).font(Typo.ui(13)).focused($naming)
                        .padding(.horizontal, 10).frame(height: 32).background(RoundedRectangle(cornerRadius: 7).fill(Theme.input))
                    TextEditor(text: $text).noWritingTools().font(Typo.ui(13)).scrollContentBackground(.hidden).padding(6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.input)).accessibilityLabel("Prompt")
                }
            }
            .frame(height: 280)
            HStack(spacing: 8) {
                if let id, let p = store.library.prompts.first(where: { $0.id == id }) {
                    SubtleButton(title: "Delete") {
                        store.library.prompts.removeAll { $0.id == id }
                        show(nil)
                        store.toast(.info, "Deleted “\(p.name)”")
                    }
                }
                Spacer()
                SubtleButton(title: changed ? "Cancel" : "Done") { store.sheet = nil }.keyboardShortcut(.cancelAction)
                AccentButton(title: "Save", action: save).keyboardShortcut("s").disabled(!ready || !changed)
            }
        }
        .padding(22).frame(width: 640).background(Theme.sheet)
        .onAppear { if let start { text = start } else { show(store.library.prompts.first) }; naming = id == nil }
    }

    private func show(_ p: SavedPrompt?) {
        // Moving on keeps what was typed.
        if changed, ready { save() }
        (id, name, text) = (p?.id, p?.name ?? "", p?.text ?? "")
        if p == nil { naming = true }
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = store.library.prompts.firstIndex(where: { $0.id == id }) { (store.library.prompts[i].name, store.library.prompts[i].text) = (n, text) } else {
            let p = SavedPrompt(name: n, text: text)
            store.library.prompts.append(p)
            id = p.id
        }
        name = n
    }
}

@MainActor
extension AppStore {
    /// Puts a prompt in the agent session in front, ready to send.
    func usePrompt(_ p: SavedPrompt) {
        guard let s = focusedSessionID.flatMap(session), s.kind == .agent, s.isLive else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(p.text, forType: .string)
            toast(.info, "Copied “\(p.name)”", detail: "No agent session is in front, so it's on the clipboard.")
            return
        }
        if let chat = ClaudeChatRegistry.shared.chat(s.id) { chat.prefill = (p.text, []) } else {
            // A paste, so its line breaks don't send it early.
            TerminalRegistry.shared.type(s.id, text: "\u{1B}[200~\(p.text)\u{1B}[201~", first: true)
            TerminalRegistry.shared.focus(s.id)
        }
    }
}
