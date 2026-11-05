import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The default transport, on `URLSession`. It owns its session, never follows redirects (the `Authorization` header
/// must not travel to another host), stores no cookies and caches nothing. Pass a `URLSessionConfiguration` to set a
/// proxy or other connection options; the transport copies it.
public final class URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let config = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    deinit {
        // Lets running tasks finish, then releases the session and its delegate.
        session.finishTasksAndInvalidate()
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let urlRequest = Self.urlRequest(for: request)
        let session = self.session
        return try await withDeadline(request.timeout) {
            try await Self.data(session: session, request: urlRequest)
        }
    }

    #if !canImport(FoundationNetworking)
        public func stream(_ request: HTTPRequest) async throws -> HTTPStreamingResponse {
            let urlRequest = Self.urlRequest(for: request)
            let session = self.session
            let head = HeadSignal()
            var streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation!
            let body = AsyncThrowingStream<Data, any Error>(bufferingPolicy: .unbounded) { streamContinuation = $0 }
            let continuation = streamContinuation!

            let worker = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                    head.resolve(.success(HTTPStreamHead(status: http.statusCode, headers: Self.headers(of: http))))
                    var buffer = Data()
                    buffer.reserveCapacity(Self.chunkSize)
                    for try await byte in bytes {
                        buffer.append(byte)
                        if buffer.count >= Self.chunkSize {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    let mapped = Self.map(error, timedOut: head.timedOut)
                    if !head.resolve(.failure(mapped)) { continuation.finish(throwing: mapped) }
                }
            }
            continuation.onTermination = { _ in worker.cancel() }

            let timer = Task {
                try await Task.sleep(nanoseconds: nanoseconds(request.timeout))
                head.markTimedOut()
                worker.cancel()
            }
            defer { timer.cancel() }

            let result = await withTaskCancellationHandler {
                await head.wait()
            } onCancel: {
                worker.cancel()
            }
            switch result {
            case .success(let value):
                return HTTPStreamingResponse(
                    status: value.status, headers: value.headers, body: body, cancel: { worker.cancel() })
            case .failure(let error):
                worker.cancel()
                throw error
            }
        }
    #endif

    // MARK: - Internals

    static let chunkSize = 64 * 1024

    static func urlRequest(for request: HTTPRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeout
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = request.body
        return urlRequest
    }

    static func headers(of response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            guard let name = name as? String else { continue }
            headers[name.lowercased()] = "\(value)"
        }
        return headers
    }

    static func map(_ error: any Error, timedOut: Bool = false) -> any Error {
        if error is TransportError { return error }
        if timedOut { return TransportError(.timeout, underlyingError: error) }
        if error is CancellationError { return error }
        if let urlError = error as? URLError {
            if urlError.code == .timedOut { return TransportError(.timeout, underlyingError: urlError) }
            if urlError.code == .cancelled, Task.isCancelled { return CancellationError() }
        }
        if Task.isCancelled { return CancellationError() }
        return TransportError(.connection, underlyingError: error)
    }

    static func data(session: URLSession, request: URLRequest) async throws -> HTTPResponse {
        let box = TaskBox()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<HTTPResponse, any Error>) in
                    let task = session.dataTask(with: request) { data, response, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let http = response as? HTTPURLResponse {
                            continuation.resume(
                                returning: HTTPResponse(
                                    status: http.statusCode, headers: headers(of: http), body: data ?? Data()))
                        } else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                        }
                    }
                    box.start(task)
                }
            } onCancel: {
                box.cancel()
            }
        } catch {
            throw map(error)
        }
    }
}

/// Refuses every redirect: the 3xx answer is returned to the client, which reports it as an error.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    #if canImport(FoundationNetworking)
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    #else
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    #endif
}

/// Holds a data task so a cancellation that races its creation still cancels it.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func start(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let cancelled = self.cancelled
        lock.unlock()
        if cancelled { task.cancel() }
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

struct HTTPStreamHead: Sendable {
    let status: Int
    let headers: [String: String]
}

/// One-shot signal carrying the head of a streamed answer (or the error that stopped it).
private final class HeadSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<HTTPStreamHead, any Error>?
    private var waiter: CheckedContinuation<Result<HTTPStreamHead, any Error>, Never>?
    private var didTimeOut = false

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didTimeOut
    }

    func markTimedOut() {
        lock.lock()
        didTimeOut = true
        lock.unlock()
    }

    /// Returns false when a result was already set.
    @discardableResult
    func resolve(_ value: Result<HTTPStreamHead, any Error>) -> Bool {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return false
        }
        result = value
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: value)
        return true
    }

    func wait() async -> Result<HTTPStreamHead, any Error> {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

/// Seconds to nanoseconds for `Task.sleep`, clamped (no overflow for huge or negative values).
func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
    guard seconds > 0 else { return 0 }
    let value = seconds * 1_000_000_000
    return value >= Double(UInt64.max / 2) ? UInt64.max / 2 : UInt64(value)
}

/// Runs `operation`, throwing `TransportError(.timeout)` when it takes longer than `seconds`.
func withDeadline<T: Sendable>(
    _ seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: nanoseconds(seconds))
            throw TransportError(.timeout)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw TransportError(.timeout) }
        return first
    }
}
