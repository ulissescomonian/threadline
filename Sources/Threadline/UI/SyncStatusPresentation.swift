import ConversationCore
import Foundation
import SwiftUI
import ThreadlineRuntime

/// One interpretation of the library's state for every surface that shows it:
/// menu bar, sidebar, and accessibility descriptions.
struct SyncStatusPresentation: Equatable {
    enum Mood: Equatable {
        /// Nothing to do.
        case calm
        /// A user-visible synchronization is moving data.
        case flowing
        /// Changes are saved locally and will be uploaded later.
        case waiting
        /// No sync space is in use.
        case local
        case attention
    }

    let mood: Mood
    let title: String
    let detail: String
    var fraction: Double?

    init(
        isSyncing: Bool,
        progress: SyncProgress?,
        automaticError: String?,
        health: HealthSnapshot,
        connection: SyncConnectionState?,
        lastSuccessfulSyncAt: Date?,
        now: Date = Date()
    ) {
        if isSyncing {
            mood = .flowing
            title = progress?.phase.threadlineTitle ?? "Preparing sync"
            detail = progress?.threadlineCompactDetail ?? "Looking for changes"
            fraction = progress?.fractionCompleted
        } else if automaticError != nil || health.hasActionableIssues {
            mood = .attention
            title = "Needs attention"
            detail = automaticError == nil
                ? "Open Needs Attention to see the next step"
                : "Threadline will retry automatically"
        } else if case .requiresReconnect = connection {
            mood = .attention
            title = "Sync folder disconnected"
            detail = "Reconnect it in Settings"
        } else if case .unavailable = connection {
            mood = .attention
            title = "Sync folder unavailable"
            detail = "Your library is safe on this Mac"
        } else if connection == nil || connection == .localOnly {
            mood = .local
            title = "On this Mac only"
            detail = "Your library is not synced"
        } else if health.pendingObjectCount > 0 {
            let count = health.pendingObjectCount
            mood = .waiting
            title = "Saved on this Mac"
            detail = "\(count.formatted()) conversation\(count == 1 ? "" : "s") will sync shortly"
        } else {
            mood = .calm
            title = "Up to date"
            detail = lastSuccessfulSyncAt.map { "Synced \($0.threadlineRelative(to: now))" }
                ?? "Waiting for the first sync"
        }
    }

    var tint: Color {
        switch mood {
        case .calm, .flowing, .waiting: ThreadlineTheme.accent
        case .local: .secondary
        case .attention: .orange
        }
    }

    var symbolName: String {
        switch mood {
        case .calm: "checkmark"
        case .flowing: "arrow.triangle.2.circlepath"
        case .waiting: "clock"
        case .local: "desktopcomputer"
        case .attention: "exclamationmark"
        }
    }
}

extension AppModel {
    var syncStatus: SyncStatusPresentation {
        SyncStatusPresentation(
            isSyncing: isSyncing,
            progress: syncProgress,
            automaticError: automaticReconciliationError,
            health: health,
            connection: syncConfiguration?.connectionState,
            lastSuccessfulSyncAt: lastSuccessfulSyncAt
        )
    }
}

extension Date {
    /// The interface is written in English, so dates follow it instead of
    /// mixing the system language into English sentences.
    func threadlineRelative(to now: Date) -> String {
        if abs(timeIntervalSince(now)) < 45 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .threadlineInterface
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        return formatter.localizedString(for: self, relativeTo: now)
    }

    /// Compact form for dense lists: a time today, a weekday this week, then a date.
    /// Under a "Yesterday" heading the time says more than repeating the day.
    func threadlineListStamp(
        underDateHeading: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: now)
        ).day ?? 0
        if days == 0 || (days == 1 && underDateHeading) {
            return formatted(.dateTime.hour().minute())
        }
        if days == 1 { return "Yesterday" }
        if (2..<7).contains(days) {
            return formatted(.dateTime.weekday(.wide).locale(.threadlineInterface))
        }
        let sameYear = calendar.isDate(self, equalTo: now, toGranularity: .year)
        return formatted((sameYear ? Date.FormatStyle.dateTime.day().month(.abbreviated) : .dateTime.day().month(.abbreviated).year())
            .locale(.threadlineInterface))
    }
}

extension Locale {
    /// The interface ships in English only, whatever the system language is.
    static let threadlineInterface = Locale(identifier: "en_US")
}

extension String {
    /// Single-line preview without Markdown punctuation.
    var threadlinePlainPreview: String {
        let flattened = split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { line in
                let marker = line.prefix { "#>-*•".contains($0) }
                let rest = line.dropFirst(marker.count)
                return !marker.isEmpty && rest.first == " " ? String(rest.dropFirst()) : line
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            // Stored previews are already flattened, so list markers sit mid-line.
            .replacingOccurrences(of: #"\s{2,}[-*•]\s+"#, with: " ", options: .regularExpression)
        let rendered = try? AttributedString(
            markdown: flattened,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        return rendered.map { String($0.characters) } ?? flattened
    }
}
