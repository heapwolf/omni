// Android: taps and arrivals from src/ui/android/OmniPush.java (through OmniEventBridge.dispatchPush and
// JNIBridge.c), and "listen" and "badge" back to it.

#if os(Android)
import Foundation
import CAndroid

/// Java calls in itself (omni_push_dispatch): nothing to connect.
@MainActor func platformConnect() {}

@MainActor func platformListen(_ listening: Bool) {
    omni_jni_push_set("listen", listening ? 1 : 0)
}

@MainActor func platformSetBadge(_ count: Int) {
    omni_jni_push_set("badge", Int32(clamping: count))
}

/// From JNIBridge.c: `kind` 0 a push while open, 1 a tap; `json` its data, with its words as title and body.
@_cdecl("omni_push_dispatch")
public func omni_push_dispatch(_ kind: Int32, _ json: UnsafePointer<CChar>?) {
    guard let json, let object = try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any]
    else { return }
    var data: [String: String] = [:]
    for (key, value) in object { if let value = value as? String { data[key] = value } }
    let title = data.removeValue(forKey: "title"), body = data.removeValue(forKey: "body")
    let notification = PushNotification(title: title, body: body, data: data)
    Task { @MainActor in
        if kind == 1 { PushEvents.opened(notification) } else { _ = PushEvents.arrived(notification) }
    }
}
#endif
