import Foundation
import UserNotifications

/// Posts the optional "Mac locked" and "couldn't unlock" notifications.
/// They're waiting in Notification Center when you get back, so a lock you
/// didn't expect always comes with a reason.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    enum Kind: String {
        case locked = "proximity-lock"
        case unlockFailed = "unlock-failed"
    }

    /// nil: not asked yet (or unknown); false: turned off in System Settings.
    private(set) var isAuthorized: Bool?
    /// Called on the main thread when `isAuthorized` changes.
    var onChange: (() -> Void)?
    /// Called on the main thread when a notification is clicked.
    var onOpen: (() -> Void)?

    /// nil when running outside an app bundle (`swift run`), where
    /// UNUserNotificationCenter raises an exception.
    private let center: UNUserNotificationCenter?

    override init() {
        center = Bundle.main.bundleURL.pathExtension == "app" ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
        refreshAuthorization()
    }

    func refreshAuthorization() {
        center?.getNotificationSettings { [weak self] settings in
            let authorized: Bool?
            switch settings.authorizationStatus {
            case .authorized, .provisional: authorized = true
            case .denied: authorized = false
            default: authorized = nil
            }
            DispatchQueue.main.async {
                guard let self, self.isAuthorized != authorized else { return }
                self.isAuthorized = authorized
                self.onChange?()
            }
        }
    }

    /// Asks once; afterwards macOS answers from the user's earlier choice.
    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        guard let center else { return completion(false) }
        center.requestAuthorization(options: [.alert]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                self?.isAuthorized = granted
                completion(granted)
            }
        }
    }

    /// Silent on purpose: you're away from the Mac when these arrive. A newer
    /// notification of the same kind replaces the older one.
    func post(_ kind: Kind, title: String, body: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = "dev.personal.ProximityLock"
        center.add(UNNotificationRequest(identifier: kind.rawValue, content: content, trigger: nil))
    }

    func remove(_ kinds: [Kind]) {
        let ids = kinds.map(\.rawValue)
        center?.removeDeliveredNotifications(withIdentifiers: ids)
        center?.removePendingNotificationRequests(withIdentifiers: ids)
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// A menu bar app counts as "in front", which would otherwise hide banners.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in self?.onOpen?() }
        completionHandler()
    }
}
