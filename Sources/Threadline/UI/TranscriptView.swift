import AppKit
import ConversationCore
import SwiftUI

struct TranscriptView: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            if let detail = model.selectedDetail {
                conversation(detail)
            } else if model.selectedConversationID != nil {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Opening conversation…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Select a Conversation",
                    systemImage: "text.bubble",
                    description: Text("Choose a conversation to read its complete timeline.")
                )
            }
        }
        .navigationSplitViewColumnWidth(min: 480, ideal: ThreadlineTheme.transcriptWidth)
    }

    private func conversation(_ detail: ConversationDetail) -> some View {
        let blocks = TranscriptBlock.blocks(for: detail.events)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ConversationHeader(
                        detail: detail,
                        onToggleFavorite: { Task { await model.toggleFavorite(detail.summary) } }
                    )
                    .id(ConversationHeader.scrollID)

                    Divider()
                        .padding(.top, 18)
                        .padding(.bottom, 26)

                    if detail.events.isEmpty {
                        ContentUnavailableView(
                            "Empty Conversation",
                            systemImage: "bubble.left",
                            description: Text("No transcript events were found for this conversation.")
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                    } else {
                        ForEach(blocks) { block in
                            TranscriptBlockView(block: block, provider: detail.summary.provider)
                                .padding(.bottom, 22)
                                .id(block.id)
                        }
                    }

                    if !detail.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        NotesView(notes: detail.notes)
                            .padding(.top, 28)
                    }
                }
                .frame(maxWidth: ThreadlineTheme.transcriptWidth, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: detail.id) {
                proxy.scrollTo(ConversationHeader.scrollID, anchor: .top)
            }
        }
        .navigationTitle(detail.summary.title.threadlinePlainPreview)
    }
}

private struct ConversationHeader: View {
    static let scrollID = "conversation-header"

    let detail: ConversationDetail
    let onToggleFavorite: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(detail.summary.title.threadlinePlainPreview)
                    .font(.system(size: 24, weight: .semibold))
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onToggleFavorite) {
                    Image(systemName: detail.summary.isFavorite ? "star.fill" : "star")
                        .font(.system(size: 15))
                        .foregroundStyle(detail.summary.isFavorite ? .yellow : .secondary)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .help(detail.summary.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityLabel(detail.summary.isFavorite ? "Remove from Favorites" : "Add to Favorites")
            }

            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    ProviderIcon(provider: detail.summary.provider, size: 13)
                    Text(detail.summary.provider.displayName)
                }
                if let project = detail.summary.project {
                    Label(project.displayName, systemImage: "folder")
                }
                if detail.branchID != "main" {
                    Label(detail.branchID, systemImage: "arrow.triangle.branch")
                }
                Text("Updated \(detail.summary.updatedAt.threadlineRelative)")
                if detail.summary.status == .active || detail.summary.status == .divergent || detail.summary.status == .unavailable {
                    Text(detail.summary.status.label)
                        .foregroundStyle(detail.summary.status.tint)
                }
                Spacer(minLength: 0)
                Image(systemName: detail.summary.syncAvailability.symbolName)
                    .foregroundStyle(detail.summary.syncAvailability.tint)
                    .help(detail.summary.syncAvailability.explanation)
                    .accessibilityLabel("Sync status: \(detail.summary.syncAvailability.label)")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct TranscriptBlockView: View {
    let block: TranscriptBlock
    let provider: ProviderKind

    var body: some View {
        switch block {
        case .message(let event): MessageEventView(event: event, provider: provider)
        case .work(let run): WorkRunView(run: run)
        case .notice(let event): NoticeEventView(event: event)
        }
    }
}

private struct MessageEventView: View {
    let event: ConversationEvent
    let provider: ProviderKind

    private var isUser: Bool { event.role == .user }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                if !isUser, event.kind == .assistantMessage {
                    ProviderIcon(provider: provider, size: 12)
                }
                Text(author)
                    .font(.system(size: 12, weight: .semibold))
                Text(event.timestamp, format: .dateTime.hour().minute())
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.secondary)

            RichText(text: event.text)
                .font(.system(size: 14))
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Questions are the landmarks of a transcript; answers read as text.
        .padding(isUser ? 16 : 0)
        .background {
            if isUser {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(ThreadlineTheme.accent.opacity(0.1))
            }
        }
        .padding(.top, isUser ? 8 : 0)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(author), \(event.timestamp.formatted(date: .omitted, time: .shortened))")
    }

    private var author: String {
        switch event.kind {
        case .assistantMessage: provider.displayName
        default: event.kind.title
        }
    }
}

private struct WorkRunView: View {
    let run: WorkRun
    @State private var isExpanded = false
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                    Text(run.title)
                        .fontWeight(.medium)
                    Text(run.toolNames)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let duration = run.formattedDuration {
                        Text(duration)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .accessibilityLabel("\(run.title): \(run.toolNames)")
            .accessibilityHint(isExpanded ? "Collapse" : "Expand to show details")

            if isExpanded {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(run.steps) { step in
                        WorkStepView(step: step)
                        if step.id != run.steps.last?.id { Divider().padding(.leading, 34) }
                    }
                }
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.top, 6)
                .transition(.opacity)
            }
        }
    }
}

private struct WorkStepView: View {
    let step: WorkRun.Step
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { isExpanded.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: step.action.kind.symbolName)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(step.action.toolTitle)
                        .font(.system(size: 12, weight: .medium))
                    Text(step.action.toolSubject)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(step.action.toolTitle): \(step.action.toolSubject)")
            .accessibilityHint(isExpanded ? "Collapse" : "Expand to show details")

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    detail(step.action, title: step.action.kind == .toolCall ? "Input" : nil)
                    if let result = step.result { detail(result, title: "Output") }
                }
                .padding(.leading, 34)
                .padding(.trailing, 10)
                .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func detail(_ event: ConversationEvent, title: String?) -> some View {
        if !event.text.isEmpty {
            HStack {
                if let title { Text(title) }
                Spacer()
                CopyButton(text: event.text)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            EventBody(text: event.text, kind: event.kind)
        }
        if !event.readableMetadata.isEmpty { MetadataGrid(entries: event.readableMetadata) }
    }
}

private struct NoticeEventView: View {
    let event: ConversationEvent

    private var isError: Bool { event.kind == .error }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: event.kind.symbolName)
                .font(.system(size: 11))
            VStack(alignment: .leading, spacing: 3) {
                Text(event.kind.title)
                    .font(.system(size: 12, weight: .medium))
                if !event.text.isEmpty {
                    Text(event.text)
                        .font(.system(size: 12))
                        .foregroundStyle(isError ? .primary : .secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .foregroundStyle(isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        .padding(isError ? 12 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isError {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.red.opacity(0.08))
            }
        }
    }
}

private struct EventBody: View {
    let text: String
    let kind: EventKind

    var body: some View {
        if [.command, .diff, .toolCall, .toolResult, .fileChange].contains(kind) {
            ScrollView(.horizontal) {
                Text(text)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        } else {
            RichText(text: text)
                .textSelection(.enabled)
        }
    }
}

private struct MetadataGrid: View {
    let entries: [(key: String, value: String)]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            ForEach(entries, id: \.key) { entry in
                GridRow {
                    Text(entry.key.replacingOccurrences(of: "_", with: " ").capitalized)
                        .foregroundStyle(.secondary)
                    Text(entry.value)
                        .textSelection(.enabled)
                }
                .font(.caption)
            }
        }
    }
}

private struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .buttonStyle(.plain)
    }
}

private struct RichText: View {
    let text: String

    var body: some View {
        let segments = MarkdownRenderCache.segments(for: text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(segments.indices, id: \.self) { index in
                switch segments[index] {
                case .prose(let prose):
                    Text(prose)
                case .code(let code):
                    CodeBlock(text: code)
                }
            }
        }
    }
}

private struct CodeBlock: View {
    let text: String
    @State private var isHovering = false

    var body: some View {
        ScrollView(.horizontal) {
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .padding(12)
        }
        .scrollIndicators(.automatic)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .topTrailing) {
            CopyButton(text: text)
                .labelStyle(.iconOnly)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(8)
                .opacity(isHovering ? 1 : 0)
        }
        .onHover { isHovering = $0 }
    }
}

/// Markdown conversion is expensive for long transcripts and SwiftUI may
/// recreate rows while scrolling or updating unrelated presentation state.
/// This cache is main-actor isolated like AppKit/SwiftUI and bounded both by
/// entry count and source length, so old transcripts do not accumulate.
@MainActor
private enum MarkdownRenderCache {
    enum Segment {
        case prose(AttributedString)
        case code(String)
    }

    private struct Entry {
        let segments: [Segment]
        let characterCount: Int
        var lastAccess: UInt64
    }

    private static let maximumEntries = 512
    private static let maximumCharacterCount = 2_000_000
    private static var entries: [String: Entry] = [:]
    private static var totalCharacterCount = 0
    private static var accessCounter: UInt64 = 0

    static func segments(for text: String) -> [Segment] {
        accessCounter &+= 1
        if var entry = entries[text] {
            entry.lastAccess = accessCounter
            entries[text] = entry
            return entry.segments
        }

        let rendered: [Segment] = RichSegment.segments(for: text).map { segment in
            switch segment {
            case .code(let code): .code(code)
            case .prose(let prose):
                .prose((try? AttributedString(
                    markdown: prose,
                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                )) ?? AttributedString(prose))
            }
        }
        let characterCount = text.count
        entries[text] = Entry(
            segments: rendered,
            characterCount: characterCount,
            lastAccess: accessCounter
        )
        totalCharacterCount += characterCount
        trimIfNeeded()
        return rendered
    }

    private static func trimIfNeeded() {
        while entries.count > maximumEntries || totalCharacterCount > maximumCharacterCount {
            guard let leastRecentlyUsed = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else {
                return
            }
            totalCharacterCount -= leastRecentlyUsed.value.characterCount
            entries.removeValue(forKey: leastRecentlyUsed.key)
        }
    }
}

private struct NotesView: View {
    let notes: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notes", systemImage: "note.text")
                .font(.headline)
            Text(notes)
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.yellow.opacity(0.07), in: RoundedRectangle(cornerRadius: ThreadlineTheme.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: ThreadlineTheme.cornerRadius)
                .strokeBorder(.yellow.opacity(0.14))
        }
    }
}
