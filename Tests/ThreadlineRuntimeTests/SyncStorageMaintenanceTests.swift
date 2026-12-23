import ConversationCore
import Foundation
import ProviderKit
import XCTest
@testable import ThreadlineRuntime

@MainActor
final class SyncStorageMaintenanceTests: XCTestCase {
    func testActiveConversationsWaitUntilQuietOrOverdue() async throws {
        let space = try MaintenanceSpace()
        defer { space.cleanup() }
        let store = try await space.store("mac-a")
        let now = Date()
        try await store.upsert(synthetic("live", origin: "mac-a", revision: 1, updatedAt: now))
        try await store.upsert(synthetic("quiet", origin: "mac-a", revision: 1, updatedAt: now.addingTimeInterval(-3_600)))

        // Never published: other Macs get a first copy right away.
        let first = try await store.pending(.settled, now: now)
        XCTAssertEqual(first.count, 2)
        try await store.markEnvelopesAcknowledged(ids: first.map(\.id))

        try await store.upsert(synthetic("live", origin: "mac-a", revision: 2, updatedAt: now))
        let whileActive = try await store.pending(.settled, now: now.addingTimeInterval(60))
        XCTAssertTrue(whileActive.isEmpty)
        let explicit = try await store.pending(.immediate, now: now.addingTimeInterval(60))
        XCTAssertEqual(explicit.count, 1, "Sync Now must not wait")
        let settled = try await store.pending(.settled, now: now.addingTimeInterval(11 * 60))
        XCTAssertEqual(settled.count, 1)

        // A session that never pauses is still published once per hour.
        let later = now.addingTimeInterval(61 * 60)
        try await store.upsert(synthetic("live", origin: "mac-a", revision: 3, updatedAt: later))
        let overdue = try await store.pending(.settled, now: later)
        XCTAssertEqual(overdue.count, 1)
    }

    func testMacThatLostItsLibraryRestoresItsOwnConversations() async throws {
        let space = try MaintenanceSpace()
        defer { space.cleanup() }
        let original = try await space.services("mac-a")
        for revision in 1...3 {
            try await original.store.upsert(synthetic("lost", origin: "mac-a", revision: revision))
            try await original.syncNow()
        }

        let rebuilt = try await space.services("mac-a", support: "mac-a-after-loss")
        try await rebuilt.syncNow()
        let restored = try await rebuilt.store.conversation(id: "lost")
        XCTAssertEqual(restored?.events.count, 3)
        XCTAssertEqual(restored?.summary.originDeviceID, "mac-a")
        XCTAssertEqual(restored?.summary.syncAvailability, .acknowledged)
        let pending = try await rebuilt.store.pendingEnvelopes(limit: 10)
        XCTAssertTrue(pending.isEmpty, "Restoring must not upload everything again")
    }

    func testRestoreNeverReplacesNewerOrQueuedLocalWork() async throws {
        let space = try MaintenanceSpace()
        defer { space.cleanup() }
        let original = try await space.services("mac-a")
        try await original.store.upsert(synthetic("work", origin: "mac-a", revision: 2))
        try await original.syncNow()

        let rebuilt = try await space.services("mac-a", support: "mac-a-newer")
        try await rebuilt.store.upsert(synthetic("work", origin: "mac-a", revision: 4))
        try await rebuilt.syncNow()
        let kept = try await rebuilt.store.conversation(id: "work")
        XCTAssertEqual(kept?.events.count, 4)
    }

    func testMaintenanceShrinksAnOldSpaceWithoutLosingAnyConversation() async throws {
        let space = try MaintenanceSpace()
        defer { space.cleanup() }
        // The other Mac still runs an older release, so history is written in
        // the older format and nothing may be removed.
        let oldPeer = try await space.services("mac-b", version: "1.0.1")
        _ = await oldPeer.devicesSnapshot(refreshRemote: true)
        let writer = try await space.services("mac-a")
        for revision in 1...4 {
            for id in ["one", "two", "three"] {
                try await writer.store.upsert(synthetic(id, origin: "mac-a", revision: revision))
            }
            try await writer.syncNow()
        }
        let blocked = try await writer.maintainSyncStorage()
        XCTAssertEqual(blocked?.outdatedDeviceNames, ["mac-b"])
        let beforeUsage = try await writer.syncStorageUsage()
        let before = try XCTUnwrap(beforeUsage)
        XCTAssertGreaterThan(before.uncompressedByteCount, 0)

        // Both Macs updated. A fresh registry instance avoids its 10-minute cache.
        let updatedPeer = try await space.services("mac-b", version: "1.1.0")
        _ = await updatedPeer.devicesSnapshot(refreshRemote: true)
        let updated = try await space.services("mac-a")
        var passes = 0
        while passes < 10 {
            let result = try await updated.maintainSyncStorage()
            let pass = try XCTUnwrap(result)
            passes += 1
            if pass.requeuedConversationCount > 0 { try await updated.syncNow(policy: .settled) }
            if pass.isFinished { break }
        }
        XCTAssertLessThan(passes, 10, "Maintenance must reach a stable end")

        let afterUsage = try await updated.syncStorageUsage()
        let after = try XCTUnwrap(afterUsage)
        XCTAssertEqual(after.uncompressedByteCount, 0)
        XCTAssertLessThan(after.totalByteCount * 10, before.totalByteCount)

        let newcomer = try await space.services("mac-c", version: "1.1.0")
        try await newcomer.syncNow()
        for id in ["one", "two", "three"] {
            let conversation = try await newcomer.store.conversation(id: id)
            XCTAssertEqual(conversation?.events.count, 4, id)
        }
        let quarantined = try await newcomer.store.healthSnapshot().issues
        XCTAssertTrue(quarantined.isEmpty)
    }
}

private extension SQLiteConversationStore {
    func pending(_ policy: SyncPublicationPolicy, now: Date) async throws -> [SyncEnvelope] {
        try await pendingEnvelopes(limit: 10, maximumBytes: 10_000_000, policy: policy, now: now)
    }
}

private struct MaintenanceSpace {
    let root: URL
    let folder: URL
    let key = Data((0..<32).map(UInt8.init))
    let manifest: FolderSyncManifest

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "ThreadlineMaintenance-\(UUID().uuidString)", directoryHint: .isDirectory)
        folder = root.appending(path: "shared", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manifest = try FolderSyncManifest.create(at: folder, keyData: key, createdByDeviceID: "mac-a")
    }

    func store(_ deviceID: String, support: String? = nil) async throws -> SQLiteConversationStore {
        let directory = root.appending(path: support ?? deviceID, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try SQLiteConversationStore(
            databaseURL: directory.appending(path: "Threadline.sqlite"), deviceID: deviceID,
            envelopeCodec: EncryptedEnvelopeCodec(keyData: key), queuesForSync: true
        )
        try await store.migrate()
        return store
    }

    func services(_ deviceID: String, support: String? = nil, version: String = "1.1.0") async throws -> ApplicationServices {
        let directory = root.appending(path: support ?? deviceID, directoryHint: .isDirectory)
        let store = try await store(deviceID, support: support)
        return ApplicationServices(
            store: store,
            configuration: RuntimeConfiguration(
                applicationSupportURL: directory,
                codexHomeURL: directory.appending(path: "codex"), claudeHomeURL: directory.appending(path: "claude")
            ),
            deviceID: deviceID,
            providers: ProviderRegistry(adapters: [:]),
            transport: FolderSyncTransport(rootURL: folder, manifest: manifest, currentDeviceID: deviceID, keyData: key),
            deviceRegistry: FolderDeviceRegistry(
                profile: DeviceProfile(id: deviceID, displayName: deviceID, systemVersion: "test", appVersion: version),
                rootURL: folder, keyData: key, keyFingerprint: manifest.keyFingerprint,
                cacheURL: directory.appending(path: "devices.json")
            ),
            remoteSyncConfigured: true,
            transportDisplayName: "Test Folder"
        )
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private func synthetic(_ id: String, origin: String, revision: Int, updatedAt: Date? = nil) -> ProviderConversation {
    let start = Date(timeIntervalSince1970: 1_000)
    return ProviderConversation(
        summary: ConversationSummary(
            id: id, provider: .claude, providerSessionID: "session-\(id)", title: "Synthetic \(id)", createdAt: start,
            updatedAt: updatedAt ?? start.addingTimeInterval(TimeInterval(revision)), originDeviceID: origin, messageCount: revision
        ),
        events: (1...revision).map { index in
            ConversationEvent(
                id: "\(id)-\(index)", conversationID: id, sequence: Int64(index), timestamp: start.addingTimeInterval(TimeInterval(index)),
                kind: .assistantMessage, role: .assistant, text: String(repeating: "synthetic answer \(index) ", count: 800),
                contentHash: "hash-\(id)-\(index)", sourceDeviceID: origin
            )
        },
        sourceFingerprint: "fingerprint-\(id)-\(revision)", sourceSchemaVersion: "test-v1"
    )
}
