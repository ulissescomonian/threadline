import ConversationCore
import CryptoKit
import Foundation

/// Original session files of one provider, which can be shared with other Macs
/// and continued with the versions received from them.
///
/// Implementations never change, move, or delete existing content. They create
/// a session file, or append what is missing to one.
public protocol SessionFiles: Sendable {
    var provider: ProviderKind { get }
    /// `false` when the provider was never used on this Mac.
    var isAvailable: Bool { get }
    func inventory(since: Date) -> SessionInventory
    /// Bookkeeping alone does not make a received copy worth sharing back.
    func hasMessages(in url: URL, after offset: Int64) -> Bool
    /// - Parameters:
    ///   - remoteFile: complete, verified copy of the other Mac's version.
    ///   - quietSince: files changed after this date may be open and are left alone.
    ///   - existing: location of the local file for a session, if any.
    ///   - wasRemoved: whether a missing session once existed on this Mac.
    func integrate(
        _ remoteFile: URL,
        _ incoming: IncomingSession,
        quietSince: Date,
        existing: (String) -> URL?,
        wasRemoved: (String) -> Bool
    ) throws -> SessionIntegration
    /// Called after files were added or continued, so the provider offers them.
    func refreshList(since: Date) async throws
}

extension SessionFiles {
    public func refreshList(since: Date) async throws {}
}

public struct SessionInventory: Sendable {
    /// Every session of this Mac, however old.
    public var locations: [String: URL]
    /// Sessions the user put away. They are neither shared nor updated.
    public var archivedIDs: Set<String>
    /// Sessions that can be resumed elsewhere and changed since the given date.
    public var recent: [TranscriptSource]

    public init(locations: [String: URL] = [:], archivedIDs: Set<String> = [], recent: [TranscriptSource] = []) {
        self.locations = locations
        self.archivedIDs = archivedIDs
        self.recent = recent
    }
}

public struct IncomingSession: Sendable {
    public let sessionID: String
    /// Untrusted location below the provider's session folder.
    public let relativePath: String
    public let modifiedAt: Date
    public let deviceID: String
    public let deviceName: String

    public init(sessionID: String, relativePath: String, modifiedAt: Date, deviceID: String, deviceName: String) {
        self.sessionID = sessionID
        self.relativePath = relativePath
        self.modifiedAt = modifiedAt
        self.deviceID = deviceID
        self.deviceName = deviceName
    }
}

public struct LocalSession: Sendable, Equatable {
    public let sessionID: String
    public let url: URL
    public let byteCount: Int64
}

public enum SessionIntegration: Sendable, Equatable {
    /// This Mac already has everything the other one shared.
    case unchanged
    /// The local file is in use. Nothing was written.
    case deferred
    case installed(LocalSession)
    case extended(LocalSession)
    /// Both Macs continued the session, so the other version was added as a
    /// separate session.
    case keptBoth(LocalSession)
    /// The user removed this session here, and it stays removed.
    case removedHere
}

/// File handling shared by the providers' session files.
enum SessionFileStore {
    static let maximumVersionCount = 4

    struct FileState: Equatable {
        let byteCount: Int64
        let modifiedAt: Date
    }

    static func state(of url: URL) throws -> FileState {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try fresh.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        ])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let byteCount = values.fileSize, let modifiedAt = values.contentModificationDate else {
            throw ThreadlineError.invalidPayload("A local session is not a regular file.")
        }
        return FileState(byteCount: Int64(byteCount), modifiedAt: modifiedAt)
    }

    /// Adds a session without ever replacing one. Missing folders are created
    /// one by one below `root`, which must already exist.
    static func create(at url: URL, below root: URL, modifiedAt: Date, writing: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent().standardizedFileURL
        var current = root.standardizedFileURL
        guard folder.path.hasPrefix(current.path + "/"), isRealDirectory(current) else {
            throw ThreadlineError.invalidPayload("A session folder is not a safe directory.")
        }
        for name in folder.pathComponents.dropFirst(current.pathComponents.count) {
            current.appendPathComponent(name, isDirectory: true)
            if !manager.fileExists(atPath: current.path) {
                try manager.createDirectory(
                    at: current, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                )
            }
            guard isRealDirectory(current) else {
                throw ThreadlineError.invalidPayload("A session folder is not a safe directory.")
            }
        }
        let temporary = folder.appendingPathComponent(".threadline-\(UUID().uuidString).partial")
        do {
            try writing(temporary)
            try manager.setAttributes(
                [.posixPermissions: 0o600, .modificationDate: modifiedAt], ofItemAtPath: temporary.path
            )
            // Moving refuses to replace a session created in the meantime.
            try manager.moveItem(at: temporary, to: url)
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    /// Returns `nil` when the file changed after it was compared.
    static func append(
        _ content: Data, to url: URL, expecting expected: FileState,
        endsWithNewline: Bool, modifiedAt: Date
    ) throws -> Int64? {
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ThreadlineError.unavailable("A local session could not be opened.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard try state(of: url) == expected else { return nil }
        if !endsWithNewline { try handle.write(contentsOf: Data("\n".utf8)) }
        try handle.write(contentsOf: content)
        try? FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        return try state(of: url).byteCount
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try? fresh.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    /// Whether another process of this user has the file open.
    static func isInUse(_ url: URL) -> Bool {
        var identifiers = [pid_t](repeating: 0, count: 64)
        let byteCount = proc_listpidspath(
            UInt32(PROC_ALL_PIDS), 0, url.path, 0, &identifiers,
            Int32(identifiers.count * MemoryLayout<pid_t>.size)
        )
        guard byteCount > 0 else { return false }
        let own = getpid()
        return identifiers.prefix(Int(byteCount) / MemoryLayout<pid_t>.size).contains { $0 != 0 && $0 != own }
    }

    static func isSessionID(_ value: String) -> Bool {
        value.utf8.count == 36 && value == value.lowercased() && UUID(uuidString: value) != nil
    }

    /// The same divergence always produces the same identifier, so later
    /// updates continue the version that was already added.
    static func versionID(of sessionID: String, deviceID: String, divergingAt message: String) -> String {
        var bytes = Array(SHA256.hash(data: Data("\(sessionID)|\(deviceID)|\(message)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        return NSUUID(uuidBytes: bytes).uuidString.lowercased()
    }
}
