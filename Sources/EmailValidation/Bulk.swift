import Foundation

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

    init(response: HTTPStreamingResponse, idleTimeout: TimeInterval) {
        self.response = response
        reader = ChunkReader(response, idleTimeout: idleTimeout)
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
    private var ended = false

    init(_ response: HTTPStreamingResponse, idleTimeout: TimeInterval) {
        iterator = response.body.makeAsyncIterator()
        cancelTransfer = response.cancel
        self.idleTimeout = idleTimeout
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
            throw Self.familyError(error)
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

    static func familyError(_ error: any Error) -> EmailValidationError {
        if let error = error as? EmailValidationError { return error }
        if error is CancellationError || Task.isCancelled { return Core.aborted(error) }
        let timedOut =
            (error as? TransportError)?.kind == .timeout || (error as? URLError)?.code == .timedOut
        if timedOut {
            return EmailValidationError(
                kind: .connection, status: 0, code: .timeout, message: Messages.timeout, underlyingError: error)
        }
        return EmailValidationError(
            kind: .connection, status: 0, code: .connectionError, message: Messages.connection, underlyingError: error)
    }
}

/// Bulk jobs: `client.bulk.create(…)`, `get`, `start`, `cancel`, `results`, `resultsStream`, `download`, `wait`. Needs
/// a key with the `bulk` scope. Since 1.1.0 every method also takes `requestTimeout:` (seconds, above 0; nil keeps the
/// client's) to replace the client `timeout` for that call (for `wait`, for each poll); the 1.0.0 forms without it
/// stay as they were.
public struct BulkJobs: Sendable {
    let core: Core

    /// Creates a job from a list of addresses (sent as JSON, up to 100,000 addresses / 4 MB).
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
            requestTimeout: nil)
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
        let query = Self.createQuery(
            column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId)
        let json = try Core.encode(["emails": emails])
        return try await core.json(
            Call(
                method: "POST", path: "/v1/bulk", query: query, json: json,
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
        let query = Self.createQuery(
            column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId)
        return try await core.json(
            Call(
                method: "POST", path: "/v1/bulk", query: query, body: file, contentType: contentType.rawValue,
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
            file: Data(file.utf8), contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, requestTimeout: requestTimeout)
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
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try await create(
            file: data, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, requestTimeout: requestTimeout)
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
        let data = try Self.readAll(stream)
        return try await create(
            file: data, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId, requestTimeout: requestTimeout)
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
    ///     (or one status with `escapeFormulas: false`) and columns `.original`; any other shape throws an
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
            try await Self.wholeBody(transport, request, refuseWhole: refuseWhole)
        }
        if refuseWhole && response.status != 206 { throw Self.rangeRefused(response.status, response.headers) }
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
    /// With `resume` (default) and a non-empty file already at `fileURL`, it asks only for the missing bytes and
    /// appends them: a download cut by a network failure continues where it stopped on the next call. A file that is
    /// already complete is left as is. Resuming needs a shape the server can send in parts (filter `.all`, or one
    /// status with `escapeFormulas: false`; columns `.original`): another shape throws `InvalidArgumentError`. With
    /// `resume: false` (or no file yet) the file is created or truncated and written from the start. A failure while
    /// writing leaves the partial file in place. Since 1.1.0.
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
        let size = resume ? Self.fileSize(fileURL) : 0
        guard size > 0 else {
            let download = try await resultsStream(
                jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas,
                requestTimeout: requestTimeout)
            let handle: FileHandle
            do {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
                handle = try FileHandle(forWritingTo: fileURL)
                try handle.truncate(atOffset: 0)
            } catch {
                download.cancel()
                throw error
            }
            defer { try? handle.close() }
            return try await Self.write(download, to: handle)
        }
        guard Self.isResumable(filter: filter, columns: columns, escapeFormulas: escapeFormulas) else {
            throw InvalidArgumentError(
                "Resuming a download needs filter .all (or one status with escapeFormulas false) and columns .original."
            )
        }
        let headers = HeaderBox()
        let download: ResultsDownload
        do {
            download = try await openStream(
                jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: "bytes=\(size)-",
                requestTimeout: requestTimeout, headers: headers)
        } catch let error as EmailValidationError
            where error.status == 416 && headers.value?["content-range"] == "bytes */\(size)"
        {
            return size  // the file is already complete
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
        } catch {
            download.cancel()
            throw error
        }
        defer { try? handle.close() }
        return size + (try await Self.write(download, to: handle))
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

    /// The streamed results call; `headers` (when given) receives the head of the last answer, error or not.
    func openStream(
        _ jobId: String, filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?, range: String?,
        requestTimeout: TimeInterval?, headers: HeaderBox?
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
        if range != nil && response.status != 206 {
            response.cancel()
            throw Self.rangeRefused(response.status, response.headers)
        }
        return ResultsDownload(response: response, idleTimeout: call.timeout ?? core.configuration.timeout)
    }

    /// One attempt of `results`: the head within `timeout`, then the body read in pieces, each within `timeout`. A 2xx
    /// other than 206 to a range request is returned with an empty body, its stream closed unread.
    static func wholeBody(_ transport: any HTTPTransport, _ request: HTTPRequest, refuseWhole: Bool) async throws
        -> HTTPResponse
    {
        let response = try await withDeadline(request.timeout) { try await transport.stream(request) }
        let success = (200..<300).contains(response.status)
        if !success || (refuseWhole && response.status != 206) {
            // An error body is small, read within `timeout` like any error body; a refused range is not read at all.
            let body =
                success ? Data() : (try? await withDeadline(request.timeout) { await response.errorBody() }) ?? Data()
            response.cancel()
            return HTTPResponse(status: response.status, headers: response.headers, body: body)
        }
        let reader = ChunkReader(response, idleTimeout: request.timeout)
        var body = Data()
        while let chunk = try await reader.read() { body.append(chunk) }
        return HTTPResponse(status: response.status, headers: response.headers, body: body)
    }

    /// Writes every chunk to the file; returns the bytes written.
    static func write(_ download: ResultsDownload, to handle: FileHandle) async throws -> Int64 {
        var written: Int64 = 0
        do {
            for try await chunk in download {
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
            }
        } catch {
            download.cancel()
            throw error
        }
        return written
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The shapes the server serves in parts.
    static func isResumable(filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?) -> Bool {
        guard columns == nil || columns == .original else { return false }
        guard let statuses = filter?.statuses else { return true }  // nil or .all
        return statuses.count == 1 && escapeFormulas == false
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

    static func rangeRefused(_ status: Int, _ headers: [String: String]) -> EmailValidationError {
        EmailValidationError(
            kind: .invalidRequest, status: status, code: .invalidRequest, message: Messages.rangeRefused,
            requestId: headers["x-request-id"])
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
