import CryptoKit
import Foundation

/// What the other Macs in a sync space are able to read.
public struct SyncPeerCapabilities: Sendable, Hashable {
    /// First release that reads compressed segments and compaction indexes.
    public static let minimumCompactVersion = [1, 1, 0]

    /// Names of active Macs that still need an update.
    public let outdatedDeviceNames: [String]

    public var supportsCompactStorage: Bool { outdatedDeviceNames.isEmpty }

    public init(outdatedDeviceNames: [String] = []) {
        self.outdatedDeviceNames = outdatedDeviceNames
    }

    /// The current Mac runs this code by definition. Retired devices cannot
    /// synchronize, so they never hold the space back.
    public init(devices: [RegisteredDevice], currentDeviceID: String) {
        outdatedDeviceNames = devices
            .filter { $0.id != currentDeviceID && !$0.isRetired && !Self.supportsCompact($0.appVersion) }
            .map(\.displayName)
    }

    /// Unknown or malformed versions are treated as outdated: publishing the
    /// older format costs space, while guessing wrong would stall that Mac.
    static func supportsCompact(_ appVersion: String) -> Bool {
        let marketing = appVersion.prefix { $0.isNumber || $0 == "." }
        let components = marketing.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        guard !components.isEmpty, !components.contains(-1) else { return false }
        let padded = components + Array(repeating: 0, count: max(0, 3 - components.count))
        return !padded.lexicographicallyPrecedes(minimumCompactVersion)
    }
}

/// Result of one bounded pass over this Mac's own published history.
public struct SyncStorageCompaction: Sendable, Hashable {
    /// Superseded versions removed from the sync space in this pass.
    public var removedVersionCount = 0
    public var reclaimedByteCount: Int64 = 0
    /// Publications whose conversation is still unknown. While any remain, the
    /// pass keeps every version it cannot prove to be superseded.
    public var unresolvedPublicationCount = 0
    /// Retired files still waiting for a later bounded pass.
    public var pendingRemovalCount = 0
    /// Conversations whose newest version still uses the older format.
    public var uncompressedConversationIDs: [String] = []
    /// Conversations queued in this pass to be uploaded again, compressed.
    public var requeuedConversationCount = 0
    /// Set when another Mac must be updated before anything can be removed.
    public var outdatedDeviceNames: [String] = []

    public init() {}

    public var hasRemainingWork: Bool {
        unresolvedPublicationCount > 0 || pendingRemovalCount > 0
    }

    public var isFinished: Bool {
        outdatedDeviceNames.isEmpty && !hasRemainingWork && requeuedConversationCount == 0
    }
}

public struct SyncStorageUsage: Sendable, Hashable {
    public var totalByteCount: Int64 = 0
    public var fileCount = 0
    /// Bytes stored in the older uncompressed container.
    public var uncompressedByteCount: Int64 = 0

    public init() {}
}

/// Sorted, disjoint, coalesced closed ranges of segment sequences.
struct FolderSequenceRanges: Sendable, Equatable {
    private(set) var ranges: [ClosedRange<Int64>] = []

    init() {}

    init?(validating pairs: [[Int64]]) {
        var previousUpperBound: Int64 = 0
        for pair in pairs {
            guard pair.count == 2, pair[0] > previousUpperBound, pair[1] >= pair[0] else { return nil }
            ranges.append(pair[0]...pair[1])
            previousUpperBound = pair[1]
        }
    }

    var isEmpty: Bool { ranges.isEmpty }
    var pairs: [[Int64]] { ranges.map { [$0.lowerBound, $0.upperBound] } }

    func range(containing sequence: Int64) -> ClosedRange<Int64>? {
        var low = 0
        var high = ranges.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if ranges[middle].contains(sequence) { return ranges[middle] }
            if ranges[middle].lowerBound > sequence { high = middle - 1 } else { low = middle + 1 }
        }
        return nil
    }

    func contains(_ sequence: Int64) -> Bool { range(containing: sequence) != nil }

    mutating func insert(_ sequences: some Sequence<Int64>) {
        let additions = sequences.map { $0...$0 }
        guard !additions.isEmpty else { return }
        var merged: [ClosedRange<Int64>] = []
        for range in (ranges + additions).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, range.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        ranges = merged
    }
}

/// Authenticated declaration that a device removed superseded segments. It is
/// always published before the files are deleted, so a reader sees either the
/// original file or an explanation for the gap, never an unexplained hole.
struct FolderCompactionIndex: Codable {
    static let fileName = "compaction.tlindex"
    static let maximumByteCount = 8 * 1_024 * 1_024

    let version: Int
    let retired: [[Int64]]
    let authenticationCode: String

    static func load(
        from deviceURL: URL,
        deviceHash: String,
        syncSpaceID: String,
        key: SymmetricKey
    ) throws -> FolderSequenceRanges {
        let url = deviceURL.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return FolderSequenceRanges() }
        let data = try FolderSyncFileSystem.readImmutableData(at: url, maximumByteCount: maximumByteCount)
        let index: FolderCompactionIndex
        do {
            index = try FolderSyncFileSystem.decoder.decode(FolderCompactionIndex.self, from: data)
        } catch {
            throw ThreadlineError.invalidPayload("A folder sync compaction index is malformed.")
        }
        guard index.version == 1,
              let ranges = FolderSequenceRanges(validating: index.retired),
              FolderSyncFileSystem.constantTimeEqual(
                index.authenticationCode,
                authenticationCode(for: ranges, deviceHash: deviceHash, syncSpaceID: syncSpaceID, key: key)
              ) else {
            throw ThreadlineError.invalidPayload("A folder sync compaction index failed authentication.")
        }
        return ranges
    }

    static func write(
        _ ranges: FolderSequenceRanges,
        to deviceURL: URL,
        deviceHash: String,
        syncSpaceID: String,
        key: SymmetricKey
    ) throws {
        let data = try FolderSyncFileSystem.encoder.encode(FolderCompactionIndex(
            version: 1,
            retired: ranges.pairs,
            authenticationCode: authenticationCode(
                for: ranges, deviceHash: deviceHash, syncSpaceID: syncSpaceID, key: key
            )
        ))
        guard data.count <= maximumByteCount else {
            throw ThreadlineError.invalidPayload("A folder sync compaction index exceeds its safe size limit.")
        }
        try FolderSyncFileSystem.writeDataAtomically(
            data,
            to: deviceURL.appendingPathComponent(fileName),
            replaceExisting: true
        )
    }

    private static func authenticationCode(
        for ranges: FolderSequenceRanges,
        deviceHash: String,
        syncSpaceID: String,
        key: SymmetricKey
    ) -> String {
        let body = ranges.ranges.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ",")
        let data = Data("threadline-folder-compaction-v1|\(syncSpaceID)|\(deviceHash)|\(body)".utf8)
        return HexEncoding.lowercaseString(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }
}

struct FolderEnvelopeSegment: Codable {
    let version: Int
    let sequence: Int64
    let writerDeviceHash: String
    let envelope: SyncEnvelope
}

/// On-disk containers for one immutable segment. The compact container keeps
/// the ciphertext as raw bytes instead of Base64 inside JSON. It uses its own
/// file extension so a release that predates it stops at the sequence and
/// resumes after updating, instead of discarding a file it cannot parse.
enum FolderSegmentContainer: CaseIterable {
    case json
    case compact

    private static let magic = Data("TLPACK2\n".utf8)

    var fileExtension: String {
        switch self {
        case .json: ".tlenvelope"
        case .compact: ".tlpack"
        }
    }

    static func matching(fileName: String) -> FolderSegmentContainer? {
        allCases.first { fileName.hasSuffix($0.fileExtension) }
    }

    func encode(sequence: Int64, writerDeviceHash: String, envelope: SyncEnvelope) throws -> Data {
        switch self {
        case .json:
            return try FolderSyncFileSystem.encoder.encode(FolderEnvelopeSegment(
                version: 1, sequence: sequence, writerDeviceHash: writerDeviceHash, envelope: envelope
            ))
        case .compact:
            let header = try FolderSyncFileSystem.encoder.encode(FolderEnvelopeSegment(
                version: 2,
                sequence: sequence,
                writerDeviceHash: writerDeviceHash,
                envelope: envelope.replacingPayload(with: Data())
            ))
            var output = Data(capacity: Self.magic.count + 4 + header.count + envelope.encryptedPayload.count)
            output.append(Self.magic)
            withUnsafeBytes(of: UInt32(header.count).bigEndian) { output.append(contentsOf: $0) }
            output.append(header)
            output.append(envelope.encryptedPayload)
            return output
        }
    }

    func decode(_ data: Data) throws -> FolderEnvelopeSegment {
        switch self {
        case .json:
            let segment = try FolderSyncFileSystem.decoder.decode(FolderEnvelopeSegment.self, from: data)
            guard segment.version == 1 else { throw Self.malformed }
            return segment
        case .compact:
            let bytes = data.startIndex == 0 ? data : Data(data)
            let prefixCount = Self.magic.count + 4
            guard bytes.count >= prefixCount, bytes.prefix(Self.magic.count) == Self.magic else { throw Self.malformed }
            let headerCount = Int(bytes[Self.magic.count..<prefixCount].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard headerCount <= FolderSyncLimits.maximumCompactHeaderBytes,
                  bytes.count - prefixCount >= headerCount else { throw Self.malformed }
            let header = try FolderSyncFileSystem.decoder.decode(
                FolderEnvelopeSegment.self,
                from: bytes[prefixCount..<(prefixCount + headerCount)]
            )
            guard header.version == 2, header.envelope.encryptedPayload.isEmpty else { throw Self.malformed }
            return FolderEnvelopeSegment(
                version: header.version,
                sequence: header.sequence,
                writerDeviceHash: header.writerDeviceHash,
                envelope: header.envelope.replacingPayload(with: Data(bytes[(prefixCount + headerCount)...]))
            )
        }
    }

    private static var malformed: ThreadlineError { .invalidPayload("A folder sync segment is malformed.") }
}

private extension SyncEnvelope {
    func replacingPayload(with payload: Data) -> SyncEnvelope {
        SyncEnvelope(
            id: id,
            objectType: objectType,
            logicalVersion: logicalVersion,
            originDeviceID: originDeviceID,
            createdAt: createdAt,
            encryptedPayload: payload,
            payloadHash: payloadHash
        )
    }
}

extension FolderSyncLimits {
    static let maximumCompactHeaderBytes = 256 * 1_024
    static let maximumRemovalsPerCoordination = 250
}
