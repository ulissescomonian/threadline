import ConversationCore
import Foundation
import ProviderKit
import XCTest
@testable import ThreadlineRuntime

final class SessionContinuityTests: XCTestCase {
    private let session = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    private var root: URL!
    private var folder: URL!
    private var manifest: FolderSyncManifest!
    private let key = Data(repeating: 0x33, count: 32)
    private let start = Date(timeIntervalSinceNow: -86_400)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ThreadlineSessionContinuityTests-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        folder = root.appending(path: "space", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manifest = try FolderSyncManifest.create(at: folder, keyData: key, createdByDeviceID: "mini")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testASessionMovesBetweenMacsInBothDirectionsAndThenSettles() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        try mini.write(session, ["a", "b"], at: start)

        let shared = try await mini.run()
        XCTAssertEqual(shared.sharedCount, 1)
        let received = try await book.run()
        XCTAssertEqual(received.updatedCount, 1)
        XCTAssertEqual(received.receivedCount, 1)
        XCTAssertEqual(received.sharedCount, 0, "A received copy without news is not shared back")
        XCTAssertEqual(try book.messages(session), ["a", "b"])

        try book.append(session, ["c", "d"], at: start.addingTimeInterval(600))
        let continued = try await book.run()
        XCTAssertEqual(continued.sharedCount, 1)
        let returned = try await mini.run()
        XCTAssertEqual(returned.updatedCount, 1)
        XCTAssertEqual(try mini.messages(session), ["a", "b", "c", "d"])

        try mini.append(session, ["e"], at: start.addingTimeInterval(1_200))
        _ = try await mini.run()
        _ = try await book.run()
        XCTAssertEqual(try book.messages(session), ["a", "b", "c", "d", "e"])

        for _ in 0..<2 {
            let miniAgain = try await mini.run(), bookAgain = try await book.run()
            XCTAssertEqual(miniAgain.updatedCount + bookAgain.updatedCount, 0, "Macs must not keep answering each other")
        }
        XCTAssertEqual(try mini.sessionCount(), 1)
        XCTAssertEqual(try book.sessionCount(), 1)
    }

    func testBothContinuationsSurviveOnBothMacsWithoutMultiplying() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        try mini.write(session, ["a"], at: start)
        _ = try await mini.run()
        _ = try await book.run()
        try mini.append(session, ["from-mini"], at: start.addingTimeInterval(60))
        try book.append(session, ["from-book"], at: start.addingTimeInterval(90))
        for _ in 0..<4 {
            _ = try await mini.run()
            _ = try await book.run()
        }
        XCTAssertEqual(try mini.messages(session), ["a", "from-mini"])
        XCTAssertEqual(try book.messages(session), ["a", "from-book"])
        for mac in [mini, book] {
            XCTAssertEqual(try mac.sessionCount(), 2)
            XCTAssertEqual(Set(try mac.allMessages().flatMap { $0 }), ["a", "from-mini", "from-book"])
        }
    }

    func testRemovedOldAndUnavailableSessionsAreNotBroughtBack() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        try mini.write(session, ["a"], at: start)
        let old = "aaaaaaaa-bbbb-4ccc-8ddd-000000000000"
        try mini.write(old, ["x"], at: Date(timeIntervalSinceNow: -40 * 86_400))
        _ = try await mini.run()
        _ = try await book.run()
        XCTAssertEqual(try book.sessionCount(), 1, "Sessions outside the sharing window stay on their Mac")

        try book.remove(session)
        try mini.append(session, ["b"], at: start.addingTimeInterval(60))
        _ = try await mini.run()
        _ = try await book.run()
        XCTAssertEqual(try book.sessionCount(), 0)

        let unused = try Mac("unused", self, usesClaude: false)
        let nothing = try await unused.run()
        XCTAssertEqual(nothing, SessionContinuitySummary())
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.projects.path))
    }

    func testAnActiveSessionIsSharedOnceSettledUnlessRequested() async throws {
        let mini = try Mac("mini", self)
        try mini.write(session, ["a"], at: Date(timeIntervalSinceNow: -30))
        _ = try await mini.run()
        let first = try await mini.sharedByteCount()
        try mini.append(session, ["b"], at: Date())
        _ = try await mini.run()
        let active = try await mini.sharedByteCount()
        XCTAssertEqual(active, first)
        _ = try await mini.run(immediately: true)
        let requested = try await mini.sharedByteCount()
        XCTAssertGreaterThan(requested, first)
    }

    func testBlocksThatHaveNotArrivedAreRetried() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        try mini.write(session, ["a"], at: start)
        _ = try await mini.run()
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        let block = try XCTUnwrap((enumerator?.allObjects as? [URL])?.first { $0.pathExtension == "tlblock" })
        let aside = root.appending(path: "aside")
        try FileManager.default.moveItem(at: block, to: aside)
        let waiting = try await book.run()
        XCTAssertEqual(waiting.waitingForDownloadCount, 1)
        XCTAssertEqual(try book.sessionCount(), 0)
        try FileManager.default.moveItem(at: aside, to: block)
        _ = try await book.run()
        XCTAssertEqual(try book.messages(session), ["a"])
    }

    private struct Mac {
        let projects: URL
        let mirror: FolderTranscriptMirror
        let continuity: SessionContinuity

        init(_ id: String, _ test: SessionContinuityTests, usesClaude: Bool = true) throws {
            let home = test.root.appending(path: id, directoryHint: .isDirectory)
            let support = home.appending(path: "support", directoryHint: .isDirectory)
            projects = home.appending(path: "claude/projects", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            if usesClaude { try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true) }
            mirror = try FolderTranscriptMirror(
                rootURL: test.folder, manifest: test.manifest, currentDeviceID: id, keyData: test.key
            )
            continuity = SessionContinuity(
                mirror: mirror,
                files: ClaudeSessionFiles(
                    claudeHomeURL: home.appending(path: "claude"), homeDirectoryURL: URL(filePath: "/Users/\(id)")
                ),
                applicationSupportURL: support
            )
            folder = projects.appending(path: "-Users-\(id)-work", directoryHint: .isDirectory)
        }

        private let folder: URL

        func run(immediately: Bool = false) async throws -> SessionContinuitySummary {
            try await continuity.run(devices: ["mini", "book"].map {
                RegisteredDevice(
                    id: $0, displayName: "This Mac", systemVersion: "test", appVersion: "1.1.0",
                    registeredAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1)
                )
            }, immediately: immediately)
        }

        func sharedByteCount() async throws -> Int64 { try await mirror.ownTranscripts().reduce(0) { $0 + $1.byteCount } }

        func write(_ session: String, _ messages: [String], at date: Date) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: url(session))
            try append(session, messages, at: date)
        }

        func append(_ session: String, _ messages: [String], at date: Date) throws {
            let handle = try FileHandle(forWritingTo: url(session))
            try handle.seekToEnd()
            for message in messages {
                try handle.write(contentsOf: Data(
                    "{\"type\":\"user\",\"uuid\":\"\(message)\",\"sessionId\":\"\(session)\"}\n".utf8
                ))
            }
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url(session).path)
        }

        func remove(_ session: String) throws { try FileManager.default.removeItem(at: url(session)) }
        func messages(_ session: String) throws -> [String] { try Self.messages(in: url(session)) }
        func sessionCount() throws -> Int { try sessionFiles().count }
        func allMessages() throws -> [[String]] { try sessionFiles().map(Self.messages) }

        private func url(_ session: String) -> URL { folder.appending(path: "\(session).jsonl") }

        private func sessionFiles() throws -> [URL] {
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        }

        private static func messages(in url: URL) throws -> [String] {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap {
                (try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["uuid"] as? String
            }
        }
    }
}
