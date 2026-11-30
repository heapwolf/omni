#if !os(iOS) && !os(Android)
func platformRegister(prompting: Bool) async throws -> PushToken {
    throw PushError.unavailable("Push notifications are for iOS and Android.")
}

@MainActor func platformConnect() {}
@MainActor func platformListen(_ listening: Bool) {}
@MainActor func platformSetBadge(_ count: Int) {}
#endif
