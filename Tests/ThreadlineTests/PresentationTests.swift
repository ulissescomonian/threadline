import ConversationCore
import Foundation
import ThreadlineRuntime
import XCTest
@testable import Threadline

final class PresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // MARK: Transcript

    func testConsecutiveToolActivityBecomesOneBlockBetweenMessages() {
        let blocks = TranscriptBlock.blocks(for: [
            event("u", .userMessage),
            event("c1", .toolCall, ["toolName": "Read", "toolUseID": "1"]),
            event("c2", .toolCall, ["toolName": "Bash", "toolUseID": "2"]),
            event("r2", .toolResult, ["toolUseID": "2"], after: 5),
            event("r1", .toolResult, ["toolUseID": "1"], after: 65),
            event("a", .assistantMessage),
            event("e", .error),
        ])

        XCTAssertEqual(blocks.map(\.id), ["u", "work:c1", "a", "e"])
        guard case .work(let run) = blocks[1] else { return XCTFail("Expected a work run") }
        XCTAssertEqual(run.steps.map(\.id), ["c1", "c2"])
        XCTAssertEqual(run.steps.map { $0.result?.id }, ["r1", "r2"], "Parallel results must reach their own call")
        XCTAssertEqual(run.toolNames, "Read, Bash")
        XCTAssertEqual(run.duration, 65)
    }

    func testNoEventIsLostWhenResultsAreOrphanedOrRepeated() {
        let events = [
            event("r0", .toolResult, ["toolUseID": "missing"]),
            event("c1", .toolCall, ["toolUseID": "1"]),
            event("r1", .toolResult, ["toolUseID": "1"]),
            event("r1b", .toolResult, ["toolUseID": "1"]),
            event("d", .diff),
            event("plain", .toolResult),
        ]
        let shown = TranscriptBlock.blocks(for: events).flatMap { block -> [String] in
            guard case .work(let run) = block else { return [block.id] }
            return run.steps.flatMap { [$0.action.id, $0.result?.id].compactMap { $0 } }
        }
        XCTAssertEqual(Set(shown), Set(events.map(\.id)))
        XCTAssertEqual(shown.count, events.count)
    }

    func testMessageSplitsCodeAndTablesFromProse() {
        let segments = RichSegment.segments(for: """
        ## Result
        - first
          * nested
        ```swift
        # not a heading
        - not a list
        ```
        | a | b |
        |---|---|
        done
        ```
        unfinished
        """)
        XCTAssertEqual(segments, [
            .prose("**Result**\n•  first\n  •  nested"),
            .code("# not a heading\n- not a list"),
            .code("| a | b |\n|---|---|"),
            .prose("done"),
            .code("unfinished"),
        ])
    }

    func testLongFenceKeepsShorterFencesInside() {
        XCTAssertEqual(
            RichSegment.segments(for: "````\n```\ninner\n```\n````"),
            [.code("```\ninner\n```")]
        )
    }

    // MARK: Status

    func testQueuedConversationsAreCalmInsteadOfAlarming() {
        XCTAssertEqual(status(health: HealthSnapshot(pendingObjectCount: 2)).mood, .waiting)
        XCTAssertEqual(status().mood, .calm)
        XCTAssertEqual(status(connection: .localOnly).mood, .local)
        XCTAssertEqual(status(isSyncing: true, error: "x").mood, .flowing)
        XCTAssertEqual(status(error: "x").mood, .attention)
        XCTAssertEqual(status(connection: .requiresReconnect("x")).mood, .attention)
        XCTAssertEqual(status(connection: .unavailable("x")).mood, .attention)
    }

    func testRelativeDatesStayInTheInterfaceLanguage() {
        XCTAssertEqual(now.addingTimeInterval(-180).threadlineRelative(to: now), "3 minutes ago")
        XCTAssertEqual(now.addingTimeInterval(-5).threadlineRelative(to: now), "just now")
        XCTAssertEqual(now.addingTimeInterval(-86_400).threadlineListStamp(now: now, calendar: calendar), "Yesterday")
    }

    func testPreviewDropsMarkdownPunctuationAndKeepsHyphens() {
        XCTAssertEqual("## Done\n- **bold** item".threadlinePlainPreview, "Done bold item")
        XCTAssertEqual("Added:  - Importer reads".threadlinePlainPreview, "Added: Importer reads")
        XCTAssertEqual("left - right".threadlinePlainPreview, "left - right")
    }

    // MARK: List

    func testDateSectionsCoverEveryConversationInOrder() {
        let ages: [Double] = [0, 0.1, 1, 3, 20, 70, 71, 400]
        let conversations = ages.enumerated().map { index, days in
            ConversationSummary(
                id: "\(index)", provider: .codex, providerSessionID: "\(index)", title: "t",
                createdAt: now, updatedAt: now.addingTimeInterval(-days * 86_400),
                originDeviceID: "mac"
            )
        }
        let sections = ConversationDateSection.sections(for: conversations, now: now, calendar: calendar)
        XCTAssertEqual(sections.prefix(4).map(\.title), ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days"])
        XCTAssertEqual(sections.flatMap { $0.conversations.map(\.id) }, conversations.map(\.id))
        XCTAssertEqual(Set(sections.map(\.id)).count, sections.count)
    }

    // MARK: Storage

    func testStorageStatusNamesTheMacThatNeedsAnUpdate() {
        var blocked = SyncStorageCompaction()
        blocked.outdatedDeviceNames = ["MacBook Air"]
        let status = SyncStorageStatus(compaction: blocked, isEnabled: true, isRunning: false)
        XCTAssertTrue(status.needsUpdate)
        XCTAssertTrue(status.detail.contains("MacBook Air"))
        XCTAssertFalse(SyncStorageStatus(compaction: blocked, isEnabled: false, isRunning: false).needsUpdate)
        XCTAssertEqual(
            SyncStorageStatus(compaction: SyncStorageCompaction(), isEnabled: true, isRunning: false).title,
            "Storage is optimized"
        )
    }

    // MARK: Sessions

    func testSessionStatusCountsWhileReceivingAndSettlesAfterwards() {
        var summary = SessionContinuitySummary()
        summary.receivedCount = 90
        summary.incomingCount = 270
        let receiving = SessionContinuityStatus(summary: summary, isEnabled: true, error: nil)
        XCTAssertEqual(receiving.fraction, 0.25)
        XCTAssertEqual(receiving.menuLine, "Receiving sessions: 90 of 360")
        XCTAssertTrue(receiving.detail.contains("90 of 360"))

        summary.incomingCount = 0
        summary.sharedCount = 12
        let settled = SessionContinuityStatus(summary: summary, isEnabled: true, error: nil)
        XCTAssertNil(settled.fraction)
        XCTAssertEqual(settled.detail, "12 shared · 90 received")
        XCTAssertEqual(settled.menuLine, "Sessions: 12 shared, 90 received")

        summary.waitingForDownloadCount = 3
        let waiting = SessionContinuityStatus(summary: summary, isEnabled: true, error: nil)
        XCTAssertEqual(waiting.menuLine, "Sessions: 3 still on their way")
        XCTAssertNil(SessionContinuityStatus(summary: summary, isEnabled: false, error: nil).menuLine)
        XCTAssertNil(SessionContinuityStatus(summary: nil, isEnabled: true, error: nil).menuLine)
    }

    // MARK: Helpers

    private func event(
        _ id: String, _ kind: EventKind, _ metadata: [String: String] = [:], after seconds: TimeInterval = 0
    ) -> ConversationEvent {
        ConversationEvent(
            id: id, conversationID: "c", sequence: 0, timestamp: now.addingTimeInterval(seconds),
            kind: kind, role: .tool, text: id, metadata: metadata, contentHash: id, sourceDeviceID: "mac"
        )
    }

    private func status(
        isSyncing: Bool = false, error: String? = nil,
        health: HealthSnapshot = HealthSnapshot(), connection: SyncConnectionState = .ready
    ) -> SyncStatusPresentation {
        SyncStatusPresentation(
            isSyncing: isSyncing, progress: nil, automaticError: error, health: health,
            connection: connection, lastSuccessfulSyncAt: now, now: now
        )
    }
}
