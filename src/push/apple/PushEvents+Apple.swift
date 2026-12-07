// iOS: taps and arrivals from OmniUI's notification center delegate (RemoteNotifications), and the badge.

#if os(iOS)
import Foundation
import UIKit
import UserNotifications
import OmniUI

@MainActor func platformConnect() {
    guard RemoteNotifications.delivered == nil else { return }
    RemoteNotifications.delivered = { content, tapped in
        let notification = PushNotification(title: content.title, body: content.body, data: content.data)
        if tapped {
            PushEvents.opened(notification)
            return true
        }
        return PushEvents.arrived(notification)
    }
}

/// The delegate asks PushEvents each time: nothing to tell it.
@MainActor func platformListen(_ listening: Bool) {}

@MainActor func platformSetBadge(_ count: Int) {
    if #available(iOS 16, *) {
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    } else {
        UIApplication.shared.applicationIconBadgeNumber = count
    }
}
#endif
