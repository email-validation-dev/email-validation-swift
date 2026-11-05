# Changelog

All notable changes to the Swift SDK. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the SDK uses [Semantic Versioning](https://semver.org/): a new vocabulary value, option or operation is a minor
release; a removed or renamed public symbol is a major one. The SDK targets API v1 (`/v1/…`).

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
