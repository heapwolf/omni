// src/cli/platform/AppIdentity.swift
import Foundation
import ArgumentParser

/// The bundle ID, version and build number for a build, on every platform.
/// Command-line options win, then omni.json, then omni's defaults.
struct AppIdentity {
    /// From --bundle-id. Builds a separate app, such as a preview build that
    /// testers can install next to the store version.
    var bundleIdentifier: String?
    /// From --version. Used for CFBundleShortVersionString, Android's
    /// versionName and the installer version.
    var version: String?
    /// From --build-number. Used for CFBundleVersion and Android's
    /// versionCode. App Store Connect and Play reject a number already used.
    var buildNumber: Int?

    static let none = AppIdentity()

    func bundleIdentifier(appPath: String, product: String) -> String {
        bundleIdentifier ?? OmniManifest.load(from: appPath).bundleIdentifier
            ?? "com.omniswift.\(product.lowercased())"
    }

    func version(appPath: String) -> String {
        version ?? OmniManifest.load(from: appPath).version ?? "1.0"
    }

    var resolvedBuildNumber: Int { buildNumber ?? 1 }

    /// Apple requires CFBundleShortVersionString to be one to three integers
    /// separated by periods. Other values are rejected at upload.
    static func isAppleVersion(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count)
            && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }

    /// A reverse-DNS ID that is valid for both Apple and Android: letters,
    /// digits and underscores, with each part starting with a letter. The
    /// value is used in shell commands, so nothing else is allowed.
    static func isBundleIdentifier(_ identifier: String) -> Bool {
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { part in
            guard let first = part.first, first.isASCII, first.isLetter else { return false }
            return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        }
    }
}

/// The --bundle-id, --version and --build-number options shared by build, run and package.
struct IdentityOptions: ParsableArguments {
    @Option(name: .customLong("bundle-id"),
            help: "Build as this bundle ID / Android package instead of omni.json's bundleIdentifier, e.g. com.example.app.preview.")
    var bundleIdentifier: String?

    @Option(name: .long,
            help: "The version users see (CFBundleShortVersionString, Android's versionName). Default: omni.json's version, or 1.0.")
    var version: String?

    @Option(name: .long,
            help: "The build number (CFBundleVersion, Android's versionCode). Each App Store Connect or Play upload needs a higher one. Default 1.")
    var buildNumber: Int?

    func validate() throws {
        if let bundleIdentifier, !AppIdentity.isBundleIdentifier(bundleIdentifier) {
            throw ValidationError("--bundle-id '\(bundleIdentifier)' isn't a reverse-DNS identifier such as com.example.app.preview.")
        }
        if let buildNumber, buildNumber < 1 {
            throw ValidationError("--build-number must be 1 or more.")
        }
    }

    var identity: AppIdentity {
        AppIdentity(bundleIdentifier: bundleIdentifier, version: version, buildNumber: buildNumber)
    }
}
