import Foundation

// Response models. Property names follow Swift conventions; the JSON keys are the API's (snake_case). Encoding a model
// gives back the API's JSON, `null` fields included. Decoding ignores unknown fields, and vocabulary fields keep values
// this SDK does not know (see `OpenStringValue`). Integers are 64-bit on every platform. Times are kept as the API's
// ISO 8601 UTC strings (`2026-10-20T09:30:00.000Z`); dates as `YYYY-MM-DD`.

/// Result of one check. Property order is the API's.
public struct ValidationResult: Codable, Hashable, Sendable {
    /// The normalised address.
    public let email: String
    public let status: Status
    public let reason: Reason
    public let action: Action
    public let account: String?
    public let domain: String?
    /// A suggested correction for a likely typo.
    public let didYouMean: String?
    public let freeEmail: Bool?
    public let roleAccount: Bool?
    public let disposable: Bool?
    public let catchAllDomain: Bool?
    public let mxFound: Bool?
    public let mxRecord: String?
    public let smtpProvider: SmtpProvider?
    public let domainAgeDays: Int64?
    /// When the check was made (ISO 8601, UTC). A result reused from a check in the last 12 months keeps that time.
    public let processedAt: String
    /// 1 when the result cost a credit; `unknown`, malformed and sandbox answers are free.
    public let creditsUsed: Int64
    public let requestId: String

    enum CodingKeys: String, CodingKey {
        case email, status, reason, action, account, domain
        case didYouMean = "did_you_mean"
        case freeEmail = "free_email"
        case roleAccount = "role_account"
        case disposable
        case catchAllDomain = "catch_all_domain"
        case mxFound = "mx_found"
        case mxRecord = "mx_record"
        case smtpProvider = "smtp_provider"
        case domainAgeDays = "domain_age_days"
        case processedAt = "processed_at"
        case creditsUsed = "credits_used"
        case requestId = "request_id"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(email, forKey: .email)
        try c.encode(status, forKey: .status)
        try c.encode(reason, forKey: .reason)
        try c.encode(action, forKey: .action)
        try c.encode(account, forKey: .account)
        try c.encode(domain, forKey: .domain)
        try c.encode(didYouMean, forKey: .didYouMean)
        try c.encode(freeEmail, forKey: .freeEmail)
        try c.encode(roleAccount, forKey: .roleAccount)
        try c.encode(disposable, forKey: .disposable)
        try c.encode(catchAllDomain, forKey: .catchAllDomain)
        try c.encode(mxFound, forKey: .mxFound)
        try c.encode(mxRecord, forKey: .mxRecord)
        try c.encode(smtpProvider, forKey: .smtpProvider)
        try c.encode(domainAgeDays, forKey: .domainAgeDays)
        try c.encode(processedAt, forKey: .processedAt)
        try c.encode(creditsUsed, forKey: .creditsUsed)
        try c.encode(requestId, forKey: .requestId)
    }
}

/// A batch of purchased credits.
public struct CreditLot: Codable, Hashable, Sendable {
    public let remaining: Int64
    /// ISO 8601, UTC.
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case remaining
        case expiresAt = "expires_at"
    }
}

/// Balance, debt, pending credits and credit lots (`GET /v1/credits`).
public struct Credits: Codable, Hashable, Sendable {
    public let balance: Int64
    public let debt: Int64
    public let pending: Int64
    /// Soonest-expiring first (the order credits are spent in).
    public let lots: [CreditLot]
}

/// Counts per status, all five present (usage).
public struct StatusCounts: Codable, Hashable, Sendable {
    public let valid: Int64
    public let invalid: Int64
    public let catchAll: Int64
    public let unknown: Int64
    public let disposable: Int64

    enum CodingKeys: String, CodingKey {
        case valid, invalid, unknown, disposable
        case catchAll = "catch_all"
    }
}

/// Counts per status with only the statuses seen so far (bulk jobs, may be empty). Encoding gives back exactly the
/// keys received.
public struct PartialStatusCounts: Codable, Hashable, Sendable {
    /// The raw counts, keyed by status.
    public let values: [String: Int64]

    public init(_ values: [String: Int64]) { self.values = values }

    public var valid: Int64? { values[Status.valid.rawValue] }
    public var invalid: Int64? { values[Status.invalid.rawValue] }
    public var catchAll: Int64? { values[Status.catchAll.rawValue] }
    public var unknown: Int64? { values[Status.unknown.rawValue] }
    public var disposable: Int64? { values[Status.disposable.rawValue] }
    public subscript(status: Status) -> Int64? { values[status.rawValue] }

    public init(from decoder: any Decoder) throws {
        values = try decoder.singleValueContainer().decode([String: Int64].self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }
}

/// Credits used on one day (UTC).
public struct UsageDay: Codable, Hashable, Sendable {
    /// `YYYY-MM-DD`.
    public let date: String
    public let creditsUsed: Int64
    /// Approximate.
    public let byStatus: StatusCounts

    enum CodingKeys: String, CodingKey {
        case date
        case creditsUsed = "credits_used"
        case byStatus = "by_status"
    }
}

/// Credits used by one API key.
public struct UsageByKey: Codable, Hashable, Sendable {
    public let keyId: String
    /// The key's name (nil for a deleted key).
    public let name: String?
    public let last4: String?
    /// Exact, from the credit ledger.
    public let creditsUsed: Int64

    enum CodingKeys: String, CodingKey {
        case keyId = "key_id"
        case name, last4
        case creditsUsed = "credits_used"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(keyId, forKey: .keyId)
        try c.encode(name, forKey: .name)
        try c.encode(last4, forKey: .last4)
        try c.encode(creditsUsed, forKey: .creditsUsed)
    }
}

/// Totals of a usage period.
public struct UsageTotals: Codable, Hashable, Sendable {
    public let creditsUsed: Int64
    public let byStatus: StatusCounts

    enum CodingKeys: String, CodingKey {
        case creditsUsed = "credits_used"
        case byStatus = "by_status"
    }
}

/// Credit usage (`GET /v1/usage`), by day or by API key.
public struct UsageResponse: Codable, Hashable, Sendable {
    /// The rows: one per day (`groupBy == .day`) or one per API key (`groupBy == .key`).
    public enum Items: Hashable, Sendable {
        case days([UsageDay])
        case keys([UsageByKey])
    }

    /// `YYYY-MM-DD`.
    public let from: String
    /// `YYYY-MM-DD`.
    public let to: String
    public let groupBy: UsageGroupBy
    public let totals: UsageTotals
    public let items: Items

    /// The rows when grouped by day (nil otherwise).
    public var days: [UsageDay]? {
        if case .days(let days) = items { return days }
        return nil
    }

    /// The rows when grouped by key (nil otherwise).
    public var keys: [UsageByKey]? {
        if case .keys(let keys) = items { return keys }
        return nil
    }

    enum CodingKeys: String, CodingKey {
        case from, to
        case groupBy = "group_by"
        case totals, items
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        from = try c.decode(String.self, forKey: .from)
        to = try c.decode(String.self, forKey: .to)
        groupBy = try c.decode(UsageGroupBy.self, forKey: .groupBy)
        totals = try c.decode(UsageTotals.self, forKey: .totals)
        items =
            groupBy == .key
            ? .keys(try c.decode([UsageByKey].self, forKey: .items))
            : .days(try c.decode([UsageDay].self, forKey: .items))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(from, forKey: .from)
        try c.encode(to, forKey: .to)
        try c.encode(groupBy, forKey: .groupBy)
        try c.encode(totals, forKey: .totals)
        switch items {
        case .days(let days): try c.encode(days, forKey: .items)
        case .keys(let keys): try c.encode(keys, forKey: .items)
        }
    }
}

/// A bulk job. Property order is the API's.
public struct BulkJob: Codable, Hashable, Sendable {
    /// `job_` followed by 22 letters and digits.
    public let id: String
    public let status: BulkJobStatus
    public let filename: String?
    /// Nil while `analyzing`.
    public let totalRows: Int64?
    public let uniqueEmails: Int64?
    public let duplicates: Int64?
    public let syntaxInvalid: Int64?
    public let localAnswered: Int64?
    public let processed: Int64
    public let creditsReserved: Int64
    public let creditsCharged: Int64
    public let counts: PartialStatusCounts
    /// Why the job `failed`, or why it waits in `ready` (its start was refused).
    public let errorCode: BulkJobErrorCode?
    public let webhookEndpointId: String?
    public let createdAt: String
    public let startedAt: String?
    public let finishedAt: String?
    public let expiresAt: String

    /// A job left in `ready` because its start was refused: it never moves on by itself.
    public var isStuckReady: Bool {
        status == .ready && !(errorCode?.rawValue.isEmpty ?? true)
    }

    enum CodingKeys: String, CodingKey {
        case id, status, filename
        case totalRows = "total_rows"
        case uniqueEmails = "unique_emails"
        case duplicates
        case syntaxInvalid = "syntax_invalid"
        case localAnswered = "local_answered"
        case processed
        case creditsReserved = "credits_reserved"
        case creditsCharged = "credits_charged"
        case counts
        case errorCode = "error_code"
        case webhookEndpointId = "webhook_endpoint_id"
        case createdAt = "created_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case expiresAt = "expires_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(status, forKey: .status)
        try c.encode(filename, forKey: .filename)
        try c.encode(totalRows, forKey: .totalRows)
        try c.encode(uniqueEmails, forKey: .uniqueEmails)
        try c.encode(duplicates, forKey: .duplicates)
        try c.encode(syntaxInvalid, forKey: .syntaxInvalid)
        try c.encode(localAnswered, forKey: .localAnswered)
        try c.encode(processed, forKey: .processed)
        try c.encode(creditsReserved, forKey: .creditsReserved)
        try c.encode(creditsCharged, forKey: .creditsCharged)
        try c.encode(counts, forKey: .counts)
        try c.encode(errorCode, forKey: .errorCode)
        try c.encode(webhookEndpointId, forKey: .webhookEndpointId)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(finishedAt, forKey: .finishedAt)
        try c.encode(expiresAt, forKey: .expiresAt)
    }
}

/// State of each part of the service.
public struct ServiceComponents: Codable, Hashable, Sendable {
    public let website: ComponentState
    public let api: ComponentState
    public let bulk: ComponentState
    public let signIn: ComponentState
    public let payments: ComponentState
    public let support: ComponentState

    enum CodingKeys: String, CodingKey {
        case website, api, bulk
        case signIn = "sign_in"
        case payments, support
    }
}

/// Public service status (`GET /v1/status`).
public struct ServiceStatus: Codable, Hashable, Sendable {
    public let status: ComponentState
    public let components: ServiceComponents
    /// ISO 8601, UTC.
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case status, components
        case updatedAt = "updated_at"
    }
}

// MARK: - Webhook events

/// Data of `bulk.completed` and `bulk.failed`.
public struct BulkWebhookData: Codable, Hashable, Sendable {
    public let jobId: String
    public let status: BulkJobStatus
    public let totalRows: Int64?
    public let uniqueEmails: Int64?
    public let processed: Int64
    public let creditsCharged: Int64
    public let counts: PartialStatusCounts
    public let errorCode: BulkJobErrorCode?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status
        case totalRows = "total_rows"
        case uniqueEmails = "unique_emails"
        case processed
        case creditsCharged = "credits_charged"
        case counts
        case errorCode = "error_code"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(jobId, forKey: .jobId)
        try c.encode(status, forKey: .status)
        try c.encode(totalRows, forKey: .totalRows)
        try c.encode(uniqueEmails, forKey: .uniqueEmails)
        try c.encode(processed, forKey: .processed)
        try c.encode(creditsCharged, forKey: .creditsCharged)
        try c.encode(counts, forKey: .counts)
        try c.encode(errorCode, forKey: .errorCode)
    }
}

/// Data of `credits.low`.
public struct CreditsLowData: Codable, Hashable, Sendable {
    public let balance: Int64
    public let threshold: Int64
}

/// Data of `credits.expiring`.
public struct CreditsExpiringData: Codable, Hashable, Sendable {
    public let credits: Int64
    /// ISO 8601, UTC.
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case credits
        case expiresAt = "expires_at"
    }
}

/// Data of `webhook.test` (sent only by "Send test" in the dashboard).
public struct WebhookTestData: Codable, Hashable, Sendable {
    public let endpointId: String

    enum CodingKeys: String, CodingKey {
        case endpointId = "endpoint_id"
    }
}

/// A verified webhook delivery: `{ "type", "timestamp", "data" }`.
public struct WebhookEvent: Codable, Hashable, Sendable {
    /// The typed `data` of the event.
    public enum Payload: Hashable, Sendable {
        case bulk(BulkWebhookData)
        case creditsLow(CreditsLowData)
        case creditsExpiring(CreditsExpiringData)
        case webhookTest(WebhookTestData)
        /// An event type this SDK does not know yet, or data it could not read: the raw JSON.
        case other(JSONValue)
    }

    public let type: WebhookEventType
    /// ISO 8601, UTC.
    public let timestamp: String
    public let data: Payload
    /// `data` as raw JSON, whatever the type. For a body that is JSON but not an object, the whole body.
    public let rawData: JSONValue

    enum CodingKeys: String, CodingKey {
        case type, timestamp, data
    }

    /// Decoding never fails on valid JSON: a missing or non-string `type` / `timestamp` gives `""`, and a body that is
    /// not an object gives an event with an empty type whose `data` is `.other(<the whole body>)`. (`verifyWebhook`
    /// refuses a body that is not a JSON object as `invalidBody`, like the other SDKs; any object is an event.)
    public init(from decoder: any Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            type = WebhookEventType(rawValue: "")
            timestamp = ""
            rawData = try decoder.singleValueContainer().decode(JSONValue.self)
            data = .other(rawData)
            return
        }
        type = (try? c.decodeIfPresent(WebhookEventType.self, forKey: .type)) ?? WebhookEventType(rawValue: "")
        timestamp = (try? c.decodeIfPresent(String.self, forKey: .timestamp)) ?? ""
        rawData = try c.decodeIfPresent(JSONValue.self, forKey: .data) ?? .null
        func typed<T: Decodable>(_: T.Type) -> T? { try? c.decode(T.self, forKey: .data) }
        switch type {
        case .bulkCompleted, .bulkFailed:
            data = typed(BulkWebhookData.self).map(Payload.bulk) ?? .other(rawData)
        case .creditsLow:
            data = typed(CreditsLowData.self).map(Payload.creditsLow) ?? .other(rawData)
        case .creditsExpiring:
            data = typed(CreditsExpiringData.self).map(Payload.creditsExpiring) ?? .other(rawData)
        case .webhookTest:
            data = typed(WebhookTestData.self).map(Payload.webhookTest) ?? .other(rawData)
        default:
            data = .other(rawData)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(timestamp, forKey: .timestamp)
        switch data {
        case .bulk(let value): try c.encode(value, forKey: .data)
        case .creditsLow(let value): try c.encode(value, forKey: .data)
        case .creditsExpiring(let value): try c.encode(value, forKey: .data)
        case .webhookTest(let value): try c.encode(value, forKey: .data)
        case .other(let value): try c.encode(value, forKey: .data)
        }
    }
}
