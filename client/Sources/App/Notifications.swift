import Foundation
import UserNotifications

extension Notification.Name {
    /// A notification action was picked; object is ["session": id, "role": raw,
    /// "since": the notified prompt's start, seconds since 1970 as a string].
    static let pitNotificationAnswer = Notification.Name("pitNotificationAnswer")
    /// A notification body was tapped; object is the session id.
    static let pitNotificationOpen = Notification.Name("pitNotificationOpen")
}

/// Local notifications for new waits, with 1 Yes / 2 Always / 3 No actions.
/// Every action needs the device unlocked (authenticationRequired): an
/// answer runs a command on the PC.
final class PitNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PitNotifier()
    static let permissionCategory = "pit.permission"
    static let questionCategory = "pit.question"

    func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let yes = UNNotificationAction(identifier: AnswerRole.yes.rawValue, title: "1 Yes", options: [.authenticationRequired])
        let always = UNNotificationAction(identifier: AnswerRole.always.rawValue, title: "2 Always", options: [.authenticationRequired])
        let no = UNNotificationAction(identifier: AnswerRole.no.rawValue, title: "3 No",
                                      options: [.authenticationRequired, .destructive])
        let open = UNNotificationAction(identifier: "open", title: "Open", options: [.authenticationRequired, .foreground])
        let local = [
            UNNotificationCategory(identifier: Self.permissionCategory, actions: [yes, always, no], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.questionCategory, actions: [open], intentIdentifiers: []),
        ]
        center.setNotificationCategories(Set(local + PushIDs.categories()))
    }

    func requestPermission() {
        #if DEBUG
        // Mock data (`-pitwallMock YES`) has no PC to notify about, and
        // `-pitNoNotifyPrompt YES` keeps screenshots clear: never ask then.
        // Real use asks only here, once a paired PC's Pit Wall attaches.
        if RootView.mockPitWall { return }
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["pitNoNotifyPrompt"] != nil { return }
        #endif
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// Posts one notification per wait; the id is the session, so a newer
    /// wait replaces an older one.
    func post(_ session: AgentSession) {
        guard UserDefaults.standard.object(forKey: "notifyWaits") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        let w = session.waiting
        content.title = session.name
        content.subtitle = w?.kind.phrase ?? "needs you"
        content.body = w?.summary ?? ""
        content.sound = .default
        content.threadIdentifier = "pit.waits"
        content.interruptionLevel = .timeSensitive
        let isPermission = w?.kind != .input && (w?.options.isEmpty != false || w?.option(.yes) != nil)
        content.categoryIdentifier = isPermission ? Self.permissionCategory : Self.questionCategory
        // The prompt this notification is for: an answer from it must not go
        // to a newer prompt in the same session.
        var info: [String: Any] = ["session": session.id]
        if let since = session.waitStart { info["since"] = since.timeIntervalSince1970 }
        content.userInfo = info
        let request = UNNotificationRequest(identifier: "wait.\(session.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func clear(_ sessionId: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["wait.\(sessionId)"])
    }

    /// Answers picked on notifications that could not be sent: the PC was
    /// not connected and the prompt changed (or it took over 30 minutes).
    func postNotSent(_ names: [String]) {
        let content = UNMutableNotificationContent()
        content.title = "Answer not sent"
        content.body = "\(names.joined(separator: ", ")) moved on before the PC was back. Open the app to answer again."
        content.threadIdentifier = "pit.waits"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "notsent.\(UUID().uuidString)",
                                                                     content: content, trigger: nil))
    }

    /// An account switch happened (or failed): the same line as the in-app
    /// banner, for when the app is in the background.
    func postSwitch(_ banner: AccountsBanner) {
        guard UserDefaults.standard.object(forKey: "notifySwitches") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = banner.kind == "switchFailed" ? "Account switch failed" : "Accounts switched"
        content.body = banner.message
        content.threadIdentifier = "pit.accounts"
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "switch.\(banner.provider)",
                                                                     content: content, trigger: nil))
    }

    /// A Yes or No picked on a remote notification did not reach the PC.
    func postAnswerFailed(name: String?, why: String) {
        let content = UNMutableNotificationContent()
        content.title = "Answer not sent"
        content.body = "\(name.map { "\($0): " } ?? "")\(why). Open the app to answer."
        content.threadIdentifier = "cwbr.claude"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "notsent.\(UUID().uuidString)",
                                                                     content: content, trigger: nil))
    }

    // MARK: Delegate

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        // In the app the Thumb Island and the Pit board already show it.
        []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        // A push from the host (or the Mac watchdog): answered or opened here;
        // returning ends the background time iOS gave the app.
        if let cwbr = content.userInfo["cwbr"] as? [String: Any] {
            let action = response.actionIdentifier
            let name = content.subtitle.isEmpty ? nil : content.subtitle
            await PushActions.handle(action: action, cwbr: cwbr, sessionName: name)
            return
        }
        guard let sid = response.notification.request.content.userInfo["session"] as? String else { return }
        let action = response.actionIdentifier
        let since = (response.notification.request.content.userInfo["since"] as? Double).map { String($0) } ?? ""
        await MainActor.run {
            if AnswerRole(rawValue: action) != nil {
                // Answered: take it off the lock screen and Notification Center.
                self.clear(sid)
                NotificationCenter.default.post(name: .pitNotificationAnswer,
                                                object: ["session": sid, "role": action, "since": since])
            } else {
                NotificationCenter.default.post(name: .pitNotificationOpen, object: sid)
            }
        }
    }
}
