# email-validation.org Swift SDK

Official Swift client for the [email-validation.org](https://email-validation.org) API: validate single addresses,
read credits, usage and service status, run bulk jobs and verify webhook signatures. `async`/`await`, `Sendable`,
Swift 6 strict concurrency, typed results and typed errors.

- Swift 6.0 tools or later (Swift 6 language mode). macOS 12, iOS 15, tvOS 15, watchOS 8, Linux (where
  `resultsStream` reads the whole file before it returns).
- One dependency: [swift-crypto](https://github.com/apple/swift-crypto) for HMAC-SHA256 (it uses CryptoKit on Apple
  platforms).
- Documentation: https://email-validation.org/docs/sdks/swift/

## Install

Swift Package Manager, in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/email-validation-dev/email-validation-swift.git", from: "1.0.0")
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "EmailValidation", package: "email-validation-swift")])
]
```

In Xcode: File > Add Package Dependencies…, then add the `EmailValidation` library to your target.

## Quick start

```swift
import EmailValidation
import Foundation

let client = try EmailValidationClient(apiKey: ProcessInfo.processInfo.environment["EV_API_KEY"] ?? "")
let result = try await client.validate("accepted@sandbox.email-validation.org")  // free test address
print(result.status, result.reason, result.action)  // valid accepted send
```

Keep the API key on your server: do not ship it inside an app. Addresses `<reason>@sandbox.email-validation.org`
are free and answer that reason (`Vocabulary.sandboxAddress(.catchAll)`).

Construct the client once and share it: it is `Sendable` and safe to use from many tasks.

## Client options

```swift
let client = try EmailValidationClient(
    apiKey: key,
    baseURL: "https://api.email-validation.org",  // default
    timeout: 30,          // seconds per attempt (connect and full answer); must be > 0
    maxRetries: 2,        // retries after 429/503 answers and failed reads; negative counts as 0
    maxRetryWait: 10,     // longest single wait (seconds) the client accepts before giving up
    transport: nil        // default URLSessionTransport()
)
```

EU data residency (validated and stored in the EU): pass `baseURL: Vocabulary.euBaseURL` to call `https://api-eu.email-validation.org`
instead of the default `https://api.email-validation.org`. See https://email-validation.org/docs/eu-data-residency/.

The initializer throws `InvalidArgumentError` for an empty key, a key containing whitespace, a base URL that does not
start with `http://` or `https://`, or a timeout of 0 or less. `client.configuration` shows the options; its text
forms (`description`, `dump`) never show the key.

## Validate an address

```swift
let result = try await client.validate(
    "accepted@sandbox.email-validation.org",
    ipAddress: "203.0.113.7",  // the IP the person used when they gave you the address (optional)
    timeout: 10,               // seconds the service may spend on the check, 5–15 (default 15)
    fresh: true                // check again even if it was checked in the last 12 months (default false)
)
switch result.action {
case .send: print("send")
case .sendWithCaution: print("send with caution")
case .remove: print("remove")
case .retryLater: print("retry later")
default: print("new action: \(result.action.rawValue)")  // a value added to the API after this release
}
```

A check costs 1 credit, except `unknown` results, malformed addresses and sandbox addresses (`creditsUsed` is 0).
Without `fresh`, a definite result from a check of the same address in the last 12 months may be returned;
`processedAt` is when the answer was produced. Keep the client `timeout` a few seconds above the `timeout` you pass
here.

`ValidationResult` has the API's fields with Swift names: `email`, `status`, `reason`, `action`, `account`, `domain`,
`didYouMean`, `freeEmail`, `roleAccount`, `disposable`, `catchAllDomain`, `mxFound`, `mxRecord`, `smtpProvider`,
`domainAgeDays`, `processedAt`, `creditsUsed`, `requestId`. Nullable fields are optionals. Times are the API's ISO
8601 UTC strings. Encoding a model with `JSONEncoder` gives back the API's JSON (snake_case keys, `null` kept).

Vocabulary values (`Status`, `Reason`, `Action`, `SmtpProvider`, `BulkJobStatus`, `BulkJobErrorCode`,
`ComponentState`, `WebhookEventType`, `ErrorCode`) are open string types with named constants (`.valid`,
`.catchAll`, …). A value added to the API after this release still decodes: it keeps its raw string and `isKnown` is
false. A `switch` over one needs a `default:` branch.

## Credits, usage and status

```swift
let credits = try await client.credits()
print(credits.balance, credits.debt, credits.pending)
for lot in credits.lots { print(lot.remaining, lot.expiresAt) }  // soonest-expiring first

let usage = try await client.usage(from: "2026-10-01", to: "2026-10-20")  // by day (default)
for day in usage.days ?? [] { print(day.date, day.creditsUsed, day.byStatus.valid) }

let byKey = try await client.usage(from: "2026-10-01", to: "2026-10-20", groupBy: .key)
for key in byKey.keys ?? [] { print(key.name ?? "deleted key", key.last4 ?? "", key.creditsUsed) }

let status = try await client.status()  // no credits used
print(status.status, status.components.api, status.updatedAt)
```

## Bulk jobs

Bulk jobs need a key with the `bulk` scope.

```swift
// From a list (sent as JSON, up to 100,000 addresses)…
var job = try await client.bulk.create(emails: ["accepted@sandbox.email-validation.org", "no_mailbox@sandbox.email-validation.org"])

// …or from a CSV or plain-text file (up to 100 MB), as Data, String or a file URL.
job = try await client.bulk.create(
    fileAt: URL(fileURLWithPath: "list.csv"),
    contentType: .csv,       // or .plainText (one address per line)
    column: "email",         // header name or 1-based index (detected when omitted)
    hasHeader: true,         // detected when omitted
    start: true,             // default true; false leaves the job in `ready` until you call start
    webhookEndpointId: nil   // a registered endpoint to notify when the job ends
)

job = try await client.bulk.wait(job.id, interval: 5, timeout: 3600) { job in
    print(job.status, job.processed)
}
guard job.status == .completed else {
    // failed, cancelled, expired, or `ready` with an errorCode (its start was refused, e.g. insufficient_credits:
    // buy credits, then call start).
    throw MyError.jobDidNotComplete(job.status, job.errorCode)
}

let csv = try await client.bulk.results(job.id)                                 // whole file in memory
let some = try await client.bulk.results(job.id, filter: [.valid, .catchAll], columns: .emailOnly)

// Large files: stream the bytes.
let download = try await client.bulk.resultsStream(job.id, filter: .all)
for try await chunk in download { fileHandle.write(chunk) }

// Resume a download with a byte range (filter .all, or one status with escapeFormulas false; columns .original).
let part = try await client.bulk.results(job.id, filter: .all, range: "bytes=1048576-")
```

| Method | Request |
|---|---|
| `bulk.create(emails:…)` / `create(file:…)` / `create(fileAt:…)` | `POST /v1/bulk` (202) |
| `bulk.get(_:)` | `GET /v1/bulk/{id}` |
| `bulk.start(_:)` | `POST /v1/bulk/{id}/start` (credits are held now) |
| `bulk.cancel(_:)` | `DELETE /v1/bulk/{id}` (unused credits are returned) |
| `bulk.results(_:filter:columns:escapeFormulas:range:)` | `GET /v1/bulk/{id}/results` → `Data` |
| `bulk.resultsStream(…)` | same, as a `ResultsDownload` (an `AsyncSequence` of `Data` chunks) |
| `bulk.wait(_:interval:timeout:onProgress:)` | polls `bulk.get` |

- `wait` returns once the job is completed, failed, cancelled or expired, or `ready` with an `errorCode`. The
  interval is at least 1 second (default 5). With `timeout`, it throws a `.connection` error with code `.timeout`
  when the next poll would pass the deadline. A job created with `start: false` waits in `ready` until you call
  `start`, so call `start` before `wait`.
- Job ids are checked locally (`job_` followed by 22 letters and digits): a malformed id throws an `.invalidRequest`
  error with status 0 and sends nothing.
- With `range`, the answer must be a `206` part. Shapes the server cannot serve in parts (several statuses,
  `.emailOnly`, one status with formula escaping) are answered with the whole file; the SDK then throws an
  `.invalidRequest` error (and closes the stream) instead of returning it, so joined parts never duplicate data.
- A `filter` with a status this SDK does not know, or an empty list, throws `InvalidArgumentError` before sending.
- The CSV is returned unchanged; the SDK never decodes it. Check `job.status` before downloading.

## Handle errors

Every API failure is an `EmailValidationError`. Branch on `kind` or `code`, never on `message`. A `resultsStream`
download whose connection drops partway through the body throws the transport's `TransportError` while you iterate.

```swift
do {
    let result = try await client.validate("accepted@sandbox.email-validation.org")
    print(result.status)
} catch let error as EmailValidationError {
    switch error.kind {
    case .insufficientCredits: print("buy credits")
    case .rateLimit: print("slow down, retry after \(error.retryAfter ?? 1) s")
    case .authentication: print("check the API key")
    case .connection where error.isCancellation: print("cancelled")
    default: print(error.kind.canonicalName, error.status, error.code, error.requestId ?? "-")
    }
}
```

| Kind (`canonicalName`) | When |
|---|---|
| `.invalidRequest` (`InvalidRequestError`) | 400, 411, 413, other 4xx, malformed job id (status 0), range answered without 206 |
| `.authentication` (`AuthenticationError`) | 401 |
| `.insufficientCredits` (`InsufficientCreditsError`) | 402 (nothing charged) |
| `.permissionDenied` (`PermissionDeniedError`) | 403 |
| `.notFound` (`NotFoundError`) | 404 |
| `.conflict` (`ConflictError`) | 409 |
| `.rateLimit` (`RateLimitError`) | 429 |
| `.serviceUnavailable` (`ServiceUnavailableError`) | 503 |
| `.server` (`ServerError`) | 500, other 5xx, any other non-2xx answer (a redirect is never followed) |
| `.connection` (`ConnectionError`) | no answer: `connection_error`, `timeout`, `aborted` (task cancelled), `bulk.wait` deadline |
| `.general` (`EmailValidationError`) | a 2xx answer that is not JSON (`unexpected_response`) |

Every error has `status` (0 when no answer arrived), `code` (one of the 15 API codes in `ErrorCode.apiCodes`, or
`connection_error`, `timeout`, `unexpected_response`, `aborted`), `message`, `requestId` (quote it to support),
`retryAfter` (seconds, from `Retry-After`) and `underlyingError`. An answer without our error envelope (or with an
unknown code) has code `unexpected_response`. The error's text shows kind, status, code and request id; it never
contains the API key, the request body or the checked address.

Invalid arguments the type system cannot catch (client options, a results filter with an unknown status) throw
`InvalidArgumentError` instead.

## Retries, timeouts and cancellation

- 429 and 503 answers are never charged, so they are retried for every method (POST included), up to `maxRetries`
  times, waiting `Retry-After` seconds (digits or an HTTP date) or, without it, an exponential backoff with jitter
  (0.25–0.5 s, 0.5–1 s, 1–2 s, … capped at 4–8 s). If the wait would be longer than `maxRetryWait`, the error is
  thrown at once. `key_daily_cap` (429) is never retried: it resets the next day.
- Network failures and timeouts are retried only for reads (GET). A `validate`, a bulk upload, start or cancel that
  reached the service may already have been charged or applied, so it is not sent again.
- Nothing else is retried (400–428, 500, 502, 504, …). The API has no idempotency header.
- `timeout` bounds each attempt (connect and full answer), not the whole call. For `resultsStream` it bounds the
  wait for the answer's head; the body then streams for as long as it takes (on Linux it bounds the whole download).
- Cancellation: cancel the calling `Task`. A request, a retry wait or a `bulk.wait` poll stops at once and throws
  `EmailValidationError` with kind `.connection`, code `.aborted` and `isCancellation == true` (the
  `underlyingError` is the `CancellationError`). Nothing is retried after a cancellation.

## Verify webhooks

Deliveries follow the Standard Webhooks scheme. Pass the **raw** request body and the headers:

```swift
do {
    let event = try verifyWebhook(payload: rawBody, headers: requestHeaders, secret: "whsec_…")
    switch event.data {
    case .bulk(let data): print(event.type, data.jobId, data.status, data.creditsCharged)
    case .creditsLow(let data): print("balance \(data.balance) below \(data.threshold)")
    case .creditsExpiring(let data): print("\(data.credits) credits expire at \(data.expiresAt)")
    case .webhookTest(let data): print("test from endpoint \(data.endpointId)")
    case .other(let json): print("new event type \(event.type): \(json)")
    }
} catch let error as WebhookVerificationError {
    // answer 400; error.reason tells which check failed
}
```

- `payload` is `Data` or `String`; `headers` is `[String: String]` or `[String: [String]]` (names in any case;
  several values are joined with a space). `tolerance` (default 300 s) and `now` are optional.
- Checks, in order: the `webhook-id`, `webhook-timestamp` and `webhook-signature` headers are present; the
  timestamp is 1–12 digits and within the tolerance; the secret is `whsec_` + base64; one `v1` signature matches
  (compared in constant time); the body is JSON. Each failure has its own `WebhookVerificationError.Reason`
  (`missingHeaders`, `invalidTimestamp`, `timestampOutOfTolerance`, `missingSecret`, `invalidSecret`,
  `noMatchingSignature`, `invalidBody`).
- Deduplicate on the `webhook-id` header: retries reuse it. Answer with a 2xx quickly and do the work afterwards.
- `webhook.test` events come from "Send test" in the dashboard.
- `signWebhook(msgId:timestamp:payload:secret:)` builds a `webhook-signature` value to test your endpoint locally.

## Constants

`Vocabulary` holds the API's lists and helpers: `statuses`, `reasons`, `reasonsByStatus`, `reasonInfo` (status and
action of every reason), `actions`, `smtpProviders`, `bulkJobStatuses`, `terminalBulkJobStatuses`,
`bulkJobErrorCodes`, `errorCodes`, `clientErrorCodes`, `webhookEvents`, `defaultBaseURL`, `euBaseURL`, `sandboxDomain`,
`defaultWebhookTolerance`, `isStatus(_:)`, `isReason(_:)` and `sandboxAddress(_:)`. Each vocabulary type also has
`known` (and `Reason.status` / `Reason.action`). `EmailValidationClient.sdkVersion` is `1.0.0`; the client sends
`User-Agent: email-validation-swift/1.0.0`.

## Bring your own HTTP client

The client talks to a small protocol, `HTTPTransport`: `send(_ request: HTTPRequest) async throws -> HTTPResponse`
(and optionally `stream(_:)` for downloads). The default, `URLSessionTransport`, owns its `URLSession`, refuses
redirects, stores no cookies and caches nothing; pass `URLSessionTransport(configuration:)` to set a proxy or other
connection options. A custom transport must not follow redirects, should bound each call by `request.timeout`
(throw `TransportError(.timeout)`), throw `TransportError(.connection)` when no answer arrived, and let the task's
cancellation surface. Tests can pass a stub transport and never touch the network. `HTTPRequest`'s text forms hide
its headers (the key) and body (the address).

## Licence

MIT (see `LICENSE`).
