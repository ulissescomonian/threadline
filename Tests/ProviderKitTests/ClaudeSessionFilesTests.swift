import ConversationCore
import Foundation
import XCTest
@testable import ProviderKit

final class ClaudeSessionFilesTests: XCTestCase {
    private let session = "11111111-2222-4333-8444-555555555555"
    private var root: URL!
    private var projects: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "ThreadlineClaudeSessionTests-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        projects = root.appending(path: "claude/projects", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testInstallsASessionForThisMacsHomeFolderWithoutLeavingPartialFiles() throws {
        let content = message("a", "user") + message("b", "assistant")
        let outcome = try integrate(content)
        let url = projects.appending(path: "-Users-local-work/\(session).jsonl")
        XCTAssertEqual(outcome, .installed(.init(sessionID: session, url: url, byteCount: Int64(content.utf8.count))))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), content)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(attributes[.modificationDate] as? Date, Date(timeIntervalSince1970: 5_000))
        XCTAssertEqual(try contents(), ["\(session).jsonl"])
        XCTAssertEqual(files.sessions().map(\.relativePath), ["~-work/\(session).jsonl"])
        XCTAssertEqual(try integrate(content), .unchanged)
    }

    func testContinuingAppendsOnlyMissingLinesAfterLocalBookkeeping() throws {
        let shared = message("a", "user") + message("b", "assistant")
        let opened = shared + "{\"type\":\"mode\",\"sessionId\":\"\(session)\"}\n" + message("local-note", "system")
        let url = try writeLocal(opened)
        let addition = message("c", "user") + "{\"type\":\"last-prompt\",\"sessionId\":\"\(session)\"}\n" + message("d", "assistant")
        guard case .extended(let result) = try integrate(shared + addition) else { return XCTFail("Expected an extension") }
        XCTAssertEqual(result.url.resolvingSymlinksInPath(), url.resolvingSymlinksInPath())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), opened + addition)
        XCTAssertEqual(try integrate(shared + addition), .unchanged)
    }

    func testAnUnfinishedLocalLineIsNeverJoinedWithReceivedContent() throws {
        let shared = message("a", "user")
        let url = try writeLocal(String(shared.dropLast()))
        _ = try integrate(shared + message("b", "assistant"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), shared + message("b", "assistant"))
    }

    func testDifferentContinuationsKeepBothVersionsAndLaterUpdatesFollowTheSameOne() throws {
        let shared = message("a", "user")
        let mine = shared + message("mine", "user")
        let url = try writeLocal(mine)
        let theirs = shared + "{\"type\":\"ai-title\",\"aiTitle\":\"Plan\",\"sessionId\":\"\(session)\"}\n" + message("theirs", "user")
        guard case .keptBoth(let added) = try integrate(theirs) else { return XCTFail("Expected both versions") }
        XCTAssertNotEqual(added.sessionID, session)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), mine, "The local version must not change")
        let copy = try String(contentsOf: added.url, encoding: .utf8)
        XCTAssertFalse(copy.contains(session))
        XCTAssertTrue(copy.contains("\"uuid\":\"theirs\""))
        XCTAssertTrue(copy.contains("Plan (Studio)"))

        try age(added.url)
        guard case .extended(let updated) = try integrate(theirs + message("more", "assistant")) else {
            return XCTFail("Expected the added version to continue")
        }
        XCTAssertEqual(updated.sessionID, added.sessionID)
        XCTAssertTrue(try String(contentsOf: updated.url, encoding: .utf8).hasPrefix(copy))
        XCTAssertEqual(try contents().count, 2)
    }

    func testAnOlderVersionAndASessionInUseAreLeftAlone() throws {
        let shared = message("a", "user")
        let longer = shared + message("b", "assistant")
        let url = try writeLocal(longer)
        XCTAssertEqual(try integrate(shared), .unchanged)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        XCTAssertEqual(try integrate(longer + message("c", "user")), .deferred)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), longer)
    }

    func testARemovedSessionStaysRemoved() throws {
        XCTAssertEqual(try integrate(message("a", "user"), wasRemoved: true), .removedHere)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: projects.path), [])
    }

    func testRejectsLocationsOutsideTheProjectFolders() throws {
        for path in ["../\(session).jsonl", "a/../\(session).jsonl", "/etc/\(session).jsonl", "\(session).jsonl",
                     "work/other.jsonl", ".hidden/\(session).jsonl", "a b/\(session).jsonl", "~/../\(session).jsonl"] {
            XCTAssertThrowsError(try integrate(message("a", "user"), relativePath: path), path)
        }
        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: projects.appending(path: "-Users-local-work"), withDestinationURL: outside
        )
        XCTAssertThrowsError(try integrate(message("a", "user")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    private var files: ClaudeSessionFiles {
        ClaudeSessionFiles(
            claudeHomeURL: root.appending(path: "claude"), homeDirectoryURL: URL(filePath: "/Users/local")
        )
    }

    private func integrate(
        _ content: String, relativePath: String? = nil, wasRemoved: Bool = false
    ) throws -> ClaudeSessionFiles.Outcome {
        let remote = root.appending(path: "remote")
        try Data(content.utf8).write(to: remote)
        let known = Dictionary(uniqueKeysWithValues: files.sessions().map { ($0.sessionID, $0.url) })
        return try files.integrate(
            remote,
            .init(
                sessionID: session, relativePath: relativePath ?? "~-work/\(session).jsonl",
                modifiedAt: Date(timeIntervalSince1970: 5_000), deviceID: "studio", deviceName: "Studio"
            ),
            quietSince: Date(timeIntervalSinceNow: -600), existing: { known[$0] }, wasRemoved: { _ in wasRemoved }
        )
    }

    private func writeLocal(_ content: String) throws -> URL {
        let folder = projects.appending(path: "-Users-local-work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(session).jsonl")
        try Data(content.utf8).write(to: url)
        try age(url)
        return url
    }

    private func age(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: url.path)
    }

    private func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: projects.appending(path: "-Users-local-work").path).sorted()
    }

    private func message(_ id: String, _ type: String) -> String {
        "{\"type\":\"\(type)\",\"uuid\":\"\(id)\",\"sessionId\":\"\(session)\"}\n"
    }
}
