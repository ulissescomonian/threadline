import ConversationCore
import SwiftUI
import ThreadlineRuntime

/// Size of the sync space and the only place where the user allows Threadline
/// to remove superseded versions from it.
struct SyncStorageView: View {
    @Bindable var model: AppModel
    @State private var showsConfirmation = false

    var body: some View {
        let status = SyncStorageStatus(
            compaction: model.storageCompaction,
            isEnabled: model.optimizesSyncStorage,
            isRunning: model.isOptimizingStorage
        )
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Storage")
                    .font(.callout.weight(.semibold))
                Spacer()
                Text(model.storageUsage?.totalByteCount.threadlineByteCount ?? "Measuring…")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if let usage = model.storageUsage, usage.totalByteCount > 0 {
                StorageBar(usage: usage)
            }

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(status.needsUpdate ? .orange : .primary)
                    Text(status.detail)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if model.optimizesSyncStorage {
                    Button("Turn Off") { model.optimizesSyncStorage = false }
                        .controlSize(.small)
                } else {
                    Button("Optimize…") { showsConfirmation = true }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isConfigurationBusy)
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .task { await model.refreshStorageUsage() }
        .alert("Optimize Sync Storage?", isPresented: $showsConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Optimize") { model.optimizesSyncStorage = true }
        } message: {
            Text("Threadline will delete older versions of the conversations this Mac published and compress the newest ones. The latest version of every conversation is kept, and your Codex and Claude Code files are not touched. Your cloud provider may keep deleted files in its trash for a while.")
        }
    }
}

/// Legacy versions against everything already stored compactly.
private struct StorageBar: View {
    let usage: SyncStorageUsage

    private var compactFraction: Double {
        1 - Double(usage.uncompressedByteCount) / Double(max(1, usage.totalByteCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(ThreadlineTheme.accent)
                        .frame(width: max(compactFraction > 0 ? 6 : 0, proxy.size.width * compactFraction))
                }
            }
            .frame(height: 6)
            HStack {
                Text("\((usage.totalByteCount - usage.uncompressedByteCount).threadlineByteCount) compact")
                Spacer()
                Text("\(usage.uncompressedByteCount.threadlineByteCount) in the older format")
            }
            .font(.caption2)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct SyncStorageStatus: Equatable {
    let title: String
    let detail: String
    var needsUpdate = false

    init(compaction: SyncStorageCompaction?, isEnabled: Bool, isRunning: Bool) {
        guard isEnabled else {
            title = "Older versions are kept"
            detail = "Every update adds a full copy of the conversation. Threadline can keep only the newest one."
            return
        }
        if let names = compaction?.outdatedDeviceNames, !names.isEmpty {
            needsUpdate = true
            title = "Waiting for another Mac"
            detail = "Update Threadline to 1.1 or later on \(names.formatted(.list(type: .and).locale(.threadlineInterface))). Nothing is removed before that."
            return
        }
        guard let compaction else {
            title = "Optimization is on"
            detail = "It starts after the next automatic sync."
            return
        }
        if compaction.isFinished {
            title = "Storage is optimized"
            detail = "Only the newest version of each conversation from this Mac is kept."
            return
        }
        title = isRunning ? "Optimizing…" : "Optimization continues automatically"
        if compaction.unresolvedPublicationCount > 0 {
            detail = "\(compaction.unresolvedPublicationCount.formatted()) older versions left to check"
        } else if compaction.pendingRemovalCount > 0 {
            detail = "\(compaction.pendingRemovalCount.formatted()) files left to remove"
        } else {
            detail = "\(compaction.uncompressedConversationIDs.count.formatted()) conversations left to compress"
        }
    }
}
