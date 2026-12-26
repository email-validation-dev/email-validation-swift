import Crypto
import Foundation

// Webhook signature verification (Standard Webhooks scheme).
//
// Signed content: `<webhook-id>.<webhook-timestamp>.<raw body>`; HMAC-SHA256 with the endpoint secret (the part after
// `whsec_`, base64-decoded); header `webhook-signature: v1,<base64> [v1,<base64> …]`.

/// A webhook delivery failed verification. Not part of the `EmailValidationError` family.
public struct WebhookVerificationError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Which check failed.
    public enum Reason: String, Sendable, CaseIterable {
        case missingHeaders = "missing_headers"
        case invalidTimestamp = "invalid_timestamp"
        case timestampOutOfTolerance = "timestamp_out_of_tolerance"
        case missingSecret = "missing_secret"
        case invalidSecret = "invalid_secret"
        case noMatchingSignature = "no_matching_signature"
        case invalidBody = "invalid_body"

        /// The fixed message shared by every SDK.
        public var message: String {
            switch self {
            case .missingHeaders: return "Missing webhook headers."
            case .invalidTimestamp: return "Invalid webhook timestamp."
            case .timestampOutOfTolerance: return "Webhook timestamp is outside the allowed tolerance."
            case .missingSecret: return "Missing webhook secret."
            case .invalidSecret: return "The webhook secret is not valid (expected whsec_ followed by base64)."
            case .noMatchingSignature: return "No webhook signature matched."
            case .invalidBody: return "The webhook body is not JSON."
            }
        }
    }

    public let reason: Reason
    public var message: String { reason.message }
    public var description: String { "WebhookVerificationError(\(reason.rawValue)): \(message)" }

    public init(_ reason: Reason) { self.reason = reason }
}

/// Verifies a webhook delivery and returns the parsed event.
///
/// Pass the **raw** request body (before any JSON parsing) and the request headers (names in any case).
/// Deduplicate on the `webhook-id` header: retries reuse it. Answer with a 2xx quickly.
///
/// - Parameters:
///   - payload: the raw request body.
///   - headers: the request headers.
///   - secret: the endpoint's signing secret (`whsec_…`).
///   - tolerance: allowed clock difference in seconds (default 300).
///   - now: the current time (tests).
/// - Throws: `WebhookVerificationError`.
public func verifyWebhook(
    payload: Data,
    headers: [String: String],
    secret: String,
    tolerance: TimeInterval = Vocabulary.defaultWebhookTolerance,
    now: Date = Date()
) throws -> WebhookEvent {
    try verifyWebhook(
        payload: payload, headers: headers.mapValues { [$0] }, secret: secret, tolerance: tolerance, now: now)
}

/// Verifies a webhook delivery given as text (the raw body, encoded as UTF-8 for the signature check).
public func verifyWebhook(
    payload: String,
    headers: [String: String],
    secret: String,
    tolerance: TimeInterval = Vocabulary.defaultWebhookTolerance,
    now: Date = Date()
) throws -> WebhookEvent {
    try verifyWebhook(payload: Data(payload.utf8), headers: headers, secret: secret, tolerance: tolerance, now: now)
}

/// Verifies a webhook delivery given as text (the raw body, encoded as UTF-8 for the signature check) whose headers
/// may carry several values (joined with a space).
///
/// Disfavoured so that a call with untyped empty headers (`[:]`) still resolves as it did in 1.0.0.
@_disfavoredOverload
public func verifyWebhook(
    payload: String,
    headers: [String: [String]],
    secret: String,
    tolerance: TimeInterval = Vocabulary.defaultWebhookTolerance,
    now: Date = Date()
) throws -> WebhookEvent {
    try verifyWebhook(payload: Data(payload.utf8), headers: headers, secret: secret, tolerance: tolerance, now: now)
}

/// Verifies a webhook delivery whose headers may carry several values (joined with a space).
public func verifyWebhook(
    payload: Data,
    headers: [String: [String]],
    secret: String,
    tolerance: TimeInterval = Vocabulary.defaultWebhookTolerance,
    now: Date = Date()
) throws -> WebhookEvent {
    guard let msgId = webhookHeader(headers, "webhook-id"), !msgId.isEmpty,
        let timestamp = webhookHeader(headers, "webhook-timestamp"), !timestamp.isEmpty,
        let signatures = webhookHeader(headers, "webhook-signature"), !signatures.isEmpty
    else { throw WebhookVerificationError(.missingHeaders) }

    let digits = timestamp.unicodeScalars
    guard digits.count <= 12, digits.allSatisfy({ $0.value >= 48 && $0.value <= 57 }), let sent = Int64(timestamp)
    else { throw WebhookVerificationError(.invalidTimestamp) }

    let current = Int64(now.timeIntervalSince1970.rounded(.down))
    guard Double(abs(current - sent)) <= tolerance else {
        throw WebhookVerificationError(.timestampOutOfTolerance)
    }

    let key = try webhookKey(secret)
    // The body is hashed once, whatever the header holds.
    let expected = Data(
        HMAC<SHA256>.authenticationCode(for: Data("\(msgId).\(timestamp).".utf8) + payload, using: key))
    guard webhookSignatureMatches(signatures, expected: expected, using: key) else {
        throw WebhookVerificationError(.noMatchingSignature)
    }
    // Any JSON object is an event (forward compatible); anything else is refused.
    guard (try? JSONSerialization.jsonObject(with: payload)) is [String: Any],
        let event = try? JSONDecoder().decode(WebhookEvent.self, from: payload)
    else { throw WebhookVerificationError(.invalidBody) }
    return event
}

/// Builds the `webhook-signature` value (`v1,<base64>`) for a payload. Useful to test your endpoint locally.
///
/// - Throws: `WebhookVerificationError` (`.missingSecret`, `.invalidSecret`) for an unusable secret.
public func signWebhook(msgId: String, timestamp: Int64, payload: Data, secret: String) throws -> String {
    let key = try webhookKey(secret)
    let mac = HMAC<SHA256>.authenticationCode(for: Data("\(msgId).\(timestamp).".utf8) + payload, using: key)
    return "v1," + Data(mac).base64EncodedString()
}

/// Builds the `webhook-signature` value for a payload given as text (signed as UTF-8).
public func signWebhook(msgId: String, timestamp: Int64, payload: String, secret: String) throws -> String {
    try signWebhook(msgId: msgId, timestamp: timestamp, payload: Data(payload.utf8), secret: secret)
}

// MARK: - Internals

/// Whether one of the header's `v1` signatures is `expected` (the HMAC of the signed content). Each is compared through a
/// second HMAC of its 32 bytes, so the comparison is the library's own (constant time).
func webhookSignatureMatches(_ signatures: String, expected: Data, using key: SymmetricKey) -> Bool {
    let proof = HMAC<SHA256>.authenticationCode(for: expected, using: key)
    // Entries are separated by spaces; a stack that joins repeated header lines with ", " leaves a trailing comma.
    for spaced in signatures.split(separator: " ") {
        let entry = spaced.hasSuffix(",") ? spaced.dropLast() : spaced[...]
        guard let comma = entry.firstIndex(of: ","), entry[..<comma] == "v1",
            let given = Data(base64Encoded: String(entry[entry.index(after: comma)...])), given.count == expected.count
        else { continue }
        if HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: given, using: key) { return true }
    }
    return false
}

/// Looks a header up by name in any case; several values (or several spellings of the name) are joined with a space.
func webhookHeader(_ headers: [String: [String]], _ name: String) -> String? {
    let values = headers.filter { $0.key.lowercased() == name }.sorted { $0.key < $1.key }.flatMap(\.value)
    return values.isEmpty ? nil : values.joined(separator: " ")
}

/// The HMAC key: the secret without a leading `whsec_`, decoded as strict standard base64.
func webhookKey(_ secret: String) throws -> SymmetricKey {
    guard !secret.isEmpty else { throw WebhookVerificationError(.missingSecret) }
    let encoded = secret.hasPrefix("whsec_") ? String(secret.dropFirst(6)) : secret
    guard let bytes = Data(base64Encoded: encoded), !bytes.isEmpty else {
        throw WebhookVerificationError(.invalidSecret)
    }
    return SymmetricKey(data: bytes)
}
