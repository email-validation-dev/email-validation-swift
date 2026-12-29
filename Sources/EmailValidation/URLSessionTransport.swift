import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The default transport, on `URLSession`. It owns its session, never follows redirects (the `Authorization` header
/// must not travel to another host), stores no cookies and caches nothing. Pass a `URLSessionConfiguration` to set a
/// proxy or other connection options; the transport copies it.
///
/// Timeouts: with `request.deadline` (JSON calls) the whole call is bounded by it and `URLRequest.timeoutInterval` is
/// the larger of `request.timeout` and the deadline. Without it (transfers) `request.timeout` is an idle timeout kept
/// by the transport itself: the call fails only when no byte was sent or received for that long
/// (`URLRequest.timeoutInterval` does not see upload progress, so it is not used for that). URLSession reports upload
/// progress when it hands a block (about 1 MB) to the socket, not when the bytes leave the machine, so until the
/// answer's head arrives an upload may be silent for
/// `timeout + min(size, 4 MiB) ÷ 128 KiB/s` while the send buffer drains (the drain allowance; the connection
/// phase of an upload falls under the same bound). A streamed body is read from the network only as fast as it is
/// consumed: at most about 1 MB waits in memory, then the transfer pauses until the next read, and its idle timer runs
/// only while a read waits for data (never while the caller is busy with a chunk). On Linux, FoundationNetworking
/// cannot pause a transfer (it hands every block to the delegate queue as an operation of its own), so there the body
/// is read as fast as it arrives and waits in memory until it is consumed; the idle timer works the same.
///
/// With FoundationNetworking (Linux, Windows) a session is never released: on Linux, releasing one that had an HTTPS
/// connection can abort the process ("_MultiHandle deallocated with non-zero retain count"). A stream there runs on the
/// transport's own session, and the sessions of a default transport serve the next one. Those of a transport with a
/// `configuration` of its own stay in memory, so make one and keep it.
public final class URLSessionTransport: HTTPTransport {
    /// Bytes per second assumed for draining the send buffer; tests pass a faster rate.
    private let drainRate: Double
    #if canImport(FoundationNetworking)
        let sessions: KeptSessions
    #else
        private let configuration: URLSessionConfiguration
        private let session: URLSession
        private let router = TaskRouter()
    #endif

    /// A transport with the default options.
    public init() {
        drainRate = Self.uploadRate
        #if canImport(FoundationNetworking)
            sessions = KeptSessions.take()
        #else
            configuration = Self.prepared(.ephemeral)
            session = URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
        #endif
    }

    public convenience init(configuration: URLSessionConfiguration) {
        self.init(configuration: configuration, drainRate: Self.uploadRate)
    }

    init(configuration: URLSessionConfiguration, drainRate: Double) {
        self.drainRate = drainRate
        #if canImport(FoundationNetworking)
            sessions = KeptSessions(Self.prepared(configuration), reusable: false)
        #else
            self.configuration = Self.prepared(configuration)
            session = URLSession(configuration: self.configuration, delegate: router, delegateQueue: nil)
        #endif
    }

    /// A copy of `configuration` without cookies and cache.
    fileprivate static func prepared(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let config = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    deinit {
        #if canImport(FoundationNetworking)
            sessions.keep()
        #else
            // Lets running tasks finish, then releases the session and its delegate.
            session.finishTasksAndInvalidate()
        #endif
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await withDeadline(request.deadline) { [self] in
            let exchange = start(request, limit: nil)
            do {
                let head = try await exchange.head()
                var body = Data()
                while let chunk = try await exchange.read() { body.append(chunk) }
                return HTTPResponse(status: head.status, headers: head.headers, body: body)
            } catch {
                exchange.cancel()
                throw error
            }
        }
    }

    public func stream(_ request: HTTPRequest) async throws -> HTTPStreamingResponse {
        let exchange = start(request, limit: Self.bufferLimit)
        let head: HTTPStreamHead
        do {
            head = try await withDeadline(request.deadline) { try await exchange.head() }
        } catch {
            exchange.cancel()
            throw error
        }
        // Dropping the stream without reading it to the end stops the transfer.
        let handle = ExchangeHandle(exchange)
        let body = AsyncThrowingStream<Data, any Error>(unfolding: { try await handle.exchange.read() })
        return HTTPStreamingResponse(status: head.status, headers: head.headers, body: body, cancel: { handle.cancel() })
    }

    // MARK: - Internals

    static let chunkSize = 64 * 1024
    /// Buffered bytes above which a streamed transfer pauses until the consumer reads.
    static let bufferLimit = 1024 * 1024
    /// `URLRequest.timeoutInterval` of a transfer, whose idle timeout the transport keeps itself.
    static let transferBackstop: TimeInterval = 7 * 24 * 3600
    /// The rate (128 KiB/s) and the cap (4 MiB) of the drain allowance, the same in every SDK.
    static let uploadRate: Double = 128 * 1024
    static let drainCap = 4 * 1024 * 1024

    /// Extra seconds an upload of `size` bytes may be silent before its answer's head: `min(size, 4 MiB) ÷ rate`.
    static func drainAllowance(size: Int, rate: Double = uploadRate) -> TimeInterval {
        Double(min(max(size, 0), drainCap)) / rate
    }

    /// Starts a request. With a buffer `limit` (a stream) it runs on a session of its own whose delegate queue waits
    /// while the buffer is full: that is what makes URLSession stop reading from the socket (a suspended task keeps
    /// delivering data), and it must not hold up the other requests. FoundationNetworking cannot pause a transfer and
    /// must not release a session, so there a stream shares the session and nothing waits.
    private func start(_ request: HTTPRequest, limit: Int?) -> Exchange {
        #if canImport(FoundationNetworking)
            var urlRequest = Self.urlRequest(for: request)
            if request.method != "GET" { urlRequest.setValue("close", forHTTPHeaderField: "Connection") }
            let session = request.method == "GET" ? sessions.session : sessions.fresh
            let router = sessions.router
            let limit: Int? = nil
        #else
            let urlRequest = Self.urlRequest(for: request)
            let session =
                limit == nil ? self.session : URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
        #endif
        let task = session.dataTask(with: urlRequest)
        let exchange = Exchange(
            task, limit: limit, idleTimeout: request.deadline == nil ? request.timeout : nil,
            drainAllowance: Self.drainAllowance(size: request.body?.count ?? 0, rate: drainRate))
        router.register(task, exchange)
        task.resume()
        #if !canImport(FoundationNetworking)
            if limit != nil { session.finishTasksAndInvalidate() }
        #endif
        return exchange
    }

    /// `URLRequest.timeoutInterval` for a bound of `seconds`. On Linux, FoundationNetworking keeps only whole seconds
    /// (`Int(timeoutInterval)`: 1.6 s became 1 s, 0.3 s became 0) and its timer then cut a call before the client's
    /// own deadline, so the interval is rounded up there; the transport's own deadline keeps the exact bound.
    static func sessionTimeout(_ seconds: TimeInterval) -> TimeInterval {
        #if canImport(FoundationNetworking)
            return seconds.rounded(.up)
        #else
            return seconds
        #endif
    }

    static func urlRequest(for request: HTTPRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        // A JSON call's deadline can be above its timeout (a list upload's drain allowance): URLSession must not cut
        // the upload before it.
        let bound = request.deadline.map { max(request.timeout, $0) } ?? transferBackstop
        urlRequest.timeoutInterval = sessionTimeout(bound)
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

    /// A finished task's error as the transport's error.
    static func map(_ error: any Error) -> any Error {
        if error is TransportError || error is CancellationError { return error }
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return TransportError(.timeout, underlyingError: urlError)
        }
        return TransportError(.connection, underlyingError: error)
    }
}

#if canImport(FoundationNetworking)
    /// The two sessions of a transport where FoundationNetworking runs them (Linux, Windows). They are never released:
    /// `keep()` holds them until the process ends, and `take()` hands out those of a default transport again.
    final class KeptSessions: @unchecked Sendable {
        let session: URLSession
        /// Non-GET requests go on connections of their own, closed after one request: libcurl re-sends a request by
        /// itself when a reused connection dies, which could charge a check twice.
        let fresh: URLSession
        fileprivate let router = TaskRouter()
        private let reusable: Bool

        private static let lock = NSLock()
        nonisolated(unsafe) private static var idle: [KeptSessions] = []
        nonisolated(unsafe) private static var retired: [KeptSessions] = []

        init(_ configuration: URLSessionConfiguration, reusable: Bool) {
            session = URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
            fresh = URLSession(configuration: configuration, delegate: router, delegateQueue: nil)
            self.reusable = reusable
        }

        static func take() -> KeptSessions {
            lock.lock()
            defer { lock.unlock() }
            if let kept = idle.popLast() { return kept }
            let configuration = URLSessionTransport.prepared(.ephemeral)
            // downloads share the session: at the usual 6, slow ones over HTTP/1.1 would hold up every other call
            configuration.httpMaximumConnectionsPerHost = 64
            return KeptSessions(configuration, reusable: true)
        }

        func keep() {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            if reusable { Self.idle.append(self) } else { Self.retired.append(self) }
        }
    }
#endif

/// The session delegate: hands each task's events to its `Exchange` and refuses every redirect (the 3xx answer is
/// returned to the client, which reports it as an error).
private final class TaskRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var exchanges: [ObjectIdentifier: Exchange] = [:]

    func register(_ task: URLSessionTask, _ exchange: Exchange) {
        lock.lock()
        exchanges[ObjectIdentifier(task)] = exchange
        lock.unlock()
    }

    private func exchange(for task: URLSessionTask, remove: Bool = false) -> Exchange? {
        lock.lock()
        defer { lock.unlock() }
        return remove ? exchanges.removeValue(forKey: ObjectIdentifier(task)) : exchanges[ObjectIdentifier(task)]
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            exchange(for: dataTask)?.receive(
                HTTPStreamHead(status: http.statusCode, headers: URLSessionTransport.headers(of: http)))
            completionHandler(.allow)
        } else {
            exchange(for: dataTask)?.complete(URLError(.badServerResponse))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        exchange(for: dataTask)?.append(data)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        exchange(for: task)?.progressed()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let exchange = exchange(for: task, remove: true) else { return }
        if error == nil, let http = task.response as? HTTPURLResponse {
            // A head that reached no `didReceive response` (some platforms skip it for empty bodies).
            exchange.receive(HTTPStreamHead(status: http.statusCode, headers: URLSessionTransport.headers(of: http)))
        }
        exchange.complete(error)
    }
}

struct HTTPStreamHead: Sendable {
    let status: Int
    let headers: [String: String]
}

/// Cancels its exchange when the stream holding it is dropped.
private final class ExchangeHandle: Sendable {
    let exchange: Exchange
    init(_ exchange: Exchange) { self.exchange = exchange }
    func cancel() { exchange.cancel() }
    deinit { exchange.cancel() }
}

/// One request on the session: its head, a buffer of body bytes, the reader waiting for them, and (for a transfer)
/// the idle timer.
private final class Exchange: @unchecked Sendable {
    private let condition = NSCondition()
    private let task: URLSessionDataTask
    /// Buffered bytes above which `append` (on the delegate queue) waits for the reader; nil: no limit.
    private let limit: Int?
    private var headValue: HTTPStreamHead?
    private var chunks: [Data] = []
    private var buffered = 0
    private var finished = false
    private var failure: (any Error)?
    private var lastActivity = ProcessInfo.processInfo.systemUptime
    /// Extra seconds of silence allowed before the head of an upload's answer (the drain allowance): progress is
    /// reported when a block reaches the socket, and nothing is reported while the send buffer drains.
    private let drainAllowance: TimeInterval
    /// Whether any body byte was reported as sent: until then (connecting, the TLS handshake) nothing can be
    /// draining, so the plain idle timeout applies.
    private var uploadStarted = false
    private var headWaiter: CheckedContinuation<HTTPStreamHead, any Error>?
    private var readWaiter: CheckedContinuation<Data?, any Error>?
    /// When the pending read started waiting; nil while no read waits (the caller is busy, or reading the buffer).
    private var readWaitingSince: TimeInterval?

    init(_ task: URLSessionDataTask, limit: Int?, idleTimeout: TimeInterval?, drainAllowance: TimeInterval) {
        self.task = task
        self.limit = limit
        self.drainAllowance = drainAllowance
        if let idleTimeout { watch(idleTimeout) }
    }

    private var ended: Bool { failure != nil || finished }

    /// Fails the transfer when no byte moved for `idle` seconds: before the head (with the drain allowance once an
    /// upload has sent its first bytes), then only while a read waits for data.
    private func watch(_ idle: TimeInterval) {
        Task { [weak self] in
            let step = min(max(idle / 4, 0.005), 1)
            while true {
                do {
                    try await Task.sleep(nanoseconds: nanoseconds(step))
                } catch {
                    return
                }
                guard let self, !self.idleCheck(idle) else { return }
            }
        }
    }

    /// True when the watch is over (the exchange ended, or it just timed out).
    private func idleCheck(_ idle: TimeInterval) -> Bool {
        condition.lock()
        if ended {
            condition.unlock()
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        let idleFor: TimeInterval
        let limit: TimeInterval
        if headValue == nil {
            // Connecting, uploading, waiting for the answer: once the upload has started, its send buffer may still
            // be draining.
            idleFor = now - lastActivity
            limit = uploadStarted ? idle + drainAllowance : idle
        } else if let since = readWaitingSince {
            idleFor = now - max(lastActivity, since)
            limit = idle
        } else {
            // No read is waiting: the caller is busy (or the buffer is full and the transfer paused).
            condition.unlock()
            return false
        }
        condition.unlock()
        guard idleFor > limit else { return false }
        end(TransportError(.timeout))
        task.cancel()
        return true
    }

    // Events from the delegate.

    func progressed() {
        condition.lock()
        uploadStarted = true
        lastActivity = ProcessInfo.processInfo.systemUptime
        condition.unlock()
    }

    func receive(_ head: HTTPStreamHead) {
        condition.lock()
        lastActivity = ProcessInfo.processInfo.systemUptime
        guard headValue == nil, failure == nil else {
            condition.unlock()
            return
        }
        headValue = head
        let waiter = headWaiter
        headWaiter = nil
        condition.unlock()
        waiter?.resume(returning: head)
    }

    /// Called on the delegate queue. With a limit it waits there while the buffer is full, which stops URLSession
    /// from reading more from the socket.
    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        condition.lock()
        lastActivity = ProcessInfo.processInfo.systemUptime
        guard !ended else {
            condition.unlock()
            return
        }
        if let waiter = readWaiter {
            readWaiter = nil
            readWaitingSince = nil
            condition.unlock()
            waiter.resume(returning: data)
            return
        }
        chunks.append(data)
        buffered += data.count
        if let limit {
            while buffered > limit && !ended { condition.wait() }
            lastActivity = ProcessInfo.processInfo.systemUptime
        }
        condition.unlock()
    }

    func complete(_ error: (any Error)?) {
        end(error.map(URLSessionTransport.map))
    }

    /// Stops the transfer: a reader waiting now (or later, once the buffer is read) gets a `CancellationError`.
    func cancel() {
        end(CancellationError())
        task.cancel()
    }

    /// Ends the exchange: with `error`, or normally when it is nil. Only the first call counts.
    private func end(_ error: (any Error)?) {
        condition.lock()
        guard !ended else {
            condition.unlock()
            return
        }
        if let error { failure = error } else { finished = true }
        let head = headWaiter
        headWaiter = nil
        let read = readWaiter
        readWaiter = nil
        readWaitingSince = nil
        let headValue = self.headValue
        condition.broadcast()
        condition.unlock()
        if let head {
            if let headValue {
                head.resume(returning: headValue)
            } else {
                head.resume(throwing: error ?? TransportError(.connection, underlyingError: URLError(.badServerResponse)))
            }
        }
        if let waiter = read {
            if let error { waiter.resume(throwing: error) } else { waiter.resume(returning: nil) }
        }
    }

    // Reads by the consumer.

    func head() async throws -> HTTPStreamHead {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPStreamHead, any Error>) in
                condition.lock()
                if let headValue {
                    condition.unlock()
                    continuation.resume(returning: headValue)
                } else if let failure {
                    condition.unlock()
                    continuation.resume(throwing: failure)
                } else if finished {
                    condition.unlock()
                    continuation.resume(throwing: TransportError(.connection))
                } else {
                    headWaiter = continuation
                    condition.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
    }

    /// The bytes buffered so far, or waits for the next ones; nil at the end of the body.
    func read() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
                condition.lock()
                if !chunks.isEmpty {
                    let data = chunks.count == 1 ? chunks[0] : chunks.reduce(into: Data(capacity: buffered)) { $0 += $1 }
                    chunks = []
                    buffered = 0
                    condition.broadcast()  // lets a waiting `append` go on
                    condition.unlock()
                    continuation.resume(returning: data)
                } else if let failure {
                    condition.unlock()
                    continuation.resume(throwing: failure)
                } else if finished {
                    condition.unlock()
                    continuation.resume(returning: nil)
                } else {
                    readWaiter = continuation
                    readWaitingSince = ProcessInfo.processInfo.systemUptime
                    condition.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
    }
}

/// Seconds to nanoseconds for `Task.sleep`, clamped (no overflow for huge or negative values).
func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
    guard seconds > 0 else { return 0 }
    let value = seconds * 1_000_000_000
    return value >= Double(UInt64.max / 2) ? UInt64.max / 2 : UInt64(value)
}

/// Runs `operation`, throwing `TransportError(.timeout)` when it takes longer than `seconds` (no bound when nil) and
/// `CancellationError` as soon as the calling task is cancelled. It returns on time even when `operation` ignores
/// cancellation: the operation then runs on, cancelled, in the background.
func withDeadline<T: Sendable>(
    _ seconds: TimeInterval?,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = Race<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            guard race.attach(continuation) else { return }
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let timer = seconds.map { seconds in
                Task {
                    do {
                        try await Task.sleep(nanoseconds: nanoseconds(seconds))
                    } catch {
                        return
                    }
                    race.finish(.failure(TransportError(.timeout)))
                }
            }
            race.own(work, timer)
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// The first of an operation, its timer and a cancellation to finish wins; the others are cancelled.
private final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var outcome: Result<T, any Error>?
    private var tasks: [Task<Void, Never>] = []

    /// False when the race was already decided (the continuation is then resumed at once).
    func attach(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func own(_ work: Task<Void, Never>, _ timer: Task<Void, Never>?) {
        lock.lock()
        let decided = outcome != nil
        if !decided {
            tasks = [work] + (timer.map { [$0] } ?? [])
        }
        lock.unlock()
        if decided {
            work.cancel()
            timer?.cancel()
        }
    }

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        let continuation = self.continuation
        self.continuation = nil
        let tasks = self.tasks
        self.tasks = []
        lock.unlock()
        continuation?.resume(with: result)
        for task in tasks { task.cancel() }
    }
}
