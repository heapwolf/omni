
import Foundation

// URLSession is in a separate module off Apple platforms.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - What goes out

public struct HTTPRequest: Sendable {
    public var url: URL
    public var method: String
    /// Ordered, duplicates allowed: Set-Cookie and Vary need both.
    public var headers: [(name: String, value: String)]
    public var body: Data?
    public var timeout: TimeInterval
    /// Enforced before a redirect is followed; see RedirectPolicy.
    public var redirect: RedirectMode
    /// The most of a body kept; nil for no limit.
    public var maxBodyBytes: Int?

    public init(url: URL, method: String = "GET",
                headers: [(name: String, value: String)] = [],
                body: Data? = nil, timeout: TimeInterval = 60,
                redirect: RedirectMode = .follow,
                maxBodyBytes: Int? = RequestInit.defaultMaxBodyBytes) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeout = timeout
        self.redirect = redirect
        self.maxBodyBytes = maxBodyBytes
    }
}

// MARK: - What comes back

public struct HTTPResponse: Sendable {
    public let status: Int
    public let headers: [(name: String, value: String)]
    public let body: Data
    /// Where the response came from, after redirects.
    public let url: URL
    public let redirected: Bool

    public init(status: Int, headers: [(name: String, value: String)],
                body: Data, url: URL, redirected: Bool) {
        self.status = status
        self.headers = headers
        self.body = body
        self.url = url
        self.redirected = redirected
    }
}

// Transport failures only; a 404 is a valid HTTPResponse.

public enum HTTPError: Error, Sendable, Equatable {
    case timedOut
    case cancelled
    /// The transport failed. The message is already diagnosed where the
    /// platform allows it; see PlatformDiagnostics.
    case transport(String)
    /// A response arrived but was not HTTP.
    case notHTTP
    /// Refused before sending: cleartext this build may not send, or a
    /// redirect from https to http. See CleartextPolicy.
    case insecure(String)
    /// `redirect: .error`, and the server redirected.
    case redirectNotAllowed(to: String)
    /// The body passed the request's maxBodyBytes.
    case responseTooLarge(limit: Int)
}

// MARK: - The seam

public protocol HTTPClient: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public final class URLSessionHTTPClient: HTTPClient, @unchecked Sendable {
    private let session: URLSession
    private let transfers = TransferDelegate()

    /// `session` lends its configuration: the client runs its own session on
    /// it, whose delegate enforces the redirect policy and the body limit.
    public init(session: URLSession? = nil) {
        let config: URLSessionConfiguration
        if let session {
            config = session.configuration
        } else {
            config = URLSessionConfiguration.ephemeral
            // waitsForConnectivity is Apple-only; off-Apple it is read-only, and
            // a request should fail rather than sit waiting for a network.
            #if canImport(Darwin)
            config.waitsForConnectivity = false
            #endif
        }
        self.session = URLSession(configuration: config, delegate: transfers, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        try CleartextPolicy.check(request.url)

        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeout
        for header in request.headers {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.name)
        }

        do {
            let task = session.dataTask(with: urlRequest)
            let (data, http, redirected) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    transfers.begin(task, redirect: request.redirect, limit: request.maxBodyBytes,
                                    continuation: continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }

            var headers: [(name: String, value: String)] = []
            for (key, value) in http.allHeaderFields {
                if let name = key as? String, let value = value as? String {
                    headers.append((name: name, value: value))
                }
            }

            return HTTPResponse(status: http.statusCode, headers: headers, body: data,
                                url: http.url ?? request.url, redirected: redirected)
        } catch let error as HTTPError {
            throw error
        } catch is CancellationError {
            throw HTTPError.cancelled
        } catch {
            throw PlatformDiagnostics.diagnose(error, url: request.url)
        }
    }
}

/// The client session's delegate: each task's body, gathered up to its limit,
/// and its redirects, decided before they are followed. Callbacks arrive on the
/// session's queue; the lock makes it safe.
final class TransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Outcome = (Data, HTTPURLResponse, Bool)

    private struct Transfer {
        let redirect: RedirectMode
        let limit: Int?
        let continuation: CheckedContinuation<Outcome, any Error>
        var data = Data()
        var redirected = false
        var failure: HTTPError?
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]

    func begin(_ task: URLSessionTask, redirect: RedirectMode, limit: Int?,
               continuation: CheckedContinuation<Outcome, any Error>) {
        lock.withLock {
            transfers[task.taskIdentifier] = Transfer(redirect: redirect, limit: limit, continuation: continuation)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let next = lock.withLock { () -> URLRequest? in
            guard var transfer = transfers[task.taskIdentifier] else { return nil }
            // Unknown, it matches no origin: credentials go.
            let from = response.url ?? task.currentRequest?.url ?? URL(string: "about:blank")!
            switch RedirectPolicy.decide(from: from, to: request, mode: transfer.redirect) {
            case .success(let followed):
                if followed != nil { transfer.redirected = true }
                transfers[task.taskIdentifier] = transfer
                return followed
            case .failure(let error):
                // Not followed: the task ends with the 3xx, and fails then.
                transfer.failure = error
                transfers[task.taskIdentifier] = transfer
                return nil
            }
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let allowed = lock.withLock { () -> Bool in
            guard var transfer = transfers[dataTask.taskIdentifier] else { return true }
            if transfer.failure != nil { return false }
            if let limit = transfer.limit, response.expectedContentLength > Int64(limit) {
                transfer.failure = .responseTooLarge(limit: limit)
                transfers[dataTask.taskIdentifier] = transfer
                return false
            }
            return true
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let over = lock.withLock { () -> Bool in
            guard var transfer = transfers[dataTask.taskIdentifier], transfer.failure == nil else { return false }
            if let limit = transfer.limit, transfer.data.count + data.count > limit {
                transfer.failure = .responseTooLarge(limit: limit)
                transfer.data = Data()
                transfers[dataTask.taskIdentifier] = transfer
                return true
            }
            transfer.data.append(data)
            transfers[dataTask.taskIdentifier] = transfer
            return false
        }
        if over { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let failure = transfer.failure {
            transfer.continuation.resume(throwing: failure)
        } else if let error {
            transfer.continuation.resume(throwing: error)
        } else if let http = task.response as? HTTPURLResponse {
            transfer.continuation.resume(returning: (transfer.data, http, transfer.redirected))
        } else {
            transfer.continuation.resume(throwing: HTTPError.notHTTP)
        }
    }
}
