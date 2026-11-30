// iOS hands an app its push device token only through its UIApplicationDelegate, which is
// OmniUI's (Core.swift's Del). The delegate passes it here; OmniPush (src/push) waits on it.
// Notifications tapped, or arriving while the app is open, come to the notification center's
// delegate, which must be in place as the app launches to hear the tap that launched it: Del
// installs `Center` then, and it holds a tap until OmniPush connects.

#if os(iOS)
import Foundation
import UserNotifications

public enum RemoteNotifications {
    /// The registration's outcome: the device token, or why there's none.
    public typealias Outcome = Result<Data, any Error>

    nonisolated(unsafe) private static var waiting: ((Outcome) -> Void)?
    private static let lock = NSLock()

    /// Called once with the next outcome. A newer wait replaces an older one.
    public static func next(_ handler: @escaping (Outcome) -> Void) {
        lock.withLock { waiting = handler }
    }

    /// From the app delegate.
    public static func finished(_ outcome: Outcome) {
        let handler = lock.withLock { () -> ((Outcome) -> Void)? in
            defer { waiting = nil }
            return waiting
        }
        handler?(outcome)
    }

    /// A notification's words and the server's data (its string values, beside `aps`).
    public struct Content: Sendable, Equatable {
        public let title: String?
        public let body: String?
        public let data: [String: String]
    }

    /// OmniPush's: a tap (`tapped` true), or an arrival while open; it answers whether the app took
    /// an arrival, so the system shows nothing.
    @MainActor public static var delivered: ((Content, _ tapped: Bool) -> Bool)? {
        didSet {
            guard let delivered, let tap = pendingTap else { return }
            pendingTap = nil
            _ = delivered(tap, true)
        }
    }

    @MainActor private static var pendingTap: Content?

    @MainActor static func deliver(_ content: Content, tapped: Bool) -> Bool {
        guard let delivered else {
            if tapped { pendingTap = content }
            return false
        }
        return delivered(content, tapped)
    }

    static func content(_ notification: UNNotification) -> Content {
        let content = notification.request.content
        var data: [String: String] = [:]
        for (key, value) in content.userInfo {
            guard let key = key as? String, key != "aps", let value = value as? String else { continue }
            data[key] = value
        }
        return Content(title: content.title.isEmpty ? nil : content.title,
                       body: content.body.isEmpty ? nil : content.body, data: data)
    }

    /// The notification center's delegate, from launch (Del).
    final class Center: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        static let shared = Center()

        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                    withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
            let content = RemoteNotifications.content(notification)
            let taken = MainActor.assumeIsolated { RemoteNotifications.deliver(content, tapped: false) }
            done(taken ? [] : [.banner, .list, .sound])
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                    withCompletionHandler done: @escaping () -> Void) {
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                let content = RemoteNotifications.content(response.notification)
                _ = MainActor.assumeIsolated { RemoteNotifications.deliver(content, tapped: true) }
            }
            done()
        }
    }
}
#endif
