// omni.json; build-time app metadata: what the OS must be told before the
// app runs. Optional throughout; an app without one builds as before.

import Foundation

struct OmniManifest: Decodable {
    var bundleIdentifier: String?
    /// Custom URL schemes: ["example"] routes example://... to the app. Declared
    /// here because the Info.plist and AndroidManifest are both generated.
    var urlSchemes: [String]?
    /// Where the iOS provisioning profile lives; see ProvisioningProfile below.
    /// A path, not the profile: safe to commit.
    var provisioningProfile: String?
    /// Google Play Integrity, for OmniKeychain's attestation on Android:
    /// `{"cloudProjectNumber": "123456789012"}`. Without it no Play code is
    /// built in (vendor/play-integrity).
    var playIntegrity: PlayIntegrity?
    /// Sign in with Apple (OmniUI's AppleSignIn). A device build's
    /// entitlement comes from its provisioning profile, once the App ID has
    /// the capability; this gives the Simulator build the same entitlement,
    /// and has a device build say when its profile lacks it.
    var signInWithApple: Bool?
    /// What iOS shows when the app asks for a permission, by Info.plist key:
    /// `{"NSCameraUsageDescription": "Focal reads link codes with the camera."}`.
    /// Replaces omni's own wording for a key it always writes (camera, photo
    /// library, Face ID) and adds any other (NSLocalNetworkUsageDescription, ...).
    /// Only `NS...UsageDescription` keys; others are ignored.
    var usageDescriptions: [String: String]?
    /// Push notifications (OmniPush). iOS needs nothing here: APNs comes with the provisioning
    /// profile's Push Notifications capability, and a device build says when it lacks it. Android's
    /// are the Google project's public ids, which every app ships and are safe to commit:
    /// `{"android": {"projectID", "appID", "apiKey", "senderID"}, "channelName": "Alerts"}`. Restrict
    /// the API key in Google's console to the Installations API and this app's package and
    /// certificate. Without `android`, no push is built into the manifest.
    var push: Push?
    /// Keeps the screen out of screenshots and the app switcher. Android: FLAG_SECURE on the
    /// app's windows (sheets and alerts too) in a store build; a debuggable one stays capturable,
    /// for screenshots and tests. iOS: a plain cover, the launch screen's colour, whenever the app
    /// isn't active, so the switcher's snapshot shows nothing.
    var secureScreen: Bool?
    /// The app version, such as "2.1.0". Used for CFBundleShortVersionString
    /// and Android's versionName. `--version` overrides it. The build number
    /// is not read from here because it must change on every upload; pass
    /// `--build-number` instead.
    var version: String?
    /// Path to the App Store provisioning profile. Works the same way as
    /// `provisioningProfile`. See ProvisioningProfile.appStoreLocation.
    var appStoreProvisioningProfile: String?
    /// Written to the Info.plist as ITSAppUsesNonExemptEncryption. Without
    /// it, App Store Connect asks about export compliance for every build.
    /// Set it to false if the app only uses the system's encryption (HTTPS,
    /// the keychain). This is a legal declaration, so omni has no default.
    var usesNonExemptEncryption: Bool?

    struct PlayIntegrity: Decodable {
        var cloudProjectNumber: String
    }

    struct Push: Decodable {
        var android: Android?
        /// Android's channel, as Settings lists it.
        var channelName: String?

        struct Android: Decodable {
            var projectID: String
            var appID: String
            var apiKey: String
            /// The project's number.
            var senderID: String
        }
    }

    static func load(from appPath: String) -> OmniManifest {
        guard let data = FileManager.default.contents(atPath: "\(appPath)/omni.json"),
              let manifest = try? JSONDecoder().decode(OmniManifest.self, from: data)
        else { return OmniManifest() }
        return manifest
    }

    var validatedSchemes: [String] {
        (urlSchemes ?? []).compactMap { raw in
            let scheme = raw.lowercased()
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789+-.")
            guard let first = scheme.first, first.isLetter,
                  scheme.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                Console.warning("omni.json: '\(raw)' is not a usable URL scheme — a letter, then letters, digits, + - or . — skipping it")
                return nil
            }
            return scheme
        }
    }
}

/// The development provisioning profile, kept out of the project directory:
/// it names the team, the registered devices and the entitlements, and does
/// not belong in a repository or in front of a tool reading the sources.
///
/// Resolved in this order:
///   1. OMNI_PROVISIONING_PROFILE, for CI
///   2. omni.json's `provisioningProfile`; `~` expands, a relative path is
///      taken from omni.json's directory
///   3. ~/.omni/provisioning/<bundleIdentifier>.mobileprovision
///
/// `omni provision` writes to the same place a build reads from.
enum ProvisioningProfile {
    static func location(appPath: String, bundleIdentifier: String) -> String {
        resolve(environment: "OMNI_PROVISIONING_PROFILE",
                manifest: OmniManifest.load(from: appPath).provisioningProfile,
                file: "\(bundleIdentifier).mobileprovision",
                appPath: appPath, bundleIdentifier: bundleIdentifier)
    }

    /// The profile `omni package --platform ios` signs with. Checked in order:
    ///   1. OMNI_APPSTORE_PROVISIONING_PROFILE
    ///   2. omni.json's `appStoreProvisioningProfile`
    ///   3. ~/.omni/provisioning/<bundleIdentifier>.appstore.mobileprovision
    static func appStoreLocation(appPath: String, bundleIdentifier: String) -> String {
        resolve(environment: "OMNI_APPSTORE_PROVISIONING_PROFILE",
                manifest: OmniManifest.load(from: appPath).appStoreProvisioningProfile,
                file: "\(bundleIdentifier).appstore.mobileprovision",
                appPath: appPath, bundleIdentifier: bundleIdentifier)
    }

    /// The path in omni.json only applies to omni.json's bundle ID. When
    /// --bundle-id builds a different one, the default location is used.
    private static func resolve(environment: String, manifest: String?, file: String,
                                appPath: String, bundleIdentifier: String) -> String {
        if let fromEnvironment = ProcessInfo.processInfo.environment[environment],
           !fromEnvironment.isEmpty {
            return expand(fromEnvironment, relativeTo: appPath)
        }
        let declared = OmniManifest.load(from: appPath).bundleIdentifier
        if let manifest, !manifest.isEmpty, declared == nil || declared == bundleIdentifier {
            return expand(manifest, relativeTo: appPath)
        }
        return "\(NSHomeDirectory())/.omni/provisioning/\(file)"
    }

    static func expand(_ raw: String, relativeTo base: String) -> String {
        let path: String
        if raw == "~" { path = NSHomeDirectory() }
        else if raw.hasPrefix("~/") { path = NSHomeDirectory() + raw.dropFirst(1) }
        else if raw.hasPrefix("/") { path = raw }
        else { path = "\(base)/\(raw)" }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Where profiles used to go: loose in the app directory. Still read, with
    /// a warning, so an existing setup keeps building.
    static func legacy(in appPath: String) -> String? {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: appPath)) ?? []
        return contents.first { $0.hasSuffix(".mobileprovision") }.map { "\(appPath)/\($0)" }
    }
}
