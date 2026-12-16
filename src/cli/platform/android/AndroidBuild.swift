// src/cli/platform/android/AndroidBuild.swift
import Foundation

struct Shell {
    #if os(Windows)
    static let sh = ProcessInfo.processInfo.environment["OMNI_SH"] ?? "C:/Program Files/Git/usr/bin/sh.exe"
    #else
    static let sh = "/bin/sh"
    #endif

    /// Runs a command through the shell and returns its stdout.
    @discardableResult
    static func run(_ command: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Shell.sh)
        process.arguments = ["-c", command]

        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    @discardableResult
    static func checked(_ command: String, step: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Shell.sh)
        process.arguments = ["-c", command]

        let errorPath = NSTemporaryDirectory() + "omni-stderr-\(UUID().uuidString)"
        _ = FileManager.default.createFile(atPath: errorPath, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: errorPath) }

        let outPipe = Pipe()
        process.standardOutput = outPipe
        if let errorHandle = FileHandle(forWritingAtPath: errorPath) {
            process.standardError = errorHandle
        }

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let out = (String(data: outData, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard process.terminationStatus == 0 else {
            let err = ((try? String(contentsOfFile: errorPath, encoding: .utf8)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ShellError.failed(step, [err, out].filter { !$0.isEmpty }
                .joined(separator: "\n"))
        }
        return out
    }

    /// Runs an executable directly. Arguments are passed as a vector, so no shell
    /// reinterprets metacharacters.
    @discardableResult
    static func exec(_ launchPath: String,
                     _ arguments: [String],
                     environment: [String: String]? = nil,
                     quiet: Bool = true) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        let pipe = Pipe()
        if quiet {
            process.standardOutput = pipe
            process.standardError = pipe
        }
        try process.run()

        var output = ""
        if quiet {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            output = String(data: data, encoding: .utf8) ?? ""
        }
        process.waitUntilExit()

        return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum ShellError: LocalizedError {
    case failed(String, String)

    var errorDescription: String? {
        switch self {
        case .failed(let step, let detail): return "\(step) failed:\n\(detail)"
        }
    }
}

enum AndroidError: LocalizedError {
    case missing(String)
    case failed(String, String)

    var errorDescription: String? {
        switch self {
        case .missing(let what): return what
        case .failed(let step, let detail): return "\(step) failed:\n\(detail)"
        }
    }
}

// MARK: - Toolchain

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Sets the flag; returns what it was.
    func swap(_ new: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let old = value; value = new; return old
    }
}

struct AndroidToolchain {
    /// "using swift.org toolchain at ..." once a run, not once a lookup.
    static let announcedSwift = OnceFlag()

    let root: String
    let buildToolsVersion = "36.0.0"
    /// The API level compiled against and targeted. Play takes uploads only from apps
    /// targeting a recent level: raise this (and the archive below) once a year.
    let platformAPI = "36"
    let platformArchive = "platform-36_r02.zip"
    let bundletoolVersion = "1.18.3"

    private let fm = FileManager.default
    private let env = ProcessInfo.processInfo.environment

    init() {
        let home = fm.homeDirectoryForCurrentUser.path
        root = env["OMNI_TOOLCHAIN"] ?? "\(home)/.omni/toolchain"
    }

    /// The only two host tags the NDK ships.
    var ndkHostTag: String {
        #if os(macOS)
            return "darwin-x86_64"
        #else
            return "linux-x86_64"
        #endif
    }

    /// platform-tools and the NDK use "darwin"...
    private var osSlug: String {
        #if os(macOS)
            return "darwin"
        #else
            return "linux"
        #endif
    }

    /// build-tools archives use "macosx"; the wrong slug 404s.
    private var buildToolsSlug: String {
        #if os(macOS)
            return "macosx"
        #else
            return "linux"
        #endif
    }

    /// Some Android binaries are x86_64-only. OMNI_X86_SHIM names a launcher
    /// (e.g. qemu-x86_64) for hosts that cannot run them natively.
    private var x86Shim: [String] {
        guard let shim = env["OMNI_X86_SHIM"], !shim.isEmpty else { return [] }
        return shim.split(separator: " ").map(String.init)
    }

    func runHostTool(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let shim = x86Shim
        if shim.isEmpty {
            return try Shell.exec(tool, arguments)
        }
        return try Shell.exec(shim[0], Array(shim.dropFirst()) + [tool] + arguments)
    }

    // MARK: Downloads

    /// Total size after redirects, or nil if the server does not say.
    private func contentLength(of url: String) -> Int64? {
        guard let head = try? Shell.exec("/usr/bin/curl", ["-sIL", url]) else { return nil }
        // Split on isNewline: Swift treats CRLF as one Character.
        let lengths = head.output
            .split(whereSeparator: \.isNewline)
            .filter { $0.lowercased().hasPrefix("content-length:") }
            // HTTP header lines end with CRLF; the \r breaks Int64 conversion.
            .compactMap { Int64($0.split(separator: ":").last?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") }
        return lengths.last
    }

    private func renderProgress(label: String,
                                expected: Int64?,
                                while running: () -> Bool,
                                bytesSoFar: () -> Int64) {
        // STDOUT_FILENO: Swift 6 will not read the mutable C `stdout` global.
        guard isatty(STDOUT_FILENO) == 1 else {
            Console.info("fetching \(label)")
            while running() { Thread.sleep(forTimeInterval: 0.2) }
            return
        }

        let width = 28
        func draw(_ done: Int64) {
            let mb = Double(done) / 1_048_576
            var line: String
            if let expected, expected > 0 {
                let fraction = min(1.0, Double(done) / Double(expected))
                let filled = Int((Double(width) * fraction).rounded())
                let bar = String(repeating: "█", count: filled)
                    + String(repeating: "░", count: width - filled)
                line = String(format: "  %@ %3.0f%%  %.0f/%.0f MB  %@",
                              bar, fraction * 100, mb,
                              Double(expected) / 1_048_576, label)
            } else {
                // Unknown total: animate rather than sit empty.
                let filled = min(width, Int(mb / 8))
                let bar = String(repeating: "█", count: filled)
                    + String(repeating: "░", count: width - filled)
                line = String(format: "  %@  %.0f MB  %@", bar, mb, label)
            }
            FileHandle.standardOutput.write(Data(("\r" + line + "\u{1B}[K").utf8))
        }

        Console.info("\(label)")
        while running() {
            draw(bytesSoFar())
            Thread.sleep(forTimeInterval: 0.2)
        }
        draw(bytesSoFar())
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

    /// Fetches only URLs pinned in ToolchainLock, and checks the hash after
    /// downloading and again each time a cached copy is reused.
    func download(_ url: String, to destination: String, label: String) throws {
        guard ToolchainLock.sha256[url] != nil else {
            throw AndroidError.failed("downloading \(label)", "\(url) has no SHA-256 in ToolchainLock.swift")
        }
        if fm.fileExists(atPath: destination) {
            if let problem = ToolchainLock.rejection(of: destination, from: url) {
                throw AndroidError.failed("checking \(label)", problem)
            }
            return
        }
        try fm.createDirectory(atPath: (destination as NSString).deletingLastPathComponent,
                               withIntermediateDirectories: true)

        // Moved into place only on success: a partial file at `destination` would be
        // mistaken for a complete download next run.
        let partial = destination + ".part"
        try? fm.removeItem(atPath: partial)

        // --retry without --retry-all-errors: a 404 just repeats.
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-fsSL", "--retry", "3", "--retry-delay", "2", "-o", partial, url]

        let errors = Pipe()
        curl.standardError = errors
        curl.standardOutput = Pipe()
        try curl.run()

        renderProgress(label: label, expected: contentLength(of: url), while: { curl.isRunning },
                       bytesSoFar: { (try? fm.attributesOfItem(atPath: partial)[.size] as? Int64) ?? 0 })

        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else {
            let detail = String(data: errors.fileHandleForReading.readDataToEndOfFile(),
                                encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? fm.removeItem(atPath: partial)
            throw AndroidError.failed("downloading \(label)", detail.isEmpty
                ? "curl exited with status \(curl.terminationStatus)" : detail)
        }

        if let problem = ToolchainLock.rejection(of: partial, from: url) {
            throw AndroidError.failed("checking \(label)", problem)
        }
        try fm.moveItem(atPath: partial, toPath: destination)
    }

    private func unzip(_ archive: String, into directory: String) throws {
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        _ = try Shell.exec("/usr/bin/unzip", ["-q", "-o", archive, "-d", directory])
    }

    /// The platform-tools omni downloads; pinned in ToolchainLock.
    static let platformToolsVersion = "37.0.3"

    /// adb, downloaded if the host has none.
    func adb() throws -> String {
        let cached = "\(root)/platform-tools/adb"
        if fm.isExecutableFile(atPath: cached) { return cached }

        if let onPath = try? Shell.run("command -v adb"), !onPath.isEmpty,
           fm.isExecutableFile(atPath: onPath) {
            return onPath
        }

        let version = Self.platformToolsVersion
        let archive = "\(root)/platform-tools-\(version).zip"
        try download("https://dl.google.com/android/repository/platform-tools_r\(version)-\(osSlug).zip",
                     to: archive, label: "platform-tools \(version)")
        try unzip(archive, into: root)
        _ = try? Shell.exec("/bin/chmod", ["+x", cached])

        guard fm.isExecutableFile(atPath: cached) else {
            throw AndroidError.missing("adb could not be installed at \(cached)")
        }
        return cached
    }

    /// build-tools, which carry aapt2, zipalign, d8 and apksigner.
    func buildTools() throws -> String {
        let dir = "\(root)/build-tools/\(buildToolsVersion)"
        if fm.fileExists(atPath: "\(dir)/aapt2") { return dir }

        let archive = "\(root)/build-tools-\(buildToolsVersion).zip"
        try download("https://dl.google.com/android/repository/build-tools_r36_\(buildToolsSlug).zip",
                     to: archive, label: "build-tools \(buildToolsVersion)")
        try unzip(archive, into: "\(root)/build-tools-staging")

        // The directory name differs per release.
        let staging = "\(root)/build-tools-staging"
        guard let inner = (try? fm.contentsOfDirectory(atPath: staging))?.first else {
            throw AndroidError.missing("build-tools archive was empty")
        }
        try? fm.removeItem(atPath: dir)
        try fm.createDirectory(atPath: "\(root)/build-tools", withIntermediateDirectories: true)
        try fm.moveItem(atPath: "\(staging)/\(inner)", toPath: dir)
        try? fm.removeItem(atPath: staging)
        return dir
    }

    /// android.jar for the compile-time API surface.
    func platformJar() throws -> String {
        let jar = "\(root)/platforms/android-\(platformAPI)/android.jar"
        if fm.fileExists(atPath: jar) { return jar }

        // Named for the level: download() keeps whatever is already at `archive`.
        let archive = "\(root)/platform-\(platformAPI).zip"
        try download("https://dl.google.com/android/repository/\(platformArchive)",
                     to: archive, label: "android-\(platformAPI) platform")
        try unzip(archive, into: "\(root)/platform-staging")

        let staging = "\(root)/platform-staging"
        guard let inner = (try? fm.contentsOfDirectory(atPath: staging))?.first else {
            throw AndroidError.missing("platform archive was empty")
        }
        try fm.createDirectory(atPath: "\(root)/platforms", withIntermediateDirectories: true)
        try? fm.removeItem(atPath: "\(root)/platforms/android-\(platformAPI)")
        try fm.moveItem(atPath: "\(staging)/\(inner)",
                        toPath: "\(root)/platforms/android-\(platformAPI)")
        try? fm.removeItem(atPath: staging)
        return jar
    }

    /// Adoptium's arch slug; their API needs no account.
    private var adoptiumArch: String {
        #if arch(arm64)
            return "aarch64"
        #else
            return "x64"
        #endif
    }

    private var adoptiumOS: String {
        #if os(macOS)
            return "mac"
        #else
            return "linux"
        #endif
    }

    /// The oldest NDK whose libc++_shared.so the Swift 6.4 runtime can load:
    /// libswiftCore.so needs std::__ndk1::__hash_memory, which r28 and r29
    /// lack. The APK ships the NDK's libc++, so an older one builds fine and
    /// then dies at launch with "cannot locate symbol".
    static let minimumNDKMajor = 30

    /// The NDK omni downloads when ANDROID_NDK_HOME is unset.
    static let ndkVersion = "r30"

    /// ANDROID_NDK_HOME if set, else omni's own copy if it's been downloaded.
    /// `major` is nil when source.properties can't be read.
    func installedNDK() -> (path: String, major: Int?, fromEnv: Bool)? {
        if let fromEnv = env["ANDROID_NDK_HOME"], fm.fileExists(atPath: fromEnv) {
            return (fromEnv, ndkMajor(fromEnv), true)
        }
        let own = "\(root)/android-ndk-\(Self.ndkVersion)"
        guard fm.fileExists(atPath: "\(own)/source.properties") else { return nil }
        return (own, ndkMajor(own), false)
    }

    /// The NDK, downloaded if ANDROID_NDK_HOME is unset.
    func ndk() throws -> String {
        if let fromEnv = env["ANDROID_NDK_HOME"], fm.fileExists(atPath: fromEnv) {
            if let major = ndkMajor(fromEnv), major < Self.minimumNDKMajor {
                throw AndroidError.missing("""
                    ANDROID_NDK_HOME is NDK r\(major), but the Swift runtime needs
                    r\(Self.minimumNDKMajor) or newer: with an older NDK's libc++
                    the app crashes at launch. Unset ANDROID_NDK_HOME to let omni
                    download r\(Self.minimumNDKMajor), or point it at a newer NDK.
                    """)
            }
            return fromEnv
        }

        let version = Self.ndkVersion
        let installed = "\(root)/android-ndk-\(version)"
        if fm.fileExists(atPath: "\(installed)/source.properties") {
            stripPythonInstallers(installed)
            return installed
        }

        let archive = "\(root)/ndk-\(version).zip"
        let url = "https://dl.google.com/android/repository/android-ndk-\(version)-\(osSlug).zip"
        try download(url, to: archive, label: "Android NDK \(version) (~700MB)")
        try unzip(archive, into: root)

        guard fm.fileExists(atPath: "\(installed)/source.properties") else {
            throw AndroidError.missing("""
                Could not install the Android NDK automatically.
                Download it and point ANDROID_NDK_HOME at it:

                  curl -fsSLO \(url)
                  shasum -a 256 android-ndk-\(version)-\(osSlug).zip   # should be \(ToolchainLock.sha256[url] ?? "")
                  unzip -q android-ndk-\(version)-\(osSlug).zip -d ~/.omni/toolchain
                  export ANDROID_NDK_HOME=~/.omni/toolchain/android-ndk-\(version)
                """)
        }
        stripPythonInstallers(installed)
        return installed
    }

    /// The NDK's major version from source.properties ("Pkg.Revision = 30.0.x").
    func ndkMajor(_ ndk: String) -> Int? {
        guard let text = try? String(contentsOfFile: "\(ndk)/source.properties", encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("Pkg.Revision") }),
              let value = line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces),
              let major = value.split(separator: ".").first.flatMap({ Int($0) })
        else { return nil }
        return major
    }

    /// The NDK's Python without pip and setuptools (NDKPython says why).
    private func stripPythonInstallers(_ ndk: String) {
        let gone = NDKPython.stripInstallers(ndk: ndk, hostTag: ndkHostTag)
        if !gone.isEmpty {
            Console.info("removed the NDK Python's package installers (pip, setuptools): nothing builds with them, and their CA store is out of date")
        }
    }

    /// Whether `home` holds a real JDK. On macOS, /usr/bin/javac is a stub that
    /// exists without any JDK installed and fails with "Unable to locate a Java
    /// Runtime", so /usr never counts.
    private func isJDK(_ home: String) -> Bool {
        #if os(macOS)
            if (home as NSString).standardizingPath == "/usr" { return false }
        #endif
        return fm.isExecutableFile(atPath: "\(home)/bin/javac")
    }

    /// JAVA_HOME, the macOS java_home registry, Android Studio's bundled JBR,
    /// a JDK on PATH, or a Temurin build from Adoptium.
    func jdkHome() throws -> String {
        if let home = installedJDK() { return home }
        return try installJDK()
    }

    /// A JDK already on this machine, or nil. Downloads nothing.
    func installedJDK() -> String? {
        if let home = env["JAVA_HOME"], isJDK(home) {
            return home
        }

        #if os(macOS)
            // Lists installed JDKs (Temurin, Zulu, Homebrew casks, ...); exits
            // non-zero and prints nothing useful when there are none.
            if let result = try? Shell.exec("/usr/libexec/java_home", []),
               result.status == 0, isJDK(result.output) {
                return result.output
            }
            // Homebrew's openjdk formulae are keg-only: neither linked onto
            // PATH nor registered with java_home, so look in the kegs.
            for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
                let kegs = ((try? fm.contentsOfDirectory(atPath: prefix)) ?? [])
                    .filter { $0 == "openjdk" || $0.hasPrefix("openjdk@") }
                    .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                for keg in kegs {
                    let home = "\(prefix)/\(keg)/libexec/openjdk.jdk/Contents/Home"
                    if isJDK(home) { return home }
                }
            }
            for app in ["/Applications/Android Studio.app",
                        "\(NSHomeDirectory())/Applications/Android Studio.app"] {
                let jbr = "\(app)/Contents/jbr/Contents/Home"
                if isJDK(jbr) { return jbr }
            }
        #endif

        if let javac = try? Shell.run("command -v javac"), !javac.isEmpty {
            // Follow symlinks (Homebrew, update-alternatives), then
            // <home>/bin/javac -> <home>
            let real = (javac as NSString).resolvingSymlinksInPath
            let home = ((real as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            if isJDK(home) { return home }
        }

        // Cached from a previous run?
        if let entries = try? fm.contentsOfDirectory(atPath: root) {
            for entry in entries where entry.hasPrefix("jdk-") {
                for candidate in ["\(root)/\(entry)/Contents/Home", "\(root)/\(entry)"] {
                    if fm.isExecutableFile(atPath: "\(candidate)/bin/javac") { return candidate }
                }
            }
        }
        return nil
    }

    /// The Temurin release omni downloads; pinned in ToolchainLock.
    static let jdkRelease = "jdk-21.0.13.1+2"

    /// Temurin 21 from Adoptium into the toolchain directory.
    private func installJDK() throws -> String {
        let release = Self.jdkRelease
        let url = "https://api.adoptium.net/v3/binary/version/"
            + "\(release.replacingOccurrences(of: "+", with: "%2B"))/"
            + "\(adoptiumOS)/\(adoptiumArch)/jdk/hotspot/normal/eclipse"
        let archive = "\(root)/temurin-\(release).tar.gz"
        try download(url, to: archive, label: "Temurin \(release)")

        let extract = try Shell.exec("/usr/bin/tar", ["xzf", archive, "-C", root])
        guard extract.status == 0 else {
            throw AndroidError.failed("extracting the JDK", extract.output)
        }

        if let entries = try? fm.contentsOfDirectory(atPath: root) {
            for entry in entries where entry.hasPrefix("jdk-") {
                // macOS bundles are jdk-21.x/Contents/Home; Linux is flat.
                for candidate in ["\(root)/\(entry)/Contents/Home", "\(root)/\(entry)"] {
                    if fm.isExecutableFile(atPath: "\(candidate)/bin/javac") { return candidate }
                }
            }
        }

        throw AndroidError.missing("""
            Could not install a JDK automatically. Install one (17 or newer) and
            set JAVA_HOME, for example:

              macOS:  brew install --cask temurin@21
              Debian: sudo apt install openjdk-21-jdk-headless
              manual: \(url)
            """)
    }

    func java(_ tool: String) throws -> String {
        let home = try jdkHome()
        let path = "\(home)/bin/\(tool)"
        guard fm.isExecutableFile(atPath: path) else {
            throw AndroidError.missing("\(tool) not found in \(home)/bin")
        }
        return path
    }

    /// Xcode's compiler prints "swiftlang-"; swift.org's doesn't.
    private func isSwiftOrg(_ candidate: String) -> Bool {
        guard fm.isExecutableFile(atPath: candidate),
              let result = try? Shell.exec(candidate, ["--version"]),
              result.status == 0 else { return false }
        return !result.output.contains("swiftlang-")
    }

    /// Where omni looks for a swift.org toolchain, best first.
    private func swiftOrgCandidates() -> [String] {
        var candidates = ["\(NSHomeDirectory())/.swiftly/bin/swift"]
        for toolchains in ["\(NSHomeDirectory())/Library/Developer/Toolchains",
                           "/Library/Developer/Toolchains"] {
            let entries = (try? fm.contentsOfDirectory(atPath: toolchains)) ?? []
            candidates += entries
                .filter { $0.hasSuffix(".xctoolchain") }
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(toolchains)/\($0)/usr/bin/swift" }
        }
        return candidates
    }

    /// A swift.org `swift` already on this machine, or nil. OMNI_SWIFT wins
    /// even when it's wrong, so swiftExecutable can say so.
    func installedSwiftOrg() -> String? {
        if let override = env["OMNI_SWIFT"] { return isSwiftOrg(override) ? override : nil }
        if let onPath = try? Shell.run("command -v swift"), isSwiftOrg(onPath) { return onPath }
        return swiftOrgCandidates().first(where: isSwiftOrg)
    }

    /// The swift.org release omni installs when there's none: one with an
    /// Android SDK, pinned in ToolchainLock.
    static let swiftOrgVersion = "6.4.3"

    #if os(macOS)
    /// Installs swift.org's toolchain package for this user only:
    /// ~/Library/Developer/Toolchains, no administrator password, and Xcode's
    /// own Swift is left alone. Returns the new `swift`.
    @discardableResult
    func installSwiftOrg(version: String) throws -> String {
        let name = "swift-\(version)-RELEASE"
        let url = "https://download.swift.org/swift-\(version)-release/xcode/\(name)/\(name)-osx.pkg"
        let pkg = "\(root)/\(name)-osx.pkg"
        try download(url, to: pkg, label: "Swift \(version) toolchain")

        // The hash pins the file; the signature says it's swift.org's, as Apple knows it.
        let signature = try Shell.exec("/usr/sbin/pkgutil", ["--check-signature", pkg])
        guard signature.status == 0,
              signature.output.contains("Status: signed by a developer certificate issued by Apple"),
              signature.output.contains("1. \(ToolchainLock.swiftPackageSigner)") else {
            try? fm.removeItem(atPath: pkg)
            throw AndroidError.failed("checking the Swift \(version) package's signature", """
                expected a valid signature by \(ToolchainLock.swiftPackageSigner); pkgutil said:
                \(signature.output)
                """)
        }

        let install = try Shell.exec("/usr/sbin/installer",
                                     ["-pkg", pkg, "-target", "CurrentUserHomeDirectory"])
        try? fm.removeItem(atPath: pkg)
        let swift = "\(NSHomeDirectory())/Library/Developer/Toolchains/\(name).xctoolchain/usr/bin/swift"
        guard install.status == 0, isSwiftOrg(swift) else {
            throw AndroidError.failed("installing Swift \(version)", install.output)
        }
        return swift
    }
    #endif

    /// A swift.org `swift`, even if PATH resolves to Xcode's: Xcode's compiler
    /// cannot read the Android SDK's modules.
    func swiftExecutable() throws -> String {
        if let override = env["OMNI_SWIFT"] {
            guard isSwiftOrg(override) else {
                throw AndroidError.missing("OMNI_SWIFT=\(override) is not a swift.org toolchain.")
            }
            return override
        }

        if let onPath = try? Shell.run("command -v swift"), isSwiftOrg(onPath) {
            return onPath
        }

        let candidates = swiftOrgCandidates()
        if let found = candidates.first(where: isSwiftOrg) {
            if !AndroidToolchain.announcedSwift.swap(true) {
                Console.info("using swift.org toolchain at \(found)")
            }
            return found
        }

        let active = (try? Shell.run("swift --version")) ?? "(none on PATH)"
        throw AndroidError.missing("""
            Cross-compiling for Android needs a swift.org toolchain. The active
            one is Xcode's, and no swift.org toolchain was found:

              \(active.split(whereSeparator: \.isNewline).first.map(String.init) ?? active)

            Even at the same version number these are different compiler builds,
            and the Android SDK's modules come from swift.org, so Xcode's
            compiler refuses them.

            omni installs one for you (for your user only, no password):

              omni doctor -p android --fix

            Looked in:
            \(candidates.map { "  " + $0 }.joined(separator: "\n"))

            Set OMNI_SWIFT to a swift binary directly if it lives elsewhere.
            Xcode stays untouched for your macOS and iOS builds.
            """)
    }

    /// The version of the toolchain that will actually be used.
    func toolchainVersion() throws -> String {
        let swift = try swiftExecutable()
        let output = (try? Shell.exec(swift, ["--version"]).output) ?? ""
        guard !output.isEmpty else {
            throw AndroidError.missing("""
                No Swift toolchain found. omni installs one for you:

                  omni doctor -p android --fix
                """)
        }
        // Anchor on "Swift version": swift prints a driver version first
        // (swift-driver version: 1.148.6 Apple Swift version 6.3.3).
        guard let range = output.range(of: #"Swift version [0-9]+(\.[0-9]+)*"#,
                                       options: .regularExpression) else {
            throw AndroidError.missing("""
                Could not read a Swift version from:
                \(output)
                """)
        }
        let version = output[range]
            .replacingOccurrences(of: "Swift version ", with: "")

        return version
    }

    /// Every directory SwiftPM may keep installed SDKs in. Both can exist at once
    /// with bundles split between them.
    private func swiftSDKsDirectories() -> [String] {
        let candidates = [
            "\(NSHomeDirectory())/Library/org.swift.swiftpm/swift-sdks",
            "\(NSHomeDirectory())/.swiftpm/swift-sdks"
        ]
        return candidates.filter { fm.fileExists(atPath: $0) }
    }

    /// The installed artifactbundle for a Swift version, if present.
    func androidBundle(version: String) -> String? {
        for directory in swiftSDKsDirectories() {
            guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { continue }
            if let match = entries.first(where: {
                $0.contains("swift-\(version)-RELEASE") && $0.lowercased().contains("android")
            }) {
                return "\(directory)/\(match)"
            }
        }
        return nil
    }

    /// Bundle directory names actually present, for diagnostics.
    func installedAndroidBundles() -> [String] {
        let directories = swiftSDKsDirectories()
        guard !directories.isEmpty else { return ["(no Swift SDK directory found)"] }

        var found: [String] = []
        for directory in directories {
            guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { continue }
            found += entries
                .filter { $0.lowercased().contains("android") }
                .map { "\(directory)/\($0)" }
        }
        return found.isEmpty ? ["(none)"] : found
    }

    func scopedSDKDirectory(version: String) throws -> String? {
        guard let bundle = androidBundle(version: version) else { return nil }

        let scope = "\(root)/sdk-scope-\(version)"
        try? fm.removeItem(atPath: scope)
        try fm.createDirectory(atPath: scope, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: "\(scope)/\((bundle as NSString).lastPathComponent)",
                                  withDestinationPath: bundle)
        return scope
    }

    /// Where the Swift runtime .so files for an ABI live inside the bundle.
    func swiftRuntimeDirectory(version: String, arch: String) -> String? {
        guard let bundle = androidBundle(version: version) else { return nil }
        let path = "\(bundle)/swift-android/swift-resources/usr/lib/swift-\(arch)/android"
        return fm.fileExists(atPath: path) ? path : nil
    }

    /// SDK and compiler versions must match exactly.
    @discardableResult
    func ensureSwiftAndroidSDK() throws -> String {
        let version = try toolchainVersion()

        if androidBundle(version: version) != nil {
            try ensureNDKSysroot(version: version)
            return version
        }

        // SwiftPM may otherwise resolve the triple to one of these.
        let installed = (try? Shell.exec(try swiftExecutable(), ["sdk", "list"]).output) ?? ""
        let stale = installed
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased().contains("android") }

        guard let checksum = ToolchainLock.swiftAndroidSDK[version] else {
            throw AndroidError.missing("""
                No Swift SDK for Android matching your toolchain (Swift \(version)):
                ToolchainLock.swift pins no checksum for that version, so it isn't installed.
                Add it there (how is in its comment), or use a pinned version:
                \(ToolchainLock.swiftAndroidSDK.keys.sorted().joined(separator: ", ")).

                \(stale.isEmpty ? "" : "Installed but mismatched: \(stale.joined(separator: ", "))\n")
                The SDK version must equal the compiler version. Either install a
                toolchain that has a published Android SDK, or install the bundle
                manually from https://www.swift.org/install/:

                  swift sdk install <artifactbundle-url> --checksum <sha256>
                """)
        }

        if !stale.isEmpty {
            Console.warning("installed Android SDKs do not match Swift \(version): \(stale.joined(separator: ", "))")
            print("   after this completes, remove the stale one so the right bundle is chosen:")
            for entry in stale { print("     swift sdk remove \(entry)") }
        }

        let url = "https://download.swift.org/swift-\(version)-release/android-sdk/"
            + "swift-\(version)-RELEASE/swift-\(version)-RELEASE_android.artifactbundle.tar.gz"

        // Streamed, not captured: roughly a gigabyte, and SwiftPM prints its own
        // percentages. Swallowing them looks like a hang.
        Console.info("installing the Swift SDK for Android \(version) (~1GB, one time)")
        let install = try Shell.exec(try swiftExecutable(),
            ["sdk", "install", url, "--checksum", checksum], quiet: false)
        guard install.status == 0 else {
            throw AndroidError.failed("swift sdk install", install.output + """


                Install it manually with:
                  swift sdk install \(url) --checksum \(checksum)
                """)
        }

        try ensureNDKSysroot(version: version)
        return version
    }

    /// The SDK ships without a sysroot; skipping the link script yields 'jni.h' not found.
    private func ensureNDKSysroot(version: String) throws {
        guard let bundle = androidBundle(version: version) else { return }

        let sdkDir = "\(bundle)/swift-android"
        if fm.fileExists(atPath: "\(sdkDir)/ndk-sysroot/usr/include/jni.h") { return }

        let script = "\(sdkDir)/scripts/setup-android-sdk.sh"
        guard fm.fileExists(atPath: script) else { return }

        Console.info("linking the SDK sysroot to the NDK")
        let ndkPath = try ndk()
        let result = try Shell.exec("/bin/bash", [script],
                                    environment: ["ANDROID_NDK_HOME": ndkPath])
        guard result.status == 0 else {
            throw AndroidError.failed("linking the NDK sysroot", result.output + """


                Run it manually:
                  ANDROID_NDK_HOME=\(ndkPath) \(script)
                """)
        }
    }

    /// bundletool, which turns a module into an .aab: what Play takes.
    func bundletool() throws -> String {
        let jar = "\(root)/bundletool-\(bundletoolVersion).jar"
        try download("https://github.com/google/bundletool/releases/download/"
                     + "\(bundletoolVersion)/bundletool-all-\(bundletoolVersion).jar",
                     to: jar, label: "bundletool \(bundletoolVersion)")
        return jar
    }

    /// An NDK LLVM tool (llvm-readelf, llvm-strip).
    func llvmTool(_ name: String) throws -> String {
        "\(try ndk())/toolchains/llvm/prebuilt/\(ndkHostTag)/bin/\(name)"
    }

    /// A debug keystore, generated once. Unsigned APKs cannot be installed.
    func debugKeystore() throws -> String {
        let keystore = "\(root)/debug.keystore"
        if fm.fileExists(atPath: keystore) { return keystore }

        Console.info("generating debug keystore")
        let keytool = try java("keytool")
        let result = try Shell.exec(keytool, [
            "-genkeypair", "-keystore", keystore,
            "-storepass", "android", "-keypass", "android",
            "-alias", "omnidebug", "-keyalg", "RSA", "-keysize", "2048",
            "-validity", "10000", "-dname", "CN=Omni Debug"
        ])
        guard result.status == 0 else {
            throw AndroidError.failed("generating keystore", result.output)
        }
        return keystore
    }
}

// MARK: - Builder

/// A store build's version: an optimized, stripped, non-debuggable build signed with
/// the app's upload key.
public struct AndroidRelease {
    /// versionName: what the store and Settings show.
    public let version: String
    /// versionCode: Play takes an upload only if it is higher than every one before.
    public let buildNumber: Int

    public init(version: String, buildNumber: Int) {
        self.version = version
        self.buildNumber = buildNumber
    }
}

public struct AndroidBuilder {
    public let target: String
    public let path: String
    /// omni.json's resolved `flags`, embedded in the generated entry.
    let flags: AppFlags
    /// nil for a debug build, the kind a device runs while developing.
    let release: AndroidRelease?
    /// From --bundle-id. Overrides omni.json's bundleIdentifier.
    let bundleIdentifier: String?

    private let tools = AndroidToolchain()
    private let fm = FileManager.default

    init(target: String, path: String, flags: AppFlags = .none, release: AndroidRelease? = nil,
         bundleIdentifier: String? = nil) {
        self.target = target
        self.path = path
        self.flags = flags
        self.release = release
        self.bundleIdentifier = bundleIdentifier
    }

    /// The manifest, MainActivity and JNI entry point are all generated from
    /// this name, so a different --bundle-id produces a separate app that can
    /// be installed alongside the original.
    func packageName(for product: String) -> String {
        bundleIdentifier
            ?? OmniManifest.load(from: path).bundleIdentifier
            ?? ProcessInfo.processInfo.environment["OMNI_PACKAGE"]
            ?? "com.omniswift.\(product.lowercased())"
    }

    /// The symbol the generated MainActivity's native method resolves to.
    func expectedJNISymbol(for product: String) -> String {
        "Java_" + packageName(for: product).replacingOccurrences(of: ".", with: "_")
            + "_MainActivity_startSwiftEngine"
    }

    /// Named for the app (--output), not the library behind it.
    func apkPath(product: String, abis: [String]) -> String {
        let abi = abis.count == 1 ? abis[0] : "universal"
        return "\(packageRoot())/.omni/android/\(appName(product: product))-\(abi)\(release == nil ? "" : "-release").apk"
    }

    func bundlePath(product: String) -> String {
        "\(packageRoot())/.omni/android/\(appName(product: product)).aab"
    }

    /// Nearest enclosing directory with a Package.swift. --app-path is often an
    /// example subdirectory rather than the package root.
    func packageRoot() -> String {
        var directory = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<12 {
            if fm.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory.path
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        return path
    }

    /// The Omni checkout the app builds against: an enclosing directory for the
    /// examples, else the package's own dependency on Omni, local or fetched.
    func frameworkRoot() -> String? {
        var directory = URL(fileURLWithPath: packageRoot()).standardizedFileURL
        for _ in 0..<12 {
            if isFramework(directory.path) { return directory.path }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }

        // A path: dependency, e.g. an app next to omni rather than inside it.
        var candidates: [String] = []
        if let swift = try? tools.swiftExecutable(),
           let dump = try? Shell.exec(swift,
                ["package", "dump-package", "--package-path", packageRoot()]),
           dump.status == 0,
           let data = dump.output.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let dependencies = json["dependencies"] as? [[String: Any]] {
            for dependency in dependencies {
                for entry in dependency["fileSystem"] as? [[String: Any]] ?? [] {
                    if let path = entry["path"] as? String { candidates.append(path) }
                }
            }
        }
        // A url: dependency lives in SwiftPM's checkouts.
        let checkouts = "\(packageRoot())/.build/checkouts"
        candidates += ((try? fm.contentsOfDirectory(atPath: checkouts)) ?? [])
            .map { "\(checkouts)/\($0)" }
        return candidates.first(where: isFramework)
    }

    private func isFramework(_ directory: String) -> Bool {
        fm.fileExists(atPath: "\(directory)/src/ui/android/OmniEventBridge.java")
    }

    /// The product to build. --output defaults to "App", so an unmatched name
    /// falls back to the sole dynamic library product.
    func resolveProduct() throws -> String {
        let root = packageRoot()
        guard fm.fileExists(atPath: "\(root)/Package.swift") else {
            throw AndroidError.missing(
                "No Package.swift found at \(path) or in any parent directory.")
        }

        let dump = try Shell.exec(try tools.swiftExecutable(),
            ["package", "dump-package", "--package-path", root])
        guard dump.status == 0,
              let data = dump.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let products = json["products"] as? [[String: Any]] else {
            throw AndroidError.failed("reading the package manifest", dump.output)
        }

        var dynamicLibraries: [String] = []
        var everything: [String] = []
        for entry in products {
            guard let name = entry["name"] as? String else { continue }
            everything.append(name)
            if let type = entry["type"] as? [String: Any],
               let library = type["library"] as? [String],
               library.contains("dynamic") {
                dynamicLibraries.append(name)
            }
        }

        if dynamicLibraries.contains(target) { return target }

        if dynamicLibraries.count == 1 {
            let only = dynamicLibraries[0]
            // Naming one of the package's own products (the app's executable) is
            // the usual case, not a mistake worth a line.
            if target != "App" && !everything.contains(target) {
                Console.info("no dynamic library product named '\(target)'; using '\(only)'")
            }
            return only
        }

        if dynamicLibraries.isEmpty {
            throw AndroidError.missing("""
                This package has no dynamic library product, which Android needs
                because the JVM loads the app as a shared library.

                Add one to Package.swift:
                    .library(name: "MyApp", type: .dynamic, targets: ["MyApp"])

                Products found: \(everything.isEmpty ? "none" : everything.joined(separator: ", "))
                """)
        }

        throw AndroidError.missing("""
            This package has several dynamic library products, so pick one:

              omni build --platform android --output <name>

            Available: \(dynamicLibraries.joined(separator: ", "))
            """)
    }

    func triple(for abi: String) throws -> String {
        switch abi {
        case "arm64-v8a": return "aarch64-unknown-linux-android28"
        case "x86_64":    return "x86_64-unknown-linux-android28"
        case "armeabi-v7a": return "armv7-unknown-linux-android28"
        default: throw AndroidError.missing("unsupported ABI: \(abi)")
        }
    }

    func swiftArch(for abi: String) throws -> String {
        switch abi {
        case "arm64-v8a": return "aarch64"
        case "x86_64":    return "x86_64"
        case "armeabi-v7a": return "armv7"
        default: throw AndroidError.missing("unsupported ABI: \(abi)")
        }
    }

    func ndkLibDir(for abi: String) throws -> String {
        switch abi {
        case "arm64-v8a": return "aarch64-linux-android"
        case "x86_64":    return "x86_64-linux-android"
        case "armeabi-v7a": return "arm-linux-androideabi"
        default: throw AndroidError.missing("unsupported ABI: \(abi)")
        }
    }

    /// Contents only: copyItem replicates permissions, which 9p and SMB refuse.
    private func copyFile(_ source: String, to destination: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: source))
        try data.write(to: URL(fileURLWithPath: destination))
    }

    /// Locates the `App` conforming type so the JNI entry can name it.
    func findAppType(in root: String) throws -> (type: String, directory: String) {
        if let explicit = ProcessInfo.processInfo.environment["OMNI_APP_TYPE"],
           let anySource = enumerateSwiftSources(root).first {
            return (explicit, (anySource as NSString).deletingLastPathComponent)
        }

        for file in enumerateSwiftSources(root) {
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            guard let range = text.range(
                of: #"struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*App\b"#,
                options: .regularExpression) else { continue }

            let declaration = String(text[range])
            let name = declaration
                .replacingOccurrences(of: #"struct\s+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s*:\s*App\b"#, with: "", options: .regularExpression)
            return (name, (file as NSString).deletingLastPathComponent)
        }

        throw AndroidError.missing("""
            No type conforming to App was found under \(root).

            An Omni app declares one, exactly as it does on iOS:

                struct MyApp: App {
                    var body: some View { ContentView() }
                }

            Set OMNI_APP_TYPE to name it explicitly if it lives elsewhere.
            """)
    }

    private func enumerateSwiftSources(_ root: String) -> [String] {
        guard let walker = fm.enumerator(atPath: root) else { return [] }
        return walker.compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.hasPrefix(".") }
            .filter { !$0.contains("/.build/") && !$0.contains(".omni/") }
            .filter { $0 != "Package.swift" }
            .map { "\(root)/\($0)" }
    }

    /// Writes the JNI entry point beside the app declaration for the build, then
    /// removes it. Keeps @_cdecl/JNIEnv/jobject out of application sources.
    func writeAndroidEntry(appType: String, directory: String, product: String) throws -> String {
        let path = "\(directory)/OmniAndroidEntry.generated.swift"
        // Compiled in, not an APK asset: Swift has no AssetManager of its own.
        // Base64, so no value needs escaping inside a Swift literal.
        let installFlags = flags.isEmpty ? ""
            : "Flags.install(base64: \"\(try flags.json().base64EncodedString())\")\n    "
        let source = """
        // Generated by `omni build --platform android`. Do not edit; this file
        // is written before the build and removed after it.
        #if os(Android)
        import OmniUI
        import CAndroid

        // @MainActor on the function: a closure boundary trips Swift 6's sending check.
        @_cdecl("\(expectedJNISymbol(for: product))")
        @MainActor
        public func omniAndroidMain(
            _ env: UnsafeMutablePointer<JNIEnv?>?,
            _ thiz: jobject?,
            _ activity: jobject?
        ) {
            \(installFlags)OmniAndroid.launch(\(appType)(), env: env, activity: activity)
        }
        #endif

        """
        try source.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// Every ABI Play serves. arm64-v8a is nearly every phone; armeabi-v7a the
    /// 32-bit ones still sold cheap; x86_64 emulators and Chromebooks.
    public static let allABIs = ["arm64-v8a", "armeabi-v7a", "x86_64"]

    /// "all", or a comma-separated list: OMNI_ABI and --abi.
    public static func abis(_ spec: String) throws -> [String] {
        if spec == "all" { return allABIs }
        let abis = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !abis.isEmpty else { throw AndroidError.missing("no ABI given") }
        for abi in abis where !allABIs.contains(abi) {
            throw AndroidError.missing("unsupported ABI: \(abi) (one of \(allABIs.joined(separator: ", ")), or all)")
        }
        return abis
    }

    public func build() throws {
        try buildAPK(abis: Self.abis(ProcessInfo.processInfo.environment["OMNI_ABI"] ?? "arm64-v8a"))
    }

    @discardableResult
    public func build(abi: String) throws -> String {
        try buildAPK(abis: [abi])
    }

    /// An installable .apk carrying every ABI in `abis`: for a device, or a store
    /// that takes APKs. Play wants buildBundle's .aab.
    @discardableResult
    public func buildAPK(abis: [String]) throws -> String {
        let staged = try stage(abis: abis, protoResources: false)
        let stage = staged.directory

        // Add dex + native libs, align, sign.
        try? fm.removeItem(atPath: "\(stage)/unsigned.apk")
        try copyFile(staged.linked, to: "\(stage)/unsigned.apk")
        try copyFile("\(stage)/dex/classes.dex", to: "\(stage)/classes.dex")

        // Native libraries stored, not deflated (-0), and zipalign -P 16 puts each on
        // a 16 KB boundary: with extractNativeLibs="false" Android maps them straight
        // out of the APK, so a phone keeps one copy of them, not the APK's and an
        // extracted one, and a 16 KB-page kernel can map them at all.
        let zip = try Shell.exec("/bin/sh", ["-c",
            "cd \(shellQuote(stage)) && zip -q unsigned.apk classes.dex && zip -q -0 -r unsigned.apk lib"])
        guard zip.status == 0 else { throw AndroidError.failed("zip", zip.output) }

        let buildTools = try tools.buildTools()
        let aligned = "\(stage)/aligned.apk"
        try? fm.removeItem(atPath: aligned)
        let zipalign = try tools.runHostTool("\(buildTools)/zipalign",
            ["-f", "-P", "16", "4", "\(stage)/unsigned.apk", aligned])
        guard zipalign.status == 0 else { throw AndroidError.failed("zipalign", zipalign.output) }

        let output = apkPath(product: staged.product, abis: abis)
        // apksigner throws if the parent directory does not already exist.
        try fm.createDirectory(atPath: (output as NSString).deletingLastPathComponent,
                               withIntermediateDirectories: true)
        try? fm.removeItem(atPath: output)
        let signing = try self.signing()
        let signer = try Shell.exec(try tools.java("java"), [
            "-cp", "\(buildTools)/lib/apksigner.jar", "com.android.apksigner.ApkSignerTool",
            "sign", "--ks", signing.keystore, "--ks-key-alias", signing.alias,
            "--ks-pass", signing.storePassword.apksigner, "--key-pass", signing.keyPassword.apksigner,
            "--min-sdk-version", "28", "--out", output, aligned
        ])
        guard signer.status == 0 else { throw AndroidError.failed("apksigner", signer.output) }

        Console.success("\(output)")
        return output
    }

    /// A signed .aab for Play, every ABI in it. Play cuts it into APKs per device,
    /// each carrying only that device's ABI and density.
    @discardableResult
    public func buildBundle(abis: [String] = allABIs) throws -> String {
        let staged = try stage(abis: abis, protoResources: true)
        let stage = staged.directory

        // A bundle module: the proto-format link's manifest under manifest/, its
        // resources.pb, res/ and assets/ where they were, plus dex/ and lib/.
        let module = "\(stage)/module"
        try? fm.removeItem(atPath: module)
        try fm.createDirectory(atPath: "\(module)/manifest", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(module)/dex", withIntermediateDirectories: true)
        let unpack = try Shell.exec("/usr/bin/unzip", ["-q", "-o", staged.linked, "-d", module])
        guard unpack.status == 0 else { throw AndroidError.failed("unzip", unpack.output) }
        try fm.moveItem(atPath: "\(module)/AndroidManifest.xml",
                        toPath: "\(module)/manifest/AndroidManifest.xml")
        try copyFile("\(stage)/dex/classes.dex", to: "\(module)/dex/classes.dex")
        try fm.copyItem(atPath: "\(stage)/lib", toPath: "\(module)/lib")

        try? fm.removeItem(atPath: "\(stage)/base.zip")
        let zip = try Shell.exec("/bin/sh", ["-c", "cd \(shellQuote(module)) && zip -q -r ../base.zip ."])
        guard zip.status == 0 else { throw AndroidError.failed("zip", zip.output) }

        // Native libraries stored and 16 KB-aligned in every APK Play cuts from this,
        // for the reason buildAPK gives.
        let config = "\(stage)/BundleConfig.json"
        try """
        {"optimizations": {"uncompressNativeLibraries": {"enabled": true, "alignment": "PAGE_ALIGNMENT_16K"}}}
        """.write(toFile: config, atomically: true, encoding: .utf8)

        let output = bundlePath(product: staged.product)
        try fm.createDirectory(atPath: (output as NSString).deletingLastPathComponent,
                               withIntermediateDirectories: true)
        let unsigned = "\(stage)/unsigned.aab"
        try? fm.removeItem(atPath: unsigned)
        Console.info("bundling")
        let bundle = try Shell.exec(try tools.java("java"), [
            "-jar", try tools.bundletool(), "build-bundle",
            "--modules=\(stage)/base.zip", "--config=\(config)", "--output=\(unsigned)"
        ])
        guard bundle.status == 0 else { throw AndroidError.failed("bundletool build-bundle", bundle.output) }

        // An .aab is signed as a jar; apksigner signs only APKs.
        let signing = try self.signing()
        let jarsigner = try Shell.exec(try tools.java("jarsigner"), [
            "-keystore", signing.keystore,
            signing.storePassword.jarsignerFlag("-storepass"), signing.storePassword.jarsignerValue,
            signing.keyPassword.jarsignerFlag("-keypass"), signing.keyPassword.jarsignerValue,
            unsigned, signing.alias
        ])
        guard jarsigner.status == 0 else { throw AndroidError.failed("jarsigner", jarsigner.output) }
        try? fm.removeItem(atPath: output)
        try fm.moveItem(atPath: unsigned, toPath: output)

        Console.success("\(output)")
        return output
    }

    /// What buildAPK and buildBundle both start from: the app's classes dexed, its
    /// native libraries under lib/<abi>/, and the manifest, resources and assets linked.
    private struct Staged {
        let directory: String
        let product: String
        /// aapt2 link's output: a binary-format APK, or proto-format for a bundle.
        let linked: String
    }

    private func stage(abis: [String], protoResources: Bool) throws -> Staged {
        flags.announce()
        let product = try resolveProduct()
        let root = packageRoot()
        let isRelease = release != nil
        // Staged off the project: zip and zipalign rewrite in place, which some
        // shares reject.
        let stage = ProcessInfo.processInfo.environment["OMNI_STAGE"]
            ?? "\(NSHomeDirectory())/.omni/build/stage-\(product)-\(protoResources ? "bundle" : abis.joined(separator: "+"))"
        try? fm.removeItem(atPath: stage)
        for sub in ["java", "classes", "dex"] + abis.map({ "lib/\($0)" }) {
            try fm.createDirectory(atPath: "\(stage)/\(sub)", withIntermediateDirectories: true)
        }

        let swiftVersion = try tools.ensureSwiftAndroidSDK()
        let ndk = try tools.ndk()
        let buildTools = try tools.buildTools()
        let androidJar = try tools.platformJar()

        let app: (type: String, directory: String)
        if let inAppPath = try? findAppType(in: path) {
            app = inAppPath
        } else {
            app = try findAppType(in: root)
        }
        let entryPath = try writeAndroidEntry(appType: app.type,
                                              directory: app.directory,
                                              product: product)
        defer { try? fm.removeItem(atPath: entryPath) }

        let javaPackageDir = "\(stage)/java/"
            + packageName(for: product).replacingOccurrences(of: ".", with: "/")
        try fm.createDirectory(atPath: javaPackageDir, withIntermediateDirectories: true)
        try mainActivity(product: product).write(toFile: "\(javaPackageDir)/MainActivity.java",
                                 atomically: true, encoding: .utf8)

        // Java -> classes, before the Swift build: it needs nothing from it and
        // takes seconds, so a Java error in the bridge fails the build now, not
        // after minutes of Swift. The framework's own bridge classes come from
        // the library sources so the APK carries them too. Dexed below.
        Console.info("compiling java")
        // MainActivity calls into com.omni, so a missing bridge is an error here,
        // not four confusing ones from javac.
        guard let framework = frameworkRoot() else {
            throw AndroidError.missing("""
                Couldn't find Omni's Java bridge (src/ui/android). Put the app inside
                the omni checkout or depend on Omni from its Package.swift.
                """)
        }
        let bridgeDir = "\(framework)/src/ui/android"
        let bridge = try fm.contentsOfDirectory(atPath: bridgeDir)
        var javaSources = ["\(javaPackageDir)/MainActivity.java"]
            + bridge.filter { $0.hasSuffix(".java") }.map { "\(bridgeDir)/\($0)" }
        var classpath = androidJar
        let play = try PlayIntegrityVendor(framework: framework, app: path)
        if let play {
            Console.info("play integrity: \(play.jar)")
            javaSources.append(play.bridge)
            classpath += ":" + play.jar
        }

        let javac = try Shell.exec(try tools.java("javac"),
            ["-nowarn", "-classpath", classpath, "-d", "\(stage)/classes"] + javaSources)
        guard javac.status == 0 else { throw AndroidError.failed("javac", javac.output) }

        // Never build unscoped: SwiftPM may resolve the triple to another compiler's bundle.
        guard let scope = try tools.scopedSDKDirectory(version: swiftVersion) else {
            throw AndroidError.missing("""
                No Swift SDK for Android matching Swift \(swiftVersion) is installed,
                so the build cannot be pinned to the right one.

                Installed bundles:
                \(tools.installedAndroidBundles().map { "  " + $0 }.joined(separator: "\n"))

                Install the matching bundle:
                  swift sdk install \
                    https://download.swift.org/swift-\(swiftVersion)-release/android-sdk/swift-\(swiftVersion)-RELEASE/swift-\(swiftVersion)-RELEASE_android.artifactbundle.tar.gz \
                    --checksum <sha256 from https://www.swift.org/install/>
                """)
        }
        for abi in abis {
            Console.info("building \(product) for \(abi) · app \(app.type)\(isRelease ? " · release" : "")")
            try buildNative(abi: abi, product: product, root: root, swiftVersion: swiftVersion,
                            ndk: ndk, scope: scope, into: "\(stage)/lib/\(abi)")
        }

        let icon = AppIcon.resolve(in: path, name: product)
        try manifest(product: product, hasIcon: true, play: play)
            .write(toFile: "\(stage)/AndroidManifest.xml", atomically: true, encoding: .utf8)

        // aapt2 needs res/ compiled before link can reference it.
        let resDir = "\(stage)/res"
        Console.info(icon.isPlaceholder
              ? "No icon.png — using the placeholder"
              : "Generating app icon...")
        try AppIcon.writeAndroidMipmaps(source: icon, into: resDir)
        try fm.createDirectory(atPath: "\(resDir)/xml", withIntermediateDirectories: true)
        try Self.dataExtractionRules.write(toFile: "\(resDir)/xml/omni_data_extraction_rules.xml",
                                           atomically: true, encoding: .utf8)

        // classes -> dex.
        let classFiles = (fm.enumerator(atPath: "\(stage)/classes")?
            .compactMap { $0 as? String }
            .filter { $0.hasSuffix(".class") }
            .map { "\(stage)/classes/\($0)" }) ?? []

        let d8 = try Shell.exec(try tools.java("java"),
            ["-cp", "\(buildTools)/lib/d8.jar", "com.android.tools.r8.D8",
             isRelease ? "--release" : "--debug",
             "--min-api", "28", "--lib", androidJar, "--output", "\(stage)/dex"] + classFiles + (play.map { [$0.jar] } ?? []))
        guard d8.status == 0 else { throw AndroidError.failed("d8", d8.output) }

        // aapt2 links the manifest and resources.
        Console.info("packaging")
        let linked = "\(stage)/base.apk"
        var linkArgs = [
            "link", "-I", androidJar,
            "--manifest", "\(stage)/AndroidManifest.xml",
            "--min-sdk-version", "28", "--target-sdk-version", tools.platformAPI,
            "--version-code", String(release?.buildNumber ?? 1),
            "--version-name", release?.version ?? "1.0",
            "-o", linked
        ]
        // bundletool reads resources as protocol buffers, not the binary an APK holds.
        if protoResources { linkArgs.append("--proto-format") }
        // The app's Fonts/<Family>/, as assets/Fonts/; see AppFonts.swift.
        let fonts = AppFonts.find(in: path)
        fonts.announce()
        let assetsDir = "\(stage)/assets"
        try? fm.removeItem(atPath: assetsDir)
        if !fonts.isEmpty {
            try fonts.copy(into: assetsDir)
            // Stored, not deflated: a font is read in place, by offset.
            linkArgs += ["-A", assetsDir, "-0", "ttf", "-0", "otf"]
        }
        // Every build has an icon, so every build has a res/.
        do {
            let compiled = "\(stage)/compiled.zip"
            let compile = try tools.runHostTool("\(buildTools)/aapt2", [
                "compile", "--dir", resDir, "-o", compiled
            ])
            guard compile.status == 0 else { throw AndroidError.failed("aapt2 compile", compile.output) }
            linkArgs.append(compiled)
        }
        let aapt2 = try tools.runHostTool("\(buildTools)/aapt2", linkArgs)
        guard aapt2.status == 0 else { throw AndroidError.failed("aapt2 link", aapt2.output) }

        return Staged(directory: stage, product: product, linked: linked)
    }

    /// The app's library for `abi`, with the Swift runtime and libc++ it loads, into `lib`.
    private func buildNative(abi: String, product: String, root: String, swiftVersion: String,
                             ndk: String, scope: String, into lib: String) throws {
        let triple = try triple(for: abi)
        let configuration = release == nil ? "debug" : "release"
        // SwiftPM's clone needs chmod, which 9p and SMB refuse.
        let scratch = ProcessInfo.processInfo.environment["OMNI_SCRATCH"]
            ?? "\(NSHomeDirectory())/.omni/build/\(product)-\(abi)"
        let buildArguments = [
            "build",
            "--product", product,
            "--package-path", root,
            "--swift-sdk", triple,
            "--scratch-path", scratch,
            "-c", configuration,
            // liblog for __android_log_print, libandroid for the platform APIs.
            "-Xlinker", "-llog",
            "-Xlinker", "-landroid",
            "--swift-sdks-path", scope
        ]
        print("   swift \(swiftVersion) · SDK scoped to \(scope)")

        // SwiftPM reuses its build plan unless it sees a directory change, and on
        // shared folders (9p, SMB, VirtioFS) a new file may not change one: the file
        // was left out of the build. Planning again costs seconds.
        try? fm.removeItem(atPath: "\(scratch)/\(triple)/\(configuration)/description.json")
        let swiftBuild = try Shell.exec(try tools.swiftExecutable(), buildArguments,
            environment: ["ANDROID_NDK_HOME": ndk], quiet: true)

        guard swiftBuild.status == 0 else {
            throw AndroidError.failed("swift build", swiftBuild.output)
        }

        let soName = "lib\(product).so"
        guard let builtSO = Self.builtLibrary(soName, in: scratch, triple: triple,
                                              configuration: configuration, fm: fm) else {
            throw AndroidError.missing("""
                \(soName) was not produced.
                Package.swift must declare the app as a dynamic library, e.g.
                    .library(name: "\(product)", type: .dynamic, targets: ["\(product)"])
                """)
        }
        // A mismatch surfaces at launch as UnsatisfiedLinkError.
        let soBytes = try Data(contentsOf: URL(fileURLWithPath: builtSO))
        guard let symbol = expectedJNISymbol(for: product).data(using: .utf8),
              soBytes.range(of: symbol) != nil else {
            throw AndroidError.missing("""
                \(soName) does not export \(expectedJNISymbol(for: product)).

                The JNI entry point's name must match the app's package. Declare it as:
                    @_cdecl("\(expectedJNISymbol(for: product))")
                    public func startSwiftEngine(
                        _ env: UnsafeMutablePointer<JNIEnv?>?,
                        _ thiz: jobject?,
                        _ activity: jobject?
                    ) { ... }

                Or set OMNI_PACKAGE to the package your entry point already targets.
                """)
        }

        try copyFile(builtSO, to: "\(lib)/\(soName)")

        // The Swift runtime + libc++, which the APK must carry itself.
        guard let swiftRuntime = tools.swiftRuntimeDirectory(
                version: swiftVersion, arch: try swiftArch(for: abi)) else {
            throw AndroidError.missing("""
                Could not find the Swift runtime for \(abi) in the Android SDK
                for Swift \(swiftVersion). Without it the APK loads no Swift
                runtime and dies at startup.
                """)
        }
        let readelf = try tools.llvmTool("llvm-readelf")
        for runtimeLib in try runtimeLibraries(needed: builtSO, runtime: swiftRuntime, readelf: readelf) {
            try copyFile("\(swiftRuntime)/\(runtimeLib)", to: "\(lib)/\(runtimeLib)")
        }
        let libcpp = "\(ndk)/toolchains/llvm/prebuilt/\(tools.ndkHostTag)/sysroot/usr/lib/"
            + "\(try ndkLibDir(for: abi))/libc++_shared.so"
        try copyFile(libcpp, to: "\(lib)/libc++_shared.so")

        // A store build keeps no symbols but the dynamic ones, which JNI and the
        // loader need: tens of MB a library, on phones with little room.
        if release != nil {
            let strip = try tools.llvmTool("llvm-strip")
            let libraries = try fm.contentsOfDirectory(atPath: lib).filter { $0.hasSuffix(".so") }
            let stripped = try Shell.exec(strip, ["--strip-unneeded"] + libraries.map { "\(lib)/\($0)" })
            guard stripped.status == 0 else { throw AndroidError.failed("llvm-strip", stripped.output) }
        }
    }

    /// The Swift runtime's libraries `library` loads, directly or through another:
    /// its DT_NEEDED entries, followed. The runtime directory also holds XCTest,
    /// Testing, FoundationXML and others an app rarely links, megabytes each.
    /// Every library in the directory when readelf can't say.
    private func runtimeLibraries(needed library: String, runtime: String, readelf: String) throws -> [String] {
        let available = Set(try fm.contentsOfDirectory(atPath: runtime).filter { $0.hasSuffix(".so") })
        func needs(_ path: String) -> [String]? {
            guard let result = try? Shell.exec(readelf, ["--dynamic", "--wide", path]),
                  result.status == 0 else { return nil }
            // "0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]"
            return result.output.split(whereSeparator: \.isNewline)
                .filter { $0.contains("(NEEDED)") }
                .compactMap { line in
                    guard let open = line.lastIndex(of: "["), let close = line.lastIndex(of: "]"),
                          open < close else { return nil }
                    return String(line[line.index(after: open)..<close])
                }
        }
        var found: [String] = []
        var queue = [library]
        while let next = queue.popLast() {
            guard let names = needs(next) else { return available.sorted() }
            for name in names where available.contains(name) && !found.contains(name) {
                found.append(name)
                queue.append("\(runtime)/\(name)")
            }
        }
        return found.sorted()
    }

    /// How the build is signed: the debug keystore while developing, the app's own
    /// upload key for a store. Passwords stay in the environment, out of `ps`.
    private struct Signing {
        enum Password {
            case literal(String)
            case environment(String)
            var apksigner: String {
                switch self {
                case .literal(let value): return "pass:\(value)"
                case .environment(let name): return "env:\(name)"
                }
            }
            func jarsignerFlag(_ flag: String) -> String {
                switch self {
                case .literal: return flag
                case .environment: return "\(flag):env"
                }
            }
            var jarsignerValue: String {
                switch self {
                case .literal(let value): return value
                case .environment(let name): return name
                }
            }
        }
        let keystore: String
        let alias: String
        let storePassword: Password
        let keyPassword: Password
    }

    private func signing() throws -> Signing {
        guard release != nil else {
            return Signing(keystore: try tools.debugKeystore(), alias: "omnidebug",
                           storePassword: .literal("android"), keyPassword: .literal("android"))
        }
        let env = ProcessInfo.processInfo.environment
        guard let keystore = env["OMNI_ANDROID_KEYSTORE"], fm.fileExists(atPath: keystore),
              let alias = env["OMNI_ANDROID_KEY_ALIAS"],
              env["OMNI_ANDROID_KEYSTORE_PASSWORD"] != nil else {
            throw AndroidError.missing("""
                A store build is signed with the app's upload key, not omni's debug one.
                Set:
                  OMNI_ANDROID_KEYSTORE           path to the keystore
                  OMNI_ANDROID_KEY_ALIAS          the key's alias in it
                  OMNI_ANDROID_KEYSTORE_PASSWORD  the keystore's password
                  OMNI_ANDROID_KEY_PASSWORD       the key's, if it differs

                No upload key yet? Make one, and keep it (and its passwords) safe:
                  keytool -genkeypair -keystore upload.jks -alias upload \\
                    -keyalg RSA -keysize 4096 -validity 10000
                """)
        }
        let keyPassword = env["OMNI_ANDROID_KEY_PASSWORD"] != nil
            ? "OMNI_ANDROID_KEY_PASSWORD" : "OMNI_ANDROID_KEYSTORE_PASSWORD"
        return Signing(keystore: keystore, alias: alias,
                       storePassword: .environment("OMNI_ANDROID_KEYSTORE_PASSWORD"),
                       keyPassword: .environment(keyPassword))
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// One VIEW intent-filter per declared scheme. BROWSABLE is what lets a
    /// link in a browser or a message reach the app.
    private func deepLinkFilters() -> String {
        let schemes = OmniManifest.load(from: path).validatedSchemes
        guard !schemes.isEmpty else { return "" }
        return schemes.map { scheme in
            """

                        <intent-filter>
                            <action android:name="android.intent.action.VIEW" />
                            <category android:name="android.intent.category.DEFAULT" />
                            <category android:name="android.intent.category.BROWSABLE" />
                            <data android:scheme="\(scheme)" />
                        </intent-filter>
            """
        }.joined()
    }

    /// singleTask is what routes a second link to onNewIntent instead of a new Activity.
    private func launchMode() -> String {
        OmniManifest.load(from: path).validatedSchemes.isEmpty
            ? "" : " android:launchMode=\"singleTask\""
    }

    /// The name under the icon: the app's (`-o`), as iOS shows, not the library it
    /// links, which differs when the package names its library something else
    /// (OneDosh, linking OneDoshKit).
    private func appName(product: String) -> String {
        target == "App" ? product : target
    }

    /// omni.json's push for Android, checked: each a manifest attribute, so no character that
    /// would end one.
    private func pushConfig() throws -> (android: OmniManifest.Push.Android, channel: String)? {
        guard let push = OmniManifest.load(from: path).push, let android = push.android else { return nil }
        let channel = push.channelName ?? "Notifications"
        for (name, value) in [("projectID", android.projectID), ("appID", android.appID), ("apiKey", android.apiKey),
                              ("senderID", android.senderID), ("channelName", channel)] {
            guard !value.isEmpty, !value.contains(where: { "\"<>&'".contains($0) || $0.isNewline }) else {
                throw AndroidError.missing("omni.json: push.\(name) is empty or has a quote, angle bracket or ampersand")
            }
        }
        guard android.senderID.allSatisfy(\.isNumber) else {
            throw AndroidError.missing("omni.json: push.android.senderID is the project's number, digits only")
        }
        return (android, channel)
    }

    /// Notifications (asked for at runtime) and Play services' delivery.
    private func pushPermissions() throws -> String {
        guard try pushConfig() != nil else { return "" }
        return """


            <!-- Push (OmniPush): showing a notification, asked for when the app asks; and Play
                 services' delivery to this app. -->
            <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
            <uses-permission android:name="com.google.android.c2dm.permission.RECEIVE" />
        """
    }

    /// The project's ids, and the one receiver: exported, but only Play services holds the
    /// permission that reaches it. No service, no provider, nothing that starts on its own.
    private func pushEntries() throws -> String {
        guard let (android, channel) = try pushConfig() else { return "" }
        return """

                <meta-data android:name="omni.push.project_id" android:value="\(android.projectID)" />
                <meta-data android:name="omni.push.app_id" android:value="\(android.appID)" />
                <meta-data android:name="omni.push.api_key" android:value="\(android.apiKey)" />
                <meta-data android:name="omni.push.sender" android:value="sender:\(android.senderID)" />
                <meta-data android:name="omni.push.channel" android:value="\(channel)" />
                <receiver android:name="com.omni.OmniPush$Receiver" android:exported="true"
                          android:permission="com.google.android.c2dm.permission.SEND">
                    <intent-filter>
                        <action android:name="com.google.android.c2dm.intent.RECEIVE" />
                    </intent-filter>
                </receiver>
        """
    }

    private func manifest(product: String, hasIcon: Bool, play: PlayIntegrityVendor? = nil) throws -> String {
        // Referencing an absent mipmap makes aapt2 link fail.
        let iconAttr = hasIcon ? "\n                         android:icon=\"@mipmap/ic_launcher\"" : ""
        // Debug builds can be debugged and reach a dev server over plain http (the
        // `local` flag's LAN address). A store build does neither: Play refuses a
        // debuggable upload.
        let buildAttrs = release == nil
            ? "\n                         android:debuggable=\"true\"\n                         android:usesCleartextTraffic=\"true\""
            : "\n                         android:usesCleartextTraffic=\"false\""
        // Nothing the app keeps (cached responses, push's installation) goes to
        // Google's backup or a new phone: allowBackup and fullBackupContent up to API 30;
        // dataExtractionRules from 31, where allowBackup no longer stops a device transfer.
        let backupAttrs = ["android:allowBackup=\"false\"", "android:fullBackupContent=\"false\"",
                           "android:dataExtractionRules=\"@xml/omni_data_extraction_rules\""]
            .map { "\n                         " + $0 }.joined()
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <manifest xmlns:android="http://schemas.android.com/apk/res/android"
                  package="\(packageName(for: product))">
            <uses-sdk android:minSdkVersion="28" android:targetSdkVersion="\(tools.platformAPI)" />

            <!-- Without this every request fails with an unhelpful error. -->
            <uses-permission android:name="android.permission.INTERNET" />

            <!-- Unconditional: the CLI cannot tell whether OmniCamera is
                 linked, and an unused permission costs nothing at runtime. -->
            <uses-permission android:name="android.permission.CAMERA" />

            <!-- Approval keys. -->
            <uses-permission android:name="android.permission.USE_BIOMETRIC" />

            <!-- Haptics with a shape (a success's two pulses): granted at install, no prompt. -->
            <uses-permission android:name="android.permission.VIBRATE" />\(try pushPermissions())

            <application android:label="\(appName(product: product))"
                         android:theme="@android:style/Theme.DeviceDefault.Light.NoActionBar"
                         android:extractNativeLibs="false"\(buildAttrs)\(backupAttrs)\(iconAttr)>
                <!-- configChanges: rotating, resizing, a keyboard coming and going, dark mode,
                     or the display size or font size changing keeps the activity. Recreating
                     it would start the engine again; omni lays the root out at the new size
                     instead, and at a new density re-renders it in the new pixels. -->
                <activity android:name="\(packageName(for: product)).MainActivity" android:exported="true"
                          android:configChanges="orientation|screenSize|screenLayout|smallestScreenSize|keyboard|keyboardHidden|navigation|uiMode|density|fontScale"\(launchMode())>
                    <intent-filter>
                        <action android:name="android.intent.action.MAIN" />
                        <category android:name="android.intent.category.LAUNCHER" />
                    </intent-filter>\(deepLinkFilters())
                </activity>

                <!-- OmniFileProvider: a file:// Uri handed to another app has
                     been blocked since API 24, and androidx.core.content
                     .FileProvider is a Gradle dependency this build cannot
                     resolve. -->
                <provider android:name="com.omni.OmniFileProvider"
                          android:authorities="\(packageName(for: product)).omnifileprovider"
                          android:exported="false"
                          android:grantUriPermissions="true" />\(play?.manifestEntries ?? "")\(try pushEntries())
            </application>
        </manifest>
        """
    }

    /// omni.json's secureScreen: the window kept out of screenshots, before it shows anything.
    private func secureScreen() -> String {
        guard OmniManifest.load(from: path).secureScreen == true else { return "" }
        return """

                    // omni.json's secureScreen; a debuggable build stays capturable.
                    com.omni.OmniEventBridge.secureScreen(this);
            """
    }

    /// Exclude-everything backup rules, for dataExtractionRules (API 31+): neither Google's
    /// backup nor a device-to-device transfer takes any of the app's files.
    static let dataExtractionRules: String = {
        let domains = ["root", "file", "database", "sharedpref", "external",
                       "device_root", "device_file", "device_database", "device_sharedpref"]
        let excludes = domains.map { "        <exclude domain=\"\($0)\" path=\".\" />" }.joined(separator: "\n")
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <data-extraction-rules>
                <cloud-backup>
            \(excludes)
                </cloud-backup>
                <device-transfer>
            \(excludes)
                </device-transfer>
            </data-extraction-rules>

            """
    }()

    private func mainActivity(product: String) -> String {
        """
        package \(packageName(for: product));

        import android.app.Activity;
        import android.content.Intent;
        import android.os.Bundle;

        public class MainActivity extends Activity {
            static {
                // Dependencies first: no RPATH finds their siblings.
                System.loadLibrary("c++_shared");
                System.loadLibrary("swiftCore");
                System.loadLibrary("\(product)");
            }

            public native void startSwiftEngine(Object activity);

            @Override
            protected void onCreate(Bundle savedInstanceState) {
                super.onCreate(savedInstanceState);\(secureScreen())
                // The app's fonts, before the first render lays text out.
                com.omni.OmniEventBridge.registerBundledFonts(this);
                startSwiftEngine(this);
                // The launch intent, for a cold start. DeepLink holds it until the app's
                // handler is installed.
                com.omni.OmniEventBridge.deliverIntent(this, getIntent());
            }

            // AppLifecycle: stopped is in the background, whatever stopped it.
            @Override
            protected void onStart() {
                super.onStart();
                com.omni.OmniEventBridge.dispatchLifecycle(true);
                com.omni.OmniPush.foreground = true;
            }

            @Override
            protected void onStop() {
                super.onStop();
                com.omni.OmniEventBridge.dispatchLifecycle(false);
                com.omni.OmniPush.foreground = false;
            }

            // Every touch passes here first, whatever view it lands on: what
            // an idle timer counts as activity. It only watches.
            @Override
            public boolean dispatchTouchEvent(android.view.MotionEvent event) {
                int action = event.getActionMasked();
                if (action == android.view.MotionEvent.ACTION_DOWN
                        || action == android.view.MotionEvent.ACTION_POINTER_DOWN) {
                    com.omni.OmniEventBridge.dispatchActivity();
                }
                return super.dispatchTouchEvent(event);
            }

            // A link arriving at a running app; reached because of singleTask.
            @Override
            protected void onNewIntent(Intent intent) {
                super.onNewIntent(intent);
                setIntent(intent);
                com.omni.OmniEventBridge.deliverIntent(this, intent);
            }

            // OmniCamera's permission and capture/pick results. Per-Activity overrides,
            // so they belong in generated code; see OmniEventBridge.java.
            @Override
            public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
                super.onRequestPermissionsResult(requestCode, permissions, grantResults);
                com.omni.OmniEventBridge.onRequestPermissionsResult(requestCode, grantResults);
            }

            @Override
            protected void onActivityResult(int requestCode, int resultCode, Intent data) {
                super.onActivityResult(requestCode, resultCode, data);
                com.omni.OmniEventBridge.onActivityResult(requestCode, resultCode, data);
            }
        }
        """
    }
}

// MARK: - Deployment

struct AndroidDevice {
    let serial: String
    let model: String
    let release: String
    let abi: String
}

public struct AndroidDeployer {
    let builder: AndroidBuilder
    private let tools = AndroidToolchain()

    init(target: String, path: String, flags: AppFlags = .none, bundleIdentifier: String? = nil) {
        builder = AndroidBuilder(target: target, path: path, flags: flags, bundleIdentifier: bundleIdentifier)
    }

    func adbx(_ device: AndroidDevice?, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let adb = try tools.adb()
        let prefix = device.map { ["-s", $0.serial] } ?? []
        return try tools.runHostTool(adb, prefix + arguments)
    }

    func attachedDevice() throws -> AndroidDevice {
        _ = try? adbx(nil, ["start-server"])
        let listing = try adbx(nil, ["devices"])

        var serials: [String] = []
        var unauthorized = false
        for line in listing.output.split(whereSeparator: \.isNewline).dropFirst() {
            let parts = line.split(separator: "\t").map(String.init)
            guard parts.count == 2 else { continue }
            if parts[1].hasPrefix("unauthorized") { unauthorized = true }
            if parts[1] == "device" { serials.append(parts[0]) }
        }

        if unauthorized {
            throw AndroidError.missing(
                "Device is unauthorized — accept the 'Allow USB debugging' prompt, then retry.")
        }
        guard let serial = serials.first else {
            throw AndroidError.missing(
                "No device detected. Connect over USB with debugging enabled, or `adb connect` a wireless one.")
        }
        if serials.count > 1 {
            Console.warning("\(serials.count) devices attached; using \(serial)")
        }

        func prop(_ name: String) -> String {
            ((try? adbx(AndroidDevice(serial: serial, model: "", release: "", abi: ""),
                        ["shell", "getprop", name]))?.output ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return AndroidDevice(serial: serial,
                             model: prop("ro.product.model"),
                             release: prop("ro.build.version.release"),
                             abi: prop("ro.product.cpu.abi"))
    }

    /// Builds for the ABI the attached device reports.
    public func run() throws {
        let device = try attachedDevice()
        Console.info("\(device.model) (Android \(device.release), \(device.abi)) [\(device.serial)]")

        let apk = try builder.build(abi: device.abi)

        Console.info("installing")
        let install = try adbx(device, ["install", "-r", "-g", apk])
        guard install.status == 0, !install.output.contains("FAILED") else {
            throw AndroidError.failed("adb install", install.output)
        }

        _ = try? adbx(device, ["logcat", "-c"])

        let product = try builder.resolveProduct()
        let activity = "\(builder.packageName(for: product))/.MainActivity"
        let launch = try adbx(device, ["shell", "am", "start", "-W", "-n", activity])
        print(launch.output)

        Thread.sleep(forTimeInterval: 3)

        let pid = try adbx(device, ["shell", "pidof", builder.packageName(for: product)])
        if pid.output.isEmpty {
            Console.failure("process is not running — it started and died")
        } else {
            Console.success("running (pid \(pid.output))")
        }

        // The crash buffer carries the exception or tombstone. Filtering the main
        // buffer by package is useless: the window manager names it on every line.
        let crash = try adbx(device, ["logcat", "-b", "crash", "-d", "-t", "200"])
        if !crash.output.isEmpty {
            print("\n--- crash ---")
            print(crash.output)
        }

        // Native aborts and linker failures use the main buffer.
        let layout = try adbx(device, ["logcat", "-d", "-s", "OmniLayout:I", "-t", "400"])
        let tree = layout.output.split(whereSeparator: \.isNewline)
            .filter { $0.contains("OmniLayout") }
        if !tree.isEmpty {
            print("\n--- layout ---")
            print(tree.joined(separator: "\n"))
        }

        let crashTags = ["AndroidRuntime", "DEBUG", "libc", "linker", "System.err", "art"]
        let log = try adbx(device, ["logcat", "-d", "-t", "400"])
        let interesting = log.output.split(whereSeparator: \.isNewline).filter { line in
            crashTags.contains { line.contains(" \($0)") }
                || line.lowercased().contains("unsatisfiedlink")
                || line.lowercased().contains("dlopen")
        }
        if !interesting.isEmpty {
            print("\n--- runtime/linker ---")
            print(interesting.suffix(40).joined(separator: "\n"))
        }

        if crash.output.isEmpty && interesting.isEmpty {
            print("""

                No crash detail captured. Get it directly with:
                  adb logcat -b crash -d
                  adb logcat -d | grep -E 'AndroidRuntime|DEBUG|libc|linker'
                """)
        }
    }
}

extension AndroidBuilder {
    /// `<triple>/debug/`, or `out/Products/<Config>-android-<arch>/` from Swift 6.4.
    /// `configuration` is "debug" or "release": a scratch directory can hold both.
    static func builtLibrary(_ soName: String, in scratch: String, triple: String,
                             configuration: String = "debug", fm: FileManager) -> String? {
        let legacy = "\(scratch)/\(triple)/\(configuration)/\(soName)"
        if fm.fileExists(atPath: legacy) { return legacy }
        let products = "\(scratch)/out/Products"
        let arch = triple.split(separator: "-").first.map(String.init) ?? ""
        let candidates = ((try? fm.contentsOfDirectory(atPath: products)) ?? [])
            .filter { $0.lowercased() == "\(configuration)-android-\(arch)" }
            .map { "\(products)/\($0)/\(soName)" }
            .filter { fm.fileExists(atPath: $0) }
        // Newest.
        return candidates.max { a, b in
            let date = { (path: String) in
                (try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
            }
            return date(a) < date(b)
        }
    }
}
