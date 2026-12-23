import ConversationCore
import SwiftUI
import ThreadlineRuntime

struct SidebarView: View {
    @Bindable var model: AppModel

    private struct Destination: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let selection: AppModel.SidebarSelection
        var badge: Int?
        var tint: Color?
        var provider: ProviderKind?
    }

    private var library: [Destination] {
        [
            Destination(id: "all", title: "All Conversations", symbol: "bubble.left.and.bubble.right", selection: .all, badge: model.totalConversationCount),
            Destination(id: "favorites", title: "Favorites", symbol: "star", selection: .favorites),
        ]
    }

    private var providers: [Destination] {
        [
            Destination(id: "codex", title: "Codex", symbol: ProviderKind.codex.symbolName, selection: .codex, tint: ProviderKind.codex.tint, provider: .codex),
            Destination(id: "claude", title: "Claude Code", symbol: ProviderKind.claude.symbolName, selection: .claude, tint: ProviderKind.claude.tint, provider: .claude),
        ]
    }

    private var system: [Destination] {
        let attentionCount = model.health.actionableIssues.count
            + (model.automaticReconciliationError == nil ? 0 : 1)
        return [
            Destination(
                id: "attention",
                title: "Needs Attention",
                symbol: "exclamationmark.triangle",
                selection: .attention,
                badge: attentionCount == 0 ? nil : attentionCount,
                tint: attentionCount > 0 ? .orange : nil
            ),
        ]
    }

    var body: some View {
        List(selection: selectionBinding) {
            Section("Library") {
                ForEach(library) { destinationRow($0) }
            }

            Section("Providers") {
                ForEach(providers) { destinationRow($0) }
            }

            Section("Continuity") {
                ForEach(system) { destinationRow($0) }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Threadline")
        .navigationSplitViewColumnWidth(min: 190, ideal: ThreadlineTheme.sidebarWidth, max: 280)
        .onChange(of: model.sidebarSelection) {
            Task { await model.reloadCurrentView() }
        }
        .safeAreaInset(edge: .bottom) {
            SyncSummaryView(status: model.syncStatus)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
        }
    }

    private var selectionBinding: Binding<AppModel.SidebarSelection?> {
        Binding(
            get: { model.sidebarSelection },
            set: { selection in
                if let selection { model.sidebarSelection = selection }
            }
        )
    }

    private func destinationRow(_ destination: Destination) -> some View {
        Label {
            HStack(spacing: 6) {
                Text(destination.title)
                Spacer(minLength: 4)
                if let badge = destination.badge, badge > 0 {
                    Text(badge, format: .number)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            if let provider = destination.provider {
                ProviderIcon(provider: provider, size: 14)
            } else if let tint = destination.tint {
                Image(systemName: destination.symbol)
                    .foregroundStyle(tint)
            } else {
                // No explicit color, so the symbol stays legible when selected.
                Image(systemName: destination.symbol)
            }
        }
        .tag(destination.selection)
        .accessibilityLabel(destination.title)
    }
}

private struct SyncSummaryView: View {
    let status: SyncStatusPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            LivingThread(mood: status.mood)
                .frame(height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.title)
                    .font(.callout.weight(.medium))
                Text(status.detail)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
