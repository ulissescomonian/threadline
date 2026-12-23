import ConversationCore
import CryptoKit
import Foundation

/// Reads and extends Claude Code's own session files, so a conversation from
/// another Mac can be resumed here with `claude --resume`.
///
/// Existing bytes are never changed, moved, or deleted. A session file is
/// either created, or continued by appending the lines it is missing.
public struct ClaudeSessionFiles: SessionFiles {
    public let provider = ProviderKind.claude

    /// Stands for the encoded home folder, which differs between user names.
    private static let homePlaceholder = "~"

    private let projectsURL: URL
    private let encodedHome: String

    public init(claudeHomeURL: URL, homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        projectsURL = claudeHomeURL.appendingPathComponent("projects", isDirectory: true).standardizedFileURL
        encodedHome = Self.encoded(homeDirectoryURL.standardizedFileURL.path)
    }

    /// Claude Code was never used on this Mac when its folder is missing, and
    /// Threadline does not create it.
    public var isAvailable: Bool { SessionFileStore.isRealDirectory(projectsURL) }

    // MARK: Local sessions

    public func inventory(since: Date) -> SessionInventory {
        let sessions = sessions()
        return SessionInventory(
            locations: Dictionary(sessions.map { ($0.sessionID, $0.url) }, uniquingKeysWith: { first, _ in first }),
            recent: sessions.filter { $0.modifiedAt >= since }
        )
    }

    /// Main sessions only. Subagent transcripts cannot be resumed on their own.
    public func sessions() -> [TranscriptSource] {
        guard isAvailable else { return [] }
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        ]
        var output: [TranscriptSource] = []
        let projects = (try? manager.contentsOfDirectory(
            at: projectsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        for project in projects where SessionFileStore.isRealDirectory(project) {
            let files = (try? manager.contentsOfDirectory(
                at: project, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )) ?? []
            for file in files where file.pathExtension == "jsonl" {
                let sessionID = file.deletingPathExtension().lastPathComponent
                guard SessionFileStore.isSessionID(sessionID),
                      let values = try? file.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      let byteCount = values.fileSize, let modifiedAt = values.contentModificationDate
                else { continue }
                output.append(TranscriptSource(
                    provider: .claude, sessionID: sessionID,
                    relativePath: "\(portableName(project.lastPathComponent))/\(sessionID).jsonl",
                    url: file, byteCount: Int64(byteCount), modifiedAt: modifiedAt
                ))
            }
        }
        return output
    }

    /// Opening a session adds bookkeeping lines. Only messages make a received
    /// copy worth sharing back.
    public func hasMessages(in url: URL, after offset: Int64) -> Bool {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return false }
        guard offset < Int64(data.count) else { return false }
        return Transcript(data, from: Int(max(0, offset))).lines.contains(where: \.isMessage)
    }

    // MARK: Received sessions

    /// - Parameters:
    ///   - remoteFile: complete, verified copy of the other Mac's version.
    ///   - existing: location of the local file for a session, if any.
    ///   - wasRemoved: whether a missing session once existed on this Mac.
    ///   - quietSince: files changed after this date may be open and are left alone.
    public func integrate(
        _ remoteFile: URL,
        _ incoming: IncomingSession,
        quietSince: Date,
        existing: (String) -> URL?,
        wasRemoved: (String) -> Bool
    ) throws -> SessionIntegration {
        guard isAvailable, let folder = destinationFolder(for: incoming) else {
            throw ThreadlineError.invalidPayload("A shared session has an unsafe location.")
        }
        let remote = Transcript(try Data(contentsOf: remoteFile, options: [.mappedIfSafe]))
        guard remote.lines.contains(where: \.isMessage) else { return .unchanged }

        var sessionID = incoming.sessionID
        for version in 0..<SessionFileStore.maximumVersionCount {
            let isOriginal = version == 0
            guard let localURL = existing(sessionID) else {
                if wasRemoved(sessionID) { return .removedHere }
                let url = folder.appendingPathComponent("\(sessionID).jsonl")
                try SessionFileStore.create(at: url, below: projectsURL, modifiedAt: incoming.modifiedAt) { temporary in
                    // Copying the file keeps very large sessions out of memory.
                    if isOriginal { return try FileManager.default.copyItem(at: remoteFile, to: temporary) }
                    var content = remote.content(of: remote.lines, renaming: incoming.sessionID, to: sessionID)
                    content.append(remote.titleLine(for: sessionID, deviceName: incoming.deviceName))
                    try content.write(to: temporary, options: [.withoutOverwriting])
                }
                let session = LocalSession(sessionID: sessionID, url: url, byteCount: try SessionFileStore.state(of: url).byteCount)
                return isOriginal ? .installed(session) : .keptBoth(session)
            }
            let before = try SessionFileStore.state(of: localURL)
            let local = Transcript(try Data(contentsOf: localURL, options: [.mappedIfSafe]))
            guard let firstMissing = remote.firstMessage(missingFrom: local) else { return .unchanged }
            if local.firstMessage(missingFrom: remote) == nil {
                guard before.modifiedAt <= quietSince else { return .deferred }
                var addition = remote.content(
                    of: remote.lines(missingFrom: local), renaming: incoming.sessionID, to: sessionID
                )
                if !isOriginal { addition.append(remote.titleLine(for: sessionID, deviceName: incoming.deviceName)) }
                guard let byteCount = try SessionFileStore.append(
                    addition, to: localURL, expecting: before,
                    endsWithNewline: local.endsWithNewline, modifiedAt: incoming.modifiedAt
                ) else { return .deferred }
                return .extended(LocalSession(sessionID: sessionID, url: localURL, byteCount: byteCount))
            }
            sessionID = SessionFileStore.versionID(of: sessionID, deviceID: incoming.deviceID, divergingAt: firstMissing)
        }
        return .unchanged
    }

    // MARK: Names

    private func portableName(_ folder: String) -> String {
        guard folder == encodedHome || folder.hasPrefix(encodedHome + "-") else { return folder }
        return Self.homePlaceholder + folder.dropFirst(encodedHome.count)
    }

    /// Accepts only `<project folder>/<session>.jsonl`, with the characters
    /// Claude Code itself uses for project folders.
    private func destinationFolder(for incoming: IncomingSession) -> URL? {
        let parts = incoming.relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, SessionFileStore.isSessionID(incoming.sessionID),
              parts[1] == "\(incoming.sessionID).jsonl" else { return nil }
        var name = parts[0]
        if name.hasPrefix(Self.homePlaceholder) {
            name = encodedHome + name.dropFirst(Self.homePlaceholder.count)
        }
        guard !name.isEmpty, name.utf8.count <= 255,
              name.utf8.allSatisfy({ Self.isAlphanumeric($0) || $0 == UInt8(ascii: "-") }) else { return nil }
        return projectsURL.appendingPathComponent(name, isDirectory: true)
    }

    private static func encoded(_ path: String) -> String {
        String(decoding: path.utf16.map { unit -> UInt8 in
            guard let byte = UInt8(exactly: unit), isAlphanumeric(byte) else { return UInt8(ascii: "-") }
            return byte
        }, as: UTF8.self)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: false
        }
    }
}

/// Line index of a session file. Messages carry a unique identifier, which
/// makes two copies comparable even when their bookkeeping lines differ.
private struct Transcript {
    struct Line {
        let range: Range<Int>
        let identifier: String?
        let isMessage: Bool
    }

    let data: Data
    let lines: [Line]
    let endsWithNewline: Bool
    private let identifiers: Set<String>
    private let title: String?

    init(_ data: Data, from start: Int = 0) {
        self.data = data
        var lines: [Line] = []
        var identifiers = Set<String>()
        var title: String?
        var lineStart = data.startIndex + start
        while lineStart < data.endIndex {
            let lineEnd = Self.newline(in: data, from: lineStart) ?? data.endIndex
            autoreleasepool {
                guard let value = try? JSONSerialization.jsonObject(with: data[lineStart..<lineEnd]) as? [String: Any]
                else { return }
                let type = value["type"] as? String
                let identifier = value["uuid"] as? String
                if let identifier { identifiers.insert(identifier) }
                title = value["customTitle"] as? String ?? value["aiTitle"] as? String ?? title
                lines.append(Line(
                    range: lineStart..<lineEnd, identifier: identifier,
                    isMessage: identifier != nil && (type == "user" || type == "assistant")
                ))
            }
            lineStart = min(lineEnd + 1, data.endIndex)
        }
        self.lines = lines
        self.identifiers = identifiers
        self.title = title
        endsWithNewline = data.last.map { $0 == UInt8(ascii: "\n") } ?? true
    }

    /// Sessions reach hundreds of megabytes, so lines are found with `memchr`.
    private static func newline(in data: Data, from start: Int) -> Int? {
        data.withUnsafeBytes { buffer -> Int? in
            let offset = start - data.startIndex
            guard let base = buffer.baseAddress, offset < buffer.count,
                  let match = memchr(base + offset, Int32(UInt8(ascii: "\n")), buffer.count - offset)
            else { return nil }
            return start + (UnsafeRawPointer(match) - (base + offset))
        }
    }

    func firstMessage(missingFrom other: Transcript) -> String? {
        lines.first { $0.isMessage && !other.identifiers.contains($0.identifier ?? "") }?.identifier
    }

    func lines(missingFrom other: Transcript) -> [Line] {
        let lastShared = lines.lastIndex { $0.identifier.map(other.identifiers.contains) ?? false } ?? -1
        return lines.enumerated().filter { index, line in
            line.identifier.map { !other.identifiers.contains($0) } ?? (index > lastShared)
        }.map(\.element)
    }

    func content(of lines: [Line], renaming oldID: String, to newID: String) -> Data {
        var output = Data()
        let old = Data("\"sessionId\":\"\(oldID)\"".utf8)
        let new = Data("\"sessionId\":\"\(newID)\"".utf8)
        for line in lines {
            var content = data[line.range]
            if oldID != newID {
                var renamed = Data()
                while let match = content.range(of: old) {
                    renamed.append(content[content.startIndex..<match.lowerBound])
                    renamed.append(new)
                    content = content[match.upperBound...]
                }
                renamed.append(content)
                content = renamed
            }
            output.append(content)
            output.append(UInt8(ascii: "\n"))
        }
        return output
    }

    func titleLine(for sessionID: String, deviceName: String) -> Data {
        let value = [
            "type": "custom-title", "sessionId": sessionID,
            "customTitle": "\(title ?? "Conversation") (\(deviceName))",
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return Data() }
        line.append(UInt8(ascii: "\n"))
        return line
    }
}
