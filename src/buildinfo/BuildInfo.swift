// Whether this is a release build: what `omni package` makes, and what a store
// or installer ships. `omni build` and `omni run` mark their builds as
// development by baking `omni.development: true` into OmniFlags.json; a build
// without that mark is a release build. So a build made any other way (a
// future iOS distribution build, an Xcode archive, a test runner) is treated
// as release: the safe side.
//
// A release build ignores `--omni-flag` launch arguments (Flags) and refuses
// cleartext HTTP (OmniHTTP). On an iPhone or iPad, a build with no
// embedded.mobileprovision (what the App Store installs) is release whatever
// it carries.
//
// Read through OmniUI's `Flags.isRelease`; OmniHTTP reads it here.

import Foundation

public enum BuildInfo {
    /// The file the CLI bakes; must match its AppFlags.fileName.
    public static let fileName = "OmniFlags.json"

    /// The key that marks a development build; must match AppFlags.developmentKey.
    public static let developmentKey = "omni.development"

    /// Set by the generated Android entry, through Flags.install, before
    /// anything reads it. Not for app code.
    nonisolated(unsafe) private static var installed: Data?

    public static func install(flags: Data?) {
        installed = flags
    }

    /// OmniFlags.json's bytes, as the build baked them.
    public static func bakedFlags() -> Data? {
        #if os(Android)
        return installed
        #elseif os(macOS) || os(iOS)
        guard let url = Bundle.main.url(forResource: "OmniFlags", withExtension: "json") else { return nil }
        return try? Data(contentsOf: url)
        #else
        guard let executable = Bundle.main.executableURL else { return nil }
        return try? Data(contentsOf: executable.deletingLastPathComponent().appendingPathComponent(fileName))
        #endif
    }

    /// True unless the build says it is a development build. Fixed for the
    /// life of the process.
    public static var isRelease: Bool { release }

    private static let release: Bool = {
        #if os(iOS) && !targetEnvironment(simulator)
        if Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") == nil { return true }
        #endif
        return !isDevelopment(bakedFlags())
    }()

    /// Whether these OmniFlags.json bytes carry the development mark.
    public static func isDevelopment(_ flags: Data?) -> Bool {
        guard let flags,
              let object = try? JSONSerialization.jsonObject(with: flags) as? [String: Any],
              let mark = object[developmentKey] as? NSNumber
        else { return false }
        return mark.boolValue
    }
}
