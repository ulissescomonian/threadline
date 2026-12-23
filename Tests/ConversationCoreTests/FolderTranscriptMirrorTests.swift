import Foundation
import XCTest
@testable import ConversationCore

final class FolderTranscriptMirrorTests: XCTestCase {
    private var root: URL!
    private var folder: URL!
    private var manifest: FolderSyncManifest!
    private let key = Data(repeating: 0x5A, count: 32)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ThreadlineTranscriptMirrorTests-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        folder = root.appending(path: "space", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manifest = try FolderSyncManifest.create(at: folder, keyData: key, createdByDeviceID: "mini")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testSharesEncryptedContentAndLeavesOutAnUnfinishedLine() async throws {
        let secret = "synthetic-secret-marker"
        let content = Data("{\"text\":\"\(secret)\"}\n{\"text\":\"unfin".utf8)
        let writer = try mirror("mini")
        let publication = try await writer.publish(
            [try source("a", content)], retaining: [], maximumUploadByteCount: .max
        )
        XCTAssertEqual(publication.sharedCount, 1)
        for file in try files() {
            let stored = try Data(contentsOf: file)
            XCTAssertNil(stored.range(of: Data(secret.utf8)))
            XCTAssertNil(stored.range(of: Data("project-a".utf8)))
        }

        let received = await (try mirror("book")).remoteTranscripts(deviceIDs: ["mini", "book"])
        let transcript = try XCTUnwrap(received.first?.transcripts.first)
        let copy = root.appending(path: "copy")
        try await (try mirror("book")).assemble(transcript, from: "mini", localCopy: nil, to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), Data("{\"text\":\"\(secret)\"}\n".utf8))
    }

    func testAGrowingSessionUploadsOnlyItsLastBlock() async throws {
        let writer = try mirror("mini")
        let first = lines(byteCount: 9 * 1_024 * 1_024)
        let initial = try await writer.publish(
            [try source("a", first)], retaining: [], maximumUploadByteCount: .max
        )
        let before = Set(try blocks().map(\.lastPathComponent))
        XCTAssertEqual(before.count, 3)

        let longer = first + Data("{\"text\":\"one more\"}\n".utf8)
        let update = try await writer.publish(
            [try source("a", longer)], retaining: [], maximumUploadByteCount: .max
        )
        let after = Set(try blocks().map(\.lastPathComponent))
        XCTAssertEqual(after.count, 3, "The replaced last block must be removed")
        XCTAssertEqual(before.intersection(after).count, 2)
        XCTAssertLessThan(update.uploadedByteCount, initial.uploadedByteCount / 2)

        let unchanged = try await writer.publish(
            [try source("a", longer)], retaining: [], maximumUploadByteCount: .max
        )
        XCTAssertEqual(unchanged.uploadedByteCount, 0)
    }

    func testAssemblingReusesLocalBlocksAndRejectsDamagedOnes() async throws {
        let content = lines(byteCount: 9 * 1_024 * 1_024)
        _ = try await mirror("mini").publish(
            [try source("a", content)], retaining: [], maximumUploadByteCount: .max
        )
        let reader = try mirror("book")
        let received = await reader.remoteTranscripts(deviceIDs: ["mini"])
        let transcript = try XCTUnwrap(received.first?.transcripts.first)
        let firstBlock = try XCTUnwrap(try blocks().first {
            $0.lastPathComponent.hasPrefix(transcript.chunks[0].name)
        })
        try Data(repeating: 1, count: 128).write(to: firstBlock)

        let local = root.appending(path: "local")
        try content.prefix(5 * 1_024 * 1_024).write(to: local)
        let copy = root.appending(path: "copy")
        try await reader.assemble(transcript, from: "mini", localCopy: local, to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), content)

        do {
            try await reader.assemble(transcript, from: "mini", localCopy: nil, to: root.appending(path: "bad"))
            XCTFail("A damaged block must be rejected")
        } catch { XCTAssertTrue(error is ThreadlineError) }
    }

    func testAnIndexIsOnlyValidForItsOwnMacAndKey() async throws {
        _ = try await mirror("mini").publish(
            [try source("a", lines(byteCount: 100))], retaining: [], maximumUploadByteCount: .max
        )
        let devices = folder.appending(path: "devices", directoryHint: .isDirectory)
        try FileManager.default.copyItem(
            at: devices.appending(path: FolderSyncFileSystem.deviceDirectoryName("mini")),
            to: devices.appending(path: FolderSyncFileSystem.deviceDirectoryName("impostor"))
        )
        let copied = await (try mirror("book")).remoteTranscripts(deviceIDs: ["impostor"])
        XCTAssertTrue(copied.isEmpty)
        let other = try FolderTranscriptMirror(
            rootURL: folder, manifest: manifest, currentDeviceID: "book", keyData: Data(repeating: 1, count: 32)
        )
        let unreadable = await other.remoteTranscripts(deviceIDs: ["mini"])
        XCTAssertTrue(unreadable.isEmpty)
    }

    func testABoundedPassKeepsWhatWasAlreadySharedAndStoppingRemovesOnlyOwnFiles() async throws {
        let writer = try mirror("mini")
        let sources = [try source("a", lines(byteCount: 500)), try source("b", lines(byteCount: 700))]
        _ = try await writer.publish(sources, retaining: [], maximumUploadByteCount: .max)
        let grown = [try source("a", lines(byteCount: 900)), try source("b", lines(byteCount: 1_100))]
        let bounded = try await writer.publish(grown, retaining: [], maximumUploadByteCount: 1)
        XCTAssertEqual(bounded.sharedCount, 1)
        XCTAssertEqual(bounded.pendingCount, 1)
        let own = try await writer.ownTranscripts()
        XCTAssertEqual(Set(own.map(\.sessionID)), ["a", "b"])

        _ = try await mirror("book").publish(
            [try source("c", lines(byteCount: 300))], retaining: [], maximumUploadByteCount: .max
        )
        try await writer.removeOwnTranscripts()
        XCTAssertEqual(try blocks().count, 1)
        let remaining = await writer.remoteTranscripts(deviceIDs: ["book"])
        XCTAssertEqual(remaining.first?.transcripts.map(\.sessionID), ["c"])
    }

    private func mirror(_ deviceID: String) throws -> FolderTranscriptMirror {
        try FolderTranscriptMirror(rootURL: folder, manifest: manifest, currentDeviceID: deviceID, keyData: key)
    }

    private func source(_ id: String, _ content: Data) throws -> TranscriptSource {
        let url = root.appending(path: "\(id).jsonl")
        try content.write(to: url)
        return TranscriptSource(
            provider: .claude, sessionID: id, relativePath: "project-a/\(id).jsonl", url: url,
            byteCount: Int64(content.count), modifiedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    private func lines(byteCount: Int) -> Data {
        var data = Data(capacity: byteCount + 64)
        var state: UInt64 = 42
        while data.count < byteCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            data.append(Data("{\"value\":\"\(state)\"}\n".utf8))
        }
        return data
    }

    private func files() throws -> [URL] {
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        return (enumerator?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private func blocks() throws -> [URL] { try files().filter { $0.pathExtension == "tlblock" } }
}
