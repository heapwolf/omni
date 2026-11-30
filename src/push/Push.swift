// Push notifications: this device's token, for the app's server to send to; the notification a
// customer tapped, and one arriving while the app is open; and the app icon's badge.
//
// iOS: APNs, the system's own. Android: Google Play services' push, with no Google library:
// platform APIs only (src/ui/android/OmniPush.java), built into the manifest when omni.json has
// `push`. Elsewhere: unavailable.

import Foundation

/// A device's push token, as the server needs it to send.
public struct PushToken: Sendable, Equatable {
    public let token: String
    /// "apns" or "fcm": which service the server sends through.
    public let provider: String
    /// APNs: "sandbox" for a development build, "production" for TestFlight and the App Store.
    /// nil for FCM, which has one.
    public let environment: String?

    public init(token: String, provider: String, environment: String?) {
        self.token = token
        self.provider = provider
        self.environment = environment
    }
}

public enum PushError: Error, Equatable {
    /// The customer said no, or turned notifications off in Settings.
    case denied
    /// Never asked, and `prompting` was false.
    case notAsked
    /// This device can't take pushes now (no Play services, no network, not configured), and why.
    case unavailable(String)
}

public enum Push {
    /// This device's token. With `prompting`, asks to notify if the customer hasn't been asked;
    /// the system remembers the answer, and never asks twice. Without it, a token only if they've
    /// already said yes: safe to call at every launch, to keep the server's token fresh.
    public static func register(prompting: Bool) async throws -> PushToken {
        try await platformRegister(prompting: prompting)
    }
}

/// A notification as the app sees it: its words, and the server's data (what it's about).
public struct PushNotification: Sendable, Equatable {
    public let title: String?
    public let body: String?
    /// The server's data, as strings: "event", "card_id" and the like.
    public let data: [String: String]

    public init(title: String?, body: String?, data: [String: String]) {
        self.title = title
        self.body = body
        self.data = data
    }
}

extension Push {
    /// The notification the customer tapped, to open what it's about. One tapped before a handler is set
    /// (the tap that launched the app) is given to it when it is.
    @MainActor public static func onOpen(_ handler: @escaping @MainActor (PushNotification) -> Void) {
        PushEvents.open = handler
        platformConnect()
        if let pending = PushEvents.pendingOpen {
            PushEvents.pendingOpen = nil
            handler(pending)
        }
    }

    /// A notification arriving while the app is open: given to `handler` and not shown by the system,
    /// so the app tells it its own way. Without a handler (or with nil) the system shows it, as when closed.
    @MainActor public static func onReceive(_ handler: (@MainActor (PushNotification) -> Void)?) {
        PushEvents.receive = handler
        platformConnect()
        platformListen(handler != nil)
    }

    /// The app icon's badge: `count`, or none at 0. iOS shows the number. Android has no badge of its own:
    /// launchers draw one from the notifications showing, so 0 takes those away, and a number is theirs to show.
    @MainActor public static func setBadge(_ count: Int) {
        platformSetBadge(max(count, 0))
    }
}

/// What the platforms hand over: a tap, or an arrival while open.
@MainActor
enum PushEvents {
    static var open: (@MainActor (PushNotification) -> Void)?
    static var receive: (@MainActor (PushNotification) -> Void)?
    static var pendingOpen: PushNotification?

    static func opened(_ notification: PushNotification) {
        if let open { open(notification) } else { pendingOpen = notification }
    }

    /// True when the app took it, so the system shows nothing.
    static func arrived(_ notification: PushNotification) -> Bool {
        guard let receive else { return false }
        receive(notification)
        return true
    }
}
