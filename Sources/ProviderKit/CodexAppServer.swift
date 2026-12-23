import Foundation

struct CodexAppServerThread: Sendable {
    let value: JSONValue
}

protocol CodexAppServerProviding: Sendable {
    /// Reads threads except those whose identifier is excluded.
    func fetchThreads(since: Date?, excluding: Set<String>) async throws -> [CodexAppServerThread]
}

/// Makes Codex aware of session files that it did not write itself.
protocol CodexSessionListing: Sendable {
    func registerSessions(since: Date) async throws
}

protocol CodexAppServerRPCSession: Sendable {
    func request(method: String, params: JSONValue, timeout: TimeInterval) throws -> JSONValue
    func notify(method: String, params: JSONValue) throws
    func close()
}

actor CodexStdioAppServer: CodexAppServerProviding, CodexSessionListing {
    private let requestTimeout: TimeInterval
    private let makeSession: @Sendable () throws -> any CodexAppServerRPCSession

    init(executableURL: URL, codexHomeURL: URL? = nil, requestTimeout: TimeInterval = 10) {
        self.requestTimeout = requestTimeout
        makeSession = { try JSONRPCStdioSession(executableURL: executableURL, codexHomeURL: codexHomeURL) }
    }

    init(
        requestTimeout: TimeInterval = 10,
        makeSession: @escaping @Sendable () throws -> any CodexAppServerRPCSession
    ) {
        self.requestTimeout = requestTimeout
        self.makeSession = makeSession
    }

    func fetchThreads(since: Date?, excluding: Set<String> = []) async throws -> [CodexAppServerThread] {
        let session = try openSession()
        defer { session.close() }

        var summaries: [JSONValue] = []
        for archived in [false, true] {
            var cursor: String?
            repeat {
                var params: [String: JSONValue] = [
                    "limit": .number(100),
                    "archived": .bool(archived),
                    "sortKey": .string("updated_at"),
                    "sortDirection": .string("desc"),
                    "useStateDbOnly": .bool(true),
                ]
                if let cursor { params["cursor"] = .string(cursor) }
                let result = try session.request(method: "thread/list", params: .object(params), timeout: requestTimeout)
                let page = result["data"]?.arrayValue ?? []
                summaries.append(contentsOf: page)
                if Self.crossedKnownBoundary(in: page, since: since) {
                    cursor = nil
                } else {
                    cursor = result["nextCursor"]?.stringValue
                }
            } while cursor != nil
        }

        var seen = Set<String>()
        var output: [CodexAppServerThread] = []
        for summary in summaries {
            guard let id = summary["id"]?.stringValue, !excluding.contains(id),
                  seen.insert(id).inserted else { continue }
            if let since, let updated = ProviderDates.parse(summary["updatedAt"]), updated < since { continue }
            do {
                try Task.checkCancellation()
                let result = try session.request(
                    method: "thread/read",
                    params: .object(["threadId": .string(id), "includeTurns": .bool(true)]),
                    timeout: requestTimeout
                )
                if let thread = result["thread"] {
                    output.append(CodexAppServerThread(value: thread))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A single unavailable, oversized, or version-skewed thread
                // must not discard the successful app-server reads around it.
                // The adapter will fill this session from its rollout JSONL.
                continue
            }
        }
        return output
    }

    /// The `codex resume` screen shows only sessions Codex has registered. A
    /// listing that is not limited to its database also looks at the files, and
    /// registers the ones it did not know.
    func registerSessions(since: Date) async throws {
        let session = try openSession()
        defer { session.close() }
        var cursor: String?
        var pageCount = 0
        repeat {
            try Task.checkCancellation()
            var params: [String: JSONValue] = [
                "limit": .number(100),
                "sortKey": .string("updated_at"),
                "sortDirection": .string("desc"),
            ]
            if let cursor { params["cursor"] = .string(cursor) }
            // Looking through every file takes longer than reading the database.
            let result = try session.request(
                method: "thread/list", params: .object(params), timeout: requestTimeout * 6
            )
            pageCount += 1
            let page = result["data"]?.arrayValue ?? []
            let isComplete = page.isEmpty || Self.crossedKnownBoundary(in: page, since: since)
            cursor = isComplete ? nil : result["nextCursor"]?.stringValue
        } while cursor != nil && pageCount < Self.maximumListingPageCount
    }

    private static let maximumListingPageCount = 200

    private func openSession() throws -> any CodexAppServerRPCSession {
        let session = try makeSession()
        do {
            _ = try session.request(
                method: "initialize",
                params: .object([
                    "clientInfo": .object([
                        "name": .string("threadline"),
                        "title": .string("Threadline"),
                        "version": .string("0.1.0"),
                    ]),
                    "capabilities": .object([
                        "optOutNotificationMethods": .array([]),
                    ]),
                ]),
                timeout: requestTimeout
            )
            try session.notify(method: "initialized", params: .object([:]))
        } catch {
            session.close()
            throw error
        }
        return session
    }

    /// `thread/list` is explicitly ordered newest-first. Consume the complete
    /// boundary page, then stop only when every entry after the first known-old
    /// item is also known-old. Unknown dates remain candidates and force the
    /// next page to be inspected rather than risking an omission.
    private static func crossedKnownBoundary(in page: [JSONValue], since: Date?) -> Bool {
        guard let since else { return false }
        var crossed = false
        for summary in page {
            guard let updated = ProviderDates.parse(summary["updatedAt"]) else {
                if crossed { return false }
                continue
            }
            if updated < since {
                crossed = true
            } else if crossed {
                // Be conservative if a provider version does not honor the
                // requested ordering exactly.
                return false
            }
        }
        return crossed
    }
}

/// Identifies a message without building its content.
private struct JSONRPCHeader: Decodable {
    let id: Int?
    let method: String?
}

/// Splits the output of the child process into lines. Each byte is searched
/// once, however many chunks a large response arrives in.
struct JSONRPCLineSplitter {
    enum Output: Equatable {
        case line(Data)
        case oversized
    }

    let maximumMessageBytes: Int
    private var buffer = Data()
    private var searchedByteCount = 0
    private var isDiscarding = false

    init(maximumMessageBytes: Int) {
        self.maximumMessageBytes = maximumMessageBytes
    }

    mutating func append(_ data: Data) -> [Output] {
        buffer.append(data)
        var output: [Output] = []
        var lineStart = buffer.startIndex
        var searchStart = buffer.startIndex + searchedByteCount
        while let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
            if isDiscarding {
                // The remainder of a message that was already reported.
                isDiscarding = false
            } else if newline - lineStart > maximumMessageBytes {
                output.append(.oversized)
            } else if newline > lineStart {
                output.append(.line(Data(buffer[lineStart..<newline])))
            }
            lineStart = newline + 1
            searchStart = lineStart
        }
        buffer = Data(buffer[lineStart...])
        if isDiscarding {
            buffer.removeAll()
        } else if buffer.count > maximumMessageBytes {
            buffer.removeAll()
            isDiscarding = true
            output.append(.oversized)
        }
        searchedByteCount = buffer.count
        return output
    }
}

private struct JSONRPCResponse: Decodable {
    struct Failure: Decodable {
        let code: Int
        let message: String
    }

    let id: Int?
    let result: JSONValue?
    let error: Failure?
}

private final class JSONRPCStdioSession: CodexAppServerRPCSession, @unchecked Sendable {
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let errorOutput: FileHandle
    private let condition = NSCondition()
    /// Touched only by the serial queue that delivers the child's output.
    private var splitter = JSONRPCLineSplitter(maximumMessageBytes: 8 * 1_024 * 1_024)
    private var awaitedID: Int?
    private var awaitedResponse: Data?
    private var nextID = 1
    private var isClosed = false
    private var oversizedResponseDetected = false

    init(executableURL: URL, codexHomeURL: URL?) throws {
        let process = Process()
        if let codexHomeURL {
            process.environment = ProcessInfo.processInfo.environment
                .merging(["CODEX_HOME": codexHomeURL.path]) { _, configured in configured }
        }
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = ["app-server"]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        self.process = process
        input = stdinPipe.fileHandleForWriting
        output = stdoutPipe.fileHandleForReading
        errorOutput = stderrPipe.fileHandleForReading

        output.readabilityHandler = { [weak self] handle in
            self?.receive(handle.availableData)
        }
        errorOutput.readabilityHandler = { handle in
            _ = handle.availableData // Drain stderr so the child can never block on a full pipe.
        }

        do {
            try process.run()
        } catch {
            close()
            throw ProviderKitError.executableUnavailable(executableURL.path)
        }
    }

    func request(method: String, params: JSONValue, timeout: TimeInterval) throws -> JSONValue {
        let id: Int = condition.withLock {
            defer { nextID += 1 }
            awaitedID = nextID
            awaitedResponse = nil
            return nextID
        }
        defer {
            condition.withLock {
                awaitedID = nil
                awaitedResponse = nil
            }
        }
        try send(.object([
            "method": .string(method),
            "id": .number(Double(id)),
            "params": params,
        ]))

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let responseWasOversized = condition.withLock {
                defer { oversizedResponseDetected = false }
                return oversizedResponseDetected
            }
            if responseWasOversized {
                throw ProviderKitError.malformedResponse("codex app-server response exceeded the safe 8 MB limit")
            }
            if let data = condition.withLock({ awaitedResponse }) {
                let response = try JSONDecoder().decode(JSONRPCResponse.self, from: data)
                if let failure = response.error {
                    throw ProviderKitError.malformedResponse("JSON-RPC \(failure.code): \(failure.message)")
                }
                return response.result ?? .object([:])
            }
            guard process.isRunning else {
                throw ProviderKitError.processFailed(executable: process.executableURL?.path ?? "codex", status: process.terminationStatus, stderr: "app-server closed its output")
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw ProviderKitError.processTimedOut("codex app-server") }
            condition.withLock {
                // A response that arrived since the check above must not wait.
                guard awaitedResponse == nil, !oversizedResponseDetected else { return }
                condition.wait(until: Date().addingTimeInterval(min(remaining, 0.2)))
            }
        }
    }

    func notify(method: String, params: JSONValue) throws {
        try send(.object(["method": .string(method), "params": params]))
    }

    func close() {
        condition.withLock {
            guard !isClosed else { return }
            isClosed = true
            output.readabilityHandler = nil
            errorOutput.readabilityHandler = nil
            try? input.close()
            if process.isRunning { process.terminate() }
        }
    }

    private func send(_ message: JSONValue) throws {
        var data = try JSONEncoder().encode(message)
        data.append(0x0A)
        try input.write(contentsOf: data)
    }

    private func receive(_ data: Data) {
        guard !data.isEmpty else {
            condition.broadcast()
            return
        }
        for output in splitter.append(data) {
            switch output {
            case .oversized:
                condition.withLock {
                    oversizedResponseDetected = true
                    condition.broadcast()
                }
            case .line(let line):
                // Notifications, server requests, and answers to requests that
                // already timed out are dropped here. Keeping them made every
                // later request decode all of them again.
                guard let header = try? JSONDecoder().decode(JSONRPCHeader.self, from: line),
                      let id = header.id, header.method == nil else { continue }
                condition.withLock {
                    guard id == awaitedID else { return }
                    awaitedResponse = line
                    condition.broadcast()
                }
            }
        }
    }
}

private extension NSCondition {
    @discardableResult
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
