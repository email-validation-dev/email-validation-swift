import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The email column of an uploaded file: a 1-based index (1–512) or a header name. Detected when omitted.
public enum BulkColumn: Sendable, Hashable, ExpressibleByIntegerLiteral, ExpressibleByStringLiteral {
    case index(Int)
    case name(String)

    public init(integerLiteral value: Int) { self = .index(value) }
    public init(stringLiteral value: String) { self = .name(value) }

    var queryValue: String {
        switch self {
        case .index(let index): return String(index)
        case .name(let name): return name
        }
    }
}

/// Format of an uploaded file.
public enum BulkFileType: String, Sendable, Hashable {
    /// `text/csv` (default).
    case csv = "text/csv"
    /// `text/plain`: one address per line.
    case plainText = "text/plain"
}

/// Columns of the results file.
public enum ResultColumns: String, Sendable, Hashable {
    /// Every column of your file plus ours (default).
    case original
    /// Only the address and our columns.
    case emailOnly = "email_only"
}

/// Which rows of the results file to download: `.all` (default), one status, or several statuses.
public struct ResultsFilter: Sendable, Hashable, ExpressibleByArrayLiteral {
    /// Nil means all rows.
    public let statuses: [Status]?

    private init(statuses: [Status]?) { self.statuses = statuses }
    public init(arrayLiteral elements: Status...) { self.init(statuses: elements) }

    public static let all = ResultsFilter(statuses: nil)
    public static let valid = ResultsFilter(statuses: [.valid])
    public static let invalid = ResultsFilter(statuses: [.invalid])
    public static let catchAll = ResultsFilter(statuses: [.catchAll])
    public static let unknown = ResultsFilter(statuses: [.unknown])
    public static let disposable = ResultsFilter(statuses: [.disposable])
    public static func status(_ status: Status) -> ResultsFilter { ResultsFilter(statuses: [status]) }
    public static func statuses(_ statuses: [Status]) -> ResultsFilter { ResultsFilter(statuses: statuses) }

    func queryValue() throws -> String {
        guard let statuses else { return "all" }
        guard !statuses.isEmpty, statuses.allSatisfy({ Status.known.contains($0) }) else {
            throw InvalidArgumentError(
                "`filter` must be .all or statuses among valid, invalid, catch_all, unknown and disposable.")
        }
        return statuses.map(\.rawValue).joined(separator: ",")
    }
}

/// A results download as a stream of byte chunks. Iterate it once; call `cancel()` to stop early.
///
/// Each read waits at most the call's `timeout` for data (no limit while you process a chunk). Every failure while
/// iterating is an `EmailValidationError` of kind `.connection`: code `.timeout`, `.connectionError`, or `.aborted`
/// when the iterating task is cancelled. A download cut short of its `Content-Length` throws; one exception is a
/// chunked answer (the shapes the server builds on the fly) cut exactly between two chunks, which URLSession reports as
/// complete.
public struct ResultsDownload: AsyncSequence, Sendable {
    public typealias Element = Data
    /// Since 1.1.0 (in 1.0.0 it was `AsyncThrowingStream<Data, any Error>.Iterator`).
    public typealias AsyncIterator = Iterator

    let response: HTTPStreamingResponse
    let reader: ChunkReader

    init(response: HTTPStreamingResponse, idleTimeout: TimeInterval, key: String) {
        self.response = response
        reader = ChunkReader(response, idleTimeout: idleTimeout, key: key)
    }

    /// HTTP status: 200 for the whole file, 206 for a range.
    public var status: Int { response.status }
    /// The `Content-Range` header of a 206 answer.
    public var contentRange: String? { response.header("content-range") }

    public func makeAsyncIterator() -> Iterator { Iterator(reader: reader) }

    /// The 1.0.0 iterator type, kept for code that names it. Prefer `Iterator` (what `for try await` uses): a stream
    /// iterator ends without an error when its task was already cancelled before a read, so with this one such a
    /// loop can end early as if the file were complete. A cancellation during a read, and every failure, still throw.
    @_disfavoredOverload
    public func makeAsyncIterator() -> AsyncThrowingStream<Data, any Error>.Iterator {
        let reader = self.reader
        return AsyncThrowingStream<Data, any Error>(unfolding: { try await reader.next() }).makeAsyncIterator()
    }

    /// Stops the download and releases the connection.
    public func cancel() { reader.stop() }

    /// Reads the rest of the body.
    public func collect() async throws -> Data {
        var data = Data()
        while let chunk = try await reader.next() { data.append(chunk) }
        return data
    }

    /// Yields the body's chunks; throws `EmailValidationError` (kind `.connection`) when the download fails or the
    /// iterating task is cancelled.
    public struct Iterator: AsyncIteratorProtocol {
        let reader: ChunkReader
        public mutating func next() async throws -> Data? { try await reader.next() }
    }
}

/// Reads a streamed body one chunk at a time, bounding each read by the idle timeout and mapping every failure into
/// the error family. It reads through an unstructured task so a transport whose body ignores cancellation cannot hang
/// the caller.
final class ChunkReader: @unchecked Sendable {
    private let lock = NSLock()
    private var iterator: AsyncThrowingStream<Data, any Error>.Iterator
    private let cancelTransfer: @Sendable () -> Void
    private let idleTimeout: TimeInterval
    private let key: String
    private var ended = false

    init(_ response: HTTPStreamingResponse, idleTimeout: TimeInterval, key: String) {
        iterator = response.body.makeAsyncIterator()
        cancelTransfer = response.cancel
        self.idleTimeout = idleTimeout
        self.key = key
    }

    /// Stops the transfer; later reads return nil.
    func stop() {
        lock.sync { ended = true }
        cancelTransfer()
    }

    func next() async throws -> Data? {
        do {
            return try await read()
        } catch {
            throw Self.familyError(error, key: key)
        }
    }

    /// `next()` with the raw error (`TransportError`, `CancellationError`, …), for a read inside the retry loop.
    func read() async throws -> Data? {
        if lock.sync({ ended }) { return nil }
        do {
            while true {
                if Task.isCancelled { throw CancellationError() }
                let chunk = try await withDeadline(idleTimeout) { [self] in try await pull() }
                guard let chunk else {
                    // A stream ended by the task's cancellation is not a complete file.
                    if Task.isCancelled { throw CancellationError() }
                    lock.sync { ended = true }
                    return nil
                }
                if !chunk.isEmpty { return chunk }
            }
        } catch {
            stop()
            throw error
        }
    }

    /// One read of the transport's stream. Only one runs at a time: `next()` awaits it, and after a timeout or a
    /// cancellation the reader has ended and never reads again.
    private func pull() async throws -> Data? {
        try await iterator.next()
    }

    static func familyError(_ error: any Error, key: String) -> EmailValidationError {
        if let error = error as? EmailValidationError { return error }
        let cause = transportError(error, key)
        if error is CancellationError || Task.isCancelled { return Core.aborted(cause) }
        let timedOut =
            (error as? TransportError)?.kind == .timeout || (error as? URLError)?.code == .timedOut
        if timedOut {
            return EmailValidationError(
                kind: .connection, status: 0, code: .timeout, message: Messages.timeout, underlyingError: cause)
        }
        return EmailValidationError(
            kind: .connection, status: 0, code: .connectionError, message: Messages.connection, underlyingError: cause)
    }
}

/// Bulk jobs: `client.bulk.create(…)`, `get`, `start`, `cancel`, `results`, `resultsStream`, `download`, `wait`. Needs
/// a key with the `bulk` scope. Since 1.1.0 every method also takes `requestTimeout:` (seconds, above 0; nil keeps the
/// client's) to replace the client `timeout` for that call (for `wait`, for each poll); the 1.0.0 forms without it
/// stay as they were.
public struct BulkJobs: Sendable {
    let core: Core

    /// Creates a job from a list of addresses (sent as JSON, up to 100,000 addresses / 4 MB). Every form of `create`
    /// sends an `Idempotency-Key`, the same on every attempt of the call, so a list sent again after a lost answer
    /// makes no second job; `idempotencyKey:` sets your own.
    ///
    /// - Parameters:
    ///   - emails: the addresses.
    ///   - start: start right after analysis (default true). With `false` the job waits in `ready` until you call
    ///     `start(_:)`.
    ///   - webhookEndpointId: a registered webhook endpoint to notify when the job ends.
    public func create(
        emails: [String],
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil
    ) async throws -> BulkJob {
        try await create(
            emails: emails, column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId,
            idempotencyKey: nil)
    }

    @_disfavoredOverload
    public func create(
        emails: [String],
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> BulkJob {
        try await create(
            emails: emails, column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId,
            idempotencyKey: nil, requestTimeout: requestTimeout)
    }

    /// `create(emails:)` with your own `Idempotency-Key`. Since 1.2.0.
    ///
    /// - Parameter idempotencyKey: 1 to 255 visible ASCII characters without spaces. Use the same key for the same
    ///   list, such as the SHA-256 of it, and a second run of your program gets the first job instead of a second one.
    ///   nil, as in the forms without it, sends a new random key, which protects only this call's own retries.
    public func create(
        emails: [String],
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        idempotencyKey: String?,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BulkJob {
        let query = Self.createQuery(
            column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId)
        let json = try Core.encode(["emails": emails])
        return try await core.json(
            Call(
                method: "POST", path: "/v1/bulk", query: query, json: json,
                headers: [Call.idempotencyKey: try Self.listKey(idempotencyKey)],
                timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Creates a job from a CSV file or a plain-text file with one address per line (up to 100 MB). The file is sent
    /// as the raw body with its length. The upload is a transfer: `timeout` is an idle timeout, so a large file on a
    /// slow link is not cut while it uploads.
    ///
    /// - Parameters:
    ///   - column: the email column (1-based index or header name; detected when omitted).
    ///   - hasHeader: whether the first row is a header (detected when omitted).
    public func create(
        file: Data,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil
    ) async throws -> BulkJob {
        try await create(
            file: file, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, requestTimeout: nil)
    }

    @_disfavoredOverload
    public func create(
        file: Data,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> BulkJob {
        try await create(
            file: file, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: nil, requestTimeout: requestTimeout)
    }

    /// `create(file:)` with your own `idempotencyKey` (see `create(emails:)`), such as the SHA-256 of the file. Since
    /// 1.2.0.
    public func create(
        file: Data,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        idempotencyKey: String?,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BulkJob {
        let query = Self.createQuery(
            column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId)
        return try await core.json(
            Call(
                method: "POST", path: "/v1/bulk", query: query, body: file, contentType: contentType.rawValue,
                headers: [Call.idempotencyKey: try Self.listKey(idempotencyKey)],
                timeout: try Core.checkRequestTimeout(requestTimeout), transfer: true))
    }

    /// Creates a job from file contents given as text (sent as UTF-8).
    public func create(
        file: String,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil
    ) async throws -> BulkJob {
        try await create(
            file: file, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, requestTimeout: nil)
    }

    @_disfavoredOverload
    public func create(
        file: String,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> BulkJob {
        try await create(
            file: file, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: nil, requestTimeout: requestTimeout)
    }

    /// `create(file:)` of text with your own `idempotencyKey` (see `create(emails:)`). Since 1.2.0.
    public func create(
        file: String,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        idempotencyKey: String?,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BulkJob {
        try await create(
            file: Data(file.utf8), contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: idempotencyKey, requestTimeout: requestTimeout)
    }

    /// Creates a job from a local file (mapped or read into memory once, so it is sent with its length and the same
    /// bytes can be re-sent on a retry).
    public func create(
        fileAt url: URL,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil
    ) async throws -> BulkJob {
        try await create(
            fileAt: url, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, requestTimeout: nil)
    }

    @_disfavoredOverload
    public func create(
        fileAt url: URL,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> BulkJob {
        try await create(
            fileAt: url, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: nil, requestTimeout: requestTimeout)
    }

    /// `create(fileAt:)` with your own `idempotencyKey` (see `create(emails:)`). Since 1.2.0.
    public func create(
        fileAt url: URL,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        idempotencyKey: String?,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BulkJob {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try await create(
            file: data, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: idempotencyKey, requestTimeout: requestTimeout)
    }

    /// Creates a job from a stream of file contents. The stream is read to its end once (in 64 KB pieces) before
    /// anything is sent, so the upload has a length and can be re-sent on a retry. A read error of the stream throws
    /// it before any request. Since 1.1.0.
    public func create(
        stream: InputStream,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BulkJob {
        try await create(
            stream: stream, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: nil, requestTimeout: requestTimeout)
    }

    /// `create(stream:)` with your own `idempotencyKey` (see `create(emails:)`). Since 1.2.0.
    public func create(
        stream: InputStream,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil,
        idempotencyKey: String?,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BulkJob {
        let data = try Self.readAll(stream)
        return try await create(
            file: data, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, idempotencyKey: idempotencyKey, requestTimeout: requestTimeout)
    }

    /// The job's current state.
    public func get(_ jobId: String) async throws -> BulkJob { try await get(jobId, requestTimeout: nil) }

    @_disfavoredOverload
    public func get(_ jobId: String, requestTimeout: TimeInterval?) async throws -> BulkJob {
        try await core.json(
            Call(
                method: "GET", path: "/v1/bulk/\(try Self.checkJobId(jobId))",
                timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Starts a job in `ready`; credits are held now.
    public func start(_ jobId: String) async throws -> BulkJob { try await start(jobId, requestTimeout: nil) }

    @_disfavoredOverload
    public func start(_ jobId: String, requestTimeout: TimeInterval?) async throws -> BulkJob {
        try await core.json(
            Call(
                method: "POST", path: "/v1/bulk/\(try Self.checkJobId(jobId))/start",
                timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Cancels a job; unused credits are returned.
    public func cancel(_ jobId: String) async throws -> BulkJob { try await cancel(jobId, requestTimeout: nil) }

    @_disfavoredOverload
    public func cancel(_ jobId: String, requestTimeout: TimeInterval?) async throws -> BulkJob {
        try await core.json(
            Call(
                method: "DELETE", path: "/v1/bulk/\(try Self.checkJobId(jobId))",
                timeout: try Core.checkRequestTimeout(requestTimeout)))
    }

    /// Downloads the results CSV into memory, unchanged. For large files use `resultsStream` or `download`. A
    /// transfer: `timeout` is an idle timeout, so a large file is not cut while it downloads.
    ///
    /// - Parameters:
    ///   - filter: `.all` (default), one status (`.valid`), or several (`[.valid, .catchAll]`).
    ///   - columns: `.original` (default) or `.emailOnly`.
    ///   - escapeFormulas: neutralise spreadsheet formulas in your own cells (default true).
    ///   - range: a byte range of the full file, e.g. `bytes=0-1048575`, to resume a download. Works with filter `.all`
    ///     (or `.valid`, `.invalid` or `.unknown` alone with `escapeFormulas: false`) and columns `.original`; any other shape throws an
    ///     `.invalidRequest` error rather than return the whole file, so joined parts never duplicate data.
    public func results(
        _ jobId: String,
        filter: ResultsFilter? = nil,
        columns: ResultColumns? = nil,
        escapeFormulas: Bool? = nil,
        range: String? = nil
    ) async throws -> Data {
        try await results(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range, requestTimeout: nil)
    }

    @_disfavoredOverload
    public func results(
        _ jobId: String,
        filter: ResultsFilter? = nil,
        columns: ResultColumns? = nil,
        escapeFormulas: Bool? = nil,
        range: String? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> Data {
        let call = try resultsCall(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range,
            requestTimeout: requestTimeout)
        let transport = core.transport
        let refuseWhole = range != nil
        // Streamed and read here in bounded pieces (the head within `timeout`, then each read), so the client bounds
        // the download whatever the transport does; a failure mid-body is retried like any failed GET.
        let response = try await core.send(call, bound: .inside) { request in
            try await Self.wholeBody(transport, request, refuseWhole: refuseWhole, key: core.configuration.apiKey)
        }
        if refuseWhole && response.status != 206 { throw rangeRefused(response.status, response.headers) }
        return response.body
    }

    /// Downloads the results CSV as a stream of byte chunks (same options as `results`). The client `timeout` bounds
    /// the wait for the answer's head and then each read; the body streams for as long as it takes, at the pace you
    /// read it.
    public func resultsStream(
        _ jobId: String,
        filter: ResultsFilter? = nil,
        columns: ResultColumns? = nil,
        escapeFormulas: Bool? = nil,
        range: String? = nil
    ) async throws -> ResultsDownload {
        try await resultsStream(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range, requestTimeout: nil)
    }

    @_disfavoredOverload
    public func resultsStream(
        _ jobId: String,
        filter: ResultsFilter? = nil,
        columns: ResultColumns? = nil,
        escapeFormulas: Bool? = nil,
        range: String? = nil,
        requestTimeout: TimeInterval?
    ) async throws -> ResultsDownload {
        try await openStream(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range,
            requestTimeout: requestTimeout, headers: nil)
    }

    /// Downloads the results CSV into a file, streaming it (never held whole in memory), and returns the file's size
    /// in bytes.
    ///
    /// The bytes go into a partial file beside `fileURL`, named after it, the job and the shape:
    /// `<name>.<job id>.<filter>-<columns>-<escaping>.part` (for example
    /// `results.csv.job_7Hq2LmX9cV4bN8tR1zK6wD.all-original-escaped.part`), which is moved onto `fileURL` once
    /// complete. A file already at `fileURL` is replaced only then: if the call fails or is cancelled it stays exactly
    /// as it was, and it is never read, continued or returned as this job's result, so the same path can be reused
    /// across jobs. With `resume` (default) the call continues this job's own partial file of the same shape where a
    /// cut download stopped (a `Range` request for the missing bytes; a complete one is just moved). Only the shapes
    /// the server sends in parts resume (filter `.all`, or `.valid`, `.invalid` or `.unknown` alone with
    /// `escapeFormulas: false`; columns `.original`); any other shape downloads from the start, and its partial file is deleted if the call fails.
    /// `resume: false` starts the partial file over. A second call after a success downloads the file again. Run one
    /// download per destination at a time. A symbolic link at `fileURL` is followed (its target is replaced, the
    /// partial file sits beside it), and a file there keeps its permissions. A directory or other non-file at
    /// `fileURL`, or a link that does not resolve, throws a file error before any request. A part that does not
    /// continue the partial file throws an `EmailValidationError` (kind `.general`, status 206, code
    /// `.unexpectedResponse`); the same call fails the same way again, so call again with `resume: false` to start
    /// over. Since 1.1.0.
    ///
    /// The partial file is never opened through a link: a symbolic link, directory or other non-file at its name
    /// throws a file error before any request, and nothing it points to is read or written. Only this user's own
    /// partial file with one name is continued; any other file there is replaced, never appended to. A new partial
    /// file is readable only by this user (mode `0600`; so is a new file at `fileURL` made from it), and a continued
    /// one is made so.
    ///
    /// On Windows no partial file is continued: each call writes a new file of its own (`<UUID>.<the name above>`),
    /// which is deleted if the call fails, and `resume` changes nothing. A new file at `fileURL`, and one that
    /// replaces another, gets the folder's permissions. A symbolic link at `fileURL` throws a file error.
    @discardableResult
    public func download(
        _ jobId: String,
        to fileURL: URL,
        filter: ResultsFilter? = nil,
        columns: ResultColumns? = nil,
        escapeFormulas: Bool? = nil,
        resume: Bool = true,
        requestTimeout: TimeInterval? = nil
    ) async throws -> Int64 {
        let id = try Self.checkJobId(jobId)
        _ = try filter?.queryValue()  // checked before the shape key is built from it
        _ = try Core.checkRequestTimeout(requestTimeout)
        let shape = Self.shapeKey(filter: filter, columns: columns, escapeFormulas: escapeFormulas)
        let destination = try Self.destination(fileURL)
        let part = Self.partURL(for: destination, jobId: id, shape: shape)
        let resumable = Self.isResumable(filter: filter, columns: columns, escapeFormulas: escapeFormulas)
        // Before any request: a link or other non-file at the part's name throws here (and is never removed).
        let partFile = try PartFile.check(part, resume: resume && resumable)
        do {
            if partFile.size > 0 {
                try await continuePart(
                    partFile, id, filter: filter, columns: columns, escapeFormulas: escapeFormulas,
                    requestTimeout: requestTimeout)
            } else {
                let download = try await openStream(
                    id, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: nil,
                    requestTimeout: requestTimeout, headers: nil)
                try await Self.write(download, to: partFile, append: false)
            }
            try partFile.seal(destination)
            _ = try partFile.checked()
            try Self.move(partFile.url, onto: destination)
        } catch {
            // A partial file that cannot be continued is of no use to the next call: one of a shape that cannot
            // resume, and every one on Windows.
            if !resumable || !PartFile.continues { partFile.remove() }
            throw error
        }
        return Self.fileSize(destination)
    }

    /// Continues the partial file of `size` bytes: appends a 206 that starts at `size`, keeps a complete one, and
    /// rewrites it from byte 0 when the API sends the whole file.
    private func continuePart(
        _ part: PartFile, _ id: String, filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?,
        requestTimeout: TimeInterval?
    ) async throws {
        let size = part.size
        let headers = HeaderBox()
        let download: ResultsDownload
        do {
            download = try await openStream(
                id, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: "bytes=\(size)-",
                requestTimeout: requestTimeout, headers: headers, acceptWhole: true)
        } catch let error as EmailValidationError where error.status == 416 {
            if headers.value?["content-range"] == "bytes */\(size)" { return }  // already complete
            part.remove()  // longer than the result file: no prefix of it
            throw error
        }
        guard download.status == 206 else {
            // The whole file (a shape the API cannot serve in parts): written from byte 0, nothing appended.
            try await Self.write(download, to: part, append: false)
            return
        }
        let requestId = Core.requestId(download.response.header("x-request-id"), core.configuration.apiKey)
        guard let (start, total) = Self.parseContentRange(download.contentRange), start == size else {
            download.cancel()
            throw Self.partMismatch(requestId)
        }
        try await Self.write(download, to: part, append: true)
        guard try part.checked() == total else { throw Self.partMismatch(requestId) }
    }

    /// Polls a job until it is completed, failed, cancelled or expired, or `ready` with an `errorCode` (its start
    /// was refused, for example `insufficient_credits`: buy credits, then call `start`). Check `job.status` before
    /// downloading results. A job created with `start: false` waits in `ready` until you call `start`, so call
    /// `start` before `wait`.
    ///
    /// - Parameters:
    ///   - interval: seconds between polls (default 5, minimum 1).
    ///   - timeout: give up after this many seconds (default: no limit) with a `.connection` error, code `.timeout`.
    ///   - onProgress: called with every polled job.
    public func wait(
        _ jobId: String,
        interval: TimeInterval? = nil,
        timeout: TimeInterval? = nil,
        onProgress: (@Sendable (BulkJob) -> Void)? = nil
    ) async throws -> BulkJob {
        try await wait(jobId, interval: interval, timeout: timeout, requestTimeout: nil, onProgress: onProgress)
    }

    /// `wait` with `requestTimeout`: replaces the client `timeout` for each poll. Since 1.1.0.
    @_disfavoredOverload
    public func wait(
        _ jobId: String,
        interval: TimeInterval? = nil,
        timeout: TimeInterval? = nil,
        requestTimeout: TimeInterval?,
        onProgress: (@Sendable (BulkJob) -> Void)? = nil
    ) async throws -> BulkJob {
        let id = try Self.checkJobId(jobId)
        _ = try Core.checkRequestTimeout(requestTimeout)
        let interval = max(1, interval ?? 5)
        let deadline = timeout.map { core.environment.uptime() + $0 }
        while true {
            let job = try await get(id, requestTimeout: requestTimeout)
            onProgress?(job)
            if job.status.isTerminal || job.isStuckReady { return job }
            if let deadline, core.environment.uptime() + interval > deadline {
                throw EmailValidationError(
                    kind: .connection, status: 0, code: .timeout, message: Messages.stillWaiting(id, job.status))
            }
            try await core.pause(interval)
        }
    }

    // MARK: - Internals

    static func createQuery(column: BulkColumn?, hasHeader: Bool?, start: Bool?, webhookEndpointId: String?)
        -> [(String, String)]
    {
        var query: [(String, String)] = []
        if let column { query.append(("column", column.queryValue)) }
        if let hasHeader { query.append(("has_header", hasHeader ? "true" : "false")) }
        if let start { query.append(("start", start ? "true" : "false")) }
        if let webhookEndpointId { query.append(("webhook_endpoint_id", webhookEndpointId)) }
        return query
    }

    /// The caller's `Idempotency-Key`, checked (a line break would add a header), or a new random one:
    /// `SystemRandomNumberGenerator`, which `random(in:)` uses, is the platform's secure random source.
    static func listKey(_ given: String?) throws -> String {
        guard let given else {
            return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        }
        guard (1...255).contains(given.utf8.count), given.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw InvalidArgumentError("`idempotencyKey` must be 1 to 255 visible ASCII characters without spaces.")
        }
        return given
    }

    func resultsCall(
        _ jobId: String, filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?, range: String?,
        requestTimeout: TimeInterval?
    ) throws -> Call {
        let id = try Self.checkJobId(jobId)
        var query: [(String, String)] = []
        if let filter { query.append(("filter", try filter.queryValue())) }
        if let columns { query.append(("columns", columns.rawValue)) }
        if let escapeFormulas { query.append(("escape_formulas", escapeFormulas ? "true" : "false")) }
        var headers: [String: String] = [:]
        if let range { headers["range"] = range }
        return Call(
            method: "GET", path: "/v1/bulk/\(id)/results", query: query, accept: "text/csv", headers: headers,
            timeout: try Core.checkRequestTimeout(requestTimeout), transfer: true)
    }

    /// The streamed results call; `headers` (when given) receives the head of the last answer, error or not. With
    /// `acceptWhole`, a 2xx other than 206 to a range is returned instead of refused.
    func openStream(
        _ jobId: String, filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?, range: String?,
        requestTimeout: TimeInterval?, headers: HeaderBox?, acceptWhole: Bool = false
    ) async throws -> ResultsDownload {
        let call = try resultsCall(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range,
            requestTimeout: requestTimeout)
        let transport = core.transport
        let response = try await core.send(call, bound: .head) { request in
            let response = try await transport.stream(request)
            headers?.set(response.headers)
            return response
        }
        if range != nil && response.status != 206 && !acceptWhole {
            response.cancel()
            throw rangeRefused(response.status, response.headers)
        }
        return ResultsDownload(
            response: response, idleTimeout: call.timeout ?? core.configuration.timeout,
            key: core.configuration.apiKey)
    }

    /// One attempt of `results`: the head within `timeout`, then the body read in pieces, each within `timeout`. A 2xx
    /// other than 206 to a range request, or one that is not CSV, is returned with an empty body, its stream closed
    /// unread.
    static func wholeBody(_ transport: any HTTPTransport, _ request: HTTPRequest, refuseWhole: Bool, key: String)
        async throws -> HTTPResponse
    {
        let response = try await withDeadline(request.timeout) { try await transport.stream(request) }
        let success = (200..<300).contains(response.status)
        if !success || (refuseWhole && response.status != 206) || Core.mediaType(response.headers) != Core.csv {
            // An error body is small, read within `timeout` like any error body; a refused 2xx is not read at all.
            let body =
                success ? Data() : (try? await withDeadline(request.timeout) { await response.errorBody() }) ?? Data()
            response.cancel()
            return HTTPResponse(status: response.status, headers: response.headers, body: body)
        }
        let reader = ChunkReader(response, idleTimeout: request.timeout, key: key)
        var body = Data()
        while let chunk = try await reader.read() { body.append(chunk) }
        return HTTPResponse(status: response.status, headers: response.headers, body: body)
    }

    /// Writes every chunk into the part: appended to the checked part (`append`), or into a new part of this call's
    /// own. The part is opened only once the answer is there, never through a link. A failure leaves the bytes written
    /// so far.
    static func write(_ download: ResultsDownload, to part: PartFile, append: Bool) async throws {
        let handle: FileHandle
        do {
            handle = append ? try part.append() : try part.create()
        } catch {
            download.cancel()
            throw error
        }
        defer { try? handle.close() }
        do {
            for try await chunk in download { try handle.write(contentsOf: chunk) }
        } catch {
            download.cancel()
            throw error
        }
    }

    #if !os(Windows)  // there: PartFileWindows.swift
        /// Moves `part` onto `destination`, replacing a file there, with one `rename(2)` (atomic on one file
        /// system).
        static func move(_ part: URL, onto destination: URL) throws {
            guard rename(part.path, destination.path) == 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                throw CocoaError(
                    .fileWriteUnknown,
                    userInfo: [NSFilePathErrorKey: destination.path, NSUnderlyingErrorKey: POSIXError(code)])
            }
        }

        /// Settles the destination before any request: a symbolic link at `fileURL` is resolved fully (every link, like
        /// `realpath`), so the partial file sits beside the real file and the move replaces the link's target, never
        /// the link; a link that does not resolve, or a directory, FIFO or device at the destination, throws a file
        /// error.
        static func destination(_ fileURL: URL) throws -> URL {
            var url = fileURL
            guard var attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return url  // nothing there (or not readable: writing the partial file reports it)
            }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                guard let resolved = realpath(url.path, nil) else { throw fileError(url, errno) }
                url = URL(fileURLWithPath: String(cString: resolved))
                free(resolved)
                guard let target = try? FileManager.default.attributesOfItem(atPath: url.path) else { return url }
                attributes = target
            }
            switch attributes[.type] as? FileAttributeType {
            case .typeRegular?: return url
            case .typeDirectory?: throw fileError(url, EISDIR)
            default: throw fileError(url, EINVAL)  // a FIFO, a device or a socket
            }
        }
    #endif

    static func fileError(_ url: URL, _ number: Int32) -> CocoaError {
        let code = POSIXErrorCode(rawValue: number) ?? .EIO
        return CocoaError(
            .fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(code)])
    }

    /// `<the file's name>.<job id>.<shape>.part`, beside the file.
    static func partURL(for fileURL: URL, jobId: String, shape: String) -> URL {
        let name = "\(fileURL.lastPathComponent).\(jobId).\(shape).part"
        return fileURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// `<filter>-<columns>-<escaping>`, the same in every official SDK: `all` or the statuses in the given order joined
    /// with `+`; `original` or `email_only`; `escaped` (the server default) or `raw`.
    static func shapeKey(filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?) -> String {
        let rows = filter?.statuses.map { $0.map(\.rawValue).joined(separator: "+") } ?? "all"
        let cells = escapeFormulas == false ? "raw" : "escaped"
        return "\(rows)-\((columns ?? .original).rawValue)-\(cells)"
    }

    /// `bytes <start>-<last>/<total>` as (start, total); nil for anything else.
    static func parseContentRange(_ value: String?) -> (start: Int64, total: Int64)? {
        guard let value, value.hasPrefix("bytes ") else { return nil }
        let halves = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let bounds = halves[0].split(separator: "-", omittingEmptySubsequences: false)
        func number(_ text: Substring) -> Int64? {
            text.isEmpty || !text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) ? nil : Int64(text)
        }
        guard bounds.count == 2, let start = number(bounds[0]), let last = number(bounds[1]),
            let total = number(halves[1]), start <= last, last < total
        else { return nil }
        return (start, total)
    }

    /// The 206 does not continue the partial file, or the partial file then differs from the announced total.
    static func partMismatch(_ requestId: String?) -> EmailValidationError {
        EmailValidationError(
            kind: .general, status: 206, code: .unexpectedResponse, message: Messages.partMismatch,
            requestId: requestId)
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The shapes the server serves in parts: `.all`, or `.valid`, `.invalid` or `.unknown` alone with
    /// `escapeFormulas: false`; columns `.original`. `.catchAll` or `.disposable` alone share one stored file with
    /// each other, so the server answers them with the whole file, built on the fly.
    static func isResumable(filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?) -> Bool {
        guard columns == nil || columns == .original else { return false }
        guard let statuses = filter?.statuses else { return true }  // nil or .all
        guard statuses.count == 1, let status = statuses.first, escapeFormulas == false else { return false }
        return [Status.valid, .invalid, .unknown].contains(status)
    }

    /// Reads a stream to its end.
    static func readAll(_ stream: InputStream) throws -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? InvalidArgumentError("The upload stream could not be read.") }
            if count == 0 { return data }
            data.append(buffer, count: count)
        }
    }

    func rangeRefused(_ status: Int, _ headers: [String: String]) -> EmailValidationError {
        EmailValidationError(
            kind: .invalidRequest, status: status, code: .invalidRequest, message: Messages.rangeRefused,
            requestId: Core.requestId(headers["x-request-id"], core.configuration.apiKey))
    }

    /// `job_` followed by exactly 22 ASCII letters and digits, matched against the whole string.
    static func checkJobId(_ id: String) throws -> String {
        let scalars = Array(id.unicodeScalars)
        let valid =
            scalars.count == 26 && id.hasPrefix("job_")
            && scalars.dropFirst(4).allSatisfy { scalar in
                switch scalar.value {
                case 48...57, 65...90, 97...122: return true
                default: return false
                }
            }
        guard valid else {
            throw EmailValidationError(
                kind: .invalidRequest, status: 0, code: .invalidRequest, message: Messages.badJobId)
        }
        return id
    }
}

/// The head of the last answer of a call (to read `Content-Range` on a 416).
final class HeaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var headers: [String: String]?
    func set(_ headers: [String: String]) { lock.sync { self.headers = headers } }
    var value: [String: String]? { lock.sync { headers } }
}
