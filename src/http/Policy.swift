// What may go out, and where a redirect may take it. Enforced at the
// URLSession layer, so every request, stream and redirect goes through it.
//
// Cleartext: on Android all traffic is swift-corelibs-foundation's curl, which
// never reads the manifest's usesCleartextTraffic, so this is the only check.
// A release build (OmniBuildInfo) sends no http:// at all. A development build
// sends it only to loopback and private-network addresses: a dev server on the
// machine, the emulator's host (10.0.2.2) or the LAN.

import Foundation
import OmniBuildInfo
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum CleartextPolicy {
    /// For tests, which run unmarked and so as release. Not for app code.
    nonisolated(unsafe) static var releaseOverride: Bool?

    static var isRelease: Bool { releaseOverride ?? BuildInfo.isRelease }

    /// Throws `.insecure` when `url` is cleartext HTTP this build may not send.
    static func check(_ url: URL) throws {
        guard url.scheme?.lowercased() == "http" else { return }
        let host = url.host ?? ""
        if isRelease {
            throw HTTPError.insecure("Cleartext HTTP to \(host) is refused in a release build. Use https.")
        }
        guard isLocal(host) else {
            throw HTTPError.insecure("Cleartext HTTP goes only to loopback or a private-network address, even in a development build; \(host) is neither. Use https.")
        }
    }

    /// Loopback, or a private, link-local or emulator-host IP literal.
    static func isLocal(_ host: String) -> Bool {
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
        if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return host.contains(":")
        }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ $0.map { (0...255).contains($0) } ?? false }) else { return false }
        let a = octets[0]!, b = octets[1]!
        return a == 127 || a == 10 || (a == 172 && (16...31).contains(b))
            || (a == 192 && b == 168) || (a == 169 && b == 254)
    }
}

enum RedirectPolicy {
    /// Headers that carry the caller's credentials, dropped on a redirect to
    /// another origin.
    static let credentials = ["authorization", "cookie", "proxy-authorization"]

    /// What to do with a redirect from `from` to `next` under `mode`: the
    /// request to follow (credentials dropped when it leaves the origin), nil
    /// to stop and hand back the 3xx itself, or the error to fail with.
    static func decide(from: URL, to next: URLRequest, mode: RedirectMode) -> Result<URLRequest?, HTTPError> {
        guard let target = next.url else { return .failure(.transport("A redirect with no URL")) }
        if from.scheme?.lowercased() == "https", target.scheme?.lowercased() != "https" {
            return .failure(.insecure("A redirect from https to \(target.scheme ?? "another scheme") (\(target.host ?? "")) was refused."))
        }
        do { try CleartextPolicy.check(target) } catch let error as HTTPError { return .failure(error) } catch {}
        switch mode {
        case .error: return .failure(.redirectNotAllowed(to: target.absoluteString))
        case .manual: return .success(nil)
        case .follow:
            guard !sameOrigin(from, target) else { return .success(next) }
            var stripped = next
            for name in credentials { stripped.setValue(nil, forHTTPHeaderField: name) }
            return .success(stripped)
        }
    }

    /// Scheme, host and port, the port defaulted by scheme.
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int) {
            let scheme = url.scheme?.lowercased() ?? ""
            return (scheme, url.host?.lowercased() ?? "", url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1))
        }
        return origin(a) == origin(b)
    }
}
