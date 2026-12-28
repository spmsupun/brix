import SwiftUI
import AppKit

/// Menu commands whose keys can be changed in Settings › Shortcuts. Keys are written the
/// way they're shown: "⇧⌘F". Go (⌘1…) and layout (⌃⌘1…) numbers stay as they are.
enum Keys {
    struct Command: Identifiable { let id: String, title: String, keys: String }

    static let groups: [(String, [Command])] = [
        ("Projects and sessions", [
            .init(id: "newTerminal", title: "New Terminal", keys: "⌘T"), .init(id: "newAgent", title: "New Agent Session", keys: "⌥⌘T"),
            .init(id: "nextWaiting", title: "Next Waiting Agent", keys: "⌘J"),
            .init(id: "newProject", title: "New Project", keys: "⇧⌘N"), .init(id: "openProject", title: "Open Project", keys: "⌘O"),
            .init(id: "previousProject", title: "Previous Project", keys: "⇧⌘["), .init(id: "nextProject", title: "Next Project", keys: "⇧⌘]"),
            .init(id: "connectServer", title: "Connect to Server", keys: "⇧⌘S"),
        ]),
        ("Files and search", [
            .init(id: "palette", title: "Command Palette", keys: "⌘K"), .init(id: "goToFile", title: "Go to File", keys: "⌘P"),
            .init(id: "find", title: "Find", keys: "⌘F"), .init(id: "findNext", title: "Find Next", keys: "⌘G"), .init(id: "findPrevious", title: "Find Previous", keys: "⇧⌘G"),
            .init(id: "findInProject", title: "Find in Project", keys: "⇧⌘F"),
            .init(id: "save", title: "Save", keys: "⌘S"), .init(id: "saveAll", title: "Save All", keys: "⌥⌘S"),
            .init(id: "back", title: "Back", keys: "⌘["), .init(id: "forward", title: "Forward", keys: "⌘]"),
        ]),
        ("Panels", [
            .init(id: "sidebar", title: "Toggle Sidebar", keys: "⌃⌘S"), .init(id: "inspector", title: "Toggle Inspector", keys: "⌥⌘0"),
            .init(id: "explorer", title: "Explorer", keys: "⌥⌘E"), .init(id: "sourceControl", title: "Source Control", keys: "⌥⌘G"),
            .init(id: "terminal", title: "Terminal", keys: "⌥⌘J"), .init(id: "inspectorPanel", title: "Inspector Panel", keys: "⌥⌘I"),
            .init(id: "connections", title: "Connections", keys: "⌥⌘L"),
            .init(id: "panelLeft", title: "Move Panel Left", keys: "⌃⌥←"), .init(id: "panelRight", title: "Move Panel Right", keys: "⌃⌥→"),
            .init(id: "panelBottom", title: "Move Panel to Bottom", keys: "⌃⌥↓"), .init(id: "panelFloat", title: "Float Panel", keys: "⌃⌥F"),
        ]),
        ("Tabs and panes", [
            .init(id: "reopenTab", title: "Reopen Closed Tab", keys: "⇧⌘T"), .init(id: "closeTab", title: "Close Tab", keys: "⌘W"),
            .init(id: "nextTab", title: "Next Tab", keys: "⌃⇥"), .init(id: "previousTab", title: "Previous Tab", keys: "⌃⇧⇥"),
            .init(id: "splitRight", title: "Split Right", keys: "⌘D"), .init(id: "splitDown", title: "Split Down", keys: "⇧⌘D"),
            .init(id: "tabToPane", title: "Move Tab to New Pane", keys: "⌃⌥⌘→"), .init(id: "equalize", title: "Equalize Sizes", keys: "⌃⌘="),
            .init(id: "maximize", title: "Maximize Pane", keys: "⇧⌘↩"), .init(id: "closePane", title: "Close Pane", keys: "⌥⌘W"),
            .init(id: "focusLeft", title: "Focus Pane Left", keys: "⌥⌘←"), .init(id: "focusRight", title: "Focus Pane Right", keys: "⌥⌘→"),
            .init(id: "focusUp", title: "Focus Pane Above", keys: "⌥⌘↑"), .init(id: "focusDown", title: "Focus Pane Below", keys: "⌥⌘↓"),
            .init(id: "tabLeft", title: "Move Tab Left", keys: "⌃⇧←"), .init(id: "tabRight", title: "Move Tab Right", keys: "⌃⇧→"),
            .init(id: "tabUp", title: "Move Tab Up", keys: "⌃⇧↑"), .init(id: "tabDown", title: "Move Tab Down", keys: "⌃⇧↓"),
        ]),
    ]
    static let all = groups.flatMap(\.1)

    /// The user's own keys by command id; "" means none.
    private static var changed: [String: String] { UIScale.shared.keys }

    static func keys(_ id: String) -> String { changed[id] ?? all.first { $0.id == id }?.keys ?? "" }
    static func shortcut(_ id: String) -> KeyboardShortcut? { parse(keys(id)) }

    /// A key label written in the interface, as it is now if its command was changed.
    static func shown(_ label: String) -> String {
        guard !changed.isEmpty, let c = all.first(where: { $0.keys == label }), let now = changed[c.id] else { return label }
        return now
    }

    private static let mods: [(Character, SwiftUI.EventModifiers, NSEvent.ModifierFlags)] = [("⌃", .control, .control), ("⌥", .option, .option), ("⇧", .shift, .shift), ("⌘", .command, .command)]
    private static let special: [(Character, KeyEquivalent, UInt16)] = [("←", .leftArrow, 123), ("→", .rightArrow, 124), ("↓", .downArrow, 125), ("↑", .upArrow, 126), ("↩", .return, 36), ("⇥", .tab, 48), ("␣", .space, 49)]

    static func parse(_ s: String) -> KeyboardShortcut? {
        var m: SwiftUI.EventModifiers = [], rest = Substring(s)
        while let c = rest.first, let k = mods.first(where: { $0.0 == c }) { m.insert(k.1); rest = rest.dropFirst() }
        guard rest.count == 1, let c = rest.first else { return nil }
        return KeyboardShortcut(special.first { $0.0 == c }?.1 ?? KeyEquivalent(Character(c.lowercased())), modifiers: m)
    }

    /// "⇧⌘F" for a key press; nil for keys that can't be a shortcut.
    static func label(_ e: NSEvent) -> String? {
        let key: String
        if let s = special.first(where: { $0.2 == e.keyCode }) { key = String(s.0) } else {
            guard let c = e.characters(byApplyingModifiers: [])?.uppercased(), c.count == 1, let u = c.unicodeScalars.first, u.value > 32, u.value != 127, !(0xF700...0xF8FF).contains(u.value) else { return nil }
            key = c
        }
        return String(mods.filter { e.modifierFlags.contains($0.2) }.map(\.0)) + key
    }

    /// Why a command can't have these keys; nil when it can.
    static func problem(_ keys: String, for id: String) -> String? {
        let m = Set(keys.dropLast())
        guard m.contains("⌘") || (m.contains("⌃") && (m.count > 1 || keys.last == "⇥")) else { return "Use ⌘, or ⌃ with ⌥ or ⇧: anything else belongs to what you type." }
        if ["⌘Q", "⌘H", "⌥⌘H", "⌘M", "⌘,", "⌘C", "⌘V", "⌘X", "⌘A", "⌘Z", "⇧⌘Z", "⌘`", "⌘␣"].contains(keys) { return "macOS uses \(keys)." }
        if let last = keys.last, last.isNumber, m == ["⌘"] || m == ["⌃", "⌘"] { return "\(keys) switches pages or layouts." }
        if let other = all.first(where: { $0.id != id && self.keys($0.id) == keys }) { return "\(keys) is \(other.title). Change that one first." }
        return nil
    }
}

extension View {
    /// The command's keys, as set in Settings › Shortcuts.
    func keys(_ id: String) -> some View { keyboardShortcut(Keys.shortcut(id)) }
}

/// Settings › Shortcuts.
struct ShortcutSettings: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accent) private var accent
    @State private var recording: String?
    @State private var problem: String?
    @State private var monitor: Any?
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(problem ?? (recording == nil ? "Click a shortcut, then press the new keys. Delete removes it, Esc cancels." : "Press the new keys…"))
                    .font(Typo.ui(12)).foregroundStyle(problem == nil ? Theme.text3 : Theme.amber).lineLimit(1)
                Spacer(minLength: 0)
                BXTextField(label: "", text: $query, placeholder: "Search").frame(width: 170)
                SubtleButton(title: "Reset All", height: 26) { store.settings.shortcuts = [:]; stop() }.disabled(store.settings.shortcuts.isEmpty)
            }
            .padding(.horizontal, 16).frame(height: 48).hairlineBottom()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Keys.groups, id: \.0) { name, commands in
                        let shown = commands.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || Keys.keys($0.id).contains(query) }
                        if !shown.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(name).font(Typo.ui(11, .semibold)).foregroundStyle(Theme.text3).padding(.bottom, 6)
                                ForEach(shown) { row($0) }
                            }
                        }
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onDisappear(perform: stop)
    }

    private func row(_ c: Keys.Command) -> some View {
        let keys = Keys.keys(c.id), on = recording == c.id
        return HStack(spacing: 8) {
            Text(c.title).font(Typo.row).foregroundStyle(Theme.text)
            Spacer(minLength: 0)
            if store.settings.shortcuts[c.id] != nil {
                IconButton(symbol: "arrow.uturn.backward", label: "Back to \(c.keys)", size: 22, iconSize: 10) {
                    if let p = Keys.problem(c.keys, for: c.id), p.contains("Change that one first") { problem = p } else { store.settings.shortcuts[c.id] = nil; stop() }
                }
            }
            Button { on ? stop() : record(c.id) } label: {
                Text(on ? "Press keys" : keys.isEmpty ? "None" : keys).font(Typo.ui(12, .medium)).foregroundStyle(on ? accent : keys.isEmpty ? Theme.text3 : Theme.text)
                    .frame(minWidth: 86).frame(height: 24).background(RoundedRectangle(cornerRadius: 6).fill(Theme.input))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? accent : Theme.controlStroke))
            }
            .buttonStyle(.hand).accessibilityLabel("\(c.title): \(keys.isEmpty ? "no shortcut" : keys)")
        }
        .frame(height: 34).hairlineBottom(Color.white(0.04))
    }

    private func record(_ id: String) {
        stop()
        recording = id
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { stop(); return nil }
            if e.keyCode == 51, e.modifierFlags.intersection([.command, .control, .option]).isEmpty { set(id, ""); return nil }
            guard let k = Keys.label(e) else { return nil }
            if let p = Keys.problem(k, for: id) { problem = p } else { set(id, k) }
            return nil
        }
    }

    private func set(_ id: String, _ keys: String) {
        store.settings.shortcuts[id] = Keys.all.first { $0.id == id }?.keys == keys ? nil : keys
        stop()
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        (monitor, recording, problem) = (nil, nil, nil)
    }
}
