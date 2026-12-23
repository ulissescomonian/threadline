import Foundation
import XCTest
@testable import ConversationCore

@MainActor
final class FolderSyncCompactionTests: XCTestCase {
    func testRangesCoalesceValidateAndLocateSequences() throws {
        var ranges = FolderSequenceRanges()
        ranges.insert([5, 1, 2, 9, 3])
        ranges.insert([4, 8])
        XCTAssertEqual(ranges.pairs, [[1, 5], [8, 9]])
        XCTAssertEqual(ranges.range(containing: 3), 1...5)
        XCTAssertTrue(ranges.contains(9))
        XCTAssertFalse(ranges.contains(7))
        XCTAssertEqual(FolderSequenceRanges(validating: ranges.pairs), ranges)
        for invalid: [[Int64]] in [[[0, 2]], [[3, 1]], [[1, 4], [4, 6]], [[1]]] {
            XCTAssertNil(FolderSequenceRanges(validating: invalid))
        }
    }

    func testPeerCapabilitiesHoldBackForOutdatedActiveMacsOnly() {
        func device(_ id: String, _ version: String, retired: Bool = false) -> RegisteredDevice {
            RegisteredDevice(
                id: id, displayName: id, systemVersion: "14.0", appVersion: version,
                registeredAt: .distantPast, lastSeenAt: .distantPast, retiredAt: retired ? Date() : nil
            )
        }
        for version in ["1.1.0", "1.1", "1.1.0 (12)", "1.10.0", "2"] {
            XCTAssertTrue(SyncPeerCapabilities.supportsCompact(version), version)
        }
        for version in ["1.0.1", "1.0.1 (9)", "Development", "", "1..2x"] {
            XCTAssertFalse(SyncPeerCapabilities.supportsCompact(version), version)
        }
        let peers = SyncPeerCapabilities(devices: [
            device("self", "Development"), device("old", "1.0.1"), device("gone", "1.0.0", retired: true),
        ], currentDeviceID: "self")
        XCTAssertEqual(peers.outdatedDeviceNames, ["old"])
        XCTAssertFalse(peers.supportsCompactStorage)
    }

    func testCompactSegmentsAreSmallerAndReadableByOtherMacs() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let conversation = compactionConversation(id: "c1", origin: "writer", revision: 3)

        let compact = await space.transport("writer")
        try await compact.push([try space.seal(conversation)])
        let compactSize = try space.byteCount("segments")
        XCTAssertEqual(try space.names("segments").map { ($0 as NSString).pathExtension }, ["tlpack"])

        let pulled = try await space.transport("reader").pull(since: SyncCursor())
        XCTAssertEqual(try pulled.envelopes.map(space.codec.open), [conversation])

        let other = try CompactionSpace()
        defer { other.cleanup() }
        try await other.transport("writer", compact: false).push([try other.seal(conversation)])
        XCTAssertEqual(try other.names("segments").map { ($0 as NSString).pathExtension }, ["tlenvelope"])
        XCTAssertLessThan(compactSize * 5, try other.byteCount("segments"))
    }

    func testOutdatedPeerKeepsReceivingTheFormatItUnderstands() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer", compact: false)
        try await writer.push([try space.seal(compactionConversation(id: "c1", origin: "writer", revision: 1))])
        let pulled = try await space.transport("reader").pull(since: SyncCursor())
        XCTAssertEqual(pulled.envelopes.map(\.logicalVersion), [SyncEnvelopeLimits.authenticatedFormatVersion])

        await writer.updatePeerCapabilities(SyncPeerCapabilities(outdatedDeviceNames: ["Old Mac"]))
        let result = try await writer.compact()
        XCTAssertEqual(result.outdatedDeviceNames, ["Old Mac"])
        XCTAssertEqual(result.removedVersionCount, 0)
        XCTAssertFalse(result.isFinished)
    }

    func testCompactionKeepsOnlyNewestVersionsForNewAndPartiallyCaughtUpReaders() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        let partial = await space.transport("partial")
        try await writer.push([
            try space.seal(compactionConversation(id: "a", origin: "writer", revision: 1)),
            try space.seal(compactionConversation(id: "b", origin: "writer", revision: 1)),
        ])
        let early = try await partial.pull(since: SyncCursor())
        XCTAssertEqual(early.envelopes.count, 2)
        for revision in 2...5 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }

        // No local receipts: every publication must be identified by its marker.
        let result = try await writer.compact()
        XCTAssertEqual(result.removedVersionCount, 4)
        XCTAssertGreaterThan(result.reclaimedByteCount, 0)
        XCTAssertTrue(result.isFinished)
        XCTAssertEqual(try space.names("segments").count, 2)
        XCTAssertEqual(try space.names("published").count, 2)

        let fresh = try await space.transport("fresh").pull(since: SyncCursor())
        XCTAssertEqual(
            Set(try fresh.envelopes.map { try space.codec.open($0).sourceFingerprint }),
            ["fingerprint-a-5", "fingerprint-b-1"]
        )
        XCTAssertEqual(fresh.remainingItemCount, 0)
        let resumed = try await partial.pull(since: early.cursor)
        XCTAssertEqual(try resumed.envelopes.map { try space.codec.open($0).sourceFingerprint }, ["fingerprint-a-5"])

        // The stream continues past the removed range.
        try await writer.push([try space.seal(compactionConversation(id: "b", origin: "writer", revision: 2))])
        let next = try await partial.pull(since: resumed.cursor)
        XCTAssertEqual(try next.envelopes.map { try space.codec.open($0).sourceFingerprint }, ["fingerprint-b-2"])
        XCTAssertEqual(try space.names("segments").last?.prefix(20), "00000000000000000007")
    }

    func testNewSegmentsArriveEvenWhenTheProviderKeepsTheFolderDate() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        let reader = await space.transport("reader")
        let segments = space.device.appending(path: "segments", directoryHint: .isDirectory)
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        func keepDate() throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: segments.path)
        }

        try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: 1))])
        try keepDate()
        let first = try await reader.pull(since: SyncCursor())
        XCTAssertEqual(first.envelopes.count, 1)
        // Fills the list the reader keeps for an unchanged folder.
        try await writer.push([try space.seal(compactionConversation(id: "b", origin: "writer", revision: 1))])
        try keepDate()
        let second = try await reader.pull(since: first.cursor)
        XCTAssertEqual(second.envelopes.count, 1)

        try await writer.push([try space.seal(compactionConversation(id: "c", origin: "writer", revision: 1))])
        try keepDate()
        let third = try await reader.pull(since: second.cursor)
        XCTAssertEqual(third.envelopes.count, 1, "The announced segment must be found without a new folder date")
    }

    func testUploadsListTheFolderOnceUntilSomethingElseChangesIt() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...4 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        var listings = await writer.ownPublicationListingCount
        XCTAssertEqual(listings, 1)

        // Repeating an upload is still recognized from the reused inventory.
        try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: 4))])
        XCTAssertEqual(try space.names("segments").count, 4)

        // A file this process did not write invalidates the inventory, and its
        // sequence is never reused.
        let foreign = String(format: "%020lld-", 9) + String(repeating: "a", count: 64) + ".tlpack"
        try Data("x".utf8).write(to: space.device.appending(path: "segments/\(foreign)"))
        try await writer.push([try space.seal(compactionConversation(id: "b", origin: "writer", revision: 1))])
        listings = await writer.ownPublicationListingCount
        XCTAssertEqual(listings, 2)
        XCTAssertEqual(try space.names("segments").last?.prefix(20), "00000000000000000010")
    }

    func testUploadAfterMaintenanceNeverReusesRetiredPublications() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...3 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        let result = try await writer.compact()
        XCTAssertEqual(result.removedVersionCount, 2)
        // The content of a removed version returns as a new publication.
        try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: 1))])
        XCTAssertEqual(try space.names("segments").map { String($0.prefix(20)) }, ["00000000000000000003", "00000000000000000004"])
    }

    func testUnidentifiedPublicationsAreNeverRemoved() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...4 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        let nothingRead = try await writer.compact(markerReads: 0)
        XCTAssertEqual(nothingRead.unresolvedPublicationCount, 4)
        XCTAssertEqual(nothingRead.removedVersionCount, 0)
        XCTAssertEqual(try space.names("segments").count, 4)

        // Newest first: two identified publications prove one is redundant.
        let partial = try await writer.compact(markerReads: 2)
        XCTAssertEqual(partial.unresolvedPublicationCount, 2)
        XCTAssertEqual(partial.removedVersionCount, 1)
        let rest = try await writer.compact(markerReads: 10)
        XCTAssertEqual(rest.removedVersionCount, 2)
        XCTAssertTrue(rest.isFinished)
    }

    func testEmptyMarkerIsIdentifiedFromItsSegment() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...3 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        try Data().write(to: space.files("published")[1])
        let result = try await space.transport("writer").compact()
        XCTAssertEqual(result.removedVersionCount, 2)
        XCTAssertTrue(result.isFinished)
        XCTAssertEqual(try space.names("segments").map { Int($0.prefix(20)) }, [3])
    }

    func testDamagedMarkerWaitsForASegmentThatIsNotDownloaded() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...3 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        try Data().write(to: space.files("published")[1])
        let offline = FolderSyncTransport(
            rootURL: space.root, manifest: space.manifest, currentDeviceID: "writer", keyData: space.key,
            segmentDataReader: { _, _ in throw POSIXError(.ETIMEDOUT) }
        )
        await offline.updatePeerCapabilities(SyncPeerCapabilities())
        let result = try await offline.compact()
        XCTAssertEqual(result.unresolvedPublicationCount, 1)
        XCTAssertFalse(result.isFinished)
        XCTAssertEqual(try space.names("segments").map { Int($0.prefix(20)) }, [2, 3])
    }

    func testUnidentifiablePublicationIsKeptWithoutHoldingBackTheRest() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...3 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        try Data().write(to: space.files("published")[0])
        try Data("damaged".utf8).write(to: space.files("segments")[0])
        let result = try await space.transport("writer").compact()
        XCTAssertEqual(result.removedVersionCount, 1)
        XCTAssertEqual(result.unresolvedPublicationCount, 0)
        XCTAssertTrue(result.isFinished)
        XCTAssertEqual(try space.names("segments").map { Int($0.prefix(20)) }, [1, 3])
    }

    func testMissingReplacementFileKeepsOlderVersions() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...3 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        let newest = try XCTUnwrap(space.files("segments").last)
        try FileManager.default.removeItem(at: newest)
        let result = try await writer.compact()
        XCTAssertEqual(result.removedVersionCount, 1)
        XCTAssertEqual(try space.names("segments").map { Int($0.prefix(20)) }, [2])
    }

    func testInterruptedRemovalResumesAndReadersSkipLeftovers() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for revision in 1...4 {
            try await writer.push([try space.seal(compactionConversation(id: "a", origin: "writer", revision: revision))])
        }
        let interrupted = try await writer.compact(removals: 2)
        XCTAssertEqual(interrupted.pendingRemovalCount, 4)
        XCTAssertFalse(interrupted.isFinished)
        let pulled = try await space.transport("reader").pull(since: SyncCursor())
        XCTAssertEqual(pulled.envelopes.count, 1, "Files already declared retired must not be read")

        let resumed = try await space.transport("writer").compact()
        XCTAssertTrue(resumed.isFinished)
        XCTAssertEqual(try space.names("segments").count, 1)
        XCTAssertEqual(try space.names("published").count, 1)
    }

    func testTamperedIndexNeverMakesReadersSkipContent() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let writer = await space.transport("writer")
        for id in ["a", "b", "c"] {
            try await writer.push([try space.seal(compactionConversation(id: id, origin: "writer", revision: 1))])
        }
        let forged = #"{"authenticationCode":"\#(String(repeating: "0", count: 64))","retired":[[1,2]],"version":1}"#
        try Data(forged.utf8).write(to: space.device.appending(path: FolderCompactionIndex.fileName))
        let pulled = try await space.transport("reader").pull(since: SyncCursor())
        XCTAssertEqual(pulled.envelopes.count, 3)
        do {
            _ = try await writer.compact()
            XCTFail("A writer must not extend an index it cannot authenticate")
        } catch {}
        XCTAssertEqual(try space.names("segments").count, 3)
    }

    func testOldSnapshotsAreRewrittenCompactAndThenRetired() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let envelope = try space.seal(compactionConversation(id: "a", origin: "writer", revision: 2))
        try await space.transport("writer", compact: false).push([envelope])
        let writer = await space.transport("writer")
        let before = try await writer.compact()
        XCTAssertEqual(before.uncompressedConversationIDs, ["a"])

        // Even byte-identical content is rewritten once, then stays idempotent.
        try await writer.push([envelope])
        try await writer.push([envelope])
        XCTAssertEqual(try space.names("segments").count, 2)
        let after = try await writer.compact()
        XCTAssertEqual(after.removedVersionCount, 1)
        XCTAssertTrue(after.uncompressedConversationIDs.isEmpty)
        XCTAssertEqual(try space.names("segments").map { ($0 as NSString).pathExtension }, ["tlpack"])
        let usage = try await writer.storageUsage()
        XCTAssertEqual(usage?.uncompressedByteCount, 0)
        XCTAssertEqual(usage?.fileCount, 2)
    }

    func testCompactionNeverTouchesAnotherMac() async throws {
        let space = try CompactionSpace()
        defer { space.cleanup() }
        let other = await space.transport("other")
        for revision in 1...3 {
            try await other.push([try space.seal(compactionConversation(id: "x", origin: "other", revision: revision), origin: "other")])
        }
        let result = try await space.transport("writer").compact()
        XCTAssertEqual(result.removedVersionCount, 0)
        let pulled = try await space.transport("reader").pull(since: SyncCursor())
        XCTAssertEqual(pulled.envelopes.count, 3)
    }
}

private extension FolderSyncTransport {
    func compact(markerReads: Int = 1_000, removals: Int = 1_000) async throws -> SyncStorageCompaction {
        let result = try await compactOwnHistory(
            knownPublications: [:], maximumMarkerReads: markerReads, maximumRemovals: removals
        )
        return try XCTUnwrap(result)
    }
}

private struct CompactionSpace {
    let root: URL
    let key = Data(repeating: 0x5A, count: 32)
    let manifest: FolderSyncManifest
    let codec: EncryptedEnvelopeCodec

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ThreadlineCompactionTests-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        manifest = try FolderSyncManifest.create(at: root, keyData: key, createdByDeviceID: "fixture")
        codec = try EncryptedEnvelopeCodec(keyData: key)
    }

    func transport(_ deviceID: String, compact: Bool = true) async -> FolderSyncTransport {
        let transport = FolderSyncTransport(rootURL: root, manifest: manifest, currentDeviceID: deviceID, keyData: key)
        if compact { await transport.updatePeerCapabilities(SyncPeerCapabilities()) }
        return transport
    }

    func seal(_ conversation: ProviderConversation, origin: String = "writer") throws -> SyncEnvelope {
        try codec.seal(conversation, originDeviceID: origin, createdAt: conversation.summary.updatedAt)
    }

    var device: URL {
        root.appending(path: "devices/\(FolderSyncFileSystem.deviceDirectoryName("writer"))", directoryHint: .isDirectory)
    }

    func files(_ folder: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: device.appending(path: folder), includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func names(_ folder: String) throws -> [String] { try files(folder).map(\.lastPathComponent) }

    func byteCount(_ folder: String) throws -> Int {
        try files(folder).reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
