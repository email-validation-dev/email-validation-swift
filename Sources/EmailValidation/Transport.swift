import Foundation

/// One HTTP request built by the client. Its text and mirror forms hide the headers (they carry the API key) and the
/// body (it carries the checked address), so printing or dumping it is safe.
public struct HTTPRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let method: String
    public let url: URL
    /// Header names in lower case. Contains `authorization`.
    public let headers: [String: String]
    /// Nil when the request has no body.
    public let body: Data?
    /// Per-attempt timeout in seconds. As an idle timeout it always applies: the attempt fails when connecting takes
    /// longer, or when no byte was sent or received for this long (`URLRequest.timeoutInterval`).
    public let timeout: TimeInterval
    /// Hard bound in seconds on the whole attempt (connect, send, the full answer), or nil. The client sets it to
    /// `timeout` for JSON calls (plus `min(size, 4 MiB) ÷ 128 KiB/s` for a request body, such as a list upload, to
    /// leave the send buffer) and leaves it nil for transfers (a file upload, a results download), which may take
    /// longer than `timeout` as long as bytes keep moving.
    public let deadline: TimeInterval?

    /// A request with no `deadline` (the 1.0.0 form).
    public init(method: String, url: URL, headers: [String: String], body: Data?, timeout: TimeInterval) {
        self.init(method: method, url: url, headers: headers, body: body, timeout: timeout, deadline: nil)
    }

    /// Since 1.1.0.
    @_disfavoredOverload
    public init(
        method: String, url: URL, headers: [String: String], body: Data?, timeout: TimeInterval,
        deadline: TimeInterval?
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
        self.deadline = deadline
    }

    /// A header value by name (any case).
    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    public var description: String { "HTTPRequest(\(method) \(url.absoluteString))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["method": method, "url": url.absoluteString, "timeout": timeout, "deadline": deadline as Any])
    }
}

/// A complete HTTP answer.
public struct HTTPResponse: Sendable {
    public let status: Int
    /// Header names in lower case.
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = Dictionary(
            headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, b in "\(a), \(b)" })
        self.body = body
    }

    /// A header value by name (any case).
    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// An HTTP answer whose body arrives in chunks (used for result downloads). The body should be pull-based: read from
/// the network only when the next chunk is asked for, holding a bounded buffer meanwhile.
public struct HTTPStreamingResponse: Sendable {
    public let status: Int
    /// Header names in lower case.
    public let headers: [String: String]
    /// The body in chunks.
    public let body: AsyncThrowingStream<Data, any Error>
    /// Stops the download and releases the connection. Safe to call more than once.
    public let cancel: @Sendable () -> Void

    public init(
        status: Int,
        headers: [String: String],
        body: AsyncThrowingStream<Data, any Error>,
        cancel: @escaping @Sendable () -> Void
    ) {
        self.status = status
        self.headers = Dictionary(
            headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, b in "\(a), \(b)" })
        self.body = body
        self.cancel = cancel
    }

    /// A header value by name (any case).
    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// Reads the whole body.
    public func collect() async throws -> Data {
        var data = Data()
        for try await chunk in body { data.append(chunk) }
        return data
    }
}

/// The request got no HTTP answer.
public struct TransportError: Error, Sendable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        /// No answer within the request's timeout.
        case timeout
        /// Network failure: DNS, refused or reset connection, TLS, …
        case connection
    }

    public let kind: Kind
    public let underlyingError: (any Error)?

    public init(_ kind: Kind, underlyingError: (any Error)? = nil) {
        self.kind = kind
        self.underlyingError = underlyingError
    }

    public var description: String { kind == .timeout ? Messages.timeout : Messages.connection }
}

/// The HTTP layer of the client. Replace it to use another HTTP stack, a proxy library, or a stub in tests.
///
/// Rules for an implementation:
/// - send the request as given (method, URL, headers, body) and never follow redirects (return the 3xx answer);
/// - use `request.timeout` as an idle timeout and `request.deadline` (when set) as a bound on the whole call, and
///   throw `TransportError(.timeout)` when one passes;
/// - throw `TransportError(.connection)` when no answer arrived;
/// - throw `CancellationError` (or let the task's cancellation surface) when the calling task is cancelled.
///
/// The client also enforces the bounds itself, so a transport that ignores them cannot hang a call: `deadline` around
/// `send`; `timeout` around `stream` up to the head and around each read of a results download (`results`,
/// `resultsStream`, `download`); and, for a file upload (no `deadline`, and no progress the client can see),
/// `timeout + size ÷ 128 KiB/s` for the upload plus `timeout` for the answer.
public protocol HTTPTransport: Sendable {
    /// Sends a request and returns the complete answer.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse

    /// Sends a request and returns the answer as soon as its head arrived, with the body as a stream. The default
    /// implementation calls `send` and yields the body in one chunk, so the client's `timeout` then bounds the whole
    /// download: implement `stream` to download large files through a custom transport.
    func stream(_ request: HTTPRequest) async throws -> HTTPStreamingResponse
}

extension HTTPTransport {
    public func stream(_ request: HTTPRequest) async throws -> HTTPStreamingResponse {
        let response = try await send(request)
        let body = AsyncThrowingStream<Data, any Error> { continuation in
            if !response.body.isEmpty { continuation.yield(response.body) }
            continuation.finish()
        }
        return HTTPStreamingResponse(status: response.status, headers: response.headers, body: body, cancel: {})
    }
}

extension NSLock {
    /// `withLock` needs macOS 13; the package supports macOS 12.
    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
