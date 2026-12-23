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

    func testCodexSessionsMoveBesideClaudeSessionsEvenAfterCodexCompactsThem() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        let compacted = "019a0000-0000-7000-8000-000000000001", open = "019a0000-0000-7000-8000-000000000002"
        try mini.write(session, ["a"], at: start)
        try mini.writeCodex(compacted, ["one"], at: start, isCompacted: true)
        try mini.writeCodex(open, ["two"], at: start)

        let shared = try await mini.run()
        XCTAssertEqual(shared.sharedCount, 3)
        let received = try await book.run()
        XCTAssertEqual(received.updatedCount, 3)
        XCTAssertEqual(received.sharedCount, 0)
        XCTAssertEqual(try book.messages(session), ["a"])
        XCTAssertEqual(try book.codexMessages(compacted), ["one"])

        // Continued on the other Mac, while this one still has the compacted file.
        try book.writeCodex(compacted, ["one", "reply"], at: start.addingTimeInterval(600))
        _ = try await book.run()
        let returned = try await mini.run()
        XCTAssertEqual(returned.updatedCount, 1)
        XCTAssertEqual(try mini.codexMessages(compacted), ["one", "reply"])

        // Compacting changes the file, not the session, so nothing is sent again.
        try mini.writeCodex(open, ["two"], at: start.addingTimeInterval(1), isCompacted: true)
        let before = try mini.sharedBlocks()
        for _ in 0..<2 {
            let miniAgain = try await mini.run(), bookAgain = try await book.run()
            XCTAssertEqual(miniAgain.updatedCount + bookAgain.updatedCount, 0)
        }
        XCTAssertEqual(try mini.sharedBlocks(), before)
    }

    func testAMacWithoutCodexKeepsWaitingForItsSessions() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self, usesCodex: false)
        try mini.writeCodex(session, ["one"], at: start)
        _ = try await mini.run()
        let waiting = try await book.run()
        XCTAssertEqual(waiting.receivedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: book.codexSessions.path))
        try FileManager.default.createDirectory(at: book.codexSessions, withIntermediateDirectories: true)
        let received = try await book.run()
        XCTAssertEqual(received.receivedCount, 1)
    }

    func testReceivedSessionsAreListedOnceAndAgainAfterAFailure() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        try mini.writeCodex(session, ["one"], at: start)
        _ = try await mini.run()
        let sent = await mini.listing.requestCount
        XCTAssertEqual(sent, 0, "Nothing was added on the Mac that shares")

        await book.listing.setFails(true)
        let received = try await book.run()
        XCTAssertEqual(received.updatedCount, 1, "The session arrives even when the provider cannot list it")
        await book.listing.setFails(false)
        for _ in 0..<3 { _ = try await book.run() }
        let requested = await book.listing.requestCount
        XCTAssertEqual(requested, 2, "One failure, one success, and no more")
    }

    func testSessionsReceivedByAnEarlierVersionAreListedToo() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        try mini.writeCodex(session, ["one"], at: start)
        _ = try await mini.run()
        _ = try await book.run()
        let record = root.appending(path: "book/support/session-continuity.json")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        XCTAssertNotNil(state.removeValue(forKey: "unlisted"))
        try JSONSerialization.data(withJSONObject: state).write(to: record)
        _ = try await book.run()
        let requested = await book.listing.requestCount
        XCTAssertEqual(requested, 2)
    }

    func testALongExchangeStartsWithTheNewestSessionAndReportsItsProgress() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        for number in 0..<6 {
            try mini.writeCodex(
                "019a0000-0000-7000-8000-00000000000\(number)", ["\(number)"],
                at: start.addingTimeInterval(TimeInterval(number) * -600)
            )
        }
        _ = try await mini.run()
        let reports = Reports()
        let newest = book.codexSessions
        let finished = try await book.run { progress in
            let names = FileManager.default.enumerator(at: newest, includingPropertiesForKeys: nil)?
                .compactMap { ($0 as? URL)?.lastPathComponent }.filter { $0.hasSuffix(".jsonl") } ?? []
            await reports.add(progress, names)
        }
        let counts = await reports.values.map { [$0.0.receivedCount, $0.0.incomingCount] }
        XCTAssertEqual(counts, (0..<6).map { [$0, 6 - $0] })
        let first = await reports.values[1].1
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first[0].hasSuffix("0.jsonl"), "The most recent session arrives first")
        XCTAssertEqual(finished.incomingCount, 0)
        XCTAssertEqual(finished.receivedCount, 6)

        try mini.writeCodex("019a0000-0000-7000-8000-000000000009", ["9"], at: start)
        _ = try await mini.run()
        _ = try await book.run { await reports.add($0, []) }
        let total = await reports.values.count
        XCTAssertEqual(total, 6, "An everyday update stays silent")
    }

    func testAProviderThatDeliversNothingIsLeftAloneUntilTheNextRun() async throws {
        let mini = try Mac("mini", self), book = try Mac("book", self)
        for number in 0..<8 {
            try mini.writeCodex("019a0000-0000-7000-8000-00000000000\(number)", ["\(number)"], at: start)
        }
        _ = try await mini.run()
        let aside = root.appending(path: "aside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        let blocks = (files ?? []).filter { $0.pathExtension == "tlblock" }
        for block in blocks { try FileManager.default.moveItem(at: block, to: aside.appending(path: block.lastPathComponent)) }
        let reports = Reports()
        let waiting = try await book.run { await reports.add($0, []) }
        XCTAssertEqual(waiting.waitingForDownloadCount, 8)
        XCTAssertEqual(waiting.incomingCount, 0)
        let attempts = await reports.values.count
        XCTAssertEqual(attempts, SessionContinuity.maximumConsecutiveFailures + 1)
        for block in blocks { try FileManager.default.moveItem(at: aside.appending(path: block.lastPathComponent), to: block) }
        let received = try await book.run()
        XCTAssertEqual(received.receivedCount, 8)
    }

    private actor Reports {
        private(set) var values: [(SessionContinuitySummary, [String])] = []
        func add(_ summary: SessionContinuitySummary, _ names: [String]) { values.append((summary, names)) }
    }

    private actor Listing {
        private(set) var requestCount = 0
        private var fails = false
        func setFails(_ value: Bool) { fails = value }
        func request() throws {
            requestCount += 1
            if fails { throw ThreadlineError.unavailable("Synthetic failure") }
        }
    }

    /// Codex files with a stand-in for the command that lists them.
    private struct ListedCodexFiles: SessionFiles {
        let files: CodexSessionFiles
        let listing: Listing
        var provider: ProviderKind { files.provider }
        var isAvailable: Bool { files.isAvailable }
        func inventory(since: Date) -> SessionInventory { files.inventory(since: since) }
        func hasMessages(in url: URL, after offset: Int64) -> Bool { files.hasMessages(in: url, after: offset) }
        func refreshList(since: Date) async throws { try await listing.request() }
        func integrate(
            _ remoteFile: URL, _ incoming: IncomingSession, quietSince: Date,
            existing: (String) -> URL?, wasRemoved: (String) -> Bool
        ) throws -> SessionIntegration {
            try files.integrate(
                remoteFile, incoming, quietSince: quietSince, existing: existing, wasRemoved: wasRemoved
            )
        }
    }

    private struct Mac {
        let listing = Listing()
        let projects: URL
        let codexSessions: URL
        let mirror: FolderTranscriptMirror
        let continuity: SessionContinuity

        init(_ id: String, _ test: SessionContinuityTests, usesClaude: Bool = true, usesCodex: Bool = true) throws {
            let home = test.root.appending(path: id, directoryHint: .isDirectory)
            let support = home.appending(path: "support", directoryHint: .isDirectory)
            projects = home.appending(path: "claude/projects", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            codexSessions = home.appending(path: "codex/sessions", directoryHint: .isDirectory)
            if usesClaude, usesCodex {
                try FileManager.default.createDirectory(at: codexSessions, withIntermediateDirectories: true)
            }
            space = test.folder
            if usesClaude { try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true) }
            mirror = try FolderTranscriptMirror(
                rootURL: test.folder, manifest: test.manifest, currentDeviceID: id, keyData: test.key
            )
            continuity = SessionContinuity(
                mirror: mirror,
                providers: [
                    ClaudeSessionFiles(
                        claudeHomeURL: home.appending(path: "claude"), homeDirectoryURL: URL(filePath: "/Users/\(id)")
                    ),
                    ListedCodexFiles(
                        files: CodexSessionFiles(codexHomeURL: home.appending(path: "codex"), executableURL: nil),
                        listing: listing
                    ),
                ],
                applicationSupportURL: support
            )
            folder = projects.appending(path: "-Users-\(id)-work", directoryHint: .isDirectory)
        }

        private let folder: URL
        private let space: URL

        func run(
            immediately: Bool = false,
            onProgress: @escaping @Sendable (SessionContinuitySummary) async -> Void = { _ in }
        ) async throws -> SessionContinuitySummary {
            try await continuity.run(devices: ["mini", "book"].map {
                RegisteredDevice(
                    id: $0, displayName: "This Mac", systemVersion: "test", appVersion: "1.1.0",
                    registeredAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1)
                )
            }, immediately: immediately, onProgress: onProgress)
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

        func writeCodex(
            _ session: String, _ messages: [String], at date: Date, isCompacted: Bool = false
        ) throws {
            var content = Data("""
            {"type":"session_meta","payload":{"id":"\(session)","source":"cli","cwd":"/work"}}

            """.utf8)
            for message in messages {
                content.append(Data("""
                {"type":"event_msg","payload":{"type":"user_message","message":"\(message)"}}

                """.utf8))
            }
            let plain = codexURL(session), compacted = plain.appendingPathExtension("zst")
            try FileManager.default.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
            for url in [plain, compacted] { try? FileManager.default.removeItem(at: url) }
            if isCompacted {
                // One frame with a single uncompressed block.
                var frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0xA0])
                withUnsafeBytes(of: UInt32(content.count).littleEndian) { frame.append(contentsOf: $0) }
                withUnsafeBytes(of: (UInt32(content.count) << 3 | 1).littleEndian) { frame.append(contentsOf: $0.prefix(3)) }
                content = frame + content
            }
            let url = isCompacted ? compacted : plain
            try content.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        func codexMessages(_ session: String) throws -> [String] {
            try String(contentsOf: codexURL(session), encoding: .utf8).split(separator: "\n").compactMap {
                let value = try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
                return (value?["payload"] as? [String: Any])?["message"] as? String
            }
        }

        func sharedBlocks() throws -> Set<String> {
            let files = FileManager.default.enumerator(at: space, includingPropertiesForKeys: nil)?.allObjects as? [URL]
            return Set((files ?? []).filter { $0.pathExtension == "tlblock" }.map(\.lastPathComponent))
        }

        private func codexURL(_ session: String) -> URL {
            codexSessions.appending(path: "2026/12/20/rollout-2026-12-20T10-00-00-\(session).jsonl")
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
