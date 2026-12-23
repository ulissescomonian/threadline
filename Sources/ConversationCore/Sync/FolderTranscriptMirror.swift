import CryptoKit
import Foundation

/// One original session file as a Mac last shared it.
public struct MirroredTranscript: Codable, Sendable, Hashable {
    public struct Chunk: Codable, Sendable, Hashable {
        /// Keyed hash of the cleartext, which is also the file name.
        public let name: String
        public let byteCount: Int
    }

    public let provider: ProviderKind
    public let sessionID: String
    /// Location below the provider's session folder. Untrusted when received.
    public let relativePath: String
    public let byteCount: Int64
    public let modifiedAt: Date
    public let sharedAt: Date
    public let chunks: [Chunk]
}

/// A local session file offered for sharing.
public struct TranscriptSource: Sendable, Hashable {
    public let provider: ProviderKind
    public let sessionID: String
    public let relativePath: String
    public let url: URL
    public let byteCount: Int64
    public let modifiedAt: Date

    public init(
        provider: ProviderKind, sessionID: String, relativePath: String,
        url: URL, byteCount: Int64, modifiedAt: Date
    ) {
        self.provider = provider
        self.sessionID = sessionID
        self.relativePath = relativePath
        self.url = url
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
    }
}

public struct RemoteTranscripts: Sendable, Hashable {
    public let deviceID: String
    public let transcripts: [MirroredTranscript]
}

public struct TranscriptPublication: Sendable, Hashable {
    public var sharedCount = 0
    public var uploadedByteCount: Int64 = 0
    /// Sessions left for a later bounded pass.
    public var pendingCount = 0
}

/// Encrypted copies of original session files, kept beside the conversation
/// segments of a folder sync space.
///
/// A session file only grows, so it is stored as fixed-size blocks named by a
/// keyed hash of their content. Sharing a longer version uploads the last block
/// and nothing else. One encrypted index per Mac lists its sessions and is
/// written after the blocks it needs and before unused blocks are deleted.
public actor FolderTranscriptMirror {
    static let chunkByteCount = 4 * 1_024 * 1_024
    public static let maximumTranscriptByteCount: Int64 = 1_024 * 1_024 * 1_024
    private static let maximumIndexByteCount = 32 * 1_024 * 1_024
    private static let maximumTranscriptCount = 10_000
    static let directoryName = "transcripts"
    private static let indexFileName = "index.tltranscripts"
    private static let chunkExtension = "tlblock"

    private struct Index: Codable {
        var version = 1
        var transcripts: [MirroredTranscript] = []
    }

    private let rootURL: URL
    private let syncSpaceID: String
    private let currentDeviceID: String
    private let encryptionKey: SymmetricKey
    private let namingKey: SymmetricKey

    public init(rootURL: URL, manifest: FolderSyncManifest, currentDeviceID: String, keyData: Data) throws {
        try FolderSyncFileSystem.validateKey(keyData)
        self.rootURL = rootURL
        syncSpaceID = manifest.syncSpaceID
        self.currentDeviceID = currentDeviceID
        let master = SymmetricKey(data: keyData)
        func derive(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: master,
                info: Data("threadline.transcripts.\(purpose).v1".utf8),
                outputByteCount: 32
            )
        }
        encryptionKey = derive("encryption")
        namingKey = derive("names")
    }

    // MARK: Sharing

    public func ownTranscripts() async throws -> [MirroredTranscript] {
        try await offload { try self.readIndex(deviceID: self.currentDeviceID) }
    }

    /// Makes this Mac's index list exactly `retained` plus the new content of
    /// `sources`, in order, until `maximumUploadByteCount` is reached.
    public func publish(
        _ sources: [TranscriptSource],
        retaining retained: [MirroredTranscript],
        maximumUploadByteCount: Int64
    ) async throws -> TranscriptPublication {
        var result = TranscriptPublication()
        var transcripts = retained
        let previous = try await ownTranscripts()
        var existing = try await offload { try self.ownChunkNames() }
        for (position, source) in sources.enumerated() {
            try Task.checkCancellation()
            guard result.uploadedByteCount < maximumUploadByteCount,
                  transcripts.count < Self.maximumTranscriptCount else {
                // Keep what is already shared for sessions that did not fit.
                let waiting = Set(sources[position...].map { Self.key($0.provider, $0.sessionID) })
                transcripts += previous.filter { waiting.contains(Self.key($0.provider, $0.sessionID)) }
                result.pendingCount = sources.count - position
                break
            }
            let known = existing
            let upload = try await offload { try self.upload(source, existing: known) }
            guard let upload else { continue }
            existing.formUnion(upload.transcript.chunks.map(\.name))
            transcripts.append(upload.transcript)
            result.uploadedByteCount += upload.writtenByteCount
            result.sharedCount += 1
        }
        let finalTranscripts = transcripts
        try await offload {
            if finalTranscripts != previous { try self.writeIndex(finalTranscripts) }
            try self.removeUnusedChunks(keeping: finalTranscripts)
        }
        return result
    }

    /// Stops sharing: removes only what this Mac published.
    public func removeOwnTranscripts() async throws {
        try await offload {
            let directory = self.directoryURL(deviceID: self.currentDeviceID)
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            try self.requireSafeDirectory(directory)
            try self.writeIndex([])
            try self.removeUnusedChunks(keeping: [])
        }
    }

    // MARK: Receiving

    /// Indexes that are missing or not downloaded yet are skipped, because the
    /// cloud provider delivers them in its own time.
    public func remoteTranscripts(deviceIDs: [String]) async -> [RemoteTranscripts] {
        var output: [RemoteTranscripts] = []
        for deviceID in deviceIDs where deviceID != currentDeviceID {
            guard let transcripts = try? await offload({ try self.readIndex(deviceID: deviceID) }),
                  !transcripts.isEmpty else { continue }
            output.append(RemoteTranscripts(deviceID: deviceID, transcripts: transcripts))
        }
        return output
    }

    /// Rebuilds a shared session at `destination`. Blocks already present in
    /// `localCopy` are taken from there instead of being downloaded.
    public func assemble(
        _ transcript: MirroredTranscript,
        from deviceID: String,
        localCopy: URL?,
        to destination: URL
    ) async throws {
        try await offload {
            try self.validate(transcript)
            let directory = self.directoryURL(deviceID: deviceID)
            guard FileManager.default.createFile(
                atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]
            ) else { throw ThreadlineError.unavailable("A shared session could not be prepared.") }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            let local = localCopy.flatMap { try? FileHandle(forReadingFrom: $0) }
            defer { try? local?.close() }
            var offset: UInt64 = 0
            for chunk in transcript.chunks {
                try Task.checkCancellation()
                try autoreleasepool {
                    var content: Data?
                    if let local, (try? local.seek(toOffset: offset)) != nil,
                       let candidate = try? local.read(upToCount: chunk.byteCount),
                       candidate.count == chunk.byteCount, self.name(for: candidate) == chunk.name {
                        content = candidate
                    }
                    try output.write(contentsOf: try content ?? self.readChunk(chunk, in: directory))
                }
                offset += UInt64(chunk.byteCount)
            }
        }
    }

    // MARK: Files

    private nonisolated func upload(
        _ source: TranscriptSource, existing: Set<String>
    ) throws -> (transcript: MirroredTranscript, writtenByteCount: Int64)? {
        guard source.byteCount > 0, source.byteCount <= Self.maximumTranscriptByteCount else { return nil }
        let directory = directoryURL(deviceID: currentDeviceID)
        try FolderSyncFileSystem.ensureDirectory(directory)
        let handle = try FileHandle(forReadingFrom: source.url)
        defer { try? handle.close() }
        var chunks: [MirroredTranscript.Chunk] = []
        var total: Int64 = 0
        var written: Int64 = 0
        var reachedEnd = false
        while !reachedEnd {
            try Task.checkCancellation()
            try autoreleasepool {
                let wanted = Int(min(Int64(Self.chunkByteCount), source.byteCount - total))
                guard wanted > 0, var content = try handle.read(upToCount: wanted), !content.isEmpty else {
                    reachedEnd = true
                    return
                }
                if total + Int64(content.count) >= source.byteCount || content.count < wanted {
                    // The provider may be writing the last line right now.
                    reachedEnd = true
                    guard let newline = content.lastIndex(of: UInt8(ascii: "\n")) else {
                        content = Data()
                        return
                    }
                    content = Data(content[content.startIndex...newline])
                }
                let name = self.name(for: content)
                if !existing.contains(name) {
                    let sealed = try seal(EnvelopeCompression.compress(content), context: "block|\(name)")
                    try FolderSyncFileSystem.writeDataAtomically(
                        sealed, to: chunkURL(name, in: directory), replaceExisting: true
                    )
                    written += Int64(sealed.count)
                }
                chunks.append(.init(name: name, byteCount: content.count))
                total += Int64(content.count)
            }
        }
        guard total > 0 else { return nil }
        return (MirroredTranscript(
            provider: source.provider, sessionID: source.sessionID, relativePath: source.relativePath,
            byteCount: total, modifiedAt: source.modifiedAt, sharedAt: Date(), chunks: chunks
        ), written)
    }

    private nonisolated func readChunk(_ chunk: MirroredTranscript.Chunk, in directory: URL) throws -> Data {
        let sealed = try FolderSyncFileSystem.readImmutableData(
            at: chunkURL(chunk.name, in: directory), maximumByteCount: Self.chunkByteCount + 64 * 1_024
        )
        let content = try EnvelopeCompression.decompress(
            try open(sealed, context: "block|\(chunk.name)"), maximumByteCount: Self.chunkByteCount
        )
        guard content.count == chunk.byteCount, name(for: content) == chunk.name else {
            throw ThreadlineError.invalidPayload("A shared session block failed its integrity check.")
        }
        return content
    }

    private nonisolated func readIndex(deviceID: String) throws -> [MirroredTranscript] {
        let url = directoryURL(deviceID: deviceID).appendingPathComponent(Self.indexFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let sealed = try FolderSyncFileSystem.readData(at: url, maximumByteCount: Self.maximumIndexByteCount)
        let content = try EnvelopeCompression.decompress(
            try open(sealed, context: indexContext(deviceID: deviceID)),
            maximumByteCount: Self.maximumIndexByteCount
        )
        guard let index = try? FolderSyncFileSystem.decoder.decode(Index.self, from: content),
              index.version == 1, index.transcripts.count <= Self.maximumTranscriptCount else {
            throw ThreadlineError.invalidPayload("The shared session index is not supported.")
        }
        try index.transcripts.forEach(validate)
        return index.transcripts
    }

    private nonisolated func writeIndex(_ transcripts: [MirroredTranscript]) throws {
        let content = try FolderSyncFileSystem.encoder.encode(Index(transcripts: transcripts))
        guard content.count <= Self.maximumIndexByteCount else {
            throw ThreadlineError.invalidPayload("The shared session index exceeds its safe size.")
        }
        try FolderSyncFileSystem.writeDataAtomically(
            try seal(EnvelopeCompression.compress(content), context: indexContext(deviceID: currentDeviceID)),
            to: directoryURL(deviceID: currentDeviceID).appendingPathComponent(Self.indexFileName),
            replaceExisting: true
        )
    }

    private nonisolated func ownChunkNames() throws -> Set<String> {
        let directory = directoryURL(deviceID: currentDeviceID)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try requireSafeDirectory(directory)
        return Set(try FolderSyncFileSystem.directoryContents(at: directory)
            .filter { $0.pathExtension == Self.chunkExtension }
            .map { $0.deletingPathExtension().lastPathComponent })
    }

    private nonisolated func removeUnusedChunks(keeping transcripts: [MirroredTranscript]) throws {
        let used = Set(transcripts.flatMap { $0.chunks.map(\.name) })
        let directory = directoryURL(deviceID: currentDeviceID)
        for name in try ownChunkNames().subtracting(used) where Self.isChunkName(name) {
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: chunkURL(name, in: directory))
        }
    }

    // MARK: Protection

    private nonisolated func validate(_ transcript: MirroredTranscript) throws {
        let total = transcript.chunks.reduce(Int64(0)) { $0 + Int64(max(0, $1.byteCount)) }
        guard total == transcript.byteCount, total > 0, total <= Self.maximumTranscriptByteCount,
              transcript.relativePath.utf8.count <= 1_024, transcript.sessionID.utf8.count <= 256,
              transcript.modifiedAt.timeIntervalSince1970.isFinite,
              transcript.chunks.allSatisfy({
                  Self.isChunkName($0.name) && $0.byteCount > 0 && $0.byteCount <= Self.chunkByteCount
              }) else {
            throw ThreadlineError.invalidPayload("A shared session has invalid details.")
        }
    }

    private nonisolated func requireSafeDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw ThreadlineError.invalidPayload("The shared session folder is not a safe directory.")
        }
    }

    private nonisolated func seal(_ content: Data, context: String) throws -> Data {
        guard let combined = try AES.GCM.seal(
            content, using: encryptionKey, authenticating: Data("\(syncSpaceID)|\(context)".utf8)
        ).combined else { throw ThreadlineError.encryption("A session block could not be encrypted.") }
        return combined
    }

    private nonisolated func open(_ sealed: Data, context: String) throws -> Data {
        do {
            return try AES.GCM.open(
                AES.GCM.SealedBox(combined: sealed), using: encryptionKey,
                authenticating: Data("\(syncSpaceID)|\(context)".utf8)
            )
        } catch {
            throw ThreadlineError.encryption("A shared session could not be decrypted.")
        }
    }

    private nonisolated func name(for content: Data) -> String {
        HexEncoding.lowercaseString(HMAC<SHA256>.authenticationCode(for: content, using: namingKey))
    }

    private nonisolated func indexContext(deviceID: String) -> String {
        "index|\(FolderSyncFileSystem.deviceDirectoryName(deviceID))"
    }

    private nonisolated func directoryURL(deviceID: String) -> URL {
        rootURL.appendingPathComponent("devices", isDirectory: true)
            .appendingPathComponent(FolderSyncFileSystem.deviceDirectoryName(deviceID), isDirectory: true)
            .appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    private nonisolated func chunkURL(_ name: String, in directory: URL) -> URL {
        directory.appendingPathComponent(name).appendingPathExtension(Self.chunkExtension)
    }

    private static func isChunkName(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
        }
    }

    private static func key(_ provider: ProviderKind, _ sessionID: String) -> String {
        "\(provider.rawValue)|\(sessionID)"
    }

    /// Opening a cloud placeholder blocks its thread until the provider
    /// delivers it, so file work never runs on the actor.
    private nonisolated func offload<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}
