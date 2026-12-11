#if canImport(Network)
import Foundation
import Network
import XCTest
@testable import OmniHTTP

/// The WebSocket against an echo server of the test's (Network's), on this machine.
@MainActor
final class WebSocketTests: XCTestCase {
    /// Echoes each binary message back.
    final class Echo: @unchecked Sendable {
        let listener: NWListener
        let ready = DispatchSemaphore(value: 0)

        init() throws {
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            listener = try NWListener(using: parameters, on: .any)
            listener.stateUpdateHandler = { [ready] state in if case .ready = state { ready.signal() } }
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                Self.echo(connection)
            }
            listener.start(queue: .global())
            _ = ready.wait(timeout: .now() + 5)
        }

        var port: UInt16 { listener.port?.rawValue ?? 0 }

        static func echo(_ connection: NWConnection) {
            connection.receiveMessage { data, context, _, error in
                guard error == nil, let data, let context else { return }
                let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
                let reply = NWConnection.ContentContext(identifier: "echo", metadata: [metadata])
                _ = context
                connection.send(content: data, contentContext: reply, isComplete: true, completion: .contentProcessed { _ in })
                echo(connection)
            }
        }
    }

    func testMessagesGoAndComeBackInOrder() async throws {
        let echo = try Echo()
        defer { echo.listener.cancel() }
        var events: [OmniHTTP.WebSocket.Event] = []
        let back = expectation(description: "three back")
        var socket: OmniHTTP.WebSocket?
        socket = OmniHTTP.WebSocket(url: URL(string: "ws://127.0.0.1:\(echo.port)/")!) { event in
            events.append(event)
            if case .opened = event {
                for n in 1...3 { socket?.send(Data([UInt8(n)])) }
            }
            if events.filter({ if case .message = $0 { return true }; return false }).count == 3 { back.fulfill() }
        }
        await fulfillment(of: [back], timeout: 10)
        guard case .opened = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(events.dropFirst().prefix(3).map { if case .message(let d) = $0 { return d } else { return Data() } },
                       [Data([1]), Data([2]), Data([3])])
        socket?.close()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(events.count, 4, "closed by us: nothing more is said")
    }

    func testARefusedConnectionClosesUnopened() async throws {
        let closed = expectation(description: "closed")
        var events: [OmniHTTP.WebSocket.Event] = []
        let socket = OmniHTTP.WebSocket(url: URL(string: "ws://127.0.0.1:9/")!) { event in
            events.append(event)
            if case .closed = event { closed.fulfill() }
        }
        await fulfillment(of: [closed], timeout: 10)
        XCTAssertEqual(events, [.closed(opened: false, serverDate: nil)])
        let ending = try XCTUnwrap(socket.ending, "read by the time closed is said")
        XCTAssertNil(ending.code, "no server answered, so no close code")
        XCTAssertNotNil(ending.error, "the error that ended it")
        socket.close()
    }

    /// What a log line says of each way it ends.
    func testAnEndingSaysHowItEnded() {
        typealias Ending = OmniHTTP.WebSocket.Ending
        XCTAssertEqual(Ending(code: 1000, reason: "", error: nil).description, "code 1000")
        XCTAssertEqual(Ending(code: 1011, reason: "Internal", error: nil).description, #"code 1011, reason "Internal""#)
        XCTAssertEqual(Ending(code: nil, reason: nil, error: "NSURLErrorDomain -1005").description, "error NSURLErrorDomain -1005")
        XCTAssertEqual(Ending(code: nil, reason: nil, error: nil).description, "no close code, no error")
    }

    func testTheServersDateIsRead() {
        let response = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 403, httpVersion: nil,
                                       headerFields: ["Date": "Tue, 08 Dec 2026 12:00:00 GMT"])
        XCTAssertEqual(OmniHTTP.WebSocket.serverDate(response), Date(timeIntervalSince1970: 1_796_731_200))
    }
}
#endif
