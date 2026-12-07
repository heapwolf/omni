// src/cli/platform/ToolchainLock.swift
//
// Every toolchain archive omni downloads, by exact URL, with its SHA-256.
// A URL not listed here is not fetched, and a file that doesn't match is
// deleted, downloaded or cached alike.
//
// To update one: change the version where the URL is built, add its URLs
// here for every host, and take each hash from the publisher, not only from
// your own download:
//   Android SDK, NDK  https://dl.google.com/android/repository/repository2-3.xml
//                     gives sha1 per archive: download it, check the sha1, record the sha256
//   Temurin           https://api.adoptium.net/v3/assets/release_name/eclipse/<release>
//                     (package.checksum), or the release's .sha256.txt files
//   bundletool        https://api.github.com/repos/google/bundletool/releases/tags/<version>
//                     (the asset's digest)
//   WebView2          nuget.org's catalog entry for the version gives a base64 sha512:
//                     check it, record the sha256
//   Swift (.pkg)      swift.org publishes no hash: download it, check
//                     `pkgutil --check-signature` names swiftPackageSigner, record the sha256

import Foundation

enum ToolchainLock {
    static let sha256: [String: String] = [
        // platform-tools 37.0.3
        "https://dl.google.com/android/repository/platform-tools_r37.0.3-darwin.zip":
            "df21339b9371fef9b19264404338dc686f59a88a1dce634b963da344909001d6",
        "https://dl.google.com/android/repository/platform-tools_r37.0.3-linux.zip":
            "214548146cadb2ca3508143d8a1d4be4c59de5bb837253e3ede89ed74cf450d1",

        // build-tools 36.0.0
        "https://dl.google.com/android/repository/build-tools_r36_macosx.zip":
            "04e7f3a72044de4926fa038fa0e251a37bba1e1c3fb8beab6f8401bfd9eb4bf3",
        "https://dl.google.com/android/repository/build-tools_r36_linux.zip":
            "5d9ac77fb6ff43d9da518a337b4fcf8f9097113df531d99ccefe80ef7ce8250b",

        // android-36 platform, one archive for every host
        "https://dl.google.com/android/repository/platform-36_r02.zip":
            "37607369a28c5b640b3a7998868d45898ebcb777565a0e85f9acf36f29631d2e",

        // NDK r30
        "https://dl.google.com/android/repository/android-ndk-r30-darwin.zip":
            "d125634de97b26deb1e1bb1a562f9d839aa5803d1784a1e414485f5ccbe6739f",
        "https://dl.google.com/android/repository/android-ndk-r30-linux.zip":
            "753611f410d002cfcd3f3dc2ef49aad532089d3180b436c060a90bf0fcb64df2",

        // Temurin jdk-21.0.13.1+2
        "https://api.adoptium.net/v3/binary/version/jdk-21.0.13.1%2B2/mac/aarch64/jdk/hotspot/normal/eclipse":
            "48067f2b7c958ed104a9d8a5749be7d25220b0a356b4d2d1bcfaab3e16ad0b14",
        "https://api.adoptium.net/v3/binary/version/jdk-21.0.13.1%2B2/mac/x64/jdk/hotspot/normal/eclipse":
            "1b5eff1741bb83d32e2e19aade71452bb42e40f047c01d3e178d438304c9a26d",
        "https://api.adoptium.net/v3/binary/version/jdk-21.0.13.1%2B2/linux/aarch64/jdk/hotspot/normal/eclipse":
            "8c72816a6b308842d5ed1f13e5826b69c567da4784f7238d7e800efa71fe54b1",
        "https://api.adoptium.net/v3/binary/version/jdk-21.0.13.1%2B2/linux/x64/jdk/hotspot/normal/eclipse":
            "bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e",

        // Swift 6.4.3 for macOS, also checked by pkgutil before it's installed
        "https://download.swift.org/swift-6.4.3-release/xcode/swift-6.4.3-RELEASE/swift-6.4.3-RELEASE-osx.pkg":
            "ccbfc46b166625613286abfa63b6e974b5b6a7c2205e5bc9e52d09f6e051e859",

        // bundletool 1.18.3
        "https://github.com/google/bundletool/releases/download/1.18.3/bundletool-all-1.18.3.jar":
            "a099cfa1543f55593bc2ed16a70a7c67fe54b1747bb7301f37fdfd6d91028e29",

        // WebView2 SDK 1.0.2792.45
        "https://www.nuget.org/api/v2/package/Microsoft.Web.WebView2/1.0.2792.45":
            "02ffd77440c09b5ff60f5f06defdc3fb07fb5630077c7cf6115bf6be793f91e3",
    ]

    /// Who signs swift.org's macOS packages, as `pkgutil --check-signature` names it.
    static let swiftPackageSigner = "Developer ID Installer: Swift Open Source (V9AUD2URP3)"

    /// Nil when the file at `path` is what `url` is pinned to. Otherwise deletes
    /// it, so a bad download isn't kept for the next run, and says why.
    /// The Swift SDK for Android's artifact bundle, by Swift version. `swift sdk install` checks the
    /// download against it. Take it from https://www.swift.org/api/v1/install/releases.json
    /// (platform "android-sdk") and check it matches swift-org-website's
    /// _data/builds/swift_releases.yml on GitHub. A version not listed isn't installed.
    static let swiftAndroidSDK: [String: String] = [
        "6.4.1": "a356b79f8f1daa6ae3a66f4c556966ca20c0208b3659805cf30a83a0a31d6772",
        "6.4.3": "a78839edf4ec161e03b9f1e22a0ef94e565ece3f3ce5c03e3c79246c6b71f0a9",
    ]

    static func rejection(of path: String, from url: String) -> String? {
        guard let pinned = sha256[url] else {
            try? FileManager.default.removeItem(atPath: path)
            return "\(url) has no SHA-256 in ToolchainLock.swift, so it isn't trusted"
        }
        let actual: String
        do {
            actual = try Digest.sha256(file: path)
        } catch {
            try? FileManager.default.removeItem(atPath: path)
            return "couldn't read \(path) to check it: \(error.localizedDescription)"
        }
        guard actual == pinned else {
            try? FileManager.default.removeItem(atPath: path)
            return """
                \(path) has SHA-256 \(actual),
                but ToolchainLock.swift pins \(pinned) for
                \(url)
                Deleted it; run again to download it afresh. If that fails too,
                what the URL serves has changed: don't use it.
                """
        }
        return nil
    }
}
