import Foundation

/// An API error code, or one of the SDK's own codes (`connection_error`, `timeout`, `unexpected_response`,
/// `aborted`). Branch on the code or on `EmailValidationError.kind`, never on the message.
public struct ErrorCode: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    // API codes
    public static let invalidRequest: ErrorCode = "invalid_request"
    public static let unauthorized: ErrorCode = "unauthorized"
    public static let insufficientCredits: ErrorCode = "insufficient_credits"
    public static let forbidden: ErrorCode = "forbidden"
    public static let forbiddenOrigin: ErrorCode = "forbidden_origin"
    public static let notFound: ErrorCode = "not_found"
    public static let conflict: ErrorCode = "conflict"
    public static let lengthRequired: ErrorCode = "length_required"
    public static let payloadTooLarge: ErrorCode = "payload_too_large"
    public static let rateLimited: ErrorCode = "rate_limited"
    public static let abuseThrottled: ErrorCode = "abuse_throttled"
    /// The key's daily cap is reached: never retried automatically (it resets the next day).
    public static let keyDailyCap: ErrorCode = "key_daily_cap"
    public static let internalError: ErrorCode = "internal_error"
    public static let serviceUnavailable: ErrorCode = "service_unavailable"
    public static let upstreamCapacity: ErrorCode = "upstream_capacity"

    // SDK codes
    /// No answer: the API could not be reached.
    public static let connectionError: ErrorCode = "connection_error"
    /// No answer within the client timeout, or `bulk.wait` passed its deadline.
    public static let timeout: ErrorCode = "timeout"
    /// An answer the SDK could not read (no error envelope, an unknown code, or a 2xx body that is not JSON).
    public static let unexpectedResponse: ErrorCode = "unexpected_response"
    /// The calling task was cancelled.
    public static let aborted: ErrorCode = "aborted"

    /// The 15 API codes, in the API's order.
    public static let apiCodes: [ErrorCode] = [
        .invalidRequest, .unauthorized, .insufficientCredits, .forbidden, .forbiddenOrigin, .notFound, .conflict,
        .lengthRequired, .payloadTooLarge, .rateLimited, .abuseThrottled, .keyDailyCap, .internalError,
        .serviceUnavailable, .upstreamCapacity,
    ]
    /// The SDK's own codes.
    public static let clientCodes: [ErrorCode] = [.connectionError, .timeout, .unexpectedResponse, .aborted]

    public static let known: [ErrorCode] = apiCodes + clientCodes
}

/// Every failure of an API call. Branch on `kind` or `code`, never on `message`.
///
/// ```swift
/// do {
///     let result = try await client.validate("accepted@sandbox.email-validation.org")
/// } catch let error as EmailValidationError where error.kind == .rateLimit {
///     print("slow down; retry after \(error.retryAfter ?? 1) s")
/// }
/// ```
public struct EmailValidationError: Error, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The error family member. `canonicalName` gives the name shared by every SDK (`RateLimitError`, …).
    public enum Kind: String, Sendable, CaseIterable {
        /// Base kind, used directly only for a 2xx answer whose body is not JSON.
        case general = "EmailValidationError"
        /// 400, 411, 413, any other 4xx without its own kind, a check refused before sending (status 0), or a range
        /// download answered without 206.
        case invalidRequest = "InvalidRequestError"
        /// 401: missing, malformed, revoked or rolled key.
        case authentication = "AuthenticationError"
        /// 402: not enough credits. Nothing was charged.
        case insufficientCredits = "InsufficientCreditsError"
        /// 403: missing scope, disallowed origin, suspended account or billing hold.
        case permissionDenied = "PermissionDeniedError"
        /// 404: no such resource for this account.
        case notFound = "NotFoundError"
        /// 409: the resource is in the wrong state (e.g. downloading results of a running job).
        case conflict = "ConflictError"
        /// 429: slow down (`retryAfter`). Retried automatically when the wait is short.
        case rateLimit = "RateLimitError"
        /// 503: temporarily unavailable, nothing charged. Retried automatically like 429.
        case serviceUnavailable = "ServiceUnavailableError"
        /// 500, any other status of 500 or more, and any other non-2xx answer (e.g. a redirect).
        case server = "ServerError"
        /// No answer: network failure, timeout, cancellation, or the `bulk.wait` deadline.
        case connection = "ConnectionError"

        /// The kind's name shared by every SDK (`InvalidRequestError`, `RateLimitError`, …).
        public var canonicalName: String { rawValue }

        /// The kind for an HTTP error status.
        public static func forStatus(_ status: Int) -> Kind {
            switch status {
            case 400, 411, 413: return .invalidRequest
            case 401: return .authentication
            case 402: return .insufficientCredits
            case 403: return .permissionDenied
            case 404: return .notFound
            case 409: return .conflict
            case 429: return .rateLimit
            case 503: return .serviceUnavailable
            case 400..<500: return .invalidRequest
            default: return .server
            }
        }
    }

    public let kind: Kind
    /// HTTP status, or 0 when no answer arrived (or the SDK refused the call before sending).
    public let status: Int
    public let code: ErrorCode
    /// For people; it may change. Never branch on it.
    public let message: String
    /// Our request id (quote it to support), when the API answered.
    public let requestId: String?
    /// Whole seconds to wait before retrying, from the `Retry-After` header.
    public let retryAfter: Int?
    /// The underlying error (a transport failure, a decoding error), when there is one.
    public let underlyingError: (any Error)?

    public init(
        kind: Kind,
        status: Int,
        code: ErrorCode,
        message: String,
        requestId: String? = nil,
        retryAfter: Int? = nil,
        underlyingError: (any Error)? = nil
    ) {
        self.kind = kind
        self.status = status
        self.code = code
        self.message = message
        self.requestId = requestId
        self.retryAfter = retryAfter
        self.underlyingError = underlyingError
    }

    /// True when the call was stopped because its task was cancelled (`code == .aborted`).
    public var isCancellation: Bool { code == .aborted }

    /// Kind, status, code and request id (never the key, the request body or the checked address).
    public var description: String {
        var text = "\(kind.canonicalName)(status: \(status), code: \(code.rawValue)"
        if let requestId { text += ", requestId: \(requestId)" }
        if let retryAfter { text += ", retryAfter: \(retryAfter)" }
        return text + "): \(message)"
    }

    public var debugDescription: String { description }
}

extension EmailValidationError: LocalizedError {
    public var errorDescription: String? { description }
}

/// An argument the type system cannot check was refused before any request (for example a results `filter` with a
/// status this SDK does not know, or an invalid client option). Not an API error.
public struct InvalidArgumentError: Error, Sendable, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { "InvalidArgumentError: \(message)" }
}

/// Fixed messages, the same in every official SDK.
enum Messages {
    static let notJSON = "The API answered with something other than JSON."
    static let unreadableJSON = "The API answered with JSON this SDK could not read."
    static let connection = "The API could not be reached."
    static let timeout = "The request timed out."
    static let aborted = "The request was aborted."
    static let badJobId = "Not a bulk job id (expected job_ followed by 22 letters and digits)."
    static let rangeRefused =
        "This download cannot be fetched in parts: use filter .all (or .valid, .invalid or .unknown alone with escapeFormulas false) and columns .original with a range."
    static let partMismatch = "The partial download does not match the result file."
    static func notCSV(_ status: Int, _ type: String) -> String {
        "The API answered with something other than CSV (HTTP \(status), \(type))."
    }
    static func unexpectedStatus(_ status: Int) -> String { "Unexpected HTTP \(status) from the API." }
    /// The status only when it is one of ours: the answer could quote the key.
    static func stillWaiting(_ id: String, _ status: BulkJobStatus) -> String {
        "Bulk job \(id) is still \(status.isKnown ? status.rawValue : "in an unknown state")."
    }
}
