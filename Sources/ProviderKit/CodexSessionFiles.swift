import ConversationCore
import CryptoKit
import Foundation
import os

/// Reads and extends Codex's own session files, so a conversation from another
/// Mac can be resumed here with `codex resume`.
///
/// Codex numbers the lines of a session and only appends to it, so two copies
/// belong together exactly when one is the beginning of the other. It compacts
/// sessions that stay idle for days (`.jsonl.zst`) and prefers a plain file
/// beside the compacted one, which lets Threadline continue such a session
/// without touching the compacted copy. Codex is asked to register new files;
/// its database is never opened.
public struct CodexSessionFiles: SessionFiles {
    public let provider = ProviderKind.codex

    private static let filePrefix = "rollout-"
    private static let plainSuffix = ".jsonl"
    private static let maximumHeaderByteCount = 4 * 1_024 * 1_024
    private static let blockByteCount = 1_024 * 1_024

    private struct Details: Sendable {
        let state: SessionFileStore.FileState
        let contentByteCount: Int64
        let isResumable: Bool
    }

    private let sessionsURL: URL
    private let archiveURL: URL
    private let listing: (any CodexSessionListing)?
    /// Spares reading the beginning of unchanged files in every pass.
    private let details = OSAllocatedUnfairLock<[String: Details]>(initialState: [:])

    /// - Parameter executableURL: the `codex` command, which registers sessions
    ///   added here. Without it, Codex shows them only when asked by identifier.
    public init(codexHomeURL: URL, executableURL: URL?) {
        self.init(codexHomeURL: codexHomeURL, listing: executableURL.map {
            CodexStdioAppServer(executableURL: $0, codexHomeURL: codexHomeURL)
        })
    }

    init(codexHomeURL: URL, listing: (any CodexSessionListing)? = nil) {
        self.listing = listing
        sessionsURL = codexHomeURL.appendingPathComponent("sessions", isDirectory: true).standardizedFileURL
        archiveURL = codexHomeURL.appendingPathComponent("archived_sessions", isDirectory: true).standardizedFileURL
    }

    public var isAvailable: Bool { SessionFileStore.isRealDirectory(sessionsURL) }

    // MARK: Local sessions

    public func inventory(since: Date) -> SessionInventory {
        guard isAvailable else { return SessionInventory() }
        var inventory = SessionInventory()
        for file in files(in: archiveURL, depth: 0) + files(in: archiveURL, depth: 3) {
            inventory.archivedIDs.insert(file.sessionID)
        }
        var files: [String: File] = [:]
        for file in self.files(in: sessionsURL, depth: 3) {
            // A plain file is the current one when both exist.
            if let other = files[file.sessionID], !SessionFileReader.isCompacted(other.url) { continue }
            files[file.sessionID] = file
        }
        for file in files.values {
            inventory.locations[file.sessionID] = file.url
            guard file.state.modifiedAt >= since, let details = details(of: file), details.isResumable else { continue }
            let folder = file.url.deletingLastPathComponent().pathComponents.suffix(3).joined(separator: "/")
            inventory.recent.append(TranscriptSource(
                provider: .codex, sessionID: file.sessionID,
                relativePath: "\(folder)/\(Self.plainName(of: file.url))",
                url: file.url, byteCount: details.contentByteCount, modifiedAt: file.state.modifiedAt
            ))
        }
        return inventory
    }

    public func hasMessages(in url: URL, after offset: Int64) -> Bool {
        var isFound = false
        try? SessionFileReader(url: url).forEachLine(after: offset) { line in
            isFound = Self.isMessage(line)
            return !isFound
        }
        return isFound
    }

    private struct File {
        let sessionID: String
        let url: URL
        let state: SessionFileStore.FileState
    }

    /// Session files exactly `depth` folders below `root` (`year/month/day`).
    private func files(in root: URL, depth: Int) -> [File] {
        guard SessionFileStore.isRealDirectory(root) else { return [] }
        var folders = [root]
        for _ in 0..<depth {
            folders = folders.flatMap { folder in
                Self.contents(of: folder).filter {
                    Self.isDatePart($0.lastPathComponent) && SessionFileStore.isRealDirectory($0)
                }
            }
        }
        return folders.flatMap(Self.contents).compactMap { url in
            guard let sessionID = Self.sessionID(fromFileName: Self.plainName(of: url)),
                  let state = try? SessionFileStore.state(of: url) else { return nil }
            return File(sessionID: sessionID, url: url, state: state)
        }
    }

    private static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
    }

    private func details(of file: File) -> Details? {
        if let known = details.withLock({ $0[file.url.path] }), known.state == file.state { return known }
        guard let count = try? SessionFileReader.contentByteCount(of: file.url),
              let isResumable = Self.isResumable(file) else { return nil }
        let fresh = Details(state: file.state, contentByteCount: count, isResumable: isResumable)
        details.withLock { $0[file.url.path] = fresh }
        return fresh
    }

    /// Subagents and automated runs are not conversations of their own, and a
    /// side chat needs the file of the session it started from. Returns `nil`
    /// while Codex is still writing the first line.
    private static func isResumable(_ file: File) -> Bool? {
        guard let reader = try? SessionFileReader(url: file.url),
              let beginning = try? reader.read(upToCount: maximumHeaderByteCount),
              let lineEnd = beginning.firstIndex(of: UInt8(ascii: "\n")),
              let header = header(of: beginning[..<lineEnd]) else { return nil }
        guard header["id"] as? String == file.sessionID, let source = header["source"] as? String else { return false }
        return source != "exec" && header["parent_thread_id"] as? String == nil
            && !(header["history_base"] is [String: Any])
    }

    private static func header(of line: Data) -> [String: Any]? {
        guard let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              value["type"] as? String == "session_meta" else { return nil }
        return value["payload"] as? [String: Any]
    }

    private static func isMessage(_ line: Data) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = value["payload"] as? [String: Any], let type = payload["type"] as? String else { return false }
        switch value["type"] as? String {
        case "response_item": return type == "message" && ["user", "assistant"].contains(payload["role"] as? String)
        case "event_msg": return type == "user_message" || type == "agent_message"
        default: return false
        }
    }

    // MARK: Received sessions

    public func refreshList(since: Date) async throws {
        guard let listing else { throw ProviderKitError.executableUnavailable("codex") }
        try await listing.registerSessions(since: since)
    }

    public func integrate(
        _ remoteFile: URL,
        _ incoming: IncomingSession,
        quietSince: Date,
        existing: (String) -> URL?,
        wasRemoved: (String) -> Bool
    ) throws -> SessionIntegration {
        guard isAvailable, let destination = destination(for: incoming) else {
            throw ThreadlineError.invalidPayload("A shared session has an unsafe location.")
        }
        var remoteFile = remoteFile
        var remote = try Data(contentsOf: remoteFile, options: [.mappedIfSafe])
        try Self.requireHeader(of: remote, sessionID: incoming.sessionID)
        guard hasMessages(in: remoteFile, after: 0) else { return .unchanged }
        var renamedFile: URL?
        defer { renamedFile.map { try? FileManager.default.removeItem(at: $0) } }

        var sessionID = incoming.sessionID
        for version in 0..<SessionFileStore.maximumVersionCount {
            let isOriginal = version == 0
            let url = destination.folder.appendingPathComponent(
                "\(destination.name)\(sessionID)\(Self.plainSuffix)"
            )
            guard let localURL = existing(sessionID) else {
                if wasRemoved(sessionID) { return .removedHere }
                let session = try install(remoteFile, at: url, sessionID: sessionID, modifiedAt: incoming.modifiedAt)
                return isOriginal ? .installed(session) : .keptBoth(session)
            }
            let before = try SessionFileStore.state(of: localURL)
            switch try Self.compare(localURL, with: remote) {
            case .complete:
                return .unchanged
            case .beginning(let localByteCount):
                guard before.modifiedAt <= quietSince, !SessionFileStore.isInUse(localURL) else { return .deferred }
                if SessionFileReader.isCompacted(localURL) {
                    guard try SessionFileStore.state(of: localURL) == before else { return .deferred }
                    let plainURL = localURL.deletingPathExtension()
                    return .extended(try install(
                        remoteFile, at: plainURL, sessionID: sessionID, modifiedAt: incoming.modifiedAt
                    ))
                }
                guard let byteCount = try SessionFileStore.append(
                    remote[(remote.startIndex + localByteCount)...], to: localURL, expecting: before,
                    endsWithNewline: true, modifiedAt: incoming.modifiedAt
                ) else { return .deferred }
                return .extended(LocalSession(sessionID: sessionID, url: localURL, byteCount: byteCount))
            case .different(let offset):
                guard hasMessages(in: remoteFile, after: Int64(offset)) else { return .unchanged }
                let start = remote.startIndex + offset
                let end = remote[start...].firstIndex(of: UInt8(ascii: "\n")) ?? remote.endIndex
                let line = SHA256.hash(data: remote[start..<end]).map { String(format: "%02x", $0) }.joined()
                let versionID = SessionFileStore.versionID(
                    of: sessionID, deviceID: incoming.deviceID, divergingAt: line
                )
                let renamed = remoteFile.deletingLastPathComponent()
                    .appendingPathComponent("\(UUID().uuidString)\(Self.plainSuffix)")
                let previous = renamedFile
                renamedFile = renamed
                try Self.write(remote, renaming: sessionID, to: versionID, at: renamed)
                if let previous { try? FileManager.default.removeItem(at: previous) }
                remoteFile = renamed
                remote = try Data(contentsOf: renamed, options: [.mappedIfSafe])
                try Self.requireHeader(of: remote, sessionID: versionID)
                sessionID = versionID
            }
        }
        return .unchanged
    }

    private func install(
        _ file: URL, at url: URL, sessionID: String, modifiedAt: Date
    ) throws -> LocalSession {
        try SessionFileStore.create(at: url, below: sessionsURL, modifiedAt: modifiedAt) { temporary in
            try FileManager.default.copyItem(at: file, to: temporary)
        }
        return LocalSession(sessionID: sessionID, url: url, byteCount: try SessionFileStore.state(of: url).byteCount)
    }

    private enum Relation {
        /// The local file already contains everything that was received.
        case complete
        case beginning(localByteCount: Int)
        /// Start of the first line that differs.
        case different(lineOffset: Int)
    }

    private static func compare(_ localURL: URL, with remote: Data) throws -> Relation {
        let reader = try SessionFileReader(url: localURL)
        var offset = 0
        while offset < remote.count {
            let relation = try autoreleasepool { () -> Relation? in
                let local = try reader.read(upToCount: min(blockByteCount, remote.count - offset))
                guard !local.isEmpty else { return .beginning(localByteCount: offset) }
                let start = remote.startIndex + offset
                let expected = remote[start..<(start + local.count)]
                guard local != expected else {
                    offset += local.count
                    return nil
                }
                let common = zip(local, expected).prefix { $0 == $1 }.count
                let lineStart = remote[..<(start + common)].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 }
                return .different(lineOffset: (lineStart ?? remote.startIndex) - remote.startIndex)
            }
            if let relation { return relation }
        }
        return .complete
    }

    /// Changes only the fields that identify the session, never its messages.
    private static func write(_ content: Data, renaming oldID: String, to newID: String, at url: URL) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]
        ) else { throw ThreadlineError.unavailable("A shared session could not be prepared.") }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let identifier = Data(oldID.utf8)
        let keys = ["id", "session_id", "thread_id"].map { Data("\"\($0)\":\"".utf8) }
        var written = content.startIndex
        var position = content.startIndex
        while let match = content.range(of: identifier, in: position..<content.endIndex) {
            position = match.upperBound
            let isIdentity = keys.contains { key in
                match.lowerBound - written >= key.count
                    && content[(match.lowerBound - key.count)..<match.lowerBound] == key
            }
            guard isIdentity else { continue }
            try handle.write(contentsOf: content[written..<match.lowerBound])
            try handle.write(contentsOf: Data(newID.utf8))
            written = match.upperBound
        }
        try handle.write(contentsOf: content[written...])
    }

    private static func requireHeader(of content: Data, sessionID: String) throws {
        let beginning = content.prefix(maximumHeaderByteCount)
        guard let lineEnd = beginning.firstIndex(of: UInt8(ascii: "\n")),
              header(of: beginning[..<lineEnd])?["id"] as? String == sessionID else {
            throw ThreadlineError.invalidPayload("A shared session has invalid details.")
        }
    }

    // MARK: Names

    /// Accepts only `<year>/<month>/<day>/rollout-<timestamp>-<session>.jsonl`.
    private func destination(for incoming: IncomingSession) -> (folder: URL, name: String)? {
        let parts = incoming.relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0].utf8.count == 4, parts[1].utf8.count == 2, parts[2].utf8.count == 2,
              parts.prefix(3).allSatisfy(Self.isDatePart),
              Self.sessionID(fromFileName: parts[3]) == incoming.sessionID else { return nil }
        let folder = parts.prefix(3).reduce(sessionsURL) { $0.appendingPathComponent($1, isDirectory: true) }
        return (folder, String(parts[3].dropLast(incoming.sessionID.count + Self.plainSuffix.count)))
    }

    private static func isDatePart(_ value: String) -> Bool {
        (value.utf8.count == 4 || value.utf8.count == 2) && value.utf8.allSatisfy(isDigit)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

    private static func plainName(of url: URL) -> String {
        SessionFileReader.isCompacted(url) ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
    }

    /// `rollout-2026-12-23T15-04-05-<session>.jsonl`
    private static func sessionID(fromFileName name: String) -> String? {
        guard name.hasPrefix(filePrefix), name.hasSuffix(plainSuffix) else { return nil }
        let body = name.dropFirst(filePrefix.count).dropLast(plainSuffix.count)
        guard body.utf8.count == 19 + 1 + 36 else { return nil }
        let sessionID = String(body.suffix(36))
        let timestamp = body.dropLast(36)
        guard SessionFileStore.isSessionID(sessionID),
              timestamp.utf8.allSatisfy({ isDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "T") })
        else { return nil }
        return sessionID
    }
}
