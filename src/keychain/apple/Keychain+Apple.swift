// iOS and macOS: Security.framework.

#if canImport(Darwin)
import Foundation
import Security

func makePlatformStore() -> any KeychainStore { AppleKeychainStore() }

public struct AppleKeychainStore: KeychainStore {
    /// Namespaces every item, so two apps sharing a device (or a test and the
    /// app) never collide.
    private let service: String

    public init(service: String = Bundle.main.bundleIdentifier ?? "omni") {
        self.service = service
    }

    /// `legacy` is macOS's file-based keychain, where the accessibility class
    /// means nothing; everywhere else, and on macOS by default, the data
    /// protection keychain, where it does.
    private func query(_ key: String, legacy: Bool = false) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        #if os(macOS)
        if !legacy { query[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return query
    }

    private func protection(_ accessibility: Accessibility) -> CFString {
        switch accessibility {
        case .whenUnlocked: return kSecAttrAccessibleWhenUnlocked
        case .afterFirstUnlock: return kSecAttrAccessibleAfterFirstUnlock
        case .whenUnlockedThisDeviceOnly: return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .afterFirstUnlockThisDeviceOnly: return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }

    #if os(macOS)
    /// The data protection keychain needs a keychain-access-groups entitlement,
    /// which an ad-hoc signed Mac build lacks. Such a build falls back to the
    /// file-based keychain, once, for the life of the process.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var legacyOnly = false

    private static var useLegacy: Bool { lock.withLock { legacyOnly } }

    /// True when the status says the data protection keychain is out of reach.
    private static func fallsBack(_ status: OSStatus) -> Bool {
        guard status == errSecMissingEntitlement else { return false }
        lock.withLock { legacyOnly = true }
        return true
    }
    #endif

    /// Updated in place, or added when absent: never deleted first, so a failed
    /// write leaves the old value rather than nothing.
    private func write(_ data: Data, _ key: String, _ accessibility: Accessibility, legacy: Bool) -> OSStatus {
        let match = query(key, legacy: legacy)
        let changes: [String: Any] = [kSecValueData as String: data,
                                      kSecAttrAccessible as String: protection(accessibility)]
        var status = SecItemUpdate(match as CFDictionary, changes as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        status = SecItemAdd(match.merging(changes) { $1 } as CFDictionary, nil)
        // Another writer added it in between.
        if status == errSecDuplicateItem {
            status = SecItemUpdate(match as CFDictionary, changes as CFDictionary)
        }
        return status
    }

    public func set(_ data: Data, for key: String, accessibility: Accessibility) throws {
        #if os(macOS)
        if !Self.useLegacy {
            let status = write(data, key, accessibility, legacy: false)
            if !Self.fallsBack(status) {
                guard status == errSecSuccess else { throw Self.error(status) }
                // Moved: any copy left in the file-based keychain goes.
                SecItemDelete(query(key, legacy: true) as CFDictionary)
                return
            }
        }
        let status = write(data, key, accessibility, legacy: true)
        #else
        let status = write(data, key, accessibility, legacy: false)
        #endif
        guard status == errSecSuccess else { throw Self.error(status) }
    }

    private func read(_ key: String, legacy: Bool) -> (OSStatus, [String: Any]?) {
        var attributes = query(key, legacy: legacy)
        attributes[kSecReturnData as String] = true
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        return (status, item as? [String: Any])
    }

    public func get(_ key: String) throws -> Data? {
        #if os(macOS)
        if !Self.useLegacy {
            let (status, item) = read(key, legacy: false)
            if status == errSecSuccess { return item?[kSecValueData as String] as? Data }
            if !Self.fallsBack(status) {
                guard status == errSecItemNotFound else { throw Self.error(status) }
                return try migrate(key)
            }
        }
        let (status, item) = read(key, legacy: true)
        #else
        let (status, item) = read(key, legacy: false)
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.error(status) }
        return item?[kSecValueData as String] as? Data
    }

    #if os(macOS)
    /// An item a build before the data protection keychain wrote: moved there,
    /// keeping its class (this-device-only where the item didn't say).
    private func migrate(_ key: String) throws -> Data? {
        let (status, item) = read(key, legacy: true)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.error(status) }
        guard let data = item?[kSecValueData as String] as? Data else { return nil }
        let stored = item?[kSecAttrAccessible as String] as? String
        let accessibility = [Accessibility.whenUnlocked, .afterFirstUnlock, .whenUnlockedThisDeviceOnly]
            .first { protection($0) as String == stored } ?? .afterFirstUnlockThisDeviceOnly
        if write(data, key, accessibility, legacy: false) == errSecSuccess {
            SecItemDelete(query(key, legacy: true) as CFDictionary)
        }
        return data
    }
    #endif

    public func delete(_ key: String) throws {
        #if os(macOS)
        // Both keychains: a migrated item may have left its old copy.
        let legacy = SecItemDelete(query(key, legacy: true) as CFDictionary)
        if !Self.useLegacy {
            let status = SecItemDelete(query(key, legacy: false) as CFDictionary)
            if status == errSecSuccess || (status == errSecItemNotFound && legacy == errSecSuccess) { return }
            if !Self.fallsBack(status) {
                if status == errSecItemNotFound { throw KeychainError.notFound }
                throw Self.error(status)
            }
        }
        if legacy == errSecItemNotFound { throw KeychainError.notFound }
        guard legacy == errSecSuccess else { throw Self.error(legacy) }
        #else
        let status = SecItemDelete(query(key) as CFDictionary)
        if status == errSecItemNotFound { throw KeychainError.notFound }
        guard status == errSecSuccess else { throw Self.error(status) }
        #endif
    }

    private static func error(_ status: OSStatus) -> KeychainError {
        let message = SecCopyErrorMessageString(status, nil) as String?
            ?? "OSStatus \(status)"
        switch status {
        case errSecInteractionNotAllowed:
            return .denied("The device is locked, or the item's accessibility class forbids access right now. \(message)")
        case errSecMissingEntitlement:
            return .denied("Missing keychain entitlement. Add a keychain-access-group matching the app's bundle id. \(message)")
        default:
            return .platform(code: Int(status), message: message)
        }
    }
}
#endif
