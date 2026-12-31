import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Client for the email-validation.org REST API (v1).
///
/// ```swift
/// let client = try EmailValidationClient(apiKey: ProcessInfo.processInfo.environment["EV_API_KEY"] ?? "")
/// let result = try await client.validate("accepted@sandbox.email-validation.org")  // free test address
/// print(result.status, result.reason, result.action)
/// ```
///
/// Retries: our answers 429 (rate limited) and 503 (temporarily unavailable) are never charged, so they are retried
/// with backoff (honouring `Retry-After`) up to `maxRetries` times, unless the requested wait is longer than
/// `maxRetryWait`. Network failures and timeouts are retried only for reads (GET) and for `bulk.create`, whose
/// `Idempotency-Key` makes a second upload the first job: a check that reached the service may already have been
/// charged.
///
/// Cancellation: cancelling the calling task stops a request or a retry/poll wait at once and throws
/// `EmailValidationError` with kind `.connection` and code `.aborted` (`isCancellation` is true). It is never retried.
///
/// The client is `Sendable`: construct it once and share it between tasks.
public final class EmailValidationClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    /// Version of this SDK (also sent in the `User-Agent`).
    public static let sdkVersion = "1.2.3"
    /// `User-Agent` sent with every request.
    public static let userAgent = "email-validation-swift/\(sdkVersion)"

    /// The client's options. Its text forms hide the API key.
    public let configuration: Configuration
    /// Bulk jobs: `create`, `get`, `start`, `cancel`, `results`, `resultsStream`, `download`, `wait`.
    public let bulk: BulkJobs

    let core: Core

    /// Creates a client.
    ///
    /// - Parameters:
    ///   - apiKey: your API key (`ev_live_…`). Keep it on your server.
    ///   - baseURL: default `https://api.email-validation.org`.
    ///   - timeout: per-attempt timeout in seconds (default 30). For JSON calls it bounds the whole attempt (a list
    ///     upload gets `min(size, 4 MiB) ÷ 128 KiB/s` more); for
    ///     transfers (a file upload, a results download) it is an idle timeout: they fail only when no byte moved for
    ///     this long. A check may take up to 15 s on our side: keep this a few seconds above the `timeout` you pass to
    ///     `validate`. Every operation also takes `requestTimeout:` (since 1.1.0) to replace it for that one call.
    ///   - maxRetries: retries after 429/503 answers, failed reads and `bulk.create` (default 2; negative counts as 0).
    ///   - maxRetryWait: longest wait between retries the client accepts before giving up (default 10 s).
    ///   - transport: the HTTP layer (default `URLSessionTransport()`).
    /// - Throws: `InvalidArgumentError` for an empty key or one with anything but visible ASCII, a base URL that is not
    ///   `https://…` (plain `http://` only to `localhost`, `127.0.0.1` or `[::1]`), or a timeout that is not a finite
    ///   number above 0.
    public convenience init(
        apiKey: String,
        baseURL: String = Vocabulary.defaultBaseURL,
        timeout: TimeInterval = 30,
        maxRetries: Int = 2,
        maxRetryWait: TimeInterval = 10,
        transport: (any HTTPTransport)? = nil
    ) throws {
        let configuration = try Configuration(
            apiKey: apiKey, baseURL: baseURL, timeout: timeout, maxRetries: maxRetries, maxRetryWait: maxRetryWait)
        self.init(configuration: configuration, transport: transport)
    }

    /// Creates a client from a configuration.
    public convenience init(configuration: Configuration, transport: (any HTTPTransport)? = nil) {
        self.init(configuration: configuration, transport: transport, environment: .live)
    }

    init(configuration: Configuration, transport: (any HTTPTransport)?, environment: Environment) {
        self.configuration = configuration
        core = Core(
            configuration: configuration, transport: transport ?? URLSessionTransport(), environment: environment)
        bulk = BulkJobs(core: core)
    }

    /// Checks one address. Costs 1 credit unless the result is `unknown`, the address is malformed or it is a sandbox
    /// address.
    ///
    /// - Parameters:
    ///   - email: the address, sent as is.
    ///   - ipAddress: the IP address the person used when they gave you the address.
    ///   - timeout: seconds the service may spend on the check (5–15, default 10). Different from the client
    ///     timeout, which should stay a few seconds above it.
    ///   - fresh: `true` checks the address again even when it was checked in the last 12 months (default `false`:
    ///     such a check's definite result may be returned; `processedAt` is when the answer was produced).
    public func validate(
        _ email: String,
        ipAddress: String? = nil,
        timeout: Int? = nil,
        fresh: Bool? = nil
    ) async throws -> ValidationResult {
        try await validate(email, ipAddress: ipAddress, timeout: timeout, fresh: fresh, requestTimeout: nil)
    }

    /// `validate` with `requestTimeout`: replaces the client `timeout` for this call (seconds, above 0; nil keeps the
    /// client's). Since 1.1.0.
    @_disfavoredOverload
    public func validate(
        _ email: String,
        ipAddress: String? = nil,
        timeout: Int? = nil,
        fresh: Bool? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> ValidationResult {
        let body = ValidateBody(email: email, ipAddress: ipAddress, timeout: timeout, fresh: fresh)
        return try await core.json(
            Call(
                method: "POST", path: "/v1/validate", json: try Core.encode(body),
                timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Balance, debt, pending credits and credit lots.
    public func credits() async throws -> Credits { try await credits(requestTimeout: nil) }

    /// `credits` with `requestTimeout` (seconds, above 0; nil keeps the client `timeout`). Since 1.1.0.
    @_disfavoredOverload
    public func credits(requestTimeout: TimeInterval?) async throws -> Credits {
        try await core.json(
            Call(method: "GET", path: "/v1/credits", timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Credit usage by day (default) or by API key.
    ///
    /// - Parameters:
    ///   - from: first day, `YYYY-MM-DD` (UTC).
    ///   - to: last day, `YYYY-MM-DD` (UTC).
    ///   - groupBy: `.day` (default) or `.key`.
    public func usage(from: String? = nil, to: String? = nil, groupBy: UsageGroupBy? = nil) async throws
        -> UsageResponse
    {
        try await usage(from: from, to: to, groupBy: groupBy, requestTimeout: nil)
    }

    /// `usage` with `requestTimeout` (seconds, above 0; nil keeps the client `timeout`). Since 1.1.0.
    @_disfavoredOverload
    public func usage(
        from: String? = nil, to: String? = nil, groupBy: UsageGroupBy? = nil, requestTimeout: TimeInterval?
    ) async throws -> UsageResponse {
        var query: [(String, String)] = []
        if let from { query.append(("from", from)) }
        if let to { query.append(("to", to)) }
        if let groupBy { query.append(("group_by", groupBy.rawValue)) }
        return try await core.json(
            Call(
                method: "GET", path: "/v1/usage", query: query, timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Public service status (no credits).
    public func status() async throws -> ServiceStatus { try await status(requestTimeout: nil) }

    /// `status` with `requestTimeout` (seconds, above 0; nil keeps the client `timeout`). Since 1.1.0.
    @_disfavoredOverload
    public func status(requestTimeout: TimeInterval?) async throws -> ServiceStatus {
        try await core.json(
            Call(method: "GET", path: "/v1/status", timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    public var description: String { "EmailValidationClient(\(configuration.summary))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["configuration": configuration]) }
}

extension EmailValidationClient {
    /// Options of a client. Its text and mirror forms hide the API key.
    public struct Configuration: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let apiKey: String
        /// Without trailing slashes.
        public let baseURL: String
        /// Per-attempt timeout in seconds: the whole attempt for JSON calls, the idle timeout for transfers.
        public let timeout: TimeInterval
        public let maxRetries: Int
        /// Seconds.
        public let maxRetryWait: TimeInterval

        /// Checks and normalises the options (see `EmailValidationClient.init(apiKey:…)`).
        public init(
            apiKey: String,
            baseURL: String = Vocabulary.defaultBaseURL,
            timeout: TimeInterval = 30,
            maxRetries: Int = 2,
            maxRetryWait: TimeInterval = 10
        ) throws {
            // visible ASCII, as every key is
            guard !apiKey.isEmpty, apiKey.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
                throw InvalidArgumentError("`apiKey` is required (visible ASCII characters, without whitespace).")
            }
            var base = baseURL
            while base.hasSuffix("/") { base.removeLast() }
            // plain http only to this machine: anywhere else the key would cross the network in clear; and the URL
            // must name a host (`https:///v1` would otherwise give every call the host `v1`)
            guard Self.allowedBaseURL(base), Self.namesHost(baseURL), URL(string: base) != nil else {
                throw InvalidArgumentError("`baseURL` must be an https URL (plain http only to localhost).")
            }
            guard timeout.isFinite, timeout > 0 else {
                throw InvalidArgumentError("`timeout` must be a finite number of seconds above 0.")
            }
            self.apiKey = apiKey
            self.baseURL = base
            self.timeout = timeout
            self.maxRetries = max(0, maxRetries)
            self.maxRetryWait = maxRetryWait > 0 ? maxRetryWait : 0
        }

        /// Whether a base URL names a host: the authority (after `://`, up to the first `/`, `\`, `?` or
        /// `#`) without its user info and port, or the inside of its `[...]`, percent-decoded, must hold a byte other
        /// than `.` and `:`, and no space or control character.
        static func namesHost(_ url: String) -> Bool {
            let bytes = Array(url.utf8)
            guard let scheme = bytes.indices.first(where: { bytes[$0...].starts(with: "://".utf8) }) else {
                return false
            }
            let rest = bytes[(scheme + 3)...]
            let authority = rest.prefix { !"/\\?#".utf8.contains($0) }
            var host = authority.lastIndex(of: UInt8(ascii: "@")).map { authority[($0 + 1)...] } ?? authority
            if host.first == UInt8(ascii: "[") {
                guard let end = host.firstIndex(of: UInt8(ascii: "]")) else { return false }
                host = host[(host.startIndex + 1)..<end]
            } else if let colon = host.firstIndex(of: UInt8(ascii: ":")) {
                host = host[..<colon]
            }
            var named = false
            var index = host.startIndex
            while index < host.endIndex {
                var byte = host[index]
                if byte == UInt8(ascii: "%") {
                    guard index + 2 < host.endIndex,
                        let high = hexValue(host[index + 1]), let low = hexValue(host[index + 2])
                    else { return false }
                    byte = high << 4 | low
                    index += 2
                }
                if byte <= 0x20 || byte == 0x7F { return false }
                named = named || (byte != UInt8(ascii: ".") && byte != UInt8(ascii: ":"))
                index += 1
            }
            return named
        }

        private static func hexValue(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
            default: return nil
            }
        }

        /// https, or plain http to a loopback host only: `localhost`, `127.0.0.1` or `[::1]`, an optional
        /// `:port`, then `/` or the end.
        static func allowedBaseURL(_ url: String) -> Bool {
            if url.hasPrefix("https://") { return true }
            guard url.hasPrefix("http://") else { return false }
            let rest = url.dropFirst("http://".count)
            for host in ["localhost", "127.0.0.1", "[::1]"] where rest.hasPrefix(host) {
                var tail = rest.dropFirst(host.count)
                if tail.first == ":" {
                    let digits = tail.dropFirst().prefix { $0.isASCII && $0.isNumber }
                    if digits.isEmpty { return false }
                    tail = tail.dropFirst(1 + digits.count)
                }
                return tail.isEmpty || tail.first == "/"
            }
            return false
        }

        var summary: String {
            "baseURL: \(baseURL), apiKey: <redacted>, timeout: \(timeout), maxRetries: \(maxRetries), maxRetryWait: \(maxRetryWait)"
        }

        public var description: String { "EmailValidationClient.Configuration(\(summary))" }
        public var debugDescription: String { description }
        public var customMirror: Mirror {
            Mirror(
                self,
                children: [
                    "baseURL": baseURL, "apiKey": "<redacted>", "timeout": timeout, "maxRetries": maxRetries,
                    "maxRetryWait": maxRetryWait,
                ])
        }
    }
}

// MARK: - Internals

/// Clock, sleep and randomness, injectable so waits can be recorded without sleeping.
struct Environment: Sendable {
    var sleep: @Sendable (TimeInterval) async throws -> Void
    var now: @Sendable () -> Date
    var uptime: @Sendable () -> TimeInterval
    var random: @Sendable () -> Double

    static let live = Environment(
        sleep: { seconds in try await Task.sleep(nanoseconds: nanoseconds(seconds)) },
        now: { Date() },
        uptime: { ProcessInfo.processInfo.systemUptime },
        random: { Double.random(in: 0..<1) }
    )
}

struct ValidateBody: Encodable {
    let email: String
    let ipAddress: String?
    let timeout: Int?
    let fresh: Bool?

    enum CodingKeys: String, CodingKey {
        case email
        case ipAddress = "ip_address"
        case timeout, fresh
    }
}

struct Call: Sendable {
    static let idempotencyKey = "idempotency-key"

    var method: String
    var path: String
    var query: [(String, String)] = []
    var body: Data? = nil
    var contentType: String? = nil
    var accept = "application/json"
    var headers: [String: String] = [:]
    /// `requestTimeout` of the call; nil means the client's `timeout`.
    var timeout: TimeInterval?
    /// A file upload or a results download: `timeout` is an idle timeout, with no bound on the whole attempt.
    var transfer: Bool
    /// `bulk.create` only: the service makes one job per key, so the call may be sent again.
    var isKeyed: Bool { headers[Self.idempotencyKey] != nil }

    init(
        method: String, path: String, query: [(String, String)] = [], json: Data? = nil, body: Data? = nil,
        contentType: String? = nil, accept: String = "application/json", headers: [String: String] = [:],
        timeout: TimeInterval? = nil, transfer: Bool = false
    ) {
        self.timeout = timeout
        self.transfer = transfer
        self.method = method
        self.path = path
        self.query = query
        if let json {
            self.body = json
            self.contentType = "application/json"
        } else {
            self.body = body
            self.contentType = body == nil ? nil : contentType
        }
        self.accept = accept
        self.headers = headers
    }
}

/// What the retry loop needs from an answer, buffered or streamed.
protocol AttemptResponse: Sendable {
    var status: Int { get }
    var headers: [String: String] { get }
    /// Reads (and for a stream, closes) the body of an error answer.
    func errorBody() async -> Data
    /// The answer without the headers that quote the key or an address: a request id goes into errors.
    func withoutKey(_ key: String) -> Self
    /// Closes a stream unread.
    func discard()
}

/// Whether `text` holds 12 characters of the key in a row, a shorter key as a whole, or an address (an @, or the %40 a
/// URL has for it). A proxy in front of the API can repeat the request, and an error's text ends in logs.
func quotesRequest(_ text: String, _ key: String) -> Bool {
    let textBytes = Array(text.utf8)
    if textBytes.contains(UInt8(ascii: "@")) || text.contains("%40") { return true }
    let keyBytes = Array(key.utf8)
    let run = min(12, keyBytes.count)
    guard run > 0, textBytes.count >= run else { return false }
    let runs = Set((0...(keyBytes.count - run)).map { keyBytes[$0..<($0 + run)] })
    return (0...(textBytes.count - run)).contains { runs.contains(textBytes[$0..<($0 + run)]) }
}

/// An error as another one's `underlyingError`: nil when a text or a field of it quotes the key or an address, since a
/// transport of the caller's own can hold the request it could not send.
func withoutKey(_ error: any Error, _ key: String) -> (any Error)? {
    var text = "\(error) \(error.localizedDescription) "
    dump(error, to: &text)
    if quotesRequest(text, key) { return nil }
    if let inner = (error as? TransportError)?.underlyingError, withoutKey(inner, key) == nil { return nil }
    return error
}

/// Stands for an error whose type is not one of ours or the system's: its name, and nothing it holds.
struct ErrorOfAnotherType: Error, CustomStringConvertible {
    let type: String
    var description: String { "\(type) (not shown: it can hold the API key)" }
}

/// What a transport threw, as another error's `underlyingError`. A transport of the caller's own can throw anything, and
/// `dump` does not show all that a type holds: of a type we do not know only the name is kept.
func transportError(_ error: any Error, _ key: String) -> (any Error)? {
    switch error {
    case let own as TransportError:
        guard let inner = own.underlyingError else { return own }
        return TransportError(own.kind, underlyingError: transportError(inner, key))
    case let url as URLError:
        // its code alone: what else it holds is the transport's to fill
        return URLError(url.code)
    case is CancellationError:
        return error
    case let own as EmailValidationError:
        return withoutKey(own, key)
    default:
        let type = String(reflecting: type(of: error))
        return quotesRequest(type, key) ? nil : ErrorOfAnotherType(type: type)
    }
}

extension HTTPResponse: AttemptResponse {
    func errorBody() async -> Data { body }

    func withoutKey(_ key: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: headers.filter { !quotesRequest($0.value, key) }, body: body)
    }
    func discard() {}
}

extension HTTPStreamingResponse: AttemptResponse {
    func withoutKey(_ key: String) -> HTTPStreamingResponse {
        HTTPStreamingResponse(
            status: status, headers: headers.filter { !quotesRequest($0.value, key) }, body: body, cancel: cancel)
    }

    func errorBody() async -> Data {
        defer { cancel() }
        return (try? await collect()) ?? Data()
    }
    func discard() { cancel() }
}

final class Core: Sendable {
    let configuration: EmailValidationClient.Configuration
    let transport: any HTTPTransport
    let environment: Environment

    init(configuration: EmailValidationClient.Configuration, transport: any HTTPTransport, environment: Environment) {
        self.configuration = configuration
        self.transport = transport
        self.environment = environment
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// `requestTimeout` checked: nil or a finite number of seconds above 0.
    static func checkRequestTimeout(_ value: TimeInterval?) throws -> TimeInterval? {
        guard let value else { return nil }
        guard value.isFinite, value > 0 else {
            throw InvalidArgumentError("`requestTimeout` must be a finite number of seconds above 0.")
        }
        return value
    }

    /// Sends a JSON call and decodes the answer.
    func json<T: Decodable>(_ call: Call) async throws -> T {
        let transport = self.transport
        let response = try await send(call) { try await transport.send($0) }
        return try Self.decode(T.self, from: response, key: configuration.apiKey)
    }

    /// A request id of our shape (`req_` and 1 to 60 letters or digits) that holds no run of the key, else nil.
    static func requestId(_ value: String?, _ key: String) -> String? {
        guard let value, value.hasPrefix("req_"), (5...64).contains(value.utf8.count),
            value.utf8.dropFirst(4).allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }), !quotesRequest(value, key)
        else { return nil }
        return value
    }

    static func decode<T: Decodable>(_ type: T.Type, from response: HTTPResponse, key: String) throws -> T {
        let requestId = requestId(response.header("x-request-id"), key)
        do {
            _ = try JSONSerialization.jsonObject(with: response.body, options: [.fragmentsAllowed])
        } catch {
            throw EmailValidationError(
                kind: .general, status: response.status, code: .unexpectedResponse, message: Messages.notJSON,
                requestId: requestId, underlyingError: withoutKey(error, key))
        }
        do {
            return try JSONDecoder().decode(T.self, from: response.body)
        } catch {
            throw EmailValidationError(
                kind: .general, status: response.status, code: .unexpectedResponse, message: Messages.unreadableJSON,
                requestId: requestId, underlyingError: withoutKey(error, key))
        }
    }

    func request(for call: Call) throws -> HTTPRequest {
        var text = configuration.baseURL + call.path
        if !call.query.isEmpty {
            text +=
                "?"
                + call.query.map { "\(Self.percentEncode($0.0))=\(Self.percentEncode($0.1))" }.joined(separator: "&")
        }
        guard let url = URL(string: text) else {
            throw EmailValidationError(
                kind: .invalidRequest, status: 0, code: .invalidRequest, message: "Could not build the request URL.")
        }
        var headers = [
            "authorization": "Bearer \(configuration.apiKey)",
            "accept": call.accept,
            "user-agent": EmailValidationClient.userAgent,
        ]
        if let contentType = call.contentType { headers["content-type"] = contentType }
        for (name, value) in call.headers { headers[name.lowercased()] = value }
        let timeout = call.timeout ?? configuration.timeout
        // A JSON call with a body (a list upload) gets the drain allowance on top: the body may still sit in the send
        // buffer while the server already has most of it.
        let drain = call.body.map { URLSessionTransport.drainAllowance(size: $0.count) } ?? 0
        return HTTPRequest(
            method: call.method, url: url, headers: headers, body: call.body, timeout: timeout,
            deadline: call.transfer ? nil : timeout + drain)
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /// How the retry loop bounds one attempt, whatever the transport does.
    enum AttemptBound {
        /// `request.deadline` (JSON calls). A file upload has none; through a caller's transport, whose progress the
        /// client cannot see, it gets `timeout + size ÷ 128 KiB/s` for the upload plus `timeout` for the answer.
        case call
        /// `request.timeout` up to the answer's head (a streamed download, whose reads are then bounded one by one).
        case head
        /// The attempt bounds itself (a whole-body download read in bounded pieces).
        case inside
    }

    /// The bound of one attempt of `request` (nil: none).
    func bound(_ kind: AttemptBound, _ request: HTTPRequest) -> TimeInterval? {
        switch kind {
        case .head: return request.timeout
        case .inside: return nil
        case .call:
            if let deadline = request.deadline { return deadline }
            guard let body = request.body, !(transport is URLSessionTransport) else { return nil }
            return 2 * request.timeout + Double(body.count) / URLSessionTransport.uploadRate
        }
    }

    /// The retry loop: returns a 2xx answer or throws an `EmailValidationError`. Each attempt is bounded here (see
    /// `AttemptBound`), so a transport that ignores its timeouts cannot hang a call.
    func send<R: AttemptResponse>(
        _ call: Call,
        bound kind: AttemptBound = .call,
        via attempt: @escaping @Sendable (HTTPRequest) async throws -> R
    ) async throws -> R {
        let request = try request(for: call)
        let bound = bound(kind, request)
        var attemptNumber = 0
        while true {
            if Task.isCancelled { throw Self.aborted(CancellationError()) }
            let response: R
            do {
                let answer = try await withDeadline(bound) { try await attempt(request) }
                response = answer.withoutKey(configuration.apiKey)
            } catch {
                let cause = transportError(error, configuration.apiKey)
                if Task.isCancelled || error is CancellationError { throw Self.aborted(cause) }
                let timedOut = (error as? TransportError)?.kind == .timeout
                if (call.method == "GET" || call.isKeyed) && attemptNumber < configuration.maxRetries {
                    try await pause(backoff(attemptNumber))
                    attemptNumber += 1
                    continue
                }
                throw EmailValidationError(
                    kind: .connection, status: 0, code: timedOut ? .timeout : .connectionError,
                    message: timedOut ? Messages.timeout : Messages.connection, underlyingError: cause)
            }

            if (200..<300).contains(response.status) {
                if call.accept == Self.csv && Self.mediaType(response.headers) != Self.csv {
                    response.discard()
                    throw Self.notCSV(response.status, response.headers, key: configuration.apiKey)
                }
                return response
            }

            // An error body is small: bounded so a stream that never ends cannot hang the call.
            let body = (try? await withDeadline(request.timeout) { await response.errorBody() }) ?? Data()
            let error = Self.apiError(
                status: response.status, headers: response.headers, body: body, now: environment.now(),
                key: configuration.apiKey)
            // a 409 with Retry-After: the first upload with this Idempotency-Key is still being stored
            let arriving = call.isKeyed && response.status == 409 && error.retryAfter != nil
            // a 429 or 503 of a proxy or gateway does not say whether the API got the request: like no answer
            let ours = error.code != .unexpectedResponse && error.requestId?.hasPrefix("req_") == true
            let repeatable = ours || call.method == "GET" || call.isKeyed
            let unavailable =
                (response.status == 429 || response.status == 503) && error.code != .keyDailyCap && repeatable
            if (arriving || unavailable) && attemptNumber < configuration.maxRetries {
                let wait = error.retryAfter.map(Double.init) ?? backoff(attemptNumber)
                if wait <= configuration.maxRetryWait {
                    try await pause(wait)
                    attemptNumber += 1
                    continue
                }
            }
            throw error
        }
    }

    /// The media type of a results file, and the `Accept` that asks for one.
    static let csv = "text/csv"

    /// The `Content-Type` in lower case without its parameters (empty when there is none).
    static func mediaType(_ headers: [String: String]) -> String {
        let value = headers["content-type"]?.prefix { $0 != ";" } ?? ""
        return value.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// The error for a 2xx that is not CSV: a proxy's web page must never be taken for the results file.
    static func notCSV(_ status: Int, _ headers: [String: String], key: String) -> EmailValidationError {
        let type = mediaType(headers)
        let named = ["text/html", "text/plain", "application/json"].contains(type)
        // any other header text is a stranger's and is not quoted
        let said = named ? type : type.isEmpty ? "no content type" : "another type"
        return EmailValidationError(
            kind: .general, status: status, code: .unexpectedResponse, message: Messages.notCSV(status, said),
            requestId: requestId(headers["x-request-id"], key))
    }

    /// Waits, turning a cancellation into the SDK's `aborted` error.
    func pause(_ seconds: TimeInterval) async throws {
        do {
            try await environment.sleep(seconds)
        } catch {
            throw Self.aborted(error)
        }
        if Task.isCancelled { throw Self.aborted(CancellationError()) }
    }

    /// Exponential backoff with jitter: 0.25–0.5 s, 0.5–1 s, 1–2 s … capped at 4–8 s.
    func backoff(_ attempt: Int) -> TimeInterval {
        let base = min(8, 0.5 * pow(2, Double(min(attempt, 16))))
        return base / 2 + environment.random() * base / 2
    }

    static func aborted(_ cause: (any Error)?) -> EmailValidationError {
        EmailValidationError(
            kind: .connection, status: 0, code: .aborted, message: Messages.aborted, underlyingError: cause)
    }

    /// Builds the error for a non-2xx answer. A message or request id that quotes the key or an address is left out.
    static func apiError(status: Int, headers: [String: String], body: Data, now: Date, key: String)
        -> EmailValidationError
    {
        let headerRequestId = requestId(headers["x-request-id"], key)
        let retryAfter = parseRetryAfter(headers["retry-after"], now: now)
        let kind = EmailValidationError.Kind.forStatus(status)
        if let envelope = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let error = envelope["error"] as? [String: Any],
            let code = error["code"] as? String,
            ErrorCode.apiCodes.contains(ErrorCode(rawValue: code))
        {
            func own(_ name: String) -> String? {
                guard let text = error[name] as? String, !quotesRequest(text, key) else { return nil }
                return text
            }
            return EmailValidationError(
                kind: kind, status: status, code: ErrorCode(rawValue: code),
                message: own("message") ?? code,
                requestId: requestId(own("request_id"), key) ?? headerRequestId, retryAfter: retryAfter)
        }
        return EmailValidationError(
            kind: kind, status: status, code: .unexpectedResponse, message: Messages.unexpectedStatus(status),
            requestId: headerRequestId, retryAfter: retryAfter)
    }

    /// `Retry-After`: digits are seconds; an HTTP date gives `max(0, ceil(date − now))`; anything else is nil.
    static func parseRetryAfter(_ value: String?, now: Date) -> Int? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) {
            // A value too large for `Int` is still a (very long) wait: clamp it so the client gives up instead of
            // treating it as absent and retrying after a short backoff.
            return Int(raw) ?? Int.max
        }
        guard let date = parseHTTPDate(raw) else { return nil }
        let seconds = (date.timeIntervalSince(now)).rounded(.up)
        return seconds <= 0 ? 0 : Int(min(seconds, Double(Int32.max)))
    }

    /// IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), RFC 850 and asctime forms.
    static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}
