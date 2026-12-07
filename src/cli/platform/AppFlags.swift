// omni.json's `flags` section: named profiles of values baked into the app,
// read at runtime through OmniUI's `Flags`.
//
//   { "flags": { "dev": { "apiBase": "https://staging..." }, "mock": { "api": "mock" } } }
//
//   omni run --flags dev,mock --flag verbose=true
//
// Profiles merge left to right, then --flag overrides. A profile that is not in
// omni.json is an error: a typo must not silently build against the real API.
//
// A store build (`omni package`) refuses what must never ship: any http:// or
// ws:// value, any profile omni.json's `devFlags` names, and any value only
// such a profile sets (`--flag api=mock` is the `mock` profile by hand).
//
//   { "devFlags": ["local", "mock"], "flags": { ... } }

import ArgumentParser
import Foundation

/// The options every building command takes.
struct FlagOptions: ParsableArguments {
    @Option(name: .customLong("flags"),
            help: "Profiles from omni.json's `flags` section, merged left to right (dev,mock).")
    var profiles: [String] = []

    @Option(name: .customLong("flag"),
            help: "One value, applied after the profiles (key=value). Repeatable.")
    var overrides: [String] = []

    func resolve(appPath: String) throws -> AppFlags {
        try AppFlags.resolve(
            appPath: appPath,
            profiles: profiles.flatMap { $0.split(separator: ",") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty },
            overrides: overrides)
    }
}

struct FlagsError: Error, CustomStringConvertible {
    let description: String
}

struct AppFlags {
    /// The file the runtime reads. Must match OmniUI's Flags.fileName.
    static let fileName = "OmniFlags.json"

    let profiles: [String]
    /// JSON scalars only: String, Bool or a number.
    let values: [String: Any]
    /// `omni build` and `omni run` set it; `omni package` doesn't. Baked in as
    /// `omni.development: true`, which the app reads as "not a release build"
    /// (OmniBuildInfo): launch overrides and cleartext to a dev server are
    /// allowed only then.
    var development = false

    /// Must match OmniBuildInfo's BuildInfo.developmentKey.
    static let developmentKey = "omni.development"

    func forDevelopment() -> AppFlags {
        var flags = self
        flags.development = true
        return flags
    }

    /// Computed: [String: Any] is not Sendable, so it cannot be a stored static.
    static var none: AppFlags { AppFlags(profiles: [], values: [:]) }

    var isEmpty: Bool { values.isEmpty && !development }

    static func resolve(appPath: String, profiles: [String], overrides: [String]) throws -> AppFlags {
        var values: [String: Any] = [:]

        if !profiles.isEmpty {
            let available = try loadProfiles(appPath: appPath)
            for name in profiles {
                guard let profile = available[name] else {
                    let names = available.keys.sorted()
                    throw FlagsError(description: """
                        No flags.\(name) in \(appPath)/omni.json \
                        (have: \(names.isEmpty ? "none" : names.joined(separator: ", "))).
                        """)
                }
                for (key, value) in profile {
                    // null unsets what an earlier profile set.
                    if value is NSNull { values.removeValue(forKey: key) } else { values[key] = value }
                }
            }
        }

        // Always strings: `--flag pin=0012` must not become the number 12. The
        // runtime's accessors read "true" and "3" where a Bool or number is asked for.
        for override in overrides {
            let parts = override.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty else {
                throw FlagsError(description: "--flag \(override): expected key=value.")
            }
            values[parts[0]] = parts[1]
        }

        // Only the build command decides it.
        if values[developmentKey] != nil {
            throw FlagsError(description: "\(developmentKey) is set by omni build and omni run, not by flags.")
        }
        return AppFlags(profiles: profiles, values: values)
    }

    /// For `omni package`: a store build carries no dev server and no mock.
    func refuseInStoreBuild(appPath: String) throws {
        var problems: [String] = []
        for key in values.keys.sorted() {
            let text = Self.display(values[key]!).trimmingCharacters(in: .whitespaces).lowercased()
            if text.hasPrefix("http://") || text.hasPrefix("ws://") {
                problems.append("\(key)=\(Self.display(values[key]!)) is not encrypted")
            }
        }
        let dev = try Self.devProfiles(appPath: appPath)
        for name in profiles where dev.names.contains(name) {
            problems.append("flags.\(name) is in omni.json's devFlags")
        }
        for key in values.keys.sorted() where dev.values.contains(Self.pair(key, values[key]!)) {
            problems.append("\(key)=\(Self.display(values[key]!)) is set only by devFlags profiles")
        }
        guard problems.isEmpty else {
            throw FlagsError(description: """
                A store build can't carry dev flags:
                \(problems.map { "  " + $0 }.joined(separator: "\n"))
                Package with release profiles only (--flags production), or none.
                """)
        }
    }

    /// omni.json's `devFlags`, and each key=value only those profiles set: one a
    /// release profile sets too is fine.
    private static func devProfiles(appPath: String) throws -> (names: Set<String>, values: Set<String>) {
        let file = "\(appPath)/omni.json"
        guard let data = FileManager.default.contents(atPath: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let listed = object["devFlags"]
        else { return ([], []) }
        guard let names = listed as? [String] else {
            throw FlagsError(description: "\(file): `devFlags` must be an array of profile names.")
        }
        let profiles = try loadProfiles(appPath: appPath)
        // A typo would let the profile ship.
        for name in names where profiles[name] == nil {
            throw FlagsError(description: "\(file): devFlags names \(name), which is not in `flags`.")
        }
        func pairs(_ profile: [String: Any]) -> Set<String> {
            Set(profile.filter { !($0.value is NSNull) }.map { pair($0.key, $0.value) })
        }
        var dev = Set<String>(), release = Set<String>()
        for (name, profile) in profiles {
            if names.contains(name) { dev.formUnion(pairs(profile)) } else { release.formUnion(pairs(profile)) }
        }
        return (Set(names), dev.subtracting(release))
    }

    /// As text: `--flag` gives strings, so true and "true" are one value here.
    private static func pair(_ key: String, _ value: Any) -> String {
        "\(key)=\(display(value))"
    }

    /// Read on its own rather than through OmniManifest, whose decode falls
    /// back to defaults on any error. A bad flags section has to be reported.
    private static func loadProfiles(appPath: String) throws -> [String: [String: Any]] {
        let file = "\(appPath)/omni.json"
        guard let data = FileManager.default.contents(atPath: file) else {
            throw FlagsError(description: "--flags needs \(file), which does not exist.")
        }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw FlagsError(description: "\(file) is not valid JSON: \(error.localizedDescription)")
        }
        guard let object = root as? [String: Any], let flags = object["flags"] else {
            throw FlagsError(description: "\(file) has no `flags` section.")
        }
        guard let sections = flags as? [String: Any] else {
            throw FlagsError(description: "\(file): `flags` must be an object of profiles.")
        }

        var profiles: [String: [String: Any]] = [:]
        for (name, section) in sections {
            guard let profile = section as? [String: Any] else {
                throw FlagsError(description: "\(file): flags.\(name) must be an object.")
            }
            for (key, value) in profile where !(value is String || value is NSNumber || value is NSNull) {
                throw FlagsError(description: """
                    \(file): flags.\(name).\(key) must be a string, number, boolean or null, \
                    not \(value is [Any] ? "an array" : "an object").
                    """)
            }
            profiles[name] = profile
        }
        return profiles
    }

    /// Sorted keys, so the same flags produce the same bytes.
    func json() throws -> Data {
        var baked = values
        if development { baked[Self.developmentKey] = true }
        return try JSONSerialization.data(withJSONObject: baked, options: [.sortedKeys])
    }

    /// Writes the file into `directory`, or removes one a previous build left:
    /// bundles are reused between builds, and a stale file would keep mocking.
    func write(into directory: String) throws {
        let file = "\(directory)/\(Self.fileName)"
        if isEmpty {
            try? FileManager.default.removeItem(atPath: file)
            return
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try json().write(to: URL(fileURLWithPath: file))
    }

    /// Every build says what it baked in, so nothing ships unnoticed.
    func announce() {
        guard !values.isEmpty else { return }
        let source = profiles.isEmpty ? "--flag" : profiles.joined(separator: ", ")
        let pairs = values.keys.sorted().map { "\($0)=\(Self.display(values[$0]!))" }
        Console.warning("flags: \(source) → \(pairs.joined(separator: ", "))")
    }

    private static func display(_ value: Any) -> String {
        // "c" is how both Foundations tag a JSON boolean; CFGetTypeID is Darwin-only.
        if let number = value as? NSNumber, String(cString: number.objCType) == "c" {
            return number.boolValue ? "true" : "false"
        }
        return "\(value)"
    }
}
