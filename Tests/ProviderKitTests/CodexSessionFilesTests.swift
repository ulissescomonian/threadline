import ConversationCore
import Foundation
import XCTest
@testable import ProviderKit

final class CodexSessionFilesTests: XCTestCase {
    private let session = "019a0000-2222-7333-8444-555555555555"
    private let timestamp = "2026-12-20T10-00-00"
    private var root: URL!
    private var sessions: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ThreadlineCodexSessionTests-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        sessions = root.appending(path: "codex/sessions", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testInstallsASessionInItsDateFolderAndOffersItAgain() throws {
        let content = header() + message("a") + message("b", "assistant")
        guard case .installed(let added) = try integrate(content) else { return XCTFail("Expected a new session") }
        XCTAssertEqual(added.sessionID, session)
        XCTAssertEqual(try read(plainURL()), content)
        let attributes = try FileManager.default.attributesOfItem(atPath: plainURL().path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(attributes[.modificationDate] as? Date, Date(timeIntervalSince1970: 5_000))
        XCTAssertEqual(try names(), [plainURL().lastPathComponent], "No partial files are left behind")
        let recent = files.inventory(since: .distantPast).recent
        XCTAssertEqual(recent.map(\.relativePath), [relativePath()])
        XCTAssertEqual(recent.map(\.byteCount), [Int64(content.utf8.count)])
        XCTAssertEqual(try integrate(content), .unchanged)
    }

    func testAppendsOnlyWhatIsMissingAndNeverShortensALocalSession() throws {
        let shared = header() + message("a")
        let longer = shared + message("b", "assistant")
        try write(String(shared.dropLast(9)), to: plainURL())
        guard case .extended = try integrate(longer) else { return XCTFail("Expected an extension") }
        XCTAssertEqual(try read(plainURL()), longer)
        XCTAssertEqual(try integrate(shared), .unchanged)
        XCTAssertEqual(try read(plainURL()), longer)
    }

    func testContinuesACompactedSessionBesideItsCompactedFile() throws {
        let shared = header() + message("a")
        let compactedURL = plainURL().appendingPathExtension("zst")
        let compacted = compact(shared)
        try write(compacted, to: compactedURL)
        let recent = files.inventory(since: .distantPast).recent
        XCTAssertEqual(recent.map(\.relativePath), [relativePath()], "The compacted form stays local")
        XCTAssertEqual(recent.map(\.byteCount), [Int64(shared.utf8.count)])
        XCTAssertEqual(try integrate(shared), .unchanged)

        let longer = shared + message("b", "assistant")
        guard case .extended(let session) = try integrate(longer) else { return XCTFail("Expected an extension") }
        XCTAssertEqual(session.url.lastPathComponent, plainURL().lastPathComponent)
        XCTAssertEqual(try read(plainURL()), longer)
        XCTAssertEqual(try Data(contentsOf: compactedURL), compacted, "Codex's own file must not change")
        XCTAssertEqual(files.inventory(since: .distantPast).recent.map(\.byteCount), [Int64(longer.utf8.count)])
        XCTAssertEqual(try integrate(longer), .unchanged)
    }

    func testDifferentContinuationsKeepBothVersionsAndLaterUpdatesFollowTheSameOne() throws {
        let shared = header() + message("a")
        let mine = shared + message("mine")
        try write(mine, to: plainURL())
        // A mention of the identifier inside a message is content.
        let theirs = shared + message("theirs \(session)") + usage()
        guard case .keptBoth(let added) = try integrate(theirs) else { return XCTFail("Expected both versions") }
        XCTAssertNotEqual(added.sessionID, session)
        XCTAssertEqual(try read(plainURL()), mine, "The local version must not change")
        let renamed = try read(added.url)
        XCTAssertTrue(renamed.contains("theirs \(session)"))
        XCTAssertEqual(renamed.components(separatedBy: "\"id\":\"\(added.sessionID)\"").count, 2)
        XCTAssertEqual(renamed.components(separatedBy: "\"thread_id\":\"\(added.sessionID)\"").count, 2)
        XCTAssertEqual(files.inventory(since: .distantPast).recent.count, 2)

        XCTAssertEqual(try integrate(theirs), .unchanged)
        guard case .extended(let again) = try integrate(theirs + message("more")) else {
            return XCTFail("Expected the same version to continue")
        }
        XCTAssertEqual(again.sessionID, added.sessionID)
        XCTAssertEqual(try read(added.url), renamed + message("more"))
        XCTAssertEqual(try names().count, 2)
    }

    func testBookkeepingAloneNeverCreatesASecondVersion() throws {
        let shared = header() + message("a")
        try write(shared + message("mine"), to: plainURL())
        XCTAssertEqual(try integrate(shared + usage()), .unchanged)
        XCTAssertEqual(try integrate(header()), .unchanged)
        XCTAssertEqual(try names().count, 1)
        XCTAssertFalse(files.hasMessages(in: plainURL(), after: Int64((shared + message("mine")).utf8.count)))
        XCTAssertTrue(files.hasMessages(in: plainURL(), after: Int64(shared.utf8.count)))
    }

    func testASessionInUseIsLeftAlone() throws {
        let shared = header() + message("a")
        let longer = shared + message("b")
        try write(shared, to: plainURL())
        XCTAssertEqual(try integrate(longer, quietSince: .distantPast), .deferred)

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tail")
        process.arguments = ["-f", plainURL().path]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        let deadline = Date(timeIntervalSinceNow: 10)
        while !SessionFileStore.isInUse(plainURL()), Date() < deadline { usleep(20_000) }
        XCTAssertEqual(try integrate(longer), .deferred, "Codex keeps the file of an open session open")
        XCTAssertEqual(try read(plainURL()), shared)
        process.terminate()
        process.waitUntilExit()
        guard case .extended = try integrate(longer) else { return XCTFail("Expected an extension") }
    }

    func testOnlyConversationsThatCanBeResumedOnTheirOwnAreOffered() throws {
        let others = [
            header(1, #""source":{"subagent":"review"}"#),
            header(2, #""source":"cli","parent_thread_id":"\#(identifier(9))""#),
            header(3, #""source":"exec""#),
            header(4, #""source":"cli","history_base":{"thread_id":"\#(identifier(9))"}"#),
            header(6, #""source":"vscode""#).replacingOccurrences(of: identifier(6), with: identifier(7)),
        ]
        for (offset, content) in others.enumerated() {
            try write(content + message("a"), to: plainURL(identifier([1, 2, 3, 4, 6][offset])))
        }
        try write(header(5, #""source":"vscode","history_base":null"#) + message("a"), to: plainURL(identifier(5)))
        let inventory = files.inventory(since: .distantPast)
        XCTAssertEqual(inventory.recent.map(\.sessionID), [identifier(5)])
        XCTAssertEqual(inventory.locations.count, 6, "Every session counts as present")
        XCTAssertTrue(files.inventory(since: .distantFuture).recent.isEmpty)
    }

    func testRemovedAndArchivedSessionsStayAway() throws {
        XCTAssertEqual(try integrate(header() + message("a"), removed: [session]), .removedHere)
        XCTAssertEqual(try names(), [])
        let archive = root.appending(path: "codex/archived_sessions", directoryHint: .isDirectory)
        try write(header() + message("a"), to: archive.appending(path: plainURL().lastPathComponent))
        let inventory = files.inventory(since: .distantPast)
        XCTAssertEqual(inventory.archivedIDs, [session])
        XCTAssertTrue(inventory.locations.isEmpty)
        XCTAssertTrue(inventory.recent.isEmpty)
    }

    func testRejectsUnsafeLocationsAndMismatchedContent() throws {
        let name = "rollout-\(timestamp)-\(session).jsonl"
        for path in [
            "../12/20/\(name)", "2026/12/\(name)", "2026/12/20/x/\(name)", "2026/1/20/\(name)", "/2026/12/20/\(name)",
            "2026/12/20/\(session).jsonl", "2026/12/20/rollout-..-\(session).jsonl", "2026/12/20/\(name).zst",
            "2026/12/20/rollout-\(timestamp)-\(identifier(3)).jsonl",
        ] {
            XCTAssertThrowsError(try integrate(header() + message("a"), at: path), path)
        }
        XCTAssertThrowsError(try integrate(header(3) + message("a")), "The content belongs to another session")
        XCTAssertThrowsError(try integrate(message("a")))

        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sessions.appending(path: "2026"), withDestinationURL: outside)
        XCTAssertThrowsError(try integrate(header() + message("a")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    // MARK: Fixtures

    private var files: CodexSessionFiles { CodexSessionFiles(codexHomeURL: root.appending(path: "codex")) }

    private func identifier(_ number: Int) -> String { "019a0000-0000-7000-8000-00000000000\(number)" }

    private func header(_ number: Int? = nil, _ fields: String = #""source":"cli""#) -> String {
        let id = number.map(identifier) ?? session
        return #"{"ordinal":0,"type":"session_meta","payload":{"id":"\#(id)","cwd":"/work",\#(fields)}}"# + "\n"
    }

    private func message(_ text: String, _ role: String = "user") -> String {
        #"{"type":"response_item","payload":{"type":"message","role":"\#(role)","content":[{"text":"\#(text)"}]}}"# + "\n"
    }

    private func usage() -> String {
        #"{"type":"token_usage_record","payload":{"thread_id":"\#(session)","model":"synthetic"}}"# + "\n"
    }

    private func relativePath(_ id: String? = nil) -> String {
        "2026/12/20/rollout-\(timestamp)-\(id ?? session).jsonl"
    }

    private func plainURL(_ id: String? = nil) -> URL { sessions.appending(path: relativePath(id)) }
    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func write(_ content: String, to url: URL) throws { try write(Data(content.utf8), to: url) }

    private func write(_ content: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: url.path
        )
    }

    /// One uncompressed Zstandard block is enough for short content.
    private func compact(_ content: String) -> Data {
        let bytes = Data(content.utf8)
        var output = Data([0x28, 0xB5, 0x2F, 0xFD, 0xA0])
        withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { output.append(contentsOf: $0) }
        withUnsafeBytes(of: (UInt32(bytes.count) << 3 | 1).littleEndian) { output.append(contentsOf: $0.prefix(3)) }
        return output + bytes
    }

    private func names() throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: [.isRegularFileKey])
        return try (enumerator?.allObjects as? [URL] ?? [])
            .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            .map(\.lastPathComponent)
    }

    private func integrate(
        _ content: String, at path: String? = nil, quietSince: Date = .distantFuture, removed: Set<String> = []
    ) throws -> SessionIntegration {
        let work = root.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let copy = work.appending(path: UUID().uuidString)
        try Data(content.utf8).write(to: copy)
        defer {
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: work.path))?.count, 1)
            try? FileManager.default.removeItem(at: copy)
        }
        let files = files
        let locations = files.inventory(since: .distantPast).locations
        return try files.integrate(
            copy,
            IncomingSession(
                sessionID: session, relativePath: path ?? relativePath(),
                modifiedAt: Date(timeIntervalSince1970: 5_000), deviceID: "mini", deviceName: "other Mac"
            ),
            quietSince: quietSince, existing: { locations[$0] }, wasRemoved: { removed.contains($0) }
        )
    }
}
