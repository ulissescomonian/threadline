import ConversationCore
import SwiftUI
import ThreadlineRuntime

struct MenuBarContent: View {
    @Bindable var model: AppModel
    let openMainWindow: () -> Void
    let openSettings: () -> Void
    let quit: () -> Void

    @State private var query = ""
    @State private var conversations: [ConversationSummary] = []
    @State private var highlightedID: String?
    @FocusState private var isSearchFocused: Bool

    private static let visibleCount = 5

    var body: some View {
        VStack(spacing: 0) {
            MenuStatusHeader(model: model, openSettings: openSettings) {
                model.sidebarSelection = .attention
                openMainWindow()
            }
                .padding(.horizontal, 16)
                .padding(.top, 14)

            searchField
                .padding(.horizontal, 12)
                .padding(.top, 12)

            conversationList
                .padding(.horizontal, 6)
                .padding(.top, 8)

            footer
                .padding(12)
        }
        .frame(width: 348)
        .tint(ThreadlineTheme.accent)
        .task { await model.start() }
        .task(id: LoadKey(query: query, revision: model.health.indexedConversationCount, syncedAt: model.lastSuccessfulSyncAt)) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(160)) }
            guard !Task.isCancelled else { return }
            let results = await model.menuConversations(matching: query, limit: Self.visibleCount)
            guard !Task.isCancelled else { return }
            conversations = results
            highlightedID = query.isEmpty ? nil : results.first?.id
        }
        .onAppear {
            isSearchFocused = true
            // The login helper may have imported or synchronized while the UI
            // was closed. Refresh only its durable status when the popover is
            // presented; provider scanning remains an explicit action.
            Task { await model.refreshStatus() }
        }
    }

    private struct LoadKey: Equatable {
        let query: String
        let revision: Int
        let syncedAt: Date?
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search conversations", text: $query)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .onSubmit(openHighlighted)
                .onKeyPress(.downArrow) { moveHighlight(by: 1) }
                .onKeyPress(.upArrow) { moveHighlight(by: -1) }
                .onKeyPress(.escape) {
                    guard !query.isEmpty else { return .ignored }
                    query = ""
                    return .handled
                }
            if !query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .contentShape(Capsule())
        .onTapGesture { isSearchFocused = true }
    }

    @ViewBuilder
    private var conversationList: some View {
        if conversations.isEmpty {
            Text(emptyMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
        } else {
            VStack(spacing: 1) {
                ForEach(conversations) { conversation in
                    MenuConversationRow(
                        conversation: conversation,
                        isHighlighted: highlightedID == conversation.id
                    ) {
                        open(conversation)
                    }
                    .onHover { isInside in
                        if isInside { highlightedID = conversation.id }
                        else if highlightedID == conversation.id { highlightedID = nil }
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                if needsSetup { openSettings() } else { Task { await model.syncNow() } }
            } label: {
                Label(primaryTitle, systemImage: needsSetup ? "cloud" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .contentShape(Capsule())
                    .threadlineGlass(in: Capsule(), tint: ThreadlineTheme.accent, interactive: true)
            }
            .buttonStyle(.plain)
            .disabled(!needsSetup && !canSync)
            .opacity(needsSetup || canSync ? 1 : 0.45)
            .help(needsSetup ? "Choose a folder to sync with your other Macs" : "Upload and download changes now")

            MenuIconButton(title: "Refresh Library", symbol: "arrow.clockwise") {
                Task { await model.refresh() }
            }
            .disabled(model.isLoading || model.isReconciliationBusy)

            MenuIconButton(title: "Open Threadline", symbol: "macwindow", action: openMainWindow)
                .keyboardShortcut("o")

            MenuIconButton(title: "Quit Threadline", symbol: "power", action: quit)
                .keyboardShortcut("q")
        }
    }

    private var needsSetup: Bool {
        guard let connection = model.syncConfiguration?.connectionState else { return false }
        if case .requiresReconnect = connection { return true }
        return connection == .localOnly
    }

    private var primaryTitle: String {
        if needsSetup {
            return model.syncConfiguration?.connectionState == .localOnly ? "Set Up Sync" : "Reconnect Folder"
        }
        return model.isSyncing ? "Syncing" : "Sync Now"
    }

    private var canSync: Bool {
        !model.isReconciliationBusy && model.syncConfiguration?.connectionState == .ready
    }

    private var emptyMessage: String {
        if !query.isEmpty { return "No conversations match “\(query)”" }
        return model.isLoading ? "Opening your library…" : "Your conversations will appear here"
    }

    private func moveHighlight(by offset: Int) -> KeyPress.Result {
        guard !conversations.isEmpty else { return .ignored }
        let current = conversations.firstIndex { $0.id == highlightedID }
        let next = current.map { $0 + offset } ?? (offset > 0 ? 0 : conversations.count - 1)
        highlightedID = conversations[min(max(next, 0), conversations.count - 1)].id
        return .handled
    }

    private func openHighlighted() {
        guard let conversation = conversations.first(where: { $0.id == highlightedID }) ?? conversations.first else { return }
        open(conversation)
    }

    private func open(_ conversation: ConversationSummary) {
        query = ""
        openMainWindow()
        Task { await model.revealConversation(conversation.id) }
    }
}

private struct MenuStatusHeader: View {
    @Bindable var model: AppModel
    let openSettings: () -> Void
    let reviewProblem: () -> Void

    var body: some View {
        let status = model.syncStatus
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title)
                        .font(.system(size: 19, weight: .semibold))
                        .contentTransition(.opacity)
                    Text(status.detail)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                MenuIconButton(title: "Settings", symbol: "gearshape", action: openSettings)
                    .keyboardShortcut(",")
            }

            HStack(spacing: 10) {
                Endpoint(symbol: "macbook", label: "This Mac", isActive: true)
                LivingThread(mood: status.mood)
                    .frame(height: 46)
                    .overlay {
                        if status.mood == .attention {
                            Image(systemName: "exclamationmark")
                                .font(.system(size: 13, weight: .heavy))
                                .foregroundStyle(.orange)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                Endpoint(
                    symbol: status.mood == .local ? "icloud.slash" : "cloud.fill",
                    label: model.syncConfiguration?.location.displayName ?? "Cloud",
                    isActive: status.mood != .local && status.mood != .attention
                )
            }

            if status.mood == .attention {
                HeaderLink(text: nil, action: "Review the problem", perform: reviewProblem)
            } else if let storageLine {
                HeaderLink(
                    text: storageLine,
                    action: suggestsOptimization ? "Make it smaller" : nil,
                    perform: openSettings
                )
                .help("Open Sync settings")
            }
            if status.mood != .attention, let sessionLine = model.sessionContinuityStatus.menuLine {
                HeaderLink(text: sessionLine, action: nil, perform: openSettings)
                    .help("Claude Code and Codex sessions you can continue on another Mac")
                    .padding(.top, -6)
            }
        }
    }

    private var suggestsOptimization: Bool {
        guard let usage = model.storageUsage else { return false }
        return !model.optimizesSyncStorage && usage.uncompressedByteCount > 500_000_000
    }

    private var storageLine: String? {
        guard let usage = model.storageUsage, let location = model.syncConfiguration?.location else { return nil }
        let size = usage.totalByteCount.threadlineByteCount
        if model.isOptimizingStorage { return "Optimizing \(size) in \(location.displayName)…" }
        return "\(size) in \(location.displayName)" + (suggestsOptimization ? "." : "")
    }
}

private struct HeaderLink: View {
    let text: String?
    let action: String?
    let perform: () -> Void

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 4) {
                if let text { Text(text) }
                if let action { Text(action).foregroundStyle(ThreadlineTheme.accent) }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct Endpoint: View {
    let symbol: String
    let label: String
    let isActive: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(isActive ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            .frame(width: 26)
            .help(label)
            .accessibilityLabel(label)
    }
}

private struct MenuConversationRow: View {
    let conversation: ConversationSummary
    let isHighlighted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ProviderIcon(provider: conversation.provider, size: 15)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(conversation.title.threadlinePlainPreview)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if let project = conversation.project?.displayName {
                        Text(project)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(conversation.updatedAt.threadlineListStamp())
                    .fixedSize()
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 42)
            .background(
                isHighlighted ? AnyShapeStyle(.primary.opacity(0.08)) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(conversation.title), \(conversation.provider.displayName), \(conversation.updatedAt.threadlineRelative)")
    }
}

private struct MenuIconButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
                .threadlineGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

extension Int64 {
    var threadlineByteCount: String {
        formatted(.byteCount(style: .file).locale(.threadlineInterface))
    }
}
