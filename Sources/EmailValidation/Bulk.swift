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
public struct ResultsDownload: AsyncSequence, Sendable {
    public typealias Element = Data

    let response: HTTPStreamingResponse

    /// HTTP status: 200 for the whole file, 206 for a range.
    public var status: Int { response.status }
    /// The `Content-Range` header of a 206 answer.
    public var contentRange: String? { response.header("content-range") }

    public func makeAsyncIterator() -> AsyncThrowingStream<Data, any Error>.Iterator {
        response.body.makeAsyncIterator()
    }

    /// Stops the download and releases the connection.
    public func cancel() { response.cancel() }

    /// Reads the rest of the body.
    public func collect() async throws -> Data { try await response.collect() }
}

/// Bulk jobs: `client.bulk.create(…)`, `get`, `start`, `cancel`, `results`, `resultsStream`, `wait`. Needs a key with
/// the `bulk` scope.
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
        let query = Self.createQuery(
            column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId)
        let json = try Core.encode(["emails": emails])
        return try await core.json(Call(method: "POST", path: "/v1/bulk", query: query, json: json))
    }

    /// Creates a job from a CSV file or a plain-text file with one address per line (up to 100 MB). The file is sent
    /// as the raw body with its length.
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
        let query = Self.createQuery(
            column: column, hasHeader: hasHeader, start: start, webhookEndpointId: webhookEndpointId)
        return try await core.json(
            Call(method: "POST", path: "/v1/bulk", query: query, body: file, contentType: contentType.rawValue))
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
            file: Data(file.utf8), contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId)
    }

    /// Creates a job from a local file (read into memory first, so it is sent with its length and can be re-sent on
    /// a retry).
    public func create(
        fileAt url: URL,
        contentType: BulkFileType = .csv,
        column: BulkColumn? = nil,
        hasHeader: Bool? = nil,
        start: Bool? = nil,
        webhookEndpointId: String? = nil
    ) async throws -> BulkJob {
        let data = try Data(contentsOf: url)
        return try await create(
            file: data, contentType: contentType, column: column, hasHeader: hasHeader, start: start,
            webhookEndpointId: webhookEndpointId)
    }

    /// The job's current state.
    public func get(_ jobId: String) async throws -> BulkJob {
        try await core.json(Call(method: "GET", path: "/v1/bulk/\(try Self.checkJobId(jobId))"))
    }

    /// Starts a job in `ready`; credits are held now.
    public func start(_ jobId: String) async throws -> BulkJob {
        try await core.json(Call(method: "POST", path: "/v1/bulk/\(try Self.checkJobId(jobId))/start"))
    }

    /// Cancels a job; unused credits are returned.
    public func cancel(_ jobId: String) async throws -> BulkJob {
        try await core.json(Call(method: "DELETE", path: "/v1/bulk/\(try Self.checkJobId(jobId))"))
    }

    /// Downloads the results CSV into memory, unchanged. For large files use `resultsStream`.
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
        let call = try resultsCall(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range)
        let transport = core.transport
        let response = try await core.send(call) { try await transport.send($0) }
        if range != nil && response.status != 206 { throw Self.rangeRefused(response.status, response.headers) }
        return response.body
    }

    /// Downloads the results CSV as a stream of byte chunks (same options as `results`). The per-attempt timeout
    /// covers the answer's head; the body then streams for as long as it takes.
    public func resultsStream(
        _ jobId: String,
        filter: ResultsFilter? = nil,
        columns: ResultColumns? = nil,
        escapeFormulas: Bool? = nil,
        range: String? = nil
    ) async throws -> ResultsDownload {
        let call = try resultsCall(
            jobId, filter: filter, columns: columns, escapeFormulas: escapeFormulas, range: range)
        let transport = core.transport
        let response = try await core.send(call) { try await transport.stream($0) }
        if range != nil && response.status != 206 {
            response.cancel()
            throw Self.rangeRefused(response.status, response.headers)
        }
        return ResultsDownload(response: response)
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
        let id = try Self.checkJobId(jobId)
        let interval = max(1, interval ?? 5)
        let deadline = timeout.map { core.environment.uptime() + $0 }
        while true {
            let job = try await get(id)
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
        _ jobId: String, filter: ResultsFilter?, columns: ResultColumns?, escapeFormulas: Bool?, range: String?
    ) throws -> Call {
        let id = try Self.checkJobId(jobId)
        var query: [(String, String)] = []
        if let filter { query.append(("filter", try filter.queryValue())) }
        if let columns { query.append(("columns", columns.rawValue)) }
        if let escapeFormulas { query.append(("escape_formulas", escapeFormulas ? "true" : "false")) }
        var headers: [String: String] = [:]
        if let range { headers["range"] = range }
        return Call(method: "GET", path: "/v1/bulk/\(id)/results", query: query, accept: "text/csv", headers: headers)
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
