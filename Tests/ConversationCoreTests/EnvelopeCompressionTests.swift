import CryptoKit
import Foundation
import XCTest
@testable import ConversationCore

@MainActor
final class EnvelopeCompressionTests: XCTestCase {
    private let key = Data(repeating: 0x11, count: 32)

    func testRoundTripsTextRandomAndEmptyData() throws {
        let text = Data(String(repeating: "conversation text ", count: 5_000).utf8)
        let random = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        for data in [text, random, Data()] {
            let framed = EnvelopeCompression.compress(data)
            XCTAssertEqual(try EnvelopeCompression.decompress(framed, maximumByteCount: 1_000_000), data)
        }
        XCTAssertLessThan(EnvelopeCompression.compress(text).count, text.count / 10)
        XCTAssertEqual(EnvelopeCompression.compress(random).count, random.count + 9)
    }

    func testRejectsExpansionPastTheCeilingAndForgedLengths() {
        let framed = EnvelopeCompression.compress(Data(repeating: 0x41, count: 100_000))
        XCTAssertThrowsError(try EnvelopeCompression.decompress(framed, maximumByteCount: 99_999))
        var understated = framed
        understated.replaceSubrange(1..<9, with: withUnsafeBytes(of: UInt64(500).bigEndian) { Data($0) })
        XCTAssertThrowsError(try EnvelopeCompression.decompress(understated, maximumByteCount: 1_000_000))
        XCTAssertThrowsError(try EnvelopeCompression.decompress(framed.prefix(5), maximumByteCount: 1_000_000))
        XCTAssertThrowsError(try EnvelopeCompression.decompress(Data([9]) + framed.dropFirst(), maximumByteCount: 1_000_000))
        XCTAssertThrowsError(try EnvelopeCompression.decompress(framed.prefix(framed.count / 2), maximumByteCount: 1_000_000))
    }

    func testCompressedAndUncompressedEnvelopesShareIdentityAndContent() throws {
        let conversation = compactionConversation(id: "c1", origin: "mac", revision: 1)
        let date = Date(timeIntervalSince1970: 1_000)
        let compact = try EncryptedEnvelopeCodec(keyData: key)
        let older = try EncryptedEnvelopeCodec(keyData: key, format: .uncompressed)
        let small = try compact.seal(conversation, originDeviceID: "mac", createdAt: date)
        let large = try older.seal(conversation, originDeviceID: "mac", createdAt: date)

        XCTAssertEqual(small.logicalVersion, SyncEnvelopeLimits.compressedFormatVersion)
        XCTAssertEqual(large.logicalVersion, SyncEnvelopeLimits.authenticatedFormatVersion)
        XCTAssertEqual(small.id, large.id)
        XCTAssertLessThan(small.encryptedPayload.count, large.encryptedPayload.count / 4)
        XCTAssertEqual(try older.open(small), conversation)
        XCTAssertEqual(try compact.open(large), conversation)

        let converted = try compact.transcode(small, to: .uncompressed)
        XCTAssertEqual(converted.logicalVersion, SyncEnvelopeLimits.authenticatedFormatVersion)
        XCTAssertEqual(converted.id, small.id)
        XCTAssertEqual(converted.createdAt, small.createdAt)
        XCTAssertEqual(try older.open(converted), conversation)
    }

    func testDowngradingTheDeclaredFormatFailsAuthentication() throws {
        let codec = try EncryptedEnvelopeCodec(keyData: key)
        let sealed = try codec.seal(compactionConversation(id: "c1", origin: "mac", revision: 1), originDeviceID: "mac")
        for version in [SyncEnvelopeLimits.legacyFormatVersion, SyncEnvelopeLimits.authenticatedFormatVersion] {
            XCTAssertThrowsError(try codec.open(SyncEnvelope(
                id: sealed.id, objectType: sealed.objectType, logicalVersion: version,
                originDeviceID: sealed.originDeviceID, createdAt: sealed.createdAt,
                encryptedPayload: sealed.encryptedPayload, payloadHash: sealed.payloadHash
            )))
        }
    }
}

/// Synthetic, highly repetitive transcript. Later revisions append events.
func compactionConversation(
    id: String,
    origin: String,
    revision: Int,
    updatedAt: Date? = nil
) -> ProviderConversation {
    let start = Date(timeIntervalSince1970: 500)
    let updated = updatedAt ?? start.addingTimeInterval(TimeInterval(revision))
    return ProviderConversation(
        summary: ConversationSummary(
            id: id, provider: .claude, providerSessionID: "session-\(id)", title: "Synthetic \(id)",
            createdAt: start, updatedAt: updated, originDeviceID: origin, messageCount: revision
        ),
        events: (1...revision).map { index in
            ConversationEvent(
                id: "\(id)-event-\(index)", conversationID: id, sequence: Int64(index),
                timestamp: start.addingTimeInterval(TimeInterval(index)), kind: .assistantMessage, role: .assistant,
                text: String(repeating: "synthetic answer \(index) ", count: 400),
                contentHash: "hash-\(id)-\(index)", sourceDeviceID: origin
            )
        },
        sourceFingerprint: "fingerprint-\(id)-\(revision)",
        sourceSchemaVersion: "test-v1"
    )
}
