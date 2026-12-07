// src/cli/omni.swift
import Foundation
import ArgumentParser

@main
struct Omni: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "omni",
        abstract: "A CLI to compile and run cross-platform declarative UI framework.",
        subcommands: [Build.self, Run.self, Package.self, Provision.self, Doctor.self, Update.self]
    )

    // ParsableCommand's own synthesized main() catches everything with
    // exit(withError:), which prints a plain, unstyled "Error: ..." — every
    // other failure in this tool goes through Console.failure's red 🅧, and a
    // thrown error should not be the one exception.
    //
    // This is a whitelist, not a blacklist: parseAsRoot()/run() throwing on
    // --help or a bad argument surfaces ArgumentParser's own internal
    // CommandError, not ValidationError/CleanExit directly (tried that
    // first — it broke --help and usage text, since CommandError matched
    // neither catch and fell into the generic handler as a raw struct dump).
    // So only our own known error types get the Console.failure treatment;
    // everything else — including ArgumentParser's own control-flow errors,
    // today's or a future version's — still goes through exit(withError:)
    // exactly as the synthesized main() would have.
    static func main() {
        do {
            var command = try parseAsRoot()
            try command.run()
        } catch let error as ProvisionError {
            Console.failure(error.description)
            Foundation.exit(1)
        } catch let error as ShellError {
            Console.failure(error.errorDescription ?? "\(error)")
            Foundation.exit(1)
        } catch let error as AndroidError {
            Console.failure(error.errorDescription ?? "\(error)")
            Foundation.exit(1)
        } catch let error as SetupError {
            Console.failure(error.errorDescription ?? "\(error)")
            Foundation.exit(1)
        } catch let error as FlagsError {
            Console.failure(error.description)
            Foundation.exit(1)
        } catch let error as WebView2Error {
            Console.failure(error.description)
            Foundation.exit(1)
        } catch {
            exit(withError: error)
        }
    }
}

struct Build: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Compiles the swift files.")

    @Option(name: .shortAndLong, help: "The output executable name.")
    var output: String = "App"

    @Option(name: [.customShort("a"), .customLong("app-path")], help: "The path containing app files.")
    var appPath: String = FileManager.default.currentDirectoryPath

    @Option(name: [.customShort("l"), .customLong("lib-path")], help: "The path containing framework lib files.")
    var libPath: String = "src/lib"

    @Option(name: [.customShort("p"), .customLong("platform")], help: "Target platform (macos, ios, ios-simulator, linux, android).")
    var platform: String = "macos"

    @OptionGroup var flagOptions: FlagOptions

    @Option(name: .long, help: "android: the ABIs in the .apk, comma-separated, or all (default arm64-v8a, or OMNI_ABI).")
    var abi: String?

    func run() throws {
        guard let targetPlatform = Platform(rawValue: platform.lowercased()) else {
            Console.failure("Invalid platform '\(platform)'. Options: macos, ios, ios-simulator, linux, android.")
            throw ExitCode.failure
        }
        // Marked development: the app takes launch overrides and dev-server cleartext.
        let flags = try flagOptions.resolve(appPath: appPath).forDevelopment()
        try Setup.ensure(targetPlatform, mode: .preflight)

        switch targetPlatform {
            case .android:
                let builder = AndroidBuilder(target: output, path: appPath, flags: flags)
                if let abi {
                    try builder.buildAPK(abis: AndroidBuilder.abis(abi))
                } else {
                    try builder.build()
                }

            case .macos, .ios, .iosSimulator:
                let builder = AppleBuilder(target: output, path: appPath, platform: targetPlatform, flags: flags)
                try builder.build()

            case .linux:
                let builder = LinuxBuilder(target: output, path: appPath, libPath: libPath, flags: flags)
                try builder.build()

            case .windows:
                let builder = WindowsBuilder(target: output, path: appPath, libPath: libPath, flags: flags)
                try builder.build()
        }
    }
}

struct Package: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Builds a distributable installer (.pkg/.deb/.rpm/.msi) for the app, "
            + "or Android's store build (.aab for Play, or a release .apk). "
            + "iOS isn't covered — it installs via devicectl/the App Store."
    )

    @Option(name: .shortAndLong, help: "The output executable name.")
    var output: String = "App"

    @Option(name: [.customShort("a"), .customLong("app-path")], help: "The path containing app files.")
    var appPath: String = FileManager.default.currentDirectoryPath

    @Option(name: [.customShort("l"), .customLong("lib-path")], help: "The path containing framework lib files.")
    var libPath: String = "src/lib"

    @Option(name: [.customShort("p"), .customLong("platform")], help: "Target platform (macos, linux, windows, android).")
    var platform: String = "macos"

    @OptionGroup var flagOptions: FlagOptions

    @Option(name: .long, help: "Installer architecture — linux: amd64/arm64 (default amd64/x86_64); windows: x64/arm64 (default x64).")
    var arch: String = ""

    @Option(name: .long, help: "Installer version string.")
    var version: String = "1.0"

    @Option(name: .long, help: "android: the build number (versionCode). Each Play upload must be higher than the last.")
    var buildNumber: Int = 1

    @Option(name: .long, help: "android: the ABIs, comma-separated, or all (the default).")
    var abi: String = "all"

    @Option(name: .long, help: "Linux package format: deb, rpm, or both (default deb). Android: aab (default) or apk.")
    var format: String = ""

    func run() throws {
        guard let targetPlatform = Platform(rawValue: platform.lowercased()) else {
            Console.failure("Invalid platform '\(platform)'. Options: macos, linux, windows, android.")
            throw ExitCode.failure
        }
        let flags = try flagOptions.resolve(appPath: appPath)
        // What a package bakes in ships: no dev server, no mock.
        try flags.refuseInStoreBuild(appPath: appPath)
        try Setup.ensure(targetPlatform, mode: .preflight)

        switch targetPlatform {
        case .macos:
            let builder = AppleBuilder(target: output, path: appPath, platform: .macos, flags: flags)
            try builder.build()
            _ = try builder.buildPkg()

        case .linux:
            let builder = LinuxBuilder(target: output, path: appPath, libPath: libPath, flags: flags)
            try builder.build()
            let format = format.isEmpty ? "deb" : format
            if format == "deb" || format == "both" {
                _ = try builder.buildDeb(architecture: arch.isEmpty ? "amd64" : arch, version: version)
            }
            if format == "rpm" || format == "both" {
                _ = try builder.buildRpm(architecture: arch.isEmpty ? "x86_64" : arch, version: version)
            }

        case .windows:
            let builder = WindowsBuilder(target: output, path: appPath, libPath: libPath, flags: flags)
            try builder.build()
            _ = try builder.buildMsi(architecture: arch.isEmpty ? "x64" : arch, version: version)

        case .android:
            // Optimized, stripped, not debuggable, signed with the app's upload key.
            let builder = AndroidBuilder(target: output, path: appPath, flags: flags,
                                         release: AndroidRelease(version: version, buildNumber: buildNumber))
            let abis = try AndroidBuilder.abis(abi)
            switch format.isEmpty ? "aab" : format {
            case "aab": try builder.buildBundle(abis: abis)
            case "apk": try builder.buildAPK(abis: abis)
            default:
                Console.failure("Invalid Android format '\(format)'. Options: aab, apk.")
                throw ExitCode.failure
            }

        case .ios, .iosSimulator:
            Console.info("\(platform) doesn't need a separate installer — iOS installs via devicectl/the App Store.")
        }
    }
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Compiles and runs the program.")

    @Option(name: .shortAndLong, help: "The output executable name.")
    var output: String = "App"

    @Option(name: [.customShort("a"), .customLong("app-path")], help: "The path containing app files.")
    var appPath: String = FileManager.default.currentDirectoryPath

    @Option(name: [.customShort("l"), .customLong("lib-path")], help: "The path containing framework lib files.")
    var libPath: String = "src/lib"

    @Option(name: [.customShort("p"), .customLong("platform")], help: "Target platform (macos, ios, ios-simulator, linux, android).")
    var platform: String = "macos"

    @OptionGroup var flagOptions: FlagOptions

    func run() throws {
        guard let targetPlatform = Platform(rawValue: platform.lowercased()) else {
            Console.failure("Invalid platform '\(platform)'. Options: macos, ios, ios-simulator, linux, android.")
            throw ExitCode.failure
        }
        // Marked development: the app takes launch overrides and dev-server cleartext.
        let flags = try flagOptions.resolve(appPath: appPath).forDevelopment()
        try Setup.ensure(targetPlatform, mode: .preflight)

        switch targetPlatform {
            case .android:
                // Builds for the ABI the attached device reports, installs,
                // launches, and reports the launch outcome with its log.
                let deployer = AndroidDeployer(target: output, path: appPath, flags: flags)
                try deployer.run()

            case .macos, .ios, .iosSimulator:
                let builder = AppleBuilder(target: output, path: appPath, platform: targetPlatform, flags: flags)
                try builder.build()
                try builder.run()

            case .linux:
                let builder = LinuxBuilder(target: output, path: appPath, libPath: libPath, flags: flags)
                try builder.build()
                try builder.run()

            case .windows:
                let builder = WindowsBuilder(target: output, path: appPath, libPath: libPath, flags: flags)
                try builder.build()
                try builder.run()
        }
    }
}

struct Provision: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Ensures a development certificate, App ID, device and profile, then writes "
            + "the profile to ~/.omni/provisioning (or omni.json's provisioningProfile). For developer machines; QA installs come "
            + "from TestFlight."
    )

    @Option(name: .shortAndLong, help: "The app name.")
    var output: String = "App"

    @Option(name: [.customShort("a"), .customLong("app-path")], help: "The path containing app files.")
    var appPath: String = FileManager.default.currentDirectoryPath

    @Flag(name: .long, help: "Sign in to App Store Connect, once per machine.")
    var login = false

    @Flag(name: .long, help: "List this team's registered devices as Apple's API reports them, then exit.")
    var listDevices = false

    func run() throws {
        let provisioner = Provisioner(path: appPath)
        if login {
            try provisioner.login()
            return
        }
        if listDevices {
            try provisioner.listDevices()
            return
        }
        try provisioner.run(product: output)
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Checks this machine has what building for a platform needs. "
            + "With --fix, installs what's missing, asking first for anything that "
            + "needs a password, an Apple ID or a large download."
    )

    @Option(name: [.customShort("p"), .customLong("platform")], help: "Target platform (macos, ios, ios-simulator, android).")
    var platform: String = "macos"

    @Flag(name: .long, help: "Install what's missing.")
    var fix = false

    func run() throws {
        guard let targetPlatform = Platform(rawValue: platform.lowercased()) else {
            Console.failure("Invalid platform '\(platform)'. Options: macos, ios, ios-simulator, android.")
            throw ExitCode.failure
        }
        try Setup.ensure(targetPlatform, mode: fix ? .fixAll : .report)
    }
}

struct Update: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Updates omni: pulls its checkout (unless it has local changes), "
            + "rebuilds, and relinks. The same as running install.sh again."
    )

    func run() throws {
        guard let checkout = Self.sourceCheckout() else {
            Console.failure("""
                Couldn't find the checkout this omni was built from. Reinstall with:

                  curl -fsSL https://raw.githubusercontent.com/heapwolf/omni/master/install.sh | bash

                That installs master as it is now. To install a commit you've reviewed,
                put its hash in place of master and run it with OMNI_REF=<commit> bash.
                """)
            throw ExitCode.failure
        }
        #if os(Windows)
        // Git's bash, beside the sh Shell uses.
        let bash = URL(fileURLWithPath: Shell.sh).deletingLastPathComponent().appendingPathComponent("bash.exe").path
        #else
        let bash = "/bin/bash"
        #endif
        let result = try Shell.exec(bash, ["\(checkout)/install.sh"],
                                    environment: ["OMNI_DIR": checkout], quiet: false)
        if result.status != 0 { throw ExitCode(result.status) }
    }

    /// The binary lives at <checkout>/.build/.../omni; walk up to the
    /// directory holding install.sh and Package.swift. On Windows it's built
    /// outside the checkout, and install.sh's launcher says where in OMNI_DIR.
    static func sourceCheckout() -> String? {
        let fm = FileManager.default
        func isCheckout(_ dir: URL) -> Bool {
            fm.fileExists(atPath: dir.appendingPathComponent("install.sh").path)
                && fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path)
        }
        if let given = ProcessInfo.processInfo.environment["OMNI_DIR"], isCheckout(URL(fileURLWithPath: given)) {
            return given
        }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        var dir = executable.deletingLastPathComponent()
        // Up to the root, which is "/" or, on Windows, a drive's ("C:/").
        while true {
            if isCheckout(dir) { return dir.path }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path || dir.path == "/" { return nil }
            dir = parent
        }
    }
}
