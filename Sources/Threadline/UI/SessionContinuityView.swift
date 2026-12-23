import SwiftUI
import ThreadlineRuntime

/// Lets the user resume recent Claude Code and Codex sessions on any connected Mac.
struct SessionContinuityView: View {
    let model: AppModel
    @State private var confirmation: Confirmation?

    private enum Confirmation: Identifiable {
        case enable, disable
        var id: Self { self }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Continue on Another Mac")
                    .font(.callout.weight(.semibold))
                Text(SessionContinuityStatus(
                    summary: model.sessionContinuity,
                    isEnabled: model.continuesSessions,
                    error: model.sessionContinuityError
                ).detail)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(model.sessionContinuityError == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(model.continuesSessions ? "Turn Off…" : "Turn On…") {
                confirmation = model.continuesSessions ? .disable : .enable
            }
            .controlSize(.small)
            .disabled(model.isStoppingSessionContinuity)
        }
        .padding(12)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .alert(item: $confirmation) { confirmation in
            switch confirmation {
            case .enable:
                Alert(
                    title: Text("Continue Sessions on Another Mac?"),
                    message: Text("Threadline will share an encrypted copy of your Claude Code and Codex sessions from the last 30 days, and add sessions from your other Macs to the same apps here. Existing messages are never changed. If both Macs continue the same session, you keep both versions. Turn this on on each Mac."),
                    primaryButton: .default(Text("Turn On")) { change(to: true) },
                    secondaryButton: .cancel()
                )
            case .disable:
                Alert(
                    title: Text("Stop Continuing Sessions?"),
                    message: Text("The copies this Mac shared are removed from the sync folder. Sessions already on your Macs stay there."),
                    primaryButton: .default(Text("Turn Off")) { change(to: false) },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    private func change(to isEnabled: Bool) {
        Task { await model.setContinuesSessions(isEnabled) }
    }
}

struct SessionContinuityStatus: Equatable {
    let detail: String

    init(summary: SessionContinuitySummary?, isEnabled: Bool, error: String?) {
        guard isEnabled || error != nil else {
            detail = "Resume recent Claude Code and Codex sessions from your other Macs."
            return
        }
        if let error {
            detail = error
            return
        }
        guard let summary else {
            detail = "Starts after the next automatic sync."
            return
        }
        var parts = ["\(summary.sharedCount.formatted()) shared", "\(summary.receivedCount.formatted()) received"]
        if summary.pendingCount > 0 { parts.append("\(summary.pendingCount.formatted()) left to upload") }
        if summary.waitingForDownloadCount > 0 {
            parts.append("\(summary.waitingForDownloadCount.formatted()) waiting for the cloud provider")
        }
        if summary.inUseCount > 0 { parts.append("\(summary.inUseCount.formatted()) in use on this Mac") }
        detail = parts.joined(separator: " · ")
    }
}
