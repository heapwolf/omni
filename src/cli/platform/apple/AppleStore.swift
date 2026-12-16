// src/cli/platform/apple/AppleStore.swift
//
// App Store builds. `omni package --platform ios` signs the device build with
// an App Store profile and zips it into an .ipa. With --upload, it also sends
// the .ipa to App Store Connect for TestFlight. The profile and certificate
// come from `omni provision --distribution`.
import Foundation

extension AppleBuilder {
    /// Builds, signs and zips the app into .omni/ios-appstore/<product>-<version>-<build>.ipa.
    func buildIPA() throws -> String {
        flags.announce()
        let product = try resolveProduct()
        let version = try version()
        let build = identity.resolvedBuildNumber
        let bundleId = bundleIdentifier(for: product)

        let profile = ProvisioningProfile.appStoreLocation(appPath: path, bundleIdentifier: bundleId)
        guard FileManager.default.fileExists(atPath: profile) else {
            let override = identity.bundleIdentifier.map { " --bundle-id \($0)" } ?? ""
            throw ShellError.failed("building for the App Store", """
                No App Store provisioning profile at \(profile).
                Run `omni provision --distribution -o \(product)\(override)`, which writes it there, \
                or set OMNI_APPSTORE_PROVISIONING_PROFILE (or omni.json's appStoreProvisioningProfile) \
                to where yours is.
                """)
        }

        if let xcode = try? Self.xcodeVersion(), xcode.isBeta {
            Console.warning("""
                This is a beta Xcode (\(xcode.build)). App Store Connect refuses builds made with one. \
                Switch to a released Xcode first: sudo xcode-select -s /Applications/Xcode.app
                """)
        }
        if OmniManifest.load(from: path).usesNonExemptEncryption == nil {
            Console.info("omni.json doesn't set usesNonExemptEncryption, so App Store Connect asks about export compliance for this build before testers get it.")
        }

        Console.info("Building \(bundleId) \(version) (\(build)) for the App Store...")
        let app = try buildIOSDevice(provisioningProfile: profile, appStore: true)
        try Shell.checked("codesign --verify --deep --strict \"\(app)\"", step: "verifying the signature")

        let directory = "\(path)/.omni/ios-appstore"
        let ipa = "\(directory)/\(product)-\(version)-\(build).ipa"
        try? FileManager.default.removeItem(atPath: ipa)
        // An .ipa is a zip file containing Payload/<product>.app.
        try Shell.checked("cd \"\(directory)\" && /usr/bin/zip -qry -X \"\(ipa)\" Payload",
                          step: "zipping the .ipa")
        Console.success("App Store package built:")
        print("   \(ipa)")
        return ipa
    }

    /// Uploads the .ipa to App Store Connect using the API key saved by
    /// `omni provision --login`. The app must already exist in App Store
    /// Connect (Apps › New App), because the API can't create it.
    func upload(_ ipa: String) throws {
        let credentials = try ASCCredentials.resolve()

        // altool needs the key as a file. Write it to a private temporary
        // directory and delete it afterwards, so it never appears in a
        // command line.
        let fm = FileManager.default
        let scratch = NSTemporaryDirectory() + "omni-altool-\(UUID().uuidString)"
        try fm.createDirectory(atPath: scratch, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: scratch) }
        let key = "\(scratch)/AuthKey_\(credentials.keyId).p8"
        guard fm.createFile(atPath: key, contents: Data(credentials.privateKeyPEM.utf8),
                            attributes: [.posixPermissions: 0o600]) else {
            throw ShellError.failed("uploading to App Store Connect", "couldn't write the API key for altool")
        }

        Console.info("Uploading \((ipa as NSString).lastPathComponent) to App Store Connect...")
        let result = try Shell.exec("/usr/bin/xcrun", [
            "altool", "--upload-app", "-f", ipa, "-t", "ios",
            "--api-key", credentials.keyId, "--api-issuer", credentials.issuerId,
            "--p8-file-path", key,
        ], quiet: false)
        guard result.status == 0 else {
            throw ShellError.failed("uploading to App Store Connect", """
                altool exited with \(result.status); its output is above. A build number App Store \
                Connect has seen before is refused: raise --build-number.
                """)
        }
        Console.success("Uploaded. TestFlight lists it once App Store Connect has processed it, usually within the hour.")
    }

    // MARK: - Info.plist

    struct XcodeVersion {
        /// "27.0", "16.4.1".
        let version: String
        /// "27A5194q". Beta builds end in a lowercase letter.
        let build: String

        var isBeta: Bool { build.last.map { $0.isLowercase } ?? false }

        /// The DTXcode format: 16.2 becomes "1620", 9.4.1 becomes "0941".
        var compact: String {
            let parts = version.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
            return String(format: "%02d%d%d", parts[0], min(parts[1], 9), min(parts[2], 9))
        }
    }

    static func xcodeVersion() throws -> XcodeVersion {
        let output = try Shell.checked("xcodebuild -version", step: "reading the Xcode version")
        var version = "", build = ""
        for line in output.split(separator: "\n") {
            if line.hasPrefix("Xcode ") { version = String(line.dropFirst(6)) }
            if line.hasPrefix("Build version ") { build = String(line.dropFirst(14)) }
        }
        guard !version.isEmpty, !build.isEmpty else {
            throw ShellError.failed("reading the Xcode version", output)
        }
        return XcodeVersion(version: version, build: build)
    }

    /// The DT* keys Xcode adds to every device build. App Store Connect uses
    /// them to check which SDK and Xcode were used, and rejects builds
    /// without them.
    static func toolchainFragment() throws -> String {
        let sdkVersion = try Shell.checked("xcrun --sdk iphoneos --show-sdk-version",
                                           step: "reading the iOS SDK version")
        let sdkBuild = try Shell.checked("xcrun --sdk iphoneos --show-sdk-build-version",
                                         step: "reading the iOS SDK build")
        let machine = try Shell.checked("sw_vers -buildVersion", step: "reading the macOS build")
        let xcode = try xcodeVersion()
        let keys: [(String, String)] = [
            ("BuildMachineOSBuild", machine),
            ("DTCompiler", "com.apple.compilers.llvm.clang.1_0"),
            ("DTPlatformBuild", sdkBuild),
            ("DTPlatformName", "iphoneos"),
            ("DTPlatformVersion", sdkVersion),
            ("DTSDKBuild", sdkBuild),
            ("DTSDKName", "iphoneos\(sdkVersion)"),
            ("DTXcode", xcode.compact),
            ("DTXcodeBuild", xcode.build),
        ]
        func escaped(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        return keys.map { "    <key>\($0.0)</key>\n    <string>\(escaped($0.1))</string>" }
            .joined(separator: "\n")
    }

    // MARK: - Profile and entitlements

    private static func readPlist(_ path: String) throws -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ShellError.failed("reading \(path)", "not a property list")
        }
        return plist
    }

    /// Fails early, with a clear message, if the profile can't be used: it is
    /// for a different bundle ID, it has expired, or (for App Store builds)
    /// it is a development or ad hoc profile.
    static func checkProfile(_ profilePlist: String, bundleIdentifier: String, appStore: Bool) throws {
        let profile = try readPlist(profilePlist)
        let entitlements = profile["Entitlements"] as? [String: Any] ?? [:]
        let name = profile["Name"] as? String ?? "The provisioning profile"
        let provision = appStore ? "omni provision --distribution" : "omni provision"

        if let appID = entitlements["application-identifier"] as? String,
           let dot = appID.firstIndex(of: ".") {
            let pattern = String(appID[appID.index(after: dot)...])
            let matches = pattern.hasSuffix("*")
                ? bundleIdentifier.hasPrefix(pattern.dropLast()) : pattern == bundleIdentifier
            guard matches else {
                throw ShellError.failed("checking the provisioning profile", """
                    '\(name)' is for \(pattern), not \(bundleIdentifier). Run `\(provision) \
                    --bundle-id \(bundleIdentifier)` for this bundle ID's own profile.
                    """)
            }
        }
        if let expires = profile["ExpirationDate"] as? Date, expires < Date() {
            throw ShellError.failed("checking the provisioning profile", """
                '\(name)' expired on \(expires). Run `\(provision)` for a new one.
                """)
        }
        if appStore {
            let devices = (profile["ProvisionedDevices"] as? [Any])?.isEmpty == false
            let everyDevice = profile["ProvisionsAllDevices"] as? Bool == true
            let debuggable = entitlements["get-task-allow"] as? Bool == true
            guard !devices, !everyDevice, !debuggable else {
                throw ShellError.failed("checking the provisioning profile", """
                    '\(name)' is a development or ad hoc profile; the App Store takes only an App \
                    Store one. Run `omni provision --distribution` for it.
                    """)
            }
        }
    }

    /// Profiles grant keychain access as a wildcard (TEAMID.*). Signing the
    /// wildcard as-is would make it the app's default keychain group. Xcode
    /// replaces it with TEAMID.<bundle ID>, so we do the same. This also keeps
    /// access to keychain items saved by an Xcode-built version of the app.
    static func narrowKeychainGroups(_ entitlementsPath: String, bundleIdentifier: String) throws {
        var entitlements = try readPlist(entitlementsPath)
        guard let groups = entitlements["keychain-access-groups"] as? [String] else { return }
        var narrowed: [String] = []
        for group in groups {
            let named: String
            if group.hasSuffix("*"), let dot = group.firstIndex(of: ".") {
                named = "\(group[..<dot]).\(bundleIdentifier)"
            } else {
                named = group
            }
            if !narrowed.contains(named) { narrowed.append(named) }
        }
        guard narrowed != groups else { return }
        entitlements["keychain-access-groups"] = narrowed
        let data = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: entitlementsPath))
    }
}
