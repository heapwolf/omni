import XCTest
import Foundation
@testable import OmniHTTP
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

final class CleartextPolicyTests: XCTestCase {
    override func tearDown() { CleartextPolicy.releaseOverride = nil; super.tearDown() }

    private func refused(_ string: String) -> Bool {
        do { try CleartextPolicy.check(URL(string: string)!); return false } catch { return true }
    }

    func testAReleaseBuildRefusesAllCleartext() {
        CleartextPolicy.releaseOverride = true
        XCTAssertTrue(refused("http://api.example.com/"))
        XCTAssertTrue(refused("http://127.0.0.1:8787/"))
        XCTAssertFalse(refused("https://api.example.com/"))
    }

    func testADevelopmentBuildAllowsOnlyLocalCleartext() {
        CleartextPolicy.releaseOverride = false
        for local in ["http://127.0.0.1:8787/", "http://localhost:3000/", "http://[::1]:80/",
                      "http://10.0.2.2:8787/", "http://192.168.0.126:8787/", "http://172.20.1.1/"] {
            XCTAssertFalse(refused(local), local)
        }
        for remote in ["http://api.example.com/", "http://8.8.8.8/", "http://172.32.0.1/",
                       "http://192.168.0.1.evil.com/", "http://fdexample.com/"] {
            XCTAssertTrue(refused(remote), remote)
        }
    }

    /// Refused by the client itself, before any connection, with a FetchError
    /// that says why.
    func testTheTransportRefusesWithAClearError() async {
        CleartextPolicy.releaseOverride = true
        do {
            _ = try await fetch("http://api.example.com/")
            XCTFail("sent")
        } catch let error as FetchError {
            guard case .insecureURL(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("release build"), message)
        } catch {
            XCTFail("\(error)")
        }
    }
}

final class RedirectPolicyTests: XCTestCase {
    private func next(_ string: String) -> URLRequest {
        var request = URLRequest(url: URL(string: string)!)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        request.setValue("session=1", forHTTPHeaderField: "Cookie")
        request.setValue("1", forHTTPHeaderField: "X-Other")
        return request
    }

    func testFollowKeepsCredentialsWithinTheOrigin() throws {
        let from = URL(string: "https://api.example.com/a")!
        let followed = try XCTUnwrap(try RedirectPolicy.decide(from: from, to: next("https://api.example.com:443/b"),
                                                               mode: .follow).get())
        XCTAssertEqual(followed.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(followed.value(forHTTPHeaderField: "Cookie"), "session=1")
    }

    func testFollowDropsCredentialsAcrossOrigins() throws {
        let from = URL(string: "https://api.example.com/a")!
        for target in ["https://cdn.example.com/b", "https://api.example.com:8443/b"] {
            let followed = try XCTUnwrap(try RedirectPolicy.decide(from: from, to: next(target), mode: .follow).get())
            XCTAssertNil(followed.value(forHTTPHeaderField: "Authorization"), target)
            XCTAssertNil(followed.value(forHTTPHeaderField: "Cookie"), target)
            XCTAssertEqual(followed.value(forHTTPHeaderField: "X-Other"), "1")
        }
    }

    func testHttpsNeverRedirectsToHttp() {
        CleartextPolicy.releaseOverride = false
        defer { CleartextPolicy.releaseOverride = nil }
        let from = URL(string: "https://api.example.com/a")!
        for mode in [RedirectMode.follow, .manual, .error] {
            guard case .failure(.insecure) = RedirectPolicy.decide(from: from, to: next("http://127.0.0.1/b"), mode: mode)
            else { return XCTFail("\(mode)") }
        }
    }

    func testErrorAndManualDoNotFollow() {
        let from = URL(string: "https://api.example.com/a")!
        XCTAssertEqual(try RedirectPolicy.decide(from: from, to: next("https://api.example.com/b"), mode: .manual).get(), nil)
        guard case .failure(.redirectNotAllowed(let to)) =
                RedirectPolicy.decide(from: from, to: next("https://api.example.com/b"), mode: .error)
        else { return XCTFail() }
        XCTAssertEqual(to, "https://api.example.com/b")
    }
}

#if canImport(Network)
/// Through a real URLSession, against a local server: redirects decided
/// before they are followed, credentials dropped across origins, and bodies
/// capped.
final class TransferPolicyTests: XCTestCase {
    private var server: LocalHTTPServer!
    private var port: UInt16 = 0

    override func setUp() async throws {
        CleartextPolicy.releaseOverride = false
        server = try LocalHTTPServer()
        port = try await server.start()
    }

    override func tearDown() {
        server.stop()
        CleartextPolicy.releaseOverride = nil
        super.tearDown()
    }

    private var credentials: RequestInit {
        RequestInit(headers: Headers(["authorization": "Bearer secret", "cookie": "session=1"]))
    }

    func testFollowWithinTheOriginKeepsCredentials() async throws {
        let response = try await fetch("http://127.0.0.1:\(port)/to/127.0.0.1/echo", credentials)
        XCTAssertTrue(response.redirected)
        let seen = try response.text().lowercased()
        // Apple's loader drops Authorization on every redirect of its own accord.
        XCTAssertTrue(seen.contains("cookie: session=1"), seen.debugDescription)
    }

    func testFollowAcrossOriginsDropsCredentials() async throws {
        let response = try await fetch("http://127.0.0.1:\(port)/to/localhost/echo", credentials)
        XCTAssertTrue(response.redirected)
        XCTAssertEqual(response.url.host, "localhost")
        let seen = try response.text().lowercased()
        XCTAssertFalse(seen.contains("authorization"), seen)
        XCTAssertFalse(seen.contains("cookie"), seen)
    }

    func testErrorFailsWithoutFollowing() async throws {
        var options = credentials
        options.redirect = .error
        do {
            _ = try await fetch("http://127.0.0.1:\(port)/to/127.0.0.1/echo", options)
            XCTFail("followed")
        } catch let error as FetchError {
            guard case .redirectNotAllowed = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(server.paths.contains("/echo"), "the redirect was followed: \(server.paths)")
    }

    func testManualHandsBackTheRedirect() async throws {
        var options = credentials
        options.redirect = .manual
        let response = try await fetch("http://127.0.0.1:\(port)/to/127.0.0.1/echo", options)
        XCTAssertEqual(response.status, 302)
        XCTAssertFalse(response.redirected)
        XCTAssertEqual(response.headers.get("location"), "http://127.0.0.1:\(port)/echo")
        XCTAssertFalse(server.paths.contains("/echo"))
    }

    func testABodyPastItsLimitFails() async throws {
        var options = RequestInit()
        options.maxBodyBytes = 1000
        do {
            _ = try await fetch("http://127.0.0.1:\(port)/big", options)
            XCTFail("kept")
        } catch let error as FetchError {
            XCTAssertEqual(error, .responseTooLarge(limit: 1000))
        }
        let within = try await fetch("http://127.0.0.1:\(port)/big")
        XCTAssertEqual(try within.bytes().count, LocalHTTPServer.bigSize)
    }
}

/// Just enough HTTP/1.1: /to/<host>/<path> redirects to that host on this
/// port, /echo answers with the request's head, /big with a body of no stated
/// length. Remembers each path asked for.
final class LocalHTTPServer: @unchecked Sendable {
    static let bigSize = 64 * 1024

    private let listener: NWListener
    private let queue = DispatchQueue(label: "http-server")
    private let lock = NSLock()
    private var seen: [String] = []

    var paths: [String] { lock.withLock { seen } }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
            let head = String(decoding: data ?? Data(), as: UTF8.self)
            let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            lock.withLock { seen.append(path) }
            let port = listener.port?.rawValue ?? 0
            var reply: Data
            if path.hasPrefix("/to/") {
                let rest = path.dropFirst("/to/".count)
                let host = rest.prefix { $0 != "/" }
                let target = "http://\(host):\(port)\(rest.dropFirst(host.count))"
                reply = Data("HTTP/1.1 302 Found\r\nlocation: \(target)\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".utf8)
            } else if path == "/big" {
                reply = Data("HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n".utf8)
                reply.append(Data(repeating: 0x61, count: Self.bigSize))
            } else {
                let body = Data(head.utf8)
                reply = Data("HTTP/1.1 200 OK\r\ncontent-length: \(body.count)\r\nconnection: close\r\n\r\n".utf8)
                reply.append(body)
            }
            connection.send(content: reply, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
#endif
