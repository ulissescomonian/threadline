import ConversationCore
import Foundation

/// Reading structure of a transcript. Agents produce long runs of tool calls
/// between two sentences; a run is one unit of work to the reader.
enum TranscriptBlock: Identifiable, Equatable {
    case message(ConversationEvent)
    case work(WorkRun)
    case notice(ConversationEvent)

    var id: String {
        switch self {
        case .message(let event), .notice(let event): event.id
        case .work(let run): "work:\(run.id)"
        }
    }

    static func blocks(for events: [ConversationEvent]) -> [TranscriptBlock] {
        var blocks: [TranscriptBlock] = []
        var run: [ConversationEvent] = []
        func closeRun() {
            guard !run.isEmpty else { return }
            blocks.append(.work(WorkRun(events: run)))
            run.removeAll()
        }
        for event in events {
            switch event.kind {
            case .command, .toolCall, .toolResult, .fileChange, .diff, .attachment, .subagent:
                run.append(event)
            case .userMessage, .assistantMessage, .systemMessage:
                closeRun()
                blocks.append(.message(event))
            case .error, .compaction, .lifecycle, .unknown:
                closeRun()
                blocks.append(.notice(event))
            }
        }
        closeRun()
        return blocks
    }
}

struct WorkRun: Equatable {
    /// One action together with the output it produced.
    struct Step: Identifiable, Equatable {
        let action: ConversationEvent
        var result: ConversationEvent?
        var id: String { action.id }
    }

    let id: String
    let steps: [Step]
    let duration: TimeInterval

    init(events: [ConversationEvent]) {
        id = events.first?.id ?? ""
        duration = max(0, (events.last?.timestamp ?? .distantPast).timeIntervalSince(events.first?.timestamp ?? .distantPast))
        var steps: [Step] = []
        var openCalls: [String: Int] = [:]
        for event in events {
            if event.kind == .toolResult {
                // Parallel calls can finish in any order, so match by the
                // provider's call identifier before falling back to adjacency.
                let index = event.toolCallID.flatMap { openCalls[$0] }
                    ?? (event.toolCallID == nil ? steps.indices.last : nil)
                if let index, steps[index].result == nil {
                    steps[index].result = event
                    continue
                }
            } else if let callID = event.toolCallID {
                openCalls[callID] = steps.count
            }
            steps.append(Step(action: event))
        }
        self.steps = steps
    }

    /// "Read, Bash, Edit", in order of first use.
    var toolNames: String {
        var seen = Set<String>()
        let names = steps.map(\.action.toolTitle).filter { seen.insert($0).inserted }
        let visible = names.prefix(4).joined(separator: ", ")
        return names.count > 4 ? "\(visible) and \(names.count - 4) more" : visible
    }

    var title: String { "\(steps.count.formatted()) step\(steps.count == 1 ? "" : "s")" }

    var formattedDuration: String? {
        guard duration >= 1 else { return nil }
        return Duration.seconds(duration.rounded()).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)
                .locale(.threadlineInterface)
        )
    }
}

extension ConversationEvent {
    var toolCallID: String? { metadata["toolUseID"] ?? metadata["callID"] ?? metadata["call_id"] }

    var toolTitle: String {
        for key in ["toolName", "name", "tool"] {
            if let value = metadata[key], !value.isEmpty { return value }
        }
        return kind.title
    }

    /// The most telling argument of a call: its command, file, or pattern.
    var toolSubject: String {
        if let object = text.data(using: .utf8).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] {
            for key in ["command", "cmd", "file_path", "path", "pattern", "query", "url", "description", "prompt"] {
                if let value = object[key] as? String, !value.isEmpty { return value.firstLine }
                if let parts = object[key] as? [String], !parts.isEmpty { return parts.joined(separator: " ").firstLine }
            }
        }
        return metadata["path"] ?? text.firstLine
    }

    /// Metadata useful to a reader, without provider bookkeeping.
    var readableMetadata: [(key: String, value: String)] {
        metadata
            .filter { key, value in
                !value.isEmpty && !key.hasPrefix("_") && !["toolName", "name", "tool"].contains(key)
                    && !key.localizedCaseInsensitiveContains("id") && !key.hasPrefix("rawPayload")
            }
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }
}

/// A message split where its layout changes. Prose stays in one piece so a
/// selection can span paragraphs; code and tables keep their columns.
enum RichSegment: Equatable {
    case prose(String)
    case code(String)

    static func segments(for text: String) -> [RichSegment] {
        var segments: [RichSegment] = []
        var prose: [Substring] = []
        var code: [Substring] = []
        var fence: Substring?

        func closeProse() {
            let body = prose.map(proseLine).joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !body.isEmpty { segments.append(.prose(body)) }
            prose.removeAll()
        }
        func closeCode() {
            if !code.isEmpty { segments.append(.code(code.joined(separator: "\n"))) }
            code.removeAll()
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if let open = fence {
                if trimmed.hasPrefix(open), trimmed.allSatisfy({ $0 == open.first || $0.isWhitespace }) {
                    closeCode()
                    fence = nil
                } else {
                    code.append(line)
                }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                closeProse()
                closeCode()
                fence = trimmed.prefix { $0 == trimmed.first }
            } else if trimmed.hasPrefix("|"), !code.isEmpty || isTableRow(lines, after: index) {
                closeProse()
                code.append(trimmed)
            } else {
                closeCode()
                prose.append(line)
            }
        }
        // An unfinished fence is still code, for example in a truncated event.
        closeProse()
        closeCode()
        return segments
    }

    private static func isTableRow(_ lines: [Substring], after index: Int) -> Bool {
        guard index + 1 < lines.count else { return false }
        return lines[index + 1].drop { $0 == " " }.hasPrefix("|")
    }

    /// Rewrites block markers the inline Markdown parser leaves untouched.
    private static func proseLine(_ line: Substring) -> String {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        let content = line.dropFirst(indent.count)
        let hashes = content.prefix { $0 == "#" }
        if (1...6).contains(hashes.count), content.dropFirst(hashes.count).first == " " {
            let title = content.dropFirst(hashes.count)
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "**", with: "")
            return title.isEmpty ? "" : "**\(title)**"
        }
        for marker in ["- ", "* ", "+ "] where content.hasPrefix(marker) {
            return "\(indent)•  \(content.dropFirst(marker.count))"
        }
        return String(line)
    }
}

private extension String {
    var firstLine: String {
        split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }
}
