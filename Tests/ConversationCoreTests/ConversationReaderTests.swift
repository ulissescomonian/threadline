import Foundation
import XCTest
@testable import ConversationCore

@MainActor
final class ConversationReaderTests: XCTestCase {
    func testInterfaceReadsFinishWhileTheStoreIsBusy() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ThreadlineReader-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let codec = GatedCodec()
        let store = try SQLiteConversationStore(
            databaseURL: directory.appending(path: "library.sqlite"), deviceID: "mac", envelopeCodec: codec
        )
        try await store.migrate()
        try await store.upsert(compactionConversation(id: "first", origin: "mac", revision: 1))

        codec.close()
        let writing = Task.detached {
            try await store.upsert(compactionConversation(id: "second", origin: "mac", revision: 1))
        }
        await codec.waitUntilBlocked()

        // The store actor is held inside the codec. These would deadlock if
        // they still needed it.
        let list = try await store.listConversations(query: nil, provider: nil, favoritesOnly: false)
        XCTAssertEqual(list.map(\.id), ["first"])
        let detail = try await store.conversation(id: "first")
        XCTAssertFalse(try XCTUnwrap(detail).events.isEmpty)
        let health = try await store.healthSnapshot()
        XCTAssertEqual(health.indexedConversationCount, 1)

        codec.open()
        try await writing.value
        // A finished write is visible to the very next read.
        let updated = try await store.listConversations(query: nil, provider: nil, favoritesOnly: false)
        XCTAssertEqual(Set(updated.map(\.id)), ["first", "second"])
        try await store.setFavorite(true, conversationID: "second")
        let favorites = try await store.listConversations(query: nil, provider: nil, favoritesOnly: true)
        XCTAssertEqual(favorites.map(\.id), ["second"])
    }
}

/// Blocks `seal` on demand, which keeps the store actor occupied.
private final class GatedCodec: SyncEnvelopeCodec, @unchecked Sendable {
    private let base = try! EncryptedEnvelopeCodec(keyData: Data(repeating: 1, count: 32))
    private let condition = NSCondition()
    private var isClosed = false
    private var isBlocked = false

    func close() { condition.withLock { isClosed = true } }

    func open() {
        condition.withLock {
            isClosed = false
            condition.broadcast()
        }
    }

    func waitUntilBlocked() async {
        while !condition.withLock({ isBlocked }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func seal(_ conversation: ProviderConversation, originDeviceID: String, createdAt: Date) throws -> SyncEnvelope {
        condition.lock()
        while isClosed {
            isBlocked = true
            condition.wait()
        }
        condition.unlock()
        return try base.seal(conversation, originDeviceID: originDeviceID, createdAt: createdAt)
    }

    func open(_ envelope: SyncEnvelope) throws -> ProviderConversation { try base.open(envelope) }
}
