import ConversationCore
import CryptoKit
import Foundation
import OSLog
import ProviderKit

public struct SessionContinuitySummary: Sendable, Hashable {
    /// Sessions this Mac currently offers to the others.
    public var sharedCount = 0
    /// Sessions still waiting to be uploaded.
    public var pendingCount = 0
    /// Sessions from other Macs that can be resumed here.
    public var receivedCount = 0
    /// Sessions added or continued on this Mac by the last run.
    public var updatedCount = 0
    /// Sessions waiting because they are open on this Mac.
    public var inUseCount = 0
    /// Sessions whose blocks have not been downloaded yet.
    public var waitingForDownloadCount = 0
    /// Sessions from other Macs that the current run has not reached yet.
    public var incomingCount = 0

    public init() {}
}

/// Keeps recent Claude Code and Codex sessions resumable on every Mac of a sync
/// space.
///
/// Received sessions are handled first, so a continuation made elsewhere is
/// part of the local file before this Mac shares it again.
public actor SessionContinuity {
    /// Older sessions stay readable in Threadline without their originals.
    public static let sharingWindow: TimeInterval = 30 * 24 * 60 * 60
    static let quietInterval: TimeInterval = 10 * 60
    static let activeSharingInterval: TimeInterval = 60 * 60
    public static let defaultUploadBudget: Int64 = 256 * 1_024 * 1_024
    /// The first exchange takes long, so its sessions appear along the way.
    static let listingInterval: TimeInterval = 60
    /// Everyday runs handle a few sessions and finish before a count helps.
    static let minimumReportedCount = 5
    /// A provider that refuses this many sessions in a row is left alone until
    /// the next run, so it cannot hold back the library behind it.
    static let maximumConsecutiveFailures = 3
    private static let maximumStateByteCount = 16 * 1_024 * 1_024

    /// Contains session identifiers and sizes, never conversation content.
    private struct State: Codable {
        var version = 1
        /// Newest version already handled, by device and session.
        var handled: [String: String] = [:]
        /// Size of each received session right after Threadline wrote it.
        var received: [String: Int64] = [:]
        /// Sessions that existed here. A missing one was removed on purpose.
        var known: Set<String> = []
        /// Providers that have not listed the received sessions yet. Missing in
        /// records written before providers were asked to.
        var unlisted: Set<ProviderKind>?
    }

    private static let logger = Logger(subsystem: "com.ulisses.threadline", category: "sessions")

    private let mirror: FolderTranscriptMirror
    private let providers: [any SessionFiles]
    private let stateURL: URL
    private let workURL: URL
    private let now: @Sendable () -> Date

    public init(
        mirror: FolderTranscriptMirror,
        providers: [any SessionFiles],
        applicationSupportURL: URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.mirror = mirror
        self.providers = providers
        self.now = now
        stateURL = applicationSupportURL.appending(path: "session-continuity.json")
        workURL = applicationSupportURL.appending(path: "Sessions.partial", directoryHint: .isDirectory)
    }

    public func run(
        devices: [RegisteredDevice],
        immediately: Bool,
        maximumUploadByteCount: Int64 = SessionContinuity.defaultUploadBudget,
        onProgress: @escaping @Sendable (SessionContinuitySummary) async -> Void = { _ in }
    ) async throws -> SessionContinuitySummary {
        let providers = providers.filter(\.isAvailable)
        guard !providers.isEmpty else { return SessionContinuitySummary() }
        var state = try loadState()
        var summary = SessionContinuitySummary()
        try? FileManager.default.removeItem(at: workURL)
        defer { try? FileManager.default.removeItem(at: workURL) }

        let oldest = now().addingTimeInterval(-Self.sharingWindow)
        var destinations: [ProviderKind: Destination] = [:]
        for files in providers {
            let inventory = await offload { files.inventory(since: oldest) }
            state.known.formUnion(inventory.locations.keys)
            state.known.formUnion(inventory.archivedIDs)
            destinations[files.provider] = Destination(files: files, locations: inventory.locations)
        }
        if state.unlisted == nil { state.unlisted = state.received.isEmpty ? [] : Set(destinations.keys) }
        try await receive(
            from: devices, into: &destinations, oldest: oldest,
            state: &state, summary: &summary, onProgress: onProgress
        )
        try await refreshLists(of: destinations, oldest: oldest, state: &state)
        try saveState(state)
        try await share(
            providers, state: state, oldest: oldest, immediately: immediately,
            budget: maximumUploadByteCount, summary: &summary
        )
        summary.receivedCount = state.received.count
        Self.logger.info(
            "Sessions: shared=\(summary.sharedCount, privacy: .public), pending=\(summary.pendingCount, privacy: .public), received=\(summary.receivedCount, privacy: .public), updated=\(summary.updatedCount, privacy: .public), inUse=\(summary.inUseCount, privacy: .public), waiting=\(summary.waitingForDownloadCount, privacy: .public)"
        )
        return summary
    }

    /// Removes this Mac's shared originals. Sessions already received by the
    /// other Macs belong to them and are not touched.
    public func stopSharing() async throws {
        try await mirror.removeOwnTranscripts()
    }

    // MARK: Receiving

    private struct Destination {
        let files: any SessionFiles
        var locations: [String: URL]
    }

    private func receive(
        from devices: [RegisteredDevice],
        into destinations: inout [ProviderKind: Destination],
        oldest: Date,
        state: inout State,
        summary: inout SessionContinuitySummary,
        onProgress: @Sendable (SessionContinuitySummary) async -> Void
    ) async throws {
        var lastListing = Date()
        let active = devices.filter { !$0.isRetired }
        let names = Dictionary(active.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        var incoming: [(deviceID: String, transcript: MirroredTranscript)] = []
        for remote in await mirror.remoteTranscripts(deviceIDs: active.map(\.id)) {
            for transcript in remote.transcripts where transcript.modifiedAt >= oldest
                // Waits until the provider is used on this Mac.
                && destinations[transcript.provider] != nil
                && state.handled[Self.key(remote.deviceID, transcript)] != Self.version(of: transcript) {
                incoming.append((remote.deviceID, transcript))
            }
        }
        // The sessions someone is most likely to continue arrive first.
        incoming.sort { $0.transcript.modifiedAt > $1.transcript.modifiedAt }
        let reportsProgress = incoming.count >= Self.minimumReportedCount
        var consecutiveFailures = 0
        for (position, (deviceID, transcript)) in incoming.enumerated() {
            try Task.checkCancellation()
            summary.incomingCount = incoming.count - position
            if reportsProgress {
                summary.receivedCount = state.received.count
                await onProgress(summary)
            }
            guard consecutiveFailures < Self.maximumConsecutiveFailures else {
                summary.waitingForDownloadCount += summary.incomingCount
                break
            }
            guard let destination = destinations[transcript.provider] else { continue }
            let key = Self.key(deviceID, transcript)
            let version = Self.version(of: transcript)
            let session = IncomingSession(
                sessionID: transcript.sessionID, relativePath: transcript.relativePath,
                modifiedAt: transcript.modifiedAt, deviceID: deviceID,
                deviceName: Self.versionLabel(for: names[deviceID])
            )
            let outcome: SessionIntegration
            do {
                outcome = try await integrate(transcript, session, into: destination, known: state.known)
                consecutiveFailures = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch ThreadlineError.invalidPayload {
                // Repeating the same rejected version cannot succeed.
                Self.logger.error("A shared session was rejected")
                state.handled[key] = version
                continue
            } catch {
                summary.waitingForDownloadCount += 1
                consecutiveFailures += 1
                continue
            }
            switch outcome {
            case .deferred:
                summary.inUseCount += 1
                continue
            case .unchanged, .removedHere:
                break
            case .installed(let local), .extended(let local), .keptBoth(let local):
                destinations[transcript.provider]?.locations[local.sessionID] = local.url
                state.known.insert(local.sessionID)
                state.received[local.sessionID] = local.byteCount
                state.unlisted?.insert(transcript.provider)
                summary.updatedCount += 1
            }
            state.handled[key] = version
            // An interruption must not lose track of a file already written.
            try saveState(state)
            if Date().timeIntervalSince(lastListing) >= Self.listingInterval {
                try await refreshLists(of: destinations, oldest: oldest, state: &state)
                lastListing = Date()
            }
        }
        summary.incomingCount = 0
    }

    /// A provider that cannot answer now is asked again in the next run.
    private func refreshLists(
        of destinations: [ProviderKind: Destination], oldest: Date, state: inout State
    ) async throws {
        for (provider, destination) in destinations where state.unlisted?.contains(provider) == true {
            do {
                try await destination.files.refreshList(since: oldest)
                state.unlisted?.remove(provider)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.logger.error("Received sessions could not be listed yet: \(error.localizedDescription, privacy: .private(mask: .hash))")
            }
        }
    }

    private func integrate(
        _ transcript: MirroredTranscript,
        _ incoming: IncomingSession,
        into destination: Destination,
        known: Set<String>
    ) async throws -> SessionIntegration {
        let files = destination.files
        let locations = destination.locations
        let local = locations[transcript.sessionID]
        if local == nil, known.contains(transcript.sessionID) { return .removedHere }
        try FileManager.default.createDirectory(
            at: workURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let copy = workURL.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try await mirror.assemble(transcript, from: incoming.deviceID, localCopy: local, to: copy)
        let quietSince = now().addingTimeInterval(-Self.quietInterval)
        return try await offload {
            try files.integrate(
                copy, incoming, quietSince: quietSince,
                existing: { locations[$0] }, wasRemoved: { known.contains($0) }
            )
        }
    }

    // MARK: Sharing

    private func share(
        _ providers: [any SessionFiles], state: State, oldest: Date, immediately: Bool,
        budget: Int64, summary: inout SessionContinuitySummary
    ) async throws {
        let date = now()
        // Receiving may have just added or continued some of them.
        var local: [(session: TranscriptSource, files: any SessionFiles)] = []
        for files in providers {
            local += await offload { files.inventory(since: oldest).recent }.map { ($0, files) }
        }
        let previous = Dictionary(
            try await mirror.ownTranscripts().map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first }
        )
        var retained: [MirroredTranscript] = []
        var changed: [TranscriptSource] = []
        for (session, files) in local.sorted(by: { $0.session.modifiedAt > $1.session.modifiedAt }) {
            let shared = previous[session.sessionID]
            if let received = state.received[session.sessionID] {
                let hasNews = session.byteCount <= received
                    ? false
                    : await offload { files.hasMessages(in: session.url, after: received) }
                if !hasNews {
                    if let shared { retained.append(shared) }
                    continue
                }
            }
            if let shared {
                let isSame = shared.byteCount == session.byteCount
                    && abs(shared.modifiedAt.timeIntervalSince(session.modifiedAt)) < 0.01
                let isSettled = immediately
                    || date.timeIntervalSince(session.modifiedAt) >= Self.quietInterval
                    || date.timeIntervalSince(shared.sharedAt) >= Self.activeSharingInterval
                if isSame || !isSettled {
                    retained.append(shared)
                    continue
                }
            }
            changed.append(session)
        }
        let publication = try await mirror.publish(
            changed, retaining: retained, maximumUploadByteCount: budget
        )
        summary.pendingCount = publication.pendingCount
        summary.sharedCount = retained.count + publication.sharedCount
    }

    // MARK: State

    private func loadState() throws -> State {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return State() }
        let data = try Data(contentsOf: stateURL)
        guard data.count <= Self.maximumStateByteCount,
              let state = try? JSONDecoder().decode(State.self, from: data), state.version == 1 else {
            // Guessing could bring back sessions that were removed here.
            throw ThreadlineError.invalidPayload("The record of shared sessions could not be read.")
        }
        return state
    }

    private func saveState(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: stateURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }

    private static func key(_ deviceID: String, _ transcript: MirroredTranscript) -> String {
        "\(deviceID)|\(transcript.sessionID)"
    }

    private static func version(of transcript: MirroredTranscript) -> String {
        let names = transcript.chunks.map(\.name).joined(separator: "|")
        return SHA256.hash(data: Data(names.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Every Mac starts out as "This Mac", which would mislead on another one.
    private static func versionLabel(for deviceName: String?) -> String {
        guard let deviceName, !deviceName.isEmpty, deviceName != "This Mac" else { return "other Mac" }
        return deviceName
    }

    private func offload<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    private func offload<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try work() }) }
        }
    }
}
