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

    public init() {}
}

/// Keeps recent Claude Code sessions resumable on every Mac of a sync space.
///
/// Received sessions are handled first, so a continuation made elsewhere is
/// part of the local file before this Mac shares it again.
public actor SessionContinuity {
    /// Older sessions stay readable in Threadline without their originals.
    public static let sharingWindow: TimeInterval = 30 * 24 * 60 * 60
    static let quietInterval: TimeInterval = 10 * 60
    static let activeSharingInterval: TimeInterval = 60 * 60
    public static let defaultUploadBudget: Int64 = 256 * 1_024 * 1_024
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
    }

    private static let logger = Logger(subsystem: "com.ulisses.threadline", category: "sessions")

    private let mirror: FolderTranscriptMirror
    private let files: ClaudeSessionFiles
    private let stateURL: URL
    private let workURL: URL
    private let now: @Sendable () -> Date

    public init(
        mirror: FolderTranscriptMirror,
        files: ClaudeSessionFiles,
        applicationSupportURL: URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.mirror = mirror
        self.files = files
        self.now = now
        stateURL = applicationSupportURL.appending(path: "session-continuity.json")
        workURL = applicationSupportURL.appending(path: "Sessions.partial", directoryHint: .isDirectory)
    }

    public func run(
        devices: [RegisteredDevice],
        immediately: Bool,
        maximumUploadByteCount: Int64 = SessionContinuity.defaultUploadBudget
    ) async throws -> SessionContinuitySummary {
        guard files.isAvailable else { return SessionContinuitySummary() }
        var state = try loadState()
        var summary = SessionContinuitySummary()
        try? FileManager.default.removeItem(at: workURL)
        defer { try? FileManager.default.removeItem(at: workURL) }

        let files = files
        let found = await offload { files.sessions() }
        state.known.formUnion(found.map(\.sessionID))
        try await receive(from: devices, found: found, state: &state, summary: &summary)
        try saveState(state)
        try await share(state: state, immediately: immediately, budget: maximumUploadByteCount, summary: &summary)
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

    private func receive(
        from devices: [RegisteredDevice],
        found: [TranscriptSource],
        state: inout State,
        summary: inout SessionContinuitySummary
    ) async throws {
        let active = devices.filter { !$0.isRetired }
        let names = Dictionary(active.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        var locations = Dictionary(found.map { ($0.sessionID, $0.url) }, uniquingKeysWith: { first, _ in first })
        let oldest = now().addingTimeInterval(-Self.sharingWindow)
        for remote in await mirror.remoteTranscripts(deviceIDs: active.map(\.id)) {
            let recent = remote.transcripts
                .filter { $0.provider == .claude && $0.modifiedAt >= oldest }
                .sorted { $0.modifiedAt > $1.modifiedAt }
            for transcript in recent {
                try Task.checkCancellation()
                let key = "\(remote.deviceID)|\(transcript.sessionID)"
                let version = Self.version(of: transcript)
                guard state.handled[key] != version else { continue }
                let incoming = ClaudeSessionFiles.Incoming(
                    sessionID: transcript.sessionID, relativePath: transcript.relativePath,
                    modifiedAt: transcript.modifiedAt, deviceID: remote.deviceID,
                    deviceName: Self.versionLabel(for: names[remote.deviceID])
                )
                let outcome: ClaudeSessionFiles.Outcome
                do {
                    outcome = try await integrate(transcript, incoming, locations: locations, known: state.known)
                } catch is CancellationError {
                    throw CancellationError()
                } catch ThreadlineError.invalidPayload {
                    // Repeating the same rejected version cannot succeed.
                    Self.logger.error("A shared session was rejected")
                    state.handled[key] = version
                    continue
                } catch {
                    summary.waitingForDownloadCount += 1
                    continue
                }
                switch outcome {
                case .deferred:
                    summary.inUseCount += 1
                    continue
                case .unchanged, .removedHere:
                    break
                case .installed(let session), .extended(let session), .keptBoth(let session):
                    locations[session.sessionID] = session.url
                    state.known.insert(session.sessionID)
                    state.received[session.sessionID] = session.byteCount
                    summary.updatedCount += 1
                }
                state.handled[key] = version
                // An interruption must not lose track of a file already written.
                try saveState(state)
            }
        }
    }

    private func integrate(
        _ transcript: MirroredTranscript,
        _ incoming: ClaudeSessionFiles.Incoming,
        locations: [String: URL],
        known: Set<String>
    ) async throws -> ClaudeSessionFiles.Outcome {
        let local = locations[transcript.sessionID]
        if local == nil, known.contains(transcript.sessionID) { return .removedHere }
        try FileManager.default.createDirectory(
            at: workURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let copy = workURL.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try await mirror.assemble(transcript, from: incoming.deviceID, localCopy: local, to: copy)
        let files = files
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
        state: State, immediately: Bool, budget: Int64, summary: inout SessionContinuitySummary
    ) async throws {
        let files = files
        let date = now()
        let oldest = date.addingTimeInterval(-Self.sharingWindow)
        // Receiving may have just added or continued some of them.
        let local = await offload { files.sessions() }.filter { $0.modifiedAt >= oldest }
        let previous = Dictionary(
            try await mirror.ownTranscripts().map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first }
        )
        var retained: [MirroredTranscript] = []
        var changed: [TranscriptSource] = []
        for session in local.sorted(by: { $0.modifiedAt > $1.modifiedAt }) {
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
