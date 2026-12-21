// src/cli/platform/windows/WindowsInstaller.swift
import Foundation

extension WindowsBuilder {
    private struct Guids {
        /// The same for every version of one app, so a newer one replaces the
        /// older. Taken from the app's name, so two omni apps don't replace each other.
        static func upgradeCode(_ app: String) -> String {
            deterministicGuid(seed: "omni-msi-upgrade-\(app)")
        }

        // Derived from name, version and arch, so the same inputs reproduce the same
        // GUIDs.
        static func product(_ seed: String) -> String {
            deterministicGuid(seed: "omni-msi-product-\(seed)")
        }
        static func package(_ seed: String) -> String {
            deterministicGuid(seed: "omni-msi-package-\(seed)")
        }
        /// One file's component: the same in every version, since it's always the same file.
        static func component(_ seed: String) -> String {
            deterministicGuid(seed: "omni-msi-component-\(seed)")
        }

        private static func deterministicGuid(seed: String) -> String {
            var hash = Digest.sha256(Array(seed.utf8))
            hash[6] = (hash[6] & 0x0F) | 0x40
            hash[8] = (hash[8] & 0x3F) | 0x80
            let hex = hash.prefix(16).map { String(format: "%02X", $0) }.joined()
            let s = Array(hex)
            let g = "\(String(s[0..<8]))-\(String(s[8..<12]))-\(String(s[12..<16]))-\(String(s[16..<20]))-\(String(s[20..<32]))"
            return "{\(g)}"
        }
    }

    /// A file or folder in the installed app, by its path inside the app's folder.
    private struct Staged {
        let relative: String
        let isDirectory: Bool
        let size: Int
    }

    /// The .msi, and a .zip of the same folder beside it, in .build/installers.
    /// Both hold everything the app needs to start on a PC with nothing
    /// installed: the .exe, OmniFlags.json, any DLLs and resource bundles the
    /// build made, and the Swift runtime's DLLs.
    /// For the builder's own architecture: the one it compiled for.
    public func buildMsi(version: String = "1.0.0") throws -> String {
        let fm = FileManager.default
        let exeName = "\(target).exe"
        let exePath = hasPackage ? try packageExecutable() : "\(path)/.omni/windows/\(exeName)"
        guard fm.fileExists(atPath: exePath) else {
            throw ShellError.failed("building .msi", "no built .exe at \(exePath) — build for Windows first")
        }
        try WindowsBuilder.requireMachine(architecture, of: exePath)
        let builtDir = URL(fileURLWithPath: exePath).deletingLastPathComponent().path

        // pkgbuild silently corrupts output written to a path containing spaces.
        let buildDir = NSTemporaryDirectory() + "omni-windows-msi-\(UUID().uuidString)"
        try? fm.removeItem(atPath: buildDir)
        let stageDir = "\(buildDir)/\(sanitizedDirName)"
        let idtDir = "\(buildDir)/idt"
        let cabDir = "\(buildDir)/cab"
        for dir in [stageDir, idtDir, cabDir] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        try stage(from: builtDir, exeName: exeName, into: stageDir)
        let files = try stagedTree(stageDir)
        let fileCount = files.filter { !$0.isDirectory }.count
        print("   \(fileCount) files staged")

        let seed = "\(target)-\(version)-\(architecture)"
        let productCode = Guids.product(seed)
        let packageCode = Guids.package(seed)

        Console.info("Building .msi (architecture=\(architecture) version=\(version))")
        print("   ProductCode: \(productCode)")

        let keys = try writeIdtFiles(into: idtDir, files: files, exeName: exeName, architecture: architecture,
                                     version: version, productCode: productCode)

        // --- Cabinet (makecab.exe, built into every Windows install) ---
        // Each file under its File table key, in the File table's Sequence order.
        let ddfPath = "\(buildDir)/omni.ddf"
        var ddf = """
        .OPTION EXPLICIT
        .Set CabinetNameTemplate=omni.cab
        .Set DiskDirectoryTemplate="\(cabDir)"
        .Set MaxDiskSize=0
        .Set CabinetFileCountThreshold=0
        .Set FolderSizeThreshold=0
        .Set MaxCabinetSize=0
        .Set Cabinet=ON
        .Set Compress=ON
        .Set CompressionType=MSZIP
        .Set RptFileName=NUL
        .Set InfFileName=NUL

        """
        for file in files where !file.isDirectory {
            ddf += "\"\(stageDir)/\(file.relative)\" \(keys[file.relative]!)\n"
        }
        try ddf.write(toFile: ddfPath, atomically: true, encoding: .utf8)

        // Shell.sh is Git's sh: without the exclusion, its runtime rewrites
        // the /F switch as a POSIX path (F:/).
        _ = try Shell.checked("MSYS2_ARG_CONV_EXCL='*' makecab.exe /F \"\(ddfPath)\"", step: "makecab.exe")
        let cabPath = "\(cabDir)/omni.cab"
        guard fm.fileExists(atPath: cabPath) else {
            throw ShellError.failed("makecab.exe", "expected cabinet not found at \(cabPath)")
        }

        // --- msidb.exe: import IDT tables, then inject the cabinet ---
        guard let msidb = findSdkTool("msidb.exe") else {
            throw ShellError.failed(
                "building .msi",
                "msidb.exe not found — install the Windows SDK (Desktop C++ Build Tools component)")
        }

        let msiPath = "\(idtDir)/omni.msi"
        try? fm.removeItem(atPath: msiPath)
        // msidb takes only backslashed paths (a "/" is error 1324), and Git's
        // sh mustn't rewrite its arguments.
        let idtWindows = idtDir.replacingOccurrences(of: "/", with: "\\")
        let cabWindows = cabPath.replacingOccurrences(of: "/", with: "\\")
        _ = try Shell.checked(
            "cd \"\(idtDir)\" && MSYS2_ARG_CONV_EXCL='*' \"\(msidb)\" -d omni.msi -c -f \"\(idtWindows)\" -i \"*\"",
            step: "msidb.exe import")
        guard fm.fileExists(atPath: msiPath) else {
            throw ShellError.failed("msidb.exe import", "no MSI produced — check IDT formatting")
        }

        _ = try Shell.checked(
            "cd \"\(idtDir)\" && MSYS2_ARG_CONV_EXCL='*' \"\(msidb)\" -d omni.msi -a \"\(cabWindows)\"",
            step: "msidb.exe cabinet injection")

        let outputDir = "\(path)/.build/installers"
        try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        let output = "\(outputDir)/\(target)-\(architecture).msi"
        try? fm.removeItem(atPath: output)
        try fm.moveItem(atPath: msiPath, toPath: output)

        try stampSummaryInformation(msiPath: output, architecture: architecture,
                                     version: version, packageCode: packageCode)

        let zip = "\(outputDir)/\(target)-\(architecture).zip"
        try? fm.removeItem(atPath: zip)
        _ = try Shell.checked(
            "powershell.exe -NoProfile -NonInteractive -Command \"Compress-Archive -Path '\(stageDir)' -DestinationPath '\(zip)'\"",
            step: "zipping the app folder")

        Console.success("Installer built: \(output)")
        print("   Install with: msiexec /i \"\(output)\" /qn")
        print("   Uninstall with: msiexec /x \(productCode) /qn")
        Console.success("The same app as a folder: \(zip)")
        print("   Unzip it anywhere and run \(sanitizedDirName)\\\(exeName); no install or admin rights needed.")
        return output
    }

    /// Copies what the app needs from the build's folder: the .exe, the
    /// flags, DLLs, and SwiftPM's resource bundles (not its object files,
    /// modules or debug symbols); then the Swift runtime's DLLs.
    private func stage(from builtDir: String, exeName: String, into stageDir: String) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: builtDir).sorted() {
            let lower = name.lowercased()
            let wanted = name == exeName || name == "OmniFlags.json" || lower.hasSuffix(".dll")
                || lower.hasSuffix(".resources")
            guard wanted else { continue }
            try fm.copyItem(atPath: "\(builtDir)/\(name)", toPath: "\(stageDir)/\(name)")
        }
        guard let runtime = swiftRuntimeDirectory() else {
            throw ShellError.failed("building .msi",
                                    "the Swift runtime (swiftCore.dll) isn't on PATH: the app couldn't start without it")
        }
        // The runtime on PATH is the host's; another architecture's must be named.
        try WindowsBuilder.requireMachine(architecture, of: "\(runtime)\\swiftCore.dll",
            hint: "set OMNI_SWIFT_RUNTIME to a folder holding the \(architecture) Swift runtime's DLLs")
        print("   Swift runtime from \(runtime)")
        for name in try fm.contentsOfDirectory(atPath: runtime).sorted() where name.lowercased().hasSuffix(".dll") {
            let target = "\(stageDir)/\(name)"
            if !fm.fileExists(atPath: target) { try fm.copyItem(atPath: "\(runtime)/\(name)", toPath: target) }
        }
    }

    /// A PE file's machine type, by the name omni uses for it.
    static func machine(of file: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
        defer { try? handle.close() }
        let dos = handle.readData(ofLength: 64)
        guard dos.count == 64, dos[0] == 0x4D, dos[1] == 0x5A else { return nil }
        let peOffset = UInt64(dos[60]) | UInt64(dos[61]) << 8 | UInt64(dos[62]) << 16 | UInt64(dos[63]) << 24
        try? handle.seek(toOffset: peOffset)
        let header = handle.readData(ofLength: 6)
        guard header.count == 6, header.prefix(4) == Data([0x50, 0x45, 0, 0]) else { return nil }
        switch UInt16(header[4]) | UInt16(header[5]) << 8 {
        case 0x8664: return "x64"
        case 0xAA64: return "arm64"
        case 0x014C: return "x86"
        default: return "unknown"
        }
    }

    /// Refuses to package a binary of another architecture than the installer's.
    static func requireMachine(_ architecture: String, of file: String, hint: String = "") throws {
        let found = machine(of: file) ?? "unreadable"
        guard found == architecture else {
            throw ShellError.failed("building .msi",
                "\(file) is \(found), but the installer is for \(architecture)" + (hint.isEmpty ? "" : ": \(hint)"))
        }
    }

    /// OMNI_SWIFT_RUNTIME, or the folder on PATH holding swiftCore.dll: the toolchain's runtime.
    private func swiftRuntimeDirectory() -> String? {
        let environment = ProcessInfo.processInfo.environment
        if let runtime = environment["OMNI_SWIFT_RUNTIME"], !runtime.isEmpty {
            return FileManager.default.fileExists(atPath: "\(runtime)\\swiftCore.dll") ? runtime : nil
        }
        let path = environment["Path"] ?? environment["PATH"] ?? ""
        for dir in path.split(separator: ";").map(String.init) where !dir.isEmpty {
            if FileManager.default.fileExists(atPath: "\(dir)\\swiftCore.dll") { return dir }
        }
        return nil
    }

    /// Every file and folder under `root`, folders before what they hold, by
    /// relative path with forward slashes.
    private func stagedTree(_ root: String) throws -> [Staged] {
        let fm = FileManager.default
        var staged: [Staged] = []
        func walk(_ relative: String) throws {
            let full = relative.isEmpty ? root : "\(root)/\(relative)"
            for name in try fm.contentsOfDirectory(atPath: full).sorted() {
                let child = relative.isEmpty ? name : "\(relative)/\(name)"
                var isDirectory: ObjCBool = false
                _ = fm.fileExists(atPath: "\(root)/\(child)", isDirectory: &isDirectory)
                if isDirectory.boolValue {
                    staged.append(Staged(relative: child, isDirectory: true, size: 0))
                    try walk(child)
                } else {
                    let size = (try? fm.attributesOfItem(atPath: "\(root)/\(child)")[.size] as? Int) ?? 0
                    staged.append(Staged(relative: child, isDirectory: false, size: size))
                }
            }
        }
        try walk("")
        return staged
    }

    /// Writes the tables, one component per file. Returns each file's key in
    /// the File table, which is also its name in the cabinet.
    private func writeIdtFiles(
        into idtDir: String, files: [Staged], exeName: String, architecture: String, version: String,
        productCode: String
    ) throws -> [String: String] {
        // A 64-bit app's files go in the 64-bit Program Files
        // (msidbComponentAttributes64bit); a 32-bit one's in Program Files (x86)
        // on 64-bit Windows, and Program Files on 32-bit Windows.
        let is32Bit = architecture == "x86"
        let programFilesFolder = is32Bit ? "ProgramFilesFolder" : "ProgramFiles64Folder"
        let componentAttributes = is32Bit ? 0 : 256
        let componentSeed = "\(target)-\(architecture)"

        var directoryRows: [String] = []
        var directoryIDs: [String: String] = ["": "APP_ROOT"]
        var componentRows: [String] = []
        var fileRows: [String] = []
        var featureRows: [String] = []
        var keys: [String: String] = [:]
        var exeKey = "", exeComponent = ""
        var sequence = 0

        for (index, item) in files.enumerated() {
            let parent = (item.relative as NSString).deletingLastPathComponent
            let name = (item.relative as NSString).lastPathComponent
            let parentID = directoryIDs[parent]!
            if item.isDirectory {
                let id = "D\(index)"
                directoryIDs[item.relative] = id
                directoryRows.append("\(id)\t\(parentID)\t\(Self.shortName("D", index, name))|\(name)")
                continue
            }
            sequence += 1
            let key = "F\(index)", component = "C\(index)"
            keys[item.relative] = key
            componentRows.append(
                "\(component)\t\(Guids.component("\(componentSeed)-\(item.relative)"))\t\(parentID)\t\(componentAttributes)\t\t\(key)")
            fileRows.append("\(key)\t\(component)\t\(Self.shortName("F", index, name))|\(name)\t\(item.size)\t\t\t512\t\(sequence)")
            featureRows.append("Complete\t\(component)")
            if item.relative == exeName { exeKey = key; exeComponent = component }
        }
        guard !exeKey.isEmpty else { throw ShellError.failed("building .msi", "\(exeName) wasn't staged") }

        let tables: [(String, String)] = [
            ("Property", """
            Property\tValue
            s72\tl0
            Property\tProperty
            UpgradeCode\t\(Guids.upgradeCode(target))
            Manufacturer\tomni-app
            ProductName\t\(target)
            ProductLanguage\t1033
            ProductCode\t\(productCode)
            ProductVersion\t\(version)
            ALLUSERS\t1
            """),
            ("Directory", """
            Directory\tDirectory_Parent\tDefaultDir
            s72\tS72\tl255
            Directory\tDirectory
            TARGETDIR\t\tSourceDir
            \(programFilesFolder)\tTARGETDIR\t.
            APP_ROOT\t\(programFilesFolder)\t\(Self.shortName("A", 0, sanitizedDirName))|\(sanitizedDirName)
            ProgramMenuFolder\tTARGETDIR\t.
            """ + directoryRows.map { "\n" + $0 }.joined()),
            ("Component", """
            Component\tComponentId\tDirectory_\tAttributes\tCondition\tKeyPath
            s72\tS38\ts72\ti2\tS255\tS72
            Component\tComponent
            """ + componentRows.map { "\n" + $0 }.joined()),
            ("File", """
            File\tComponent_\tFileName\tFileSize\tVersion\tLanguage\tAttributes\tSequence
            s72\ts72\tl255\ti4\tS72\tS20\tI2\ti2
            File\tFile
            """ + fileRows.map { "\n" + $0 }.joined()),
            ("Feature", """
            Feature\tFeature_Parent\tTitle\tDescription\tDisplay\tLevel\tDirectory_\tAttributes
            s38\tS38\tL64\tL255\tI2\ti2\tS72\ti4
            Feature\tFeature
            Complete\t\t\(target)\t\(target)\t1\t1\tAPP_ROOT\t0
            """),
            ("FeatureComponents", """
            Feature_\tComponent_
            s38\ts72
            FeatureComponents\tFeature_\tComponent_
            """ + featureRows.map { "\n" + $0 }.joined()),
            ("Media", """
            DiskId\tLastSequence\tDiskPrompt\tCabinet\tVolumeLabel\tSource
            i2\ti2\tL64\tS255\tS32\tS72
            Media\tDiskId
            1\t\(sequence)\t\t#omni.cab\t\t
            """),
            ("Shortcut", """
            Shortcut\tDirectory_\tName\tComponent_\tTarget\tArguments\tDescription\tHotkey\tIcon_\tIconIndex\tShowCmd\tWkDir
            s38\ts72\tl128\ts72\ts72\tL255\tL255\tI2\tS72\tI2\tI2\tS72
            Shortcut\tShortcut
            AppShortcut\tProgramMenuFolder\t\(Self.shortName("S", 0, target))|\(target)\t\(exeComponent)\t[#\(exeKey)]\t\t\t\t\t\t3\tAPP_ROOT
            """),
            ("Upgrade", """
            UpgradeCode\tVersionMin\tVersionMax\tLanguage\tAttributes\tRemove\tActionProperty
            s72\tS20\tS20\tS20\ti4\tS255\ts72
            Upgrade\tUpgradeCode\tVersionMin\tVersionMax\tLanguage\tAttributes
            \(Guids.upgradeCode(target))\t0.0.0\t\(version)\t1033\t257\t\tOLDPRODUCTS
            """),
            ("InstallExecuteSequence", """
            Action\tCondition\tSequence
            s72\tS255\tI2
            InstallExecuteSequence\tAction
            FindRelatedProducts\t\t25
            LaunchConditions\t\t100
            CostInitialize\t\t800
            FileCost\t\t900
            CostFinalize\t\t1000
            InstallValidate\t\t1400
            RemoveExistingProducts\t\t1450
            InstallInitialize\t\t1500
            ProcessComponents\t\t1600
            RemoveShortcuts\t\t3200
            RemoveFiles\t\t3500
            InstallFiles\t\t4000
            CreateShortcuts\t\t4500
            RegisterProduct\t\t6100
            PublishFeatures\t\t6300
            PublishProduct\t\t6400
            InstallFinalize\t\t6600
            """),
            ("AdminExecuteSequence", """
            Action\tCondition\tSequence
            s72\tS255\tI2
            AdminExecuteSequence\tAction
            CostInitialize\t\t800
            FileCost\t\t900
            CostFinalize\t\t1000
            InstallValidate\t\t1400
            InstallInitialize\t\t1500
            InstallFiles\t\t4000
            InstallFinalize\t\t6600
            """)
        ]

        for (name, content) in tables {
            // Each row ends in a line break, the last too: without one msidb
            // drops a last row's empty trailing fields (Media: error 2216).
            try (content + "\r\n").write(toFile: "\(idtDir)/\(name).idt", atomically: true, encoding: .ascii)
        }
        return keys
    }

    /// An 8.3 name for the short|long pair Windows Installer wants when a
    /// name isn't one already: a letter and the row's number, and the
    /// extension cut to three letters. Unique in its folder because the
    /// number is.
    static func shortName(_ letter: String, _ index: Int, _ long: String) -> String {
        let ext = (long as NSString).pathExtension.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(3)
        let stem = letter + String(index)
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    private var sanitizedDirName: String {
        target.replacingOccurrences(of: " ", with: "")
    }

    private func findSdkTool(_ name: String) -> String? {
        if let onPath = try? WindowsBuilder.findOnPath(name) { return onPath }
        // <root>\<SDK version>\<arch>\<tool>, newest SDK first; any arch runs
        // (x86 everywhere). By name without case: the SDK ships MsiDb.exe.
        let fm = FileManager.default
        let roots = [
            "C:\\Program Files (x86)\\Windows Kits\\10\\bin",
            "C:\\Program Files\\Windows Kits\\10\\bin"
        ]
        for root in roots {
            let versions = ((try? fm.contentsOfDirectory(atPath: root)) ?? [])
                .filter { $0.first?.isNumber == true }
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            for version in versions {
                for arch in [WindowsBuilder.hostArchitecture, "x64", "x86"] {
                    let dir = "\(root)\\\(version)\\\(arch)"
                    if let file = (try? fm.contentsOfDirectory(atPath: dir))?
                        .first(where: { $0.lowercased() == name.lowercased() }) {
                        return "\(dir)\\\(file)"
                    }
                }
            }
        }
        return nil
    }

    private func stampSummaryInformation(
        msiPath: String, architecture: String, version: String, packageCode: String
    ) throws {
        // "Intel" is 32-bit x86: the one package 32-bit Windows can install.
        let platform = architecture == "arm64" ? "Arm64" : architecture == "x86" ? "Intel" : "x64"
        let template = "\(platform);1033"
        let minSchema = architecture == "arm64" ? 500 : 200

        let script = """
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $installer.GetType().InvokeMember('UILevel','SetProperty',$null,$installer,@(2))
        $database = $installer.GetType().InvokeMember('OpenDatabase','InvokeMethod',$null,$installer,@('\(msiPath)',1))
        $summary = $database.GetType().InvokeMember('SummaryInformation','GetProperty',$null,$database,@(20))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(1,1252))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(2,'Installation Database'))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(3,'\(target) \(version)'))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(4,'omni-app'))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(7,'\(template)'))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(9,'\(packageCode)'))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(14,\(minSchema)))
        $summary.GetType().InvokeMember('Property','SetProperty',$null,$summary,@(15,2))
        $summary.GetType().InvokeMember('Persist','InvokeMethod',$null,$summary,$null)
        $database.GetType().InvokeMember('Commit','InvokeMethod',$null,$database,$null)
        """

        let scriptPath = NSTemporaryDirectory() + "omni-msi-summary-\(UUID().uuidString).ps1"
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: scriptPath) }

        _ = try Shell.checked(
            // Bypass, for this process only: Windows' default policy refuses to run any script file.
            "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"\(scriptPath)\"",
            step: "stamping Summary Information Stream")
    }
}
