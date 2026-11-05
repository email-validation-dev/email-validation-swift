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
    /// Per-attempt timeout in seconds (connect and full answer).
    public let timeout: TimeInterval

    public init(method: String, url: URL, headers: [String: String], body: Data?, timeout: TimeInterval) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    /// A header value by name (any case).
    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    public var description: String { "HTTPRequest(\(method) \(url.absoluteString))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["method": method, "url": url.absoluteString, "timeout": timeout])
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

/// An HTTP answer whose body arrives in chunks (used for result downloads).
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
/// - bound each call by `request.timeout` and throw `TransportError(.timeout)` when it passes;
/// - throw `TransportError(.connection)` when no answer arrived;
/// - throw `CancellationError` (or let the task's cancellation surface) when the calling task is cancelled.
public protocol HTTPTransport: Sendable {
    /// Sends a request and returns the complete answer.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse

    /// Sends a request and returns the answer as soon as its head arrived, with the body as a stream. The default
    /// implementation calls `send` and yields the body in one chunk.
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
