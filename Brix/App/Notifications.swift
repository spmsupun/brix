import Foundation
@preconcurrency import UserNotifications
import AppKit

/// What a notification lets you do without opening Brix.
enum NoticeAnswer: Equatable {
    case none
    /// Allow or Deny the request named by `key`.
    case permission(key: String)
    /// Type the agent's next message.
    case reply
}

/// macOS notifications for agent sessions that finish or need input.
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()
    weak var store: AppStore?
    private var center: UNUserNotificationCenter? {
        // UNUserNotificationCenter crashes when the process has no bundle (unit tests).
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    /// `store` is set at launch, so clicking a notification from an earlier run opens its session.
    func install(store: AppStore? = nil) {
        if let store { self.store = store }
        center?.delegate = self
        let allow = UNNotificationAction(identifier: "allow", title: "Allow", options: .authenticationRequired)
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: .destructive)
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: .authenticationRequired, textInputButtonTitle: "Send", textInputPlaceholder: "Next message")
        center?.setNotificationCategories([
            UNNotificationCategory(identifier: "permission", actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: "reply", actions: [reply], intentIdentifiers: []),
        ])
    }

    /// Allow is only offered when the notification has room for the whole request.
    static func fits(_ text: String) -> Bool { text.count <= 300 && text.filter { $0 == "\n" }.count < 8 }

    /// Asks for permission on first use only.
    @MainActor
    func notify(title: String, body: String, sessionID: String, answer: NoticeAnswer = .none, sound: Bool, store: AppStore) {
        self.store = store
        // You're already looking at this session: nothing to tell you.
        if store.isWatching(sessionID) { PerfMonitor.shared.note("notify skipped, watching \(sessionID)"); return }
        // Kept in the notification list, so a missed one can be read later.
        store.recordNotice(title: title, body: body.components(separatedBy: "\n").first ?? body, session: sessionID)
        // The in-app notice and sound never depend on macOS notifications.
        store.toast(.info, title, detail: body.components(separatedBy: "\n").first, session: sessionID)
        if sound { Self.chime(store.settings) }
        guard let center else { return }
        let send = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.userInfo = ["session": sessionID]
            switch answer {
            case .permission(let key) where Self.fits(body):
                content.categoryIdentifier = "permission"
                content.userInfo["ask"] = key
            case .reply: content.categoryIdentifier = "reply"
            default: break
            }
            // No macOS sound: Brix plays its own below, so there's one sound even
            // when macOS has Brix's banners or sounds turned off.
            // One per session: a newer one replaces the session's last in Notification Center.
            center.add(UNNotificationRequest(identifier: sessionID, content: content, trigger: nil)) { error in
                PerfMonitor.shared.note("notify sent \(sessionID) sound=\(sound) error=\(error?.localizedDescription ?? "none")")
                if let error {
                    Task { @MainActor in store.toast(.error, "Notification failed", detail: error.localizedDescription) }
                }
            }
        }
        // Asked per app, not per library: a new build (Brix Dev, a signed
        // release) starts with no permission even when the library was asked.
        center.getNotificationSettings { settings in
            PerfMonitor.shared.note("notify settings \(Self.describe(settings))")
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in if granted { send() } }
            case .denied:
                Task { @MainActor in
                    guard !store.library.notificationsAsked else { return }
                    store.library.notificationsAsked = true
                    store.toast(.info, "Notifications are off for Brix", detail: "Turn them on in System Settings > Notifications > Brix to hear when agents finish.")
                }
            default:
                send()
            }
        }
    }

    /// Brix's own sound for a finished or waiting agent. A system sound, played by
    /// Brix itself, so it doesn't depend on macOS notification settings.
    @MainActor
    static func chime(_ settings: AppSettings) {
        // A copy: playing a shared named sound again while it plays does nothing.
        guard let sound = NSSound(named: settings.notifySoundName)?.copy() as? NSSound ?? NSSound(named: "Glass") else { return NSSound.beep() }
        sound.volume = Float(min(max(settings.notifyVolume, 0), 1))
        if !sound.play() { NSSound.beep() }
    }

    /// The sounds macOS ships, for the picker in Settings.
    static let sounds: [String] = {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? []
        let list = names.map { ($0 as NSString).deletingPathExtension }.sorted()
        return list.isEmpty ? ["Glass"] : list
    }()

    /// "allowed, banners on, sound off": what macOS lets Brix do right now.
    static func describe(_ s: UNNotificationSettings) -> String {
        let auth = switch s.authorizationStatus {
        case .authorized, .provisional, .ephemeral: "allowed"
        case .denied: "off"
        default: "not asked yet"
        }
        return "\(auth), banners \(s.alertSetting == .enabled ? "on" : "off"), sound \(s.soundSetting == .enabled ? "on" : "off")"
    }

    /// Settings > Notifications: sends one notification now and says what macOS allows.
    @MainActor
    func test(store: AppStore) {
        guard let center else { return }
        let send = {
            let content = UNMutableNotificationContent()
            content.title = "Brix test notification"
            content.body = "Brix notifications and sounds are working."
            center.add(UNNotificationRequest(identifier: "test-\(UUID().uuidString)", content: content, trigger: nil)) { error in
                if let error { Task { @MainActor in store.toast(.error, "Notification failed", detail: error.localizedDescription) } }
            }
        }
        center.getNotificationSettings { settings in
            let state = Self.describe(settings)
            PerfMonitor.shared.note("notify test, settings \(state)")
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in if granted { send() } }
                return
            }
            send()
            Task { @MainActor in
                if store.settings.notifySound { Self.chime(store.settings) }
                let fix = settings.authorizationStatus == .denied || settings.soundSetting != .enabled
                store.toast(fix ? .error : .info, "macOS: notifications \(state)",
                            detail: fix ? "Turn them on in System Settings > Notifications > \(Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "Brix"). A Focus mode also silences them."
                                        : "No sound? Check Focus (Do Not Disturb) in Control Center.")
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let id = info["session"] as? String, ask = info["ask"] as? String
        let action = response.actionIdentifier, typed = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor in
            if let id, let store = self.store, self.answer(id, action, ask: ask, typed: typed, store: store) { completionHandler(); return }
            AppDelegate.bringToFront()
            if let id { self.store?.reveal(session: id) }
            completionHandler()
        }
    }

    /// Runs a notification's button. False opens the session instead: a plain click,
    /// or an answer that no longer fits what the agent is doing.
    @MainActor
    func answer(_ id: String, _ action: String, ask: String?, typed: String?, store: AppStore) -> Bool {
        switch action {
        case "allow", "deny":
            if let ask, store.answerPermission(id, key: ask, allow: action == "allow") { return true }
            store.toast(.info, "That request is no longer waiting", detail: "Nothing was sent.", session: id)
        case "reply":
            guard let text = typed?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return false }
            // Typed into a terminal that's now showing a choice list, it would pick a choice.
            if let s = store.session(id), s.state == .idle || (s.isChat && s.state != .finished && s.state != .failed) {
                store.sendInput(id, text)
                store.markSeen(id, opened: true)
                return true
            }
            store.copyToPasteboard(text, label: "message")
            store.toast(.info, "Your reply wasn't sent", detail: "The agent isn't at its prompt any more. The text is on the clipboard.", session: id)
        default: break
        }
        return false
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
