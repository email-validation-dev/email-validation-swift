# Changelog

All notable changes to the Swift SDK. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the SDK uses [Semantic Versioning](https://semver.org/): a new vocabulary value, option or operation is a minor
release; a removed or renamed public symbol is a major one. The SDK targets API v1 (`/v1/…`).

## [1.2.3] - 2026-12-31

### Security

- Security fixes. Please update to 1.2.3.

## [1.2.2] - 2026-12-29

### Fixed

- On Linux, a program could abort with "Object of class _MultiHandle deallocated with non-zero retain count 2" after
  `bulk.download`, `bulk.results` or `bulk.resultsStream` over HTTPS, or after a client was released. The cause is in
  Foundation for Linux: it can abort when a `URLSession` that had an HTTPS connection is released. The SDK no longer
  releases a session there: a download uses the client's own session, and the sessions of a released client serve the
  next one. The same code runs on Windows, where this was not tested. Nothing changes on Apple platforms.

## [1.2.1] - 2026-12-28

### Fixed

- The build on Windows stopped at names that Windows does not have, such as `uid_t`. The SDK no longer uses them there.
  It was built with Swift 6.4.4 on Windows Server 2025, and downloads to a file were tried there; the rest of the test
  suite has not run on Windows (its tests use socket calls of macOS and Linux). Nothing changes on macOS, iOS, tvOS,
  watchOS and Linux.
- On Windows, `bulk.download` never continues a partial file: each call writes a new file of its own and deletes it if the
  call fails, so a download cut short starts from byte 0. A symbolic link at the path is refused, and the finished file
  gets the folder's permissions.

## [1.2.0] - 2026-12-23

### Added

- The reason `unspecified` (`Reason.unspecified`): an `invalid` address whose exact cause is not known. Its action is
  `remove`, as for every other `invalid`.
- `bulk.create` (every form) sends an `Idempotency-Key`, the same on every attempt of one call, so a list sent again
  after a lost answer makes one job and is charged once. It is now retried after a network failure or a timeout, and
  after a `409` with `Retry-After` (the first upload is still being stored). `idempotencyKey:` sets your own key, for a
  program that may run twice.

### Fixed

- Security fixes. Please update to 1.2.0.
- `validate`, `bulk.start` and `bulk.cancel` are sent again after a `429` or `503` only when the answer is the API's
  own. The error page of a proxy or gateway in between does not say whether the API got the request, and a check sent
  twice is charged twice: the call now ends with the error. Reads, and `bulk.create` with its key, are sent again as
  before.
- Results are taken only from an answer that says `text/csv`. When something in between answers with a web page (a
  company proxy, the sign-in page of a hotel network), the call ends with an error that names the status and the type.
  Before, that page was handed over as the results, and a download replaced an older file with it. If you put an HTTP
  client of your own into the SDK, it has to pass the answer's `Content-Type` on: without it, results are refused.

## [1.1.1] - not released separately (included in 1.2.0)

Bug fixes, and one stricter check: the base URL must be `https://` (plain `http://` only to `localhost`, `127.0.0.1` or
`[::1]`) and must name a host, so a mistyped one fails when the client is created.

### Changed

- `baseURL` must be an `https://` URL; plain `http://` is accepted only for `localhost`, `127.0.0.1` and `[::1]` (local
  testing). Any other `http://` base URL is now refused when the client is created.
- Docs: the README and the initializer's documentation state the base URL rule above (`https://`; plain `http://` only
  to `localhost`, `127.0.0.1` or `[::1]`).
- Docs: the README and the doc comment give the validate `timeout:` as 5 to 15 seconds with a service default of 10
  (since 2026-11-10); the 1.1.0 README still said 15. Nothing changes in the code: the SDK sends no `timeout` unless you
  pass one.
- Docs: a `bulk.create` that ends in a `.timeout` or `.connectionError`, or is cancelled (code `.aborted`), may still
  have created the job (and, unless `start` was off, charged it). The README says to look for it under **Bulk lists** in
  the dashboard before uploading the list again. A webhook reaches only the job's own `webhookEndpointId:` endpoint, and
  only when the job ends.
- Docs: the README and the transport's documentation say that on Linux a `resultsStream` body is read as fast as it
  arrives (FoundationNetworking cannot pause a transfer), so the about 1 MB limit does not hold there and the rest
  waits in memory until you iterate. `download` reads through the same stream and behaves the same way. The SDK's
  tests now all run on Linux too.
- Docs: "Bring your own HTTP client" lists what a transport of your own must do: never resend, send every request other
  than GET on a fresh connection, and close a connection whose answer was not read to the end.
- A list of addresses may take up to 32 seconds longer than `timeout`.
- `bulk.download` writes a `.part` file beside the path and moves it onto the path when complete. A second call
  downloads again.

### Fixed

- Reliability fixes for list runs. Please update.
- Fixes for list downloads. Please update to 1.2.0.
- Docs: the 1.1.0 README said that there is no idempotency header. That was wrong: the API takes an `Idempotency-Key`
  for a list.
- Builds outside Apple platforms no longer depend on another file's import: `Bulk.swift`, which uses `URLError`, now
  imports FoundationNetworking itself where it exists (Linux, Windows), like the transport does. The README and the
  docs page say the SDK is tested on macOS and Linux, and not on Windows.
- A `baseURL` that names no host is now refused with `InvalidArgumentError` when the client is created, instead of
  creating a client whose every call fails. That covers `https:///v1` (`v1` is a path, not a host; `https://` and
  `https:///` were already refused). It also covers an authority with only a user info, a port or empty brackets
  (`https://user@/v1`, `https://:8443`, `https://[]`), `https://[::]`, a host of only dots, a bad percent escape, and a
  percent-encoded dot or space. A host with an ASCII space or control character is refused the same way, so a base URL
  read from an env file with a trailing newline now fails at construction.
- A file upload that cannot connect (before its first body byte is sent) now times out after `timeout`. It could take
  `timeout` plus the drain allowance.
- On Linux, `URLSessionTransport` rounds `URLRequest.timeoutInterval` up to whole seconds. FoundationNetworking keeps
  only the whole seconds of it, so its own timer could cut a call before the client's deadline: a large
  `bulk.create(emails:)` whose deadline was 1.6 s ended with `.timeout` after 1 s. The client's deadline still bounds
  the call exactly.

### Security

- Security fixes. Please update to 1.2.0.

## [1.1.0] - 2026-11-06

One behaviour for retries, timeouts, errors, bulk transfers and webhooks across the official SDKs.

Source compatible with 1.0.0 except one narrow case of the iterator type (see Changed): every 1.0.0 signature is
unchanged and the new parameters come as separate overloads (`SourceCompatibilityTests.swift` compiles 1.0.0 caller
code: unapplied references such as `client.credits` or `client.bulk.start`, protocols that mirror the methods, the
1.0.0 iterator type named explicitly).

### Added
- `requestTimeout:` on every operation (for `bulk.wait`, on each poll): replaces the client `timeout` for that call;
  0, negative or non-finite values throw `InvalidArgumentError` before sending. Each is an overload next to the 1.0.0
  method (which forwards to it with `nil`), marked `@_disfavoredOverload` so a reference without arguments still
  picks the 1.0.0 form.
- `bulk.download(_:to:filter:columns:escapeFormulas:resume:requestTimeout:)`: streams the results into a file and
  resumes a partial file with a byte range (a complete file is left as is).
- `bulk.create(stream:…)`: upload from an `InputStream` (read to its end once, sent with its length).
- `HTTPRequest.deadline`: the bound on the whole attempt (JSON calls); nil for transfers. A new initializer takes it;
  the 1.0.0 initializer stays and sets it to nil.

### Changed
- `ResultsDownload.Iterator`, its own iterator type, now `ResultsDownload.AsyncIterator` and what `for try await`
  uses: it is what lets a loop whose task is cancelled throw `.aborted` (a stream iterator ends without an error when
  its task was cancelled before a read). `makeAsyncIterator()` returning the 1.0.0 type,
  `AsyncThrowingStream<Data, any Error>.Iterator`, stays as an overload, so code that names that type still compiles
  (with it, such a loop can still end early without an error, as in 1.0.0). The one form that no longer compiles is
  code that treats `ResultsDownload.AsyncIterator`, or a variable inferred from `makeAsyncIterator()`, as an
  `AsyncThrowingStream<Data, any Error>.Iterator` (for example passing it to a function that takes one): annotate the
  variable with that type, or take `ResultsDownload.Iterator`.

### Fixed
- Reliability fixes for list runs. Please update.
- Cancelling the task that iterates a `resultsStream` ended the loop as if the file were complete; it now throws
  `.aborted`. Every failure while iterating is an `EmailValidationError` (`.timeout`, `.connectionError`,
  `.aborted`), never a raw `TransportError`, `URLError` or `CancellationError`.
- The client now bounds every attempt itself (`deadline` for JSON calls, `timeout` up to the head of a download and
  for each read of it, and `timeout + size ÷ 128 KiB/s` plus `timeout` for a file upload through a custom transport,
  whose progress it cannot see), so a custom transport that ignores its timeouts cannot hang a call. `results` now
  reads through the transport's `stream` for this (a transport with only `send` serves it in one piece, so `timeout`
  bounds that whole download, as it did in 1.0.0).
- Transfers (file uploads, `results`, `resultsStream`) had a hard 30 s bound on the whole attempt and were cut while
  still moving; `timeout` is now an idle timeout for them, kept by the transport from upload and download progress
  (`URLRequest.timeoutInterval` does not see upload progress). A fix, not a break. URLSession reports
  upload progress per block handed to the system (about 1 MB), so until the answer's head an upload may also be
  silent for `timeout + min(size, 4 MiB) ÷ 128 KiB/s` while the send buffer drains (the drain allowance);
  without it, an upload that was still moving could be cut at its end, after the server had the whole file.
- A results stream's idle timer runs only while a read waits for data, never while the caller is busy with a chunk.
- `results(range:)` answered with the whole file is refused at the head, without reading the body (it read up to the
  whole file first).
- `resultsStream` buffered the whole body without bound and read it byte by byte; it now reads only as fast as it is
  consumed (about 1 MB at most in memory) and pauses the transfer, without timing out, while the caller is busy. It
  is no longer compiled out on Linux (Linux builds are not tested yet).
- `timeout: .infinity` is refused like 0 and negative values.
- `verifyWebhook` refuses a signed body that is JSON but not an object (`invalidBody`), and verifies signatures
  joined with `, ` or several spaces (a stack that joins repeated header lines).
- A file URL upload is mapped rather than copied into memory when the system allows it.

### Known limitation
- URLSession cannot tell a chunked answer cut exactly between two chunks from a complete one. The results shapes the
  server builds on the fly (several statuses, `.emailOnly`, one status with formula escaping) are sent chunked, so
  such a cut ends `results`, a stream or `download` without an error. The resumable shapes are sent with their length,
  where a cut always throws.

### Security

- Security fixes. Please update to 1.1.0 or later.

## [1.0.1] - not released separately (included in 1.1.0)

### Fixed
- `verifyWebhook(payload: String, headers: [String: [String]], secret:tolerance:now:)`: a text body with multi-value
  headers, the one combination of the four the docs promise that did not compile. A fix, so a patch release.
  It is `@_disfavoredOverload`, so every call that compiled on 1.0.0 still compiles and picks the same overload.

## [1.0.0] - 2026-11-05

First version, at parity with the JavaScript and Python SDKs.

### Added
- `EmailValidationClient` (`async throws`, `Sendable`, Swift 6 strict concurrency): `validate`, `credits`, `usage`,
  `status`, and `bulk.create` (list, `Data`, `String` or file URL), `get`, `start`, `cancel`, `results`,
  `resultsStream` (an `AsyncSequence` of byte chunks) and `wait`.
- Retries of 429/503 answers for every method (honouring `Retry-After`, never for `key_daily_cap`) and of network
  failures for GET only, with exponential backoff and jitter; per-attempt timeout; task cancellation (`aborted`).
- `EmailValidationError` with `kind`, `status`, `code`, `message`, `requestId`, `retryAfter`; `InvalidArgumentError`
  for refused options.
- Typed `Codable` models that re-encode to the API's JSON, and open string types for every vocabulary so values
  added to the API later still decode.
- Webhook verification and signing (Standard Webhooks) with `WebhookVerificationError` reasons.
- `Vocabulary` constants, `sandboxAddress(_:)`, `HTTPTransport` seam with the default `URLSessionTransport`
  (no redirects, no cookies, no cache).
