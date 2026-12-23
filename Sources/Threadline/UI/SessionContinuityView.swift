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
        let status = model.sessionContinuityStatus
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Continue on Another Mac")
                    .font(.callout.weight(.semibold))
                Text(status.detail)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(model.sessionContinuityError == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .fixedSize(horizontal: false, vertical: true)
                if let fraction = status.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(maxWidth: 260)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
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

extension AppModel {
    var sessionContinuityStatus: SessionContinuityStatus {
        SessionContinuityStatus(
            summary: sessionContinuity, isEnabled: continuesSessions, error: sessionContinuityError
        )
    }
}

struct SessionContinuityStatus: Equatable {
    /// Full sentence for Settings.
    let detail: String
    /// One line for the menu bar, or `nil` when there is nothing to tell.
    let menuLine: String?
    /// Part of the other Macs' sessions that already arrived, while receiving.
    let fraction: Double?

    init(summary: SessionContinuitySummary?, isEnabled: Bool, error: String?) {
        guard isEnabled || error != nil else {
            detail = "Resume recent Claude Code and Codex sessions from your other Macs."
            menuLine = nil
            fraction = nil
            return
        }
        if let error {
            detail = error
            menuLine = "Sessions could not be exchanged."
            fraction = nil
            return
        }
        guard let summary else {
            detail = "Checking for sessions…"
            menuLine = nil
            fraction = nil
            return
        }
        let received = summary.receivedCount
        if summary.incomingCount > 0 {
            let total = received + summary.incomingCount
            let progress = "\(received.formatted()) of \(total.formatted())"
            detail = "Receiving \(progress) sessions from your other Macs. The most recent arrive first."
            menuLine = "Receiving sessions: \(progress)"
            fraction = Double(received) / Double(total)
            return
        }
        fraction = nil
        var parts = ["\(summary.sharedCount.formatted()) shared", "\(received.formatted()) received"]
        if summary.pendingCount > 0 { parts.append("\(summary.pendingCount.formatted()) left to upload") }
        if summary.waitingForDownloadCount > 0 {
            parts.append("\(summary.waitingForDownloadCount.formatted()) waiting for the cloud provider")
        }
        if summary.inUseCount > 0 { parts.append("\(summary.inUseCount.formatted()) in use on this Mac") }
        detail = parts.joined(separator: " · ")
        menuLine = if summary.waitingForDownloadCount > 0 {
            "Sessions: \(summary.waitingForDownloadCount.formatted()) still on their way"
        } else if summary.pendingCount > 0 {
            "Sessions: \(summary.pendingCount.formatted()) left to upload"
        } else {
            "Sessions: \(summary.sharedCount.formatted()) shared, \(received.formatted()) received"
        }
    }
}
