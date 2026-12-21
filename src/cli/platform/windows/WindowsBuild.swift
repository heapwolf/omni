// src/cli/platform/windows/WindowsBuild.swift
import ArgumentParser
import Foundation

public struct WindowsBuilder {
    public let target: String
    public let path: String
    public let libPath: String
    /// Names the WebView2 loader to link; the package ships x64, arm64 and x86.
    public let architecture: String
    /// omni.json's resolved `flags`, written beside the .exe.
    let flags: AppFlags

    /// The machine omni itself was built for: what it builds for, too.
    static var hostArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x64"
        #endif
    }

    init(target: String, path: String, libPath: String = "src/lib",
         architecture: String = WindowsBuilder.hostArchitecture, flags: AppFlags = .none) {
        self.target = target
        self.path = path
        self.libPath = libPath
        self.architecture = architecture
        self.flags = flags
    }

    /// The architectures a Windows build can target.
    /// x86 is 32-bit Windows (and 32-bit apps on 64-bit Windows).
    static let architectures = ["x64", "arm64", "x86"]

    /// The Swift target triple for `architecture`.
    static func triple(_ architecture: String) -> String {
        switch architecture {
        case "arm64": return "aarch64-unknown-windows-msvc"
        case "x86": return "i686-unknown-windows-msvc"
        default: return "x86_64-unknown-windows-msvc"
        }
    }

    var isCrossBuild: Bool { architecture != WindowsBuilder.hostArchitecture }

    /// For another architecture than the host's: SwiftPM's native build
    /// system and the target triple (Swift Build ignores `--triple` on Windows
    /// and builds for the host).
    private var crossArguments: [String] {
        isCrossBuild ? ["--build-system", "native", "--triple", WindowsBuilder.triple(architecture)] : []
    }

    private var buildDir: String { "\(path)/.omni/windows" }
    var hasPackage: Bool { FileManager.default.fileExists(atPath: "\(path)/Package.swift") }

    public func build() throws {
        flags.announce()
        if hasPackage {
            try buildPackage()
        } else {
            try buildSources()
        }
    }

    public func run() throws {
        // `omni run` has just built it: only where it is is needed here.
        let exe = hasPackage ? try packageExecutable() : "\(buildDir)/\(target).exe"
        if !FileManager.default.fileExists(atPath: exe) {
            Console.warning("Windows binary not found at \(exe). Running build step first...")
            try build()
        }
        Console.info("Launching \(URL(fileURLWithPath: exe).lastPathComponent) on Windows...\n")
        // The .exe itself, not through a shell; from its own folder, where it
        // reads OmniFlags.json and finds a WebView2Loader.dll.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.currentDirectoryURL = URL(fileURLWithPath: exe).deletingLastPathComponent()
        try process.run()
        process.waitUntilExit()
    }

    // MARK: - A Swift package (the app's Package.swift): SwiftPM builds it

    /// OMNI_SCRATCH: a build folder other than the package's .build (a
    /// checkout on a network drive, or one a Mac builds in too).
    private var scratchArguments: [String] {
        ProcessInfo.processInfo.environment["OMNI_SCRATCH"].map { ["--scratch-path", $0] } ?? []
    }

    /// Builds the package's executable with `swift build`. SwiftPM gets its
    /// arguments as a list: no command line to outgrow (an app's ~300 files in
    /// one swiftc command didn't fit Windows' limit), no shell to split a path
    /// with a space in it.
    private func buildPackage() throws {
        let swift = try WindowsBuilder.findOnPath("swift.exe")
        let product = try executableProduct(swift: swift)
        Console.info("Compiling \(product) for Windows \(architecture) (swift build)...")

        var arguments = ["build", "--package-path", path, "--product", product] + scratchArguments + crossArguments
        do {
            let webView2 = try WebView2SDK().ensure(architecture: architecture)
            arguments += ["-Xcc", "-I\(webView2.includeDirectory)", "-Xlinker", webView2.loaderLibrary]
            if webView2.requiresLoaderDLL {
                print("   linking WebView2Loader.dll.lib — WebView2Loader.dll must ship with the app")
            }
        } catch {
            Console.warning("\(error)")
            print("   Building without WebView2 — WebView will report that this machine has no engine.")
        }
        if let icon = try iconResource(name: product) { arguments += ["-Xlinker", icon] }
        // SwiftPM renames an executable's main to <module>_main and links with
        // /ALTERNATENAME:main=<module>_main; on 32-bit x86 C names carry a
        // leading underscore, so that alias never matches and _main is undefined.
        if architecture == "x86" {
            let module = try entryModule(swift: swift, product: product)
            arguments += ["-Xlinker", "/ALTERNATENAME:_main=_\(module)_main"]
        }

        let result = try Shell.exec(swift, arguments, quiet: false)
        guard result.status == 0 else {
            Console.failure("swift build failed (above).")
            throw ExitCode(result.status)
        }

        let exe = try packageExecutable()
        try flags.write(into: URL(fileURLWithPath: exe).deletingLastPathComponent().path)
        Console.success("Windows build succeeded! Binary located at:")
        print("   \(exe)")
    }

    /// Where `swift build` puts the product, without building it.
    func packageExecutable() throws -> String {
        let swift = try WindowsBuilder.findOnPath("swift.exe")
        let product = try executableProduct(swift: swift)
        let binPath = try Shell.exec(swift, ["build", "--package-path", path, "--product", product, "--show-bin-path"]
                                     + scratchArguments + crossArguments)
        // The path is the last line; a warning can come before it. isNewline,
        // not "\n": Swift reads Windows' "\r\n" as one Character.
        guard binPath.status == 0,
              let dir = binPath.output.split(whereSeparator: \.isNewline).last
                .map({ $0.trimmingCharacters(in: .whitespaces) }) else {
            Console.failure("swift build --show-bin-path failed: \(binPath.output)")
            throw ExitCode.failure
        }
        return "\(dir)/\(product).exe"
    }

    /// The module SwiftPM names an executable product's entry point after: its
    /// executable target's, as an identifier ("My-App" is My_App).
    private func entryModule(swift: String, product: String) throws -> String {
        var target = product
        let dump = try Shell.exec(swift, ["package", "--package-path", path, "dump-package"])
        if dump.status == 0, let start = dump.output.firstIndex(of: "{"),
           let json = try? JSONSerialization.jsonObject(with: Data(dump.output[start...].utf8)) as? [String: Any],
           let products = json["products"] as? [[String: Any]],
           let match = products.first(where: { $0["name"] as? String == product }),
           let targets = match["targets"] as? [String] {
            let declared = (json["targets"] as? [[String: Any]]) ?? []
            let executables = Set(declared.filter { $0["type"] as? String == "executable" }.compactMap { $0["name"] as? String })
            target = targets.first(where: executables.contains) ?? targets.first ?? product
        }
        return String(target.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
    }

    /// `-o`'s product, or the package's one executable when `-o` was left at its default.
    private func executableProduct(swift: String) throws -> String {
        guard target == "App" else { return target }
        let dump = try Shell.exec(swift, ["package", "--package-path", path, "dump-package"])
        guard dump.status == 0,
              let start = dump.output.firstIndex(of: "{"),
              let json = try? JSONSerialization.jsonObject(with: Data(dump.output[start...].utf8)) as? [String: Any],
              let products = json["products"] as? [[String: Any]] else { return target }
        let executables = products.filter { ($0["type"] as? [String: Any])?["executable"] != nil }
            .compactMap { $0["name"] as? String }
        if executables.count == 1 { return executables[0] }
        if executables.count > 1 {
            Console.failure("This package has several executables (\(executables.joined(separator: ", "))): pick one with -o.")
            throw ExitCode.failure
        }
        return target
    }

    // MARK: - Loose sources, no package: one swiftc

    private func buildSources() throws {
        if isCrossBuild {
            Console.failure("Building for \(architecture) on a \(WindowsBuilder.hostArchitecture) machine needs a Package.swift.")
            throw ExitCode.failure
        }
        Console.info("Compiling \(target) for Windows...")
        let fm = FileManager.default
        var sourceFiles: [String] = []

        // Swift and C files from the app directory and the framework.
        for searchPath in [path, libPath] {
            guard fm.fileExists(atPath: searchPath), let enumerator = fm.enumerator(atPath: searchPath) else { continue }
            for case let file as String in enumerator {
                if file.contains("Package.swift") { continue }
                let fullPath = URL(fileURLWithPath: searchPath).appendingPathComponent(file).path
                if file.hasSuffix(".swift") || (file.hasSuffix(".c") && searchPath == libPath) {
                    sourceFiles.append(fullPath)
                }
            }
        }
        guard !sourceFiles.isEmpty else {
            Console.failure("No source files found for Windows build (and no Package.swift in \(path)).")
            throw NSError(domain: "WindowsBuilder", code: 1, userInfo: nil)
        }

        try? fm.createDirectory(atPath: buildDir, withIntermediateDirectories: true)
        let outputExe = "\(buildDir)/\(target).exe"

        // Win32 GUI, COM and Direct2D.
        var extraFlags = [
            "-import-objc-header", "\(libPath)/CWindows/CWinBridge.h",
            "-Xlinker", "User32.lib", "-Xlinker", "Ole32.lib", "-Xlinker", "D2d1.lib", "-Xlinker", "Dwrite.lib"
        ]
        do {
            let webView2 = try WebView2SDK().ensure(architecture: architecture)
            extraFlags += ["-Xcc", "-I\(webView2.includeDirectory)", "-Xlinker", webView2.loaderLibrary]
        } catch {
            Console.warning("\(error)")
            print("   Building without WebView2 — WebView will report that this machine has no engine.")
        }
        let icon = try iconResource(name: target).map { [$0] } ?? []

        Console.info("Executing swiftc for \(sourceFiles.count) source files...")
        // A response file, each argument quoted on its own line: neither the
        // command-line limit nor a space in a path can break it.
        let arguments = sourceFiles + icon + ["-o", outputExe] + extraFlags
        let responseFile = "\(buildDir)/swiftc.rsp"
        try arguments.map { "\"\($0.replacingOccurrences(of: "\\", with: "/"))\"" }.joined(separator: "\n")
            .write(toFile: responseFile, atomically: true, encoding: .utf8)
        let result = try Shell.exec(try WindowsBuilder.findOnPath("swiftc.exe"), ["@\(responseFile)"], quiet: false)
        guard result.status == 0 else {
            Console.failure("swiftc failed (above).")
            throw ExitCode(result.status)
        }
        try flags.write(into: buildDir)
        Console.success("Windows build succeeded! Binary located at:")
        print("   \(outputExe)")
    }

    // MARK: - Shared

    /// The .ico is always generated; embedding it in the .exe needs a resource
    /// compiler (llvm-rc, which comes with Swift, or rc.exe). Returns the
    /// compiled .res to link, if there is one.
    private func iconResource(name: String) throws -> String? {
        try? FileManager.default.createDirectory(atPath: buildDir, withIntermediateDirectories: true)
        let icon = AppIcon.resolve(in: path, name: name)
        Console.info(icon.isPlaceholder ? "No icon.png — using the placeholder" : "Generating app icon...")
        let icoPath = "\(buildDir)/\(name).ico"
        try AppIcon.writeWindowsIco(source: icon, output: icoPath)

        guard let rc = (try? WindowsBuilder.findOnPath("llvm-rc.exe")) ?? (try? WindowsBuilder.findOnPath("rc.exe")) else {
            print("   no rc.exe/llvm-rc on PATH — \(icoPath) generated but not embedded in the .exe")
            return nil
        }
        let rcScript = "\(buildDir)/\(name).rc"
        try "1 ICON \"\(icoPath.replacingOccurrences(of: "\\", with: "/"))\""
            .write(toFile: rcScript, atomically: true, encoding: .utf8)
        let resObj = "\(buildDir)/\(name).res"
        let rcResult = try Shell.exec(rc, ["/FO", resObj, rcScript])
        guard rcResult.status == 0 else {
            Console.warning("\(rc) failed, leaving \(icoPath) unembedded: \(rcResult.output)")
            return nil
        }
        print("   embedded as the .exe's own icon resource")
        return resObj
    }

    /// A program's full path from PATH: Process needs one, and there's no shell to look it up.
    static func findOnPath(_ name: String) throws -> String {
        let fm = FileManager.default
        let entries = (ProcessInfo.processInfo.environment["Path"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ";").map(String.init)
        for dir in entries where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        throw NSError(domain: "WindowsBuilder", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "\(name) isn't on PATH"])
    }
}
