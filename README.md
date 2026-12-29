# email-validation.org Swift SDK

Official Swift client for the [email-validation.org](https://email-validation.org) API: validate single addresses,
read credits, usage and service status, run bulk jobs and verify webhook signatures. `async`/`await`, `Sendable`,
Swift 6 strict concurrency, typed results and typed errors. One dependency,
[swift-crypto](https://github.com/apple/swift-crypto), for HMAC-SHA256 (it uses CryptoKit on Apple platforms). Needs
the Swift 6.0 tools or later (Swift 6 language mode) and macOS 12, iOS 15, tvOS 15 or watchOS 8; tested with Swift
6.4 on macOS and on Linux (Ubuntu 26.04, with FoundationNetworking). On Windows: built with Swift 6.4.4 on Windows
Server 2025, and downloads to a file tried there; the rest of the test suite has not run on Windows (its tests use
socket calls of macOS and Linux).

Documentation: https://email-validation.org/docs/sdks/swift/

## Install

With Swift Package Manager: in a terminal (on Windows: PowerShell), make a project folder with a folder for the
program's code:

```bash
mkdir ev-quickstart
cd ev-quickstart
mkdir Sources
mkdir Sources/Quickstart
```

Then save this as `Package.swift` in the `ev-quickstart` folder. It adds the SDK to a command-line program (an
executable target) called `Quickstart`:

```swift
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ev-quickstart",
    platforms: [.macOS(.v12)],
    dependencies: [
        .package(url: "https://github.com/email-validation-dev/email-validation-swift.git", from: "1.2.0"),
    ],
    targets: [
        .executableTarget(
            name: "Quickstart",
            dependencies: [.product(name: "EmailValidation", package: "email-validation-swift")]
        ),
    ]
)
```

In an existing package, add the same `.package(…)` line to its `dependencies` and the `.product(…)` to its target. In
Xcode: File > Add Package Dependencies…, then add the `EmailValidation` library to your target.

## Quick start

Save this as `main.swift` in `Sources/Quickstart`:

```swift
import EmailValidation
import Foundation

let client = try EmailValidationClient(apiKey: ProcessInfo.processInfo.environment["EV_API_KEY"] ?? "")
let result = try await client.validate("accepted@sandbox.email-validation.org")  // free test address
print(result.status, result.reason, result.action)  // valid accepted send
```

Create a key under [API keys](https://email-validation.org/app/api-keys/)
([quickstart step 1](https://email-validation.org/docs/quickstart/#key)). The code reads it from the `EV_API_KEY`
environment variable. In the same terminal, run the line for your system, paste the key and press Enter (the key does
not show). In Command Prompt (cmd.exe), run `set /p EV_API_KEY=` instead and paste the key: Command Prompt shows it as
you paste, so run `cls` afterwards to clear the screen.

```bash
# bash or zsh
read -rs EV_API_KEY && export EV_API_KEY
```

```powershell
# Windows PowerShell 5.1 and PowerShell 7 (this window only)
$env:EV_API_KEY = [Net.NetworkCredential]::new('', (Read-Host -AsSecureString)).Password
```

Then run it in the same terminal:
```bash
swift run
```

The first run fetches and builds the SDK. In Xcode, set `EV_API_KEY` under Product > Scheme > Edit Scheme… > Run >
Arguments.

Every result has one of five statuses: `valid`, `invalid`,
`catch_all`, `unknown` or `disposable`; `reason` says why and `action` what to do. Addresses
`<reason>@sandbox.email-validation.org` are free and answer that reason (`Vocabulary.sandboxAddress(.catchAll)`).

Keep the API key on your server: never ship it inside an app. An iOS or macOS app you give to other people calls
your own backend, which holds the key and calls the API. Construct the client once and share it: it is
`Sendable` and safe to use from many tasks.

## Client options

```swift
let client = try EmailValidationClient(
    apiKey: key,
    baseURL: "https://api.email-validation.org",  // default; Vocabulary.euBaseURL for the EU
    timeout: 30,  // seconds per attempt; must be a finite number above 0
    maxRetries: 2,  // retries after 429/503 answers and failed reads; negative counts as 0
    maxRetryWait: 10,  // longest single wait (seconds) the client accepts before giving up
    transport: nil  // default URLSessionTransport()
)
```

- `timeout` bounds each attempt. For JSON calls (`validate`, `credits`, `bulk.get`, …) it is a hard bound on the
  whole attempt: connect, send and read the full answer (`bulk.create(emails:)` gets `min(size, 4 MiB) ÷ 128 KiB/s`
  more, for its list to leave the send buffer). For transfers (`bulk.create(file:…)` and the other upload
  forms, `bulk.results`, `resultsStream`, `download`) it is an idle timeout: they fail only when no byte was sent or
  received for that long, so a 100 MB file on a slow link is not cut while it moves. URLSession reports upload
  progress per block handed to the system, not as bytes leave, so until the answer starts an upload may also be
  silent for `timeout + min(size, 4 MiB) ÷ 128 KiB/s` (at most `timeout` + 32 s) while the send buffer drains.
- Every operation takes `requestTimeout:` (seconds, above 0) to replace `timeout` for that one call, with the same
  JSON / transfer meaning (for `bulk.wait`, for each poll).
- EU data residency (validated and stored in the EU): `baseURL: Vocabulary.euBaseURL` calls
  `https://api-eu.email-validation.org` instead of the default `https://api.email-validation.org`. See
  https://email-validation.org/docs/eu-data-residency/.

```swift
let euClient = try EmailValidationClient(apiKey: key, baseURL: Vocabulary.euBaseURL)
```

The initializer throws `InvalidArgumentError` for an empty key, a key with anything but visible ASCII characters, a base URL that is not
`https://` (plain `http://` only to `localhost`, `127.0.0.1` or `[::1]`), or a timeout that is not a finite number
above 0. `client.configuration` shows
the options; its text forms (`description`, `dump`) never show the key.

## Validate an address

```swift
let result = try await client.validate(
    "accepted@sandbox.email-validation.org",
    ipAddress: "203.0.113.7",  // the IP the person used when they gave you the address (optional)
    timeout: 10,  // seconds the service may spend on the check, 5–15 (default 10)
    fresh: true,  // check again even if it was checked in the last 12 months (default false)
    requestTimeout: 20  // this call's client timeout (default: the client's `timeout`)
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
`processedAt` is when the answer was produced. Keep the client timeout a few seconds above the `timeout` you pass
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

let usage = try await client.usage(from: "2026-12-01", to: "2026-12-20")  // by day (default), in the last 90 days
for day in usage.days ?? [] { print(day.date, day.creditsUsed, day.byStatus.valid) }

let byKey = try await client.usage(from: "2026-12-01", to: "2026-12-20", groupBy: .key)
for key in byKey.keys ?? [] { print(key.name ?? "deleted key", key.last4 ?? "", key.creditsUsed) }

let status = try await client.status()  // no credits used
print(status.status, status.components.api, status.updatedAt)
```

## Bulk jobs

Bulk jobs need a key with the `bulk` scope. Each example below creates exactly one job and follows that job's id: copy
one of them, not several (every `create` is a new job, and a job that starts uses credits).

```swift
// From a list (sent as JSON, up to 100,000 addresses)
var job = try await client.bulk.create(emails: [
    "accepted@sandbox.email-validation.org", "no_mailbox@sandbox.email-validation.org",
])

job = try await client.bulk.wait(job.id, interval: 5, timeout: 3600) { job in
    print(job.status, job.processed)
}
guard job.status == .completed else {
    // failed, cancelled, expired, or `ready` with an errorCode (its start was refused, e.g. insufficient_credits:
    // buy credits, then call start).
    throw MyError.jobDidNotComplete(job.status, job.errorCode)
}

let csv = try await client.bulk.results(job.id)  // whole file in memory
let some = try await client.bulk.results(job.id, filter: [.valid, .catchAll], columns: .emailOnly)

// Large files: stream the bytes…
let download = try await client.bulk.resultsStream(job.id, filter: .all)
for try await chunk in download { fileHandle.write(chunk) }

// …or a byte range (filter .all, or .valid, .invalid or .unknown alone with escapeFormulas false; columns .original)…
let part = try await client.bulk.results(job.id, filter: .all, range: "bytes=1048576-")

// …or straight into a file: a call cut short resumes on the next call, from this job's own partial file.
let size = try await client.bulk.download(job.id, to: URL(fileURLWithPath: "results-\(job.id).csv"))
print(csv.count, some.count, part.count, size)
```

Or from a CSV or plain-text file (up to 100 MB): a file URL, `Data`, `String` or an `InputStream`. Here it is created
with `start: false`, to start by hand; then fetch the results as above:

```swift
var job = try await client.bulk.create(
    fileAt: URL(fileURLWithPath: "list.csv"),
    contentType: .csv,  // or .plainText (one address per line)
    column: "email",  // header name or 1-based index (detected when omitted)
    hasHeader: true,  // detected when omitted
    start: false,  // default true; false: analyzed, then waits in `ready` until you call start
    webhookEndpointId: nil  // a registered endpoint to notify when the job ends
)

// start: false: the job is analyzed first, and a start before it is ready answers 409. Poll until it is ready.
let deadline = Date().addingTimeInterval(600)
while job.status == .analyzing, Date() < deadline {
    try await Task.sleep(nanoseconds: 5_000_000_000)
    job = try await client.bulk.get(job.id)
}
guard job.status == .ready else {
    fatalError("not ready: \(job.status)")  // still analyzing at the deadline, or failed
}

print("\(job.id): \(job.uniqueEmails ?? 0) addresses to check")
```

Stop here and look at the number: nothing has started, and nothing is charged yet. Starting a list of your own spends
credits, at most one for each address counted. To start it, use the id printed above:

```swift
let jobID = "job_3Fv8QpL2xM7nC1rT9kW4yB"  // the id printed above
_ = try await client.bulk.start(jobID)
let job = try await client.bulk.wait(jobID)
print(job.status)
```

From a stream:

```swift
var job = try await client.bulk.create(stream: InputStream(fileAtPath: "list.txt")!, contentType: .plainText)
job = try await client.bulk.wait(job.id)
print(job.status)
```

This is your own list: the job starts by itself and spends credits, at most one for each address.

| Method | Request |
|---|---|
| `bulk.create(emails:…)` / `create(file:…)` / `create(fileAt:…)` / `create(stream:…)` | `POST /v1/bulk` (202) |
| `bulk.get(_:)` | `GET /v1/bulk/{id}` |
| `bulk.start(_:)` | `POST /v1/bulk/{id}/start` (credits are held now) |
| `bulk.cancel(_:)` | `DELETE /v1/bulk/{id}` (unused credits are returned) |
| `bulk.results(_:filter:columns:escapeFormulas:range:)` | `GET /v1/bulk/{id}/results` → `Data` |
| `bulk.resultsStream(…)` | same, as a `ResultsDownload` (an `AsyncSequence` of `Data` chunks) |
| `bulk.download(_:to:filter:columns:escapeFormulas:resume:)` | same, streamed into a file; returns its size |
| `bulk.wait(_:interval:timeout:onProgress:)` | polls `bulk.get` |

- Uploads are sent with their length (never chunked) and held in memory once; a file URL is mapped rather than
  copied when the system allows it, and a stream is read to its end before anything is sent, so a 429/503 retry
  re-sends the same bytes.
- `wait` returns once the job is completed, failed, cancelled or expired, or `ready` with an `errorCode`. The
  interval is at least 1 second (default 5). With `timeout`, it throws a `.connection` error with code `.timeout`
  when the next poll would pass the deadline. A job created with `start: false` is analyzed first and then waits
  in `ready` until you call `start`: call it once the job is `ready` (not while it is still `analyzing`: that answers
  `409`), then `wait`.
- Job ids are checked locally (`job_` followed by 22 letters and digits): a malformed id throws an `.invalidRequest`
  error with status 0 and sends nothing.
- `resultsStream` reads from the network only as fast as you iterate (at most about 1 MB waits in memory). On Linux,
  FoundationNetworking cannot pause a transfer (the SDK's tests check this on Linux), so there the 1 MB limit does not
  hold: the body is read as fast as it arrives and the rest waits in memory until you iterate. `download` reads
  through the same stream, so it behaves the same way: it writes each chunk to the file as soon as it reads it, but on
  Linux nothing caps the memory used when the network delivers faster than the file is written. Each read
  waits at most `timeout` for data, and there is no limit while you process a chunk. A failure while iterating is an
  `EmailValidationError` (`.timeout`, `.connectionError`); cancelling the iterating task throws `.aborted`, and an
  answer cut short of its `Content-Length` throws `.connectionError`. One case URLSession cannot see: the shapes the
  server builds on the fly (several statuses, `.catchAll` or `.disposable` alone, `.emailOnly`, one status with
  formula escaping) arrive chunked, without a length, and a connection cut exactly between two chunks ends like a
  complete answer. The shapes that can resume (filter `.all`, or `.valid`, `.invalid` or `.unknown` alone with
  `escapeFormulas: false`; columns `.original`) always have a length, so for a large file prefer one of them (with
  `download`).
- With `range`, the answer must be a `206` part. Shapes the server cannot serve in parts (several statuses,
  `.catchAll` or `.disposable` alone, `.emailOnly`, one status with formula escaping) are answered with the whole file; the SDK then throws an
  `.invalidRequest` error (and closes the answer unread) instead of returning it, so joined parts never duplicate data.
- `download(_:to:…)` streams into a partial file beside the path given as `to:`, `<name>.<job id>.<shape>.part` (for
  `results.csv`: `results.csv.job_7Hq2LmX9cV4bN8tR1zK6wD.all-original-escaped.part`; the shape is
  `<filter>-<columns>-<escaping>`), and moves it onto that path once complete. A file already at that
  path is replaced only then; if the call fails or is cancelled, it stays exactly as it was. That file is
  never read or continued, so the same path can be reused across jobs, and a second call after a success downloads
  the file again. With `resume` (default) a call continues this job's own partial file of the same shape: it asks
  for the missing bytes (`Range: bytes=<size>-`) and appends them, a complete one is just moved (the answer is `416`
  with `Content-Range: bytes */<size>`), and a whole-file answer is written from the start. Only filter `.all` (or
  `.valid`, `.invalid` or `.unknown` alone with `escapeFormulas: false`) with columns `.original` can resume; other shapes download from the
  start and delete their partial file if the call fails. `resume: false` starts the partial file over. A `206` answer
  that does not continue the partial file throws an `EmailValidationError` (status 206, code `.unexpectedResponse`) and
  leaves both files as they were; call again with `resume: false` to start over. Run one download per path
  at a time. A symbolic link at that path is followed (its target is replaced), and the file keeps its
  permissions. A directory or other non-file at that path is refused before any request. The partial file is
  readable only by you (mode `0600`; so is a new file at that path), only your own partial file with no other name
  (hard link) is continued, and a symbolic link or other non-file at its name throws a `CocoaError` before any
  request. Leftover `*.part`
  files of other jobs or options beside that path can be deleted.
- On Windows, `download` never continues a partial file. Each call writes a new file of its own beside the path
  given as `to:` (`<UUID>.<name>.<job id>.<shape>.part`) and deletes it if the call fails, so a download cut short
  starts from byte 0 and `resume` changes nothing. A symbolic link at that path throws a `CocoaError` before any
  request, and the finished file gets the folder's permissions, also when it replaces one. Close a file that is open in
  another program first: Windows does not let it be replaced. The longer name counts for the length that Windows allows
  for a path.
- A `filter` with a status this SDK does not know, or an empty list, throws `InvalidArgumentError` before sending.
- The CSV is returned unchanged; the SDK never decodes it. Check `job.status` before downloading.

## Handle errors

Every failure of an API call, including one while you iterate a `resultsStream`, is an `EmailValidationError`.
Branch on `kind` or `code`, never on `message`.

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
| `.general` (`EmailValidationError`) | a 2xx answer that is not JSON, a `download` part that does not continue its partial file (`unexpected_response`) |

Every error has `status` (0 when no answer arrived), `code` (one of the 15 API codes in `ErrorCode.apiCodes`, or
`connection_error`, `timeout`, `unexpected_response`, `aborted`), `message`, `requestId` (quote it to support),
`retryAfter` (seconds, from `Retry-After`) and `underlyingError`. An answer without our error envelope (or with an
unknown code) has code `unexpected_response`. The error's text shows kind, status, code and request id; it never
contains the API key, the request body or the checked address.

Invalid arguments the type system cannot catch (client options, `requestTimeout`, a results filter with an unknown
status) throw `InvalidArgumentError` instead, before any request.

## Retries, timeouts and cancellation

- The API's 429 and 503 answers are never charged, so they are retried for every method (POST included), up to
  `maxRetries` times, waiting `Retry-After` seconds (digits or an HTTP date) or, without it, an exponential backoff with
  jitter (0.25–0.5 s, 0.5–1 s, 1–2 s, … capped at 4–8 s). If the wait would be longer than `maxRetryWait`, the error is
  thrown at once. `key_daily_cap` (429) is never retried: it resets the next day.
- A `429` or `503` of something in between (a proxy, a gateway) does not say whether the API got the request: after it
  only a read, and a list with its `Idempotency-Key`, are sent again. A check sent twice could be charged twice.
  Starting a list again yourself is safe: a list that has begun is returned as it is and charged once, so do not cancel
  it because of such an answer.
- Results are taken only from an answer that says `text/csv`. A web page in its place (a company proxy, the sign-in page
  of a hotel network) is an error that names the status and the type, and an older results file stays as it was. If you
  put an HTTP client of your own into the SDK, it has to pass the answer's `Content-Type` on: without it, results are
  refused.
- Network failures and timeouts are retried only for reads (GET) and `bulk.create`. A `validate`, a bulk start or cancel
  that reached the service may already have been charged or applied, so it is never sent again, by the SDK or by the
  HTTP stack underneath (tested against a server that reads the request and drops the connection).
- Nothing else is retried (400–428, 500, 502, 504, …). A results stream or download is not retried once a byte
  reached you; `download` resumes its partial file on the next call.
- `bulk.create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list whose answer was lost is
  sent again and still makes one job, charged once. That key is random and ends with the call. **If your program may
  run twice** (a cron job, a queue, a restart), pass your own `idempotencyKey:`, the same for the same list, such as
  the SHA-256 of the file: within 24 hours the API answers with the first job, also when that one failed or was
  canceled. The API does not compare the content: another list of the same size under the same key gets the first job.
  The same key with another size, type or option is a `.conflict` error. A conflict with a `Retry-After` means the
  first upload is still being stored: look for its job before you send the list without that key.
- A `bulk.create` that still ends in a `.connection` error (code `.timeout` or `.connectionError`), or is cancelled
  (code `.aborted`), may still have created the job: the service can receive the whole list after the SDK stopped
  waiting, and unless you passed `start: false` that job may have started and charged its eligible checks. Call it again
  with the same key of your own. Without one, before you upload the list again, look for the job under **Bulk lists** in
  the dashboard (jobs created through the API are listed there too, as "Untitled list" with their upload time). A
  webhook cannot tell you: a job created through the API sends `bulk.completed` / `bulk.failed` only to the endpoint you
  passed as `webhookEndpointId:`, and only when the job ends.
- `timeout` bounds each attempt: the whole attempt for JSON calls, an idle timeout for transfers (see Client
  options). `requestTimeout:` replaces it for one call. The client enforces both itself, so a custom transport that
  ignores them cannot hang a call.
- Cancellation: cancel the calling `Task`. A request, a retry wait, a `bulk.wait` poll or a read of a results stream
  stops at once and throws `EmailValidationError` with kind `.connection`, code `.aborted` and `isCancellation ==
  true` (the `underlyingError` is the `CancellationError`). Nothing is retried after a cancellation.

```swift
let task = Task { try await client.bulk.wait(job.id, requestTimeout: 10) }
task.cancel()  // the wait throws .aborted
```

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
    print(error.reason)  // answer 400
}
```

- `payload` is `Data` or `String`; `headers` is `[String: String]` or `[String: [String]]` (names in any case;
  several values are joined with a space, and signatures joined with `, ` still verify). `tolerance` (default 300 s,
  `Vocabulary.defaultWebhookTolerance`) and `now` are optional.
- Checks, in order: the `webhook-id`, `webhook-timestamp` and `webhook-signature` headers are present; the
  timestamp is 1–12 digits and within the tolerance; the secret is `whsec_` + strict base64; one `v1` signature
  matches (compared in constant time); the body is a JSON object (any object is an event, so new fields and types
  still arrive). Each failure has its own `WebhookVerificationError.Reason` (`missingHeaders`, `invalidTimestamp`,
  `timestampOutOfTolerance`, `missingSecret`, `invalidSecret`, `noMatchingSignature`, `invalidBody`).
- Deduplicate on the `webhook-id` header: retries reuse it. Answer with a 2xx quickly and do the work afterwards.
- `webhook.test` events come from "Send test" in the dashboard.
- `signWebhook(msgId:timestamp:payload:secret:)` builds a `webhook-signature` value to test your endpoint locally.

## Constants

`Vocabulary` holds the API's lists and helpers: `statuses`, `reasons`, `reasonsByStatus`, `reasonInfo` (status and
action of every reason), `actions`, `smtpProviders`, `bulkJobStatuses`, `terminalBulkJobStatuses`,
`bulkJobErrorCodes`, `errorCodes`, `clientErrorCodes`, `webhookEvents`, `defaultBaseURL`, `euBaseURL`, `sandboxDomain`,
`defaultWebhookTolerance`, `isStatus(_:)`, `isReason(_:)` and `sandboxAddress(_:)`. Each vocabulary type also has
`known` (and `Reason.status` / `Reason.action`). `EmailValidationClient.sdkVersion` is `1.2.2`; the client sends
`User-Agent: email-validation-swift/1.2.2`.

## Bring your own HTTP client

The client talks to a small protocol, `HTTPTransport`: `send(_ request: HTTPRequest) async throws -> HTTPResponse`
and optionally `stream(_:)` for downloads (without it, `results`, `resultsStream` and `download` are served from
`send`, so `timeout` then bounds the whole download). The default, `URLSessionTransport`, owns its `URLSession`,
refuses redirects, stores no cookies and caches nothing; pass `URLSessionTransport(configuration:)` to set a proxy or
other connection options. On Linux and Windows, make such a transport once and keep it: its sessions and their
connections stay until the program ends, because Foundation on Linux can abort the program when a session is released.

A custom transport must not follow redirects, should use `request.timeout` as an idle timeout and `request.deadline`
(set for JSON calls, nil for transfers) as a bound on the whole call (throw `TransportError(.timeout)`), throw
`TransportError(.connection)` when no answer arrived, never re-send a request by itself, and let the task's
cancellation surface. The client bounds every attempt and every download read itself as well, so a transport that
ignores its timeouts cannot hang a call. It cannot see the progress of a custom transport's upload, so it bounds a file
upload sent through one by `timeout + size ÷ 128 KiB/s` plus `timeout` for the answer (100 MB: about 13.5 minutes);
the built-in transport keeps its own idle timer instead. Tests can pass a stub transport and never touch the network.

A transport of your own must also keep three rules, or a validation or a bulk list can be charged twice, or a call
can get another call's answer:

- Never send a request again by itself: no retrying library or proxy. The SDK's retry rules decide what may be sent
  again; a validation, bulk upload, start or cancel that reached the service may already have been charged or applied.
- Send every request other than `GET` on a fresh connection that is never reused, so no HTTP stack sends it a second
  time when a kept-alive connection dies before the answer.
- Close a connection whose answer was not read to the end (after an error, a timeout or a cancellation) instead of
  reusing it, or the next call can read the abandoned call's late answer: the result of another address.

## Privacy

- The API key travels only in the `Authorization` header: never in a URL, a log line, an error, or the text and
  mirror forms (`description`, `dump`) of the client, its configuration or an `HTTPRequest` (which also hides the
  body, where the checked address is).
- The SDK writes nothing to stdout or stderr and has no telemetry.

## Licence

MIT, see `LICENSE`.
