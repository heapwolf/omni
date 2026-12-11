import Foundation

// URLSession is in a separate module off Apple platforms.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A WebSocket of binary messages: sent in the order `send` is called, and what comes back handed
/// over on the main actor in the order it came. It ends once, however it ends (`closed`); `close()`
/// ends it without saying so.
public final class WebSocket: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    public enum Event: Sendable, Equatable {
        /// The handshake is done. The server's clock, if its answer had a Date.
        case opened(serverDate: Date?)
        case message(Data)
        /// It ended: whether it had opened, and the server's clock if its answer said it (a refused
        /// handshake's Date says how far the phone's clock is off).
        case closed(opened: Bool, serverDate: Date?)
    }

    private let onEvent: @MainActor (Event) -> Void
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var opened = false
    private var ended = false
    private var _ending: Ending?

    /// How it ended: the close code the server sent with its reason, or the error that ended it.
    /// A dropped link has no code (1006, "abnormal", is never sent; it means none came).
    public struct Ending: Sendable, Equatable, CustomStringConvertible {
        /// The server's close code (1000 normal, 1001 going away, 1008 policy, 1011 server error…), if one came.
        public let code: Int?
        public let reason: String?
        /// The error's domain and code, if one ended it.
        public let error: String?

        public var description: String {
            [code.map { "code \($0)" }, reason.flatMap { $0.isEmpty ? nil : "reason \"\($0)\"" }, error.map { "error \($0)" }]
                .compactMap { $0 }.joined(separator: ", ").ifEmpty("no close code, no error")
        }
    }

    /// Set once it has ended (before `closed` is delivered).
    public var ending: Ending? { lock.withLock { _ending } }

    /// Opens at once. `headers` go on the handshake.
    @MainActor public init(url: URL, headers: [(name: String, value: String)] = [], onEvent: @escaping @MainActor (Event) -> Void) {
        self.onEvent = onEvent
        super.init()
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        for header in headers { request.addValue(header.value, forHTTPHeaderField: header.name) }
        let task = session.webSocketTask(with: request)
        self.session = session
        self.task = task
        task.resume()
        receive()
    }

    /// `sent`, if given, is told once the message has gone, or failed to (off the main actor): how
    /// far behind the socket is.
    @MainActor public func send(_ data: Data, sent: (@Sendable () -> Void)? = nil) {
        task?.send(.data(data)) { [weak self] error in
            sent?()
            if let error { self?.end(error) }
        }
    }

    @MainActor public func close() {
        lock.withLock { ended = true }
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.data(let data)):
                deliver(.message(data))
                receive()
            case .success:
                receive()
            case .failure(let error):
                end(error)
            }
        }
    }

    private func deliver(_ event: Event) {
        guard !lock.withLock({ ended }) else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onEvent(event) } }
    }

    private func end(_ error: (any Error)? = nil) {
        let ending = Self.ending(of: task, error: error)
        let (first, wasOpen) = lock.withLock { () -> (Bool, Bool) in
            defer { ended = true }
            if !ended { _ending = ending }
            return (!ended, opened)
        }
        guard first else { return }
        let event = Event.closed(opened: wasOpen, serverDate: Self.serverDate(task?.response))
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onEvent(event) } }
        session?.finishTasksAndInvalidate()
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.withLock { opened = true }
        deliver(.opened(serverDate: Self.serverDate(webSocketTask.response)))
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        end()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        end(error)
    }

    static func ending(of task: URLSessionWebSocketTask?, error: (any Error)?) -> Ending {
        let code = task.map { $0.closeCode.rawValue }.flatMap { $0 == URLSessionWebSocketTask.CloseCode.invalid.rawValue ? nil : $0 }
        let reason = task?.closeReason.map { String(decoding: $0, as: UTF8.self) }
        let failure = (error ?? task?.error).map { error -> String in
            let ns = error as NSError
            return "\(ns.domain) \(ns.code)"
        }
        return Ending(code: code, reason: reason, error: failure)
    }

    /// `Date: Tue, 08 Dec 2026 12:00:00 GMT` (RFC 9110's IMF-fixdate).
    static func serverDate(_ response: URLResponse?) -> Date? {
        guard let text = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date") else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: text)
    }
}

private extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}
