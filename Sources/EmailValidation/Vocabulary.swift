// The API's closed vocabularies (statuses, reasons, actions, …) as open string types, plus the constants every SDK
// exports. A value the SDK does not know yet (a reason added after this release, for example) still decodes: it keeps
// its raw string and `isKnown` is false. `switch` statements therefore need a `default:` branch.

/// A string value from one of the API's vocabularies. Decodes from and encodes to the raw JSON string.
public protocol OpenStringValue: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible,
    ExpressibleByStringLiteral
where RawValue == String {
    init(rawValue: String)
    /// Every value this SDK release knows, in the API's order.
    static var known: [Self] { get }
}

extension OpenStringValue {
    public init(stringLiteral value: String) { self.init(rawValue: value) }
    public init(_ rawValue: String) { self.init(rawValue: rawValue) }
    public var description: String { rawValue }
    /// Whether this SDK release knows the value (false for a value added to the API later).
    public var isKnown: Bool { Self.known.contains(self) }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Result status of a check: `valid`, `invalid`, `catch_all`, `unknown` or `disposable`.
public struct Status: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let valid: Status = "valid"
    public static let invalid: Status = "invalid"
    public static let catchAll: Status = "catch_all"
    /// The check could not be finished (never charged). Not to be confused with a value this SDK does not know.
    public static let unknown: Status = "unknown"
    public static let disposable: Status = "disposable"

    public static let known: [Status] = [.valid, .invalid, .catchAll, .unknown, .disposable]
}

/// Why a check ended with its status. Each reason has one status and one recommended action (`Vocabulary.reasonInfo`).
public struct Reason: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    // valid
    public static let accepted: Reason = "accepted"
    public static let alias: Reason = "alias"
    public static let normalized: Reason = "normalized"
    public static let lowEngagement: Reason = "low_engagement"
    public static let highEngagement: Reason = "high_engagement"
    public static let trustedCatchAll: Reason = "trusted_catch_all"
    public static let aiAgent: Reason = "ai_agent"
    public static let roleAccount: Reason = "role_account"
    public static let abuseLinked: Reason = "abuse_linked"
    public static let suppressed: Reason = "suppressed"
    public static let trapPattern: Reason = "trap_pattern"
    public static let spamtrap: Reason = "spamtrap"
    public static let complainer: Reason = "complainer"
    // invalid
    public static let noMailbox: Reason = "no_mailbox"
    public static let noInboundMail: Reason = "no_inbound_mail"
    public static let invalidSyntax: Reason = "invalid_syntax"
    public static let likelyTypo: Reason = "likely_typo"
    public static let noDNS: Reason = "no_dns"
    public static let mailboxFull: Reason = "mailbox_full"
    public static let unroutable: Reason = "unroutable"
    public static let unspecified: Reason = "unspecified"
    // catch_all
    public static let catchAll: Reason = "catch_all"
    public static let roleCatchAll: Reason = "role_catch_all"
    public static let forwardingDomain: Reason = "forwarding_domain"
    // disposable
    public static let disposable: Reason = "disposable"
    // unknown
    public static let serverUnavailable: Reason = "server_unavailable"
    public static let temporaryError: Reason = "temporary_error"
    public static let greylisted: Reason = "greylisted"
    public static let antiSpamBlock: Reason = "anti_spam_block"
    public static let timeout: Reason = "timeout"
    public static let internalError: Reason = "internal_error"

    /// In the API's order: by status, `unknown` last.
    public static let known: [Reason] = [Status.valid, .invalid, .catchAll, .disposable, .unknown]
        .flatMap { Vocabulary.reasonsByStatus[$0] ?? [] }

    /// The status this reason belongs to (nil for a reason this SDK does not know).
    public var status: Status? { Vocabulary.reasonInfo[self]?.status }
    /// The recommended action for this reason (nil for a reason this SDK does not know).
    public var action: Action? { Vocabulary.reasonInfo[self]?.action }
}

/// What to do with the address: `send`, `send_with_caution`, `remove` or `retry_later`.
public struct Action: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let send: Action = "send"
    public static let sendWithCaution: Action = "send_with_caution"
    public static let remove: Action = "remove"
    public static let retryLater: Action = "retry_later"

    public static let known: [Action] = [.send, .sendWithCaution, .remove, .retryLater]
}

/// Mailbox provider detected from the domain's MX records.
public struct SmtpProvider: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let google: SmtpProvider = "google"
    public static let microsoft: SmtpProvider = "microsoft"
    public static let yahoo: SmtpProvider = "yahoo"
    public static let apple: SmtpProvider = "apple"
    public static let zoho: SmtpProvider = "zoho"
    public static let proton: SmtpProvider = "proton"
    public static let fastmail: SmtpProvider = "fastmail"
    public static let gmx: SmtpProvider = "gmx"
    public static let yandex: SmtpProvider = "yandex"
    public static let mailru: SmtpProvider = "mailru"
    public static let amazon: SmtpProvider = "amazon"
    public static let mimecast: SmtpProvider = "mimecast"
    public static let proofpoint: SmtpProvider = "proofpoint"
    public static let barracuda: SmtpProvider = "barracuda"
    public static let other: SmtpProvider = "other"

    public static let known: [SmtpProvider] = [
        .google, .microsoft, .yahoo, .apple, .zoho, .proton, .fastmail, .gmx, .yandex, .mailru, .amazon, .mimecast,
        .proofpoint, .barracuda, .other,
    ]
}

/// State of a bulk job.
public struct BulkJobStatus: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let analyzing: BulkJobStatus = "analyzing"
    public static let ready: BulkJobStatus = "ready"
    public static let queued: BulkJobStatus = "queued"
    public static let running: BulkJobStatus = "running"
    public static let cancelling: BulkJobStatus = "cancelling"
    public static let finalizing: BulkJobStatus = "finalizing"
    public static let completed: BulkJobStatus = "completed"
    public static let failed: BulkJobStatus = "failed"
    public static let cancelled: BulkJobStatus = "cancelled"
    public static let expired: BulkJobStatus = "expired"

    public static let known: [BulkJobStatus] = [
        .analyzing, .ready, .queued, .running, .cancelling, .finalizing, .completed, .failed, .cancelled, .expired,
    ]
    /// Statuses a job never leaves.
    public static let terminal: [BulkJobStatus] = [.completed, .failed, .cancelled, .expired]

    /// Whether the job has ended (completed, failed, cancelled or expired).
    public var isTerminal: Bool { Self.terminal.contains(self) }
}

/// Why a bulk job `failed`, or why it waits in `ready` (its start was refused).
public struct BulkJobErrorCode: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    // failed
    public static let invalidCSV: BulkJobErrorCode = "invalid_csv"
    public static let tooManyRows: BulkJobErrorCode = "too_many_rows"
    public static let emptyFile: BulkJobErrorCode = "empty_file"
    public static let emailColumnNotFound: BulkJobErrorCode = "email_column_not_found"
    public static let uploadMissing: BulkJobErrorCode = "upload_missing"
    public static let pipelineMismatch: BulkJobErrorCode = "pipeline_mismatch"
    public static let missingResults: BulkJobErrorCode = "missing_results"
    public static let internalError: BulkJobErrorCode = "internal_error"
    // ready
    public static let insufficientCredits: BulkJobErrorCode = "insufficient_credits"
    public static let upstreamCapacity: BulkJobErrorCode = "upstream_capacity"
    public static let accountSuspended: BulkJobErrorCode = "account_suspended"
    public static let billingHold: BulkJobErrorCode = "billing_hold"
    public static let invalidKey: BulkJobErrorCode = "invalid_key"
    public static let forbiddenScope: BulkJobErrorCode = "forbidden_scope"
    public static let keyDailyCap: BulkJobErrorCode = "key_daily_cap"
    public static let uploadExpired: BulkJobErrorCode = "upload_expired"

    public static let known: [BulkJobErrorCode] = [
        .invalidCSV, .tooManyRows, .emptyFile, .emailColumnNotFound, .uploadMissing, .pipelineMismatch,
        .missingResults, .internalError, .insufficientCredits, .upstreamCapacity, .accountSuspended, .billingHold,
        .invalidKey, .forbiddenScope, .keyDailyCap, .uploadExpired,
    ]
}

/// State of the service or one of its components.
public struct ComponentState: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let operational: ComponentState = "operational"
    public static let degraded: ComponentState = "degraded"
    public static let outage: ComponentState = "outage"

    public static let known: [ComponentState] = [.operational, .degraded, .outage]
}

/// Grouping of `GET /v1/usage`: by `day` (default) or by API `key`.
public struct UsageGroupBy: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let day: UsageGroupBy = "day"
    public static let key: UsageGroupBy = "key"

    public static let known: [UsageGroupBy] = [.day, .key]
}

/// Type of a webhook event.
public struct WebhookEventType: OpenStringValue {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let bulkCompleted: WebhookEventType = "bulk.completed"
    public static let bulkFailed: WebhookEventType = "bulk.failed"
    public static let creditsLow: WebhookEventType = "credits.low"
    public static let creditsExpiring: WebhookEventType = "credits.expiring"
    /// Sent only by "Send test" in the dashboard; answer it with 2xx.
    public static let webhookTest: WebhookEventType = "webhook.test"

    public static let known: [WebhookEventType] = [
        .bulkCompleted, .bulkFailed, .creditsLow, .creditsExpiring, .webhookTest,
    ]
}

/// The status a reason belongs to and the action recommended for it.
public struct ReasonInfo: Hashable, Sendable {
    public let status: Status
    public let action: Action
}

/// The constants of the API's vocabulary, the default base URL and the sandbox helpers.
public enum Vocabulary {
    /// `https://api.email-validation.org`.
    public static let defaultBaseURL = "https://api.email-validation.org"
    /// `https://api-eu.email-validation.org`: EU data residency, validated and stored in the EU. Pass it as `baseURL:`.
    public static let euBaseURL = "https://api-eu.email-validation.org"
    /// Free test addresses: `<reason>@sandbox.email-validation.org` answers that reason and never costs a credit.
    public static let sandboxDomain = "sandbox.email-validation.org"
    /// Default allowed clock difference for webhook timestamps, in seconds (300).
    public static let defaultWebhookTolerance: Double = 300

    public static let statuses: [Status] = Status.known
    public static let actions: [Action] = Action.known
    public static let smtpProviders: [SmtpProvider] = SmtpProvider.known
    public static let bulkJobStatuses: [BulkJobStatus] = BulkJobStatus.known
    public static let terminalBulkJobStatuses: [BulkJobStatus] = BulkJobStatus.terminal
    public static let bulkJobErrorCodes: [BulkJobErrorCode] = BulkJobErrorCode.known
    public static let webhookEvents: [WebhookEventType] = WebhookEventType.known
    /// The 15 API error codes, in the API's order.
    public static let errorCodes: [ErrorCode] = ErrorCode.apiCodes
    /// The SDK's own codes for failures without a usable API answer.
    public static let clientErrorCodes: [ErrorCode] = ErrorCode.clientCodes

    /// Reasons per status, in the API's order.
    public static let reasonsByStatus: [Status: [Reason]] = [
        .valid: [
            .accepted, .alias, .normalized, .lowEngagement, .highEngagement, .trustedCatchAll, .aiAgent, .roleAccount,
            .abuseLinked, .suppressed, .trapPattern, .spamtrap, .complainer,
        ],
        .invalid: [.noMailbox, .noInboundMail, .invalidSyntax, .likelyTypo, .noDNS, .mailboxFull, .unroutable,
                   .unspecified],
        .catchAll: [.catchAll, .roleCatchAll, .forwardingDomain],
        .unknown: [.serverUnavailable, .temporaryError, .greylisted, .antiSpamBlock, .timeout, .internalError],
        .disposable: [.disposable],
    ]

    /// Every reason, grouped by status in the API's order.
    public static let reasons: [Reason] = Reason.known

    /// The status and the recommended action of every reason.
    public static let reasonInfo: [Reason: ReasonInfo] = {
        let actions: [Reason: Action] = [
            .accepted: .send, .alias: .send, .normalized: .send, .lowEngagement: .sendWithCaution,
            .highEngagement: .send, .trustedCatchAll: .send, .aiAgent: .sendWithCaution,
            .roleAccount: .sendWithCaution, .abuseLinked: .remove, .suppressed: .remove, .trapPattern: .remove,
            .spamtrap: .remove, .complainer: .remove, .catchAll: .sendWithCaution, .roleCatchAll: .sendWithCaution,
            .forwardingDomain: .sendWithCaution, .disposable: .remove,
        ]
        var info: [Reason: ReasonInfo] = [:]
        for status in statuses {
            for reason in reasonsByStatus[status] ?? [] {
                let fallback: Action = status == .invalid ? .remove : .retryLater
                info[reason] = ReasonInfo(status: status, action: actions[reason] ?? fallback)
            }
        }
        return info
    }()

    /// Whether `value` is one of the five statuses.
    public static func isStatus(_ value: String) -> Bool { statuses.contains(Status(rawValue: value)) }

    /// Whether `value` is one of the known reasons.
    public static func isReason(_ value: String) -> Bool { reasons.contains(Reason(rawValue: value)) }

    /// `<reason>@sandbox.email-validation.org`: a free test address that answers that reason.
    public static func sandboxAddress(_ reason: Reason) -> String { "\(reason.rawValue)@\(sandboxDomain)" }
}
