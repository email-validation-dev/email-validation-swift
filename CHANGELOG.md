# Changelog

All notable changes to the Swift SDK. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the SDK uses [Semantic Versioning](https://semver.org/): a new vocabulary value, option or operation is a minor
release; a removed or renamed public symbol is a major one. The SDK targets API v1 (`/v1/…`).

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
- `URLSessionTransport` runs every request through its delegate, so a redirect is refused on every platform (tested
  against a real local socket: the 3xx is returned and its target sees no request).
- On Linux, requests other than GET go on a fresh connection (`Connection: close`, a session of their own), so
  libcurl cannot re-send a check on a dead reused connection (written for Linux, not tested there yet). On Apple
  platforms a local dead-socket test proves URLSession sends a `POST /v1/validate`, `bulk.start` and `bulk.cancel`
  once.
- `timeout: .infinity` is refused like 0 and negative values.
- `verifyWebhook` refuses a signed body that is JSON but not an object (`invalidBody`), and verifies signatures
  joined with `, ` or several spaces (a stack that joins repeated header lines).
- A file URL upload is mapped rather than copied into memory when the system allows it.

### Known limitation
- URLSession cannot tell a chunked answer cut exactly between two chunks from a complete one. The results shapes the
  server builds on the fly (several statuses, `.emailOnly`, one status with formula escaping) are sent chunked, so
  such a cut ends `results`, a stream or `download` without an error. The resumable shapes are sent with their length,
  where a cut always throws.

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
