import Foundation

public enum ProviderIngestionScope: Sendable, Equatable {
    /// Discover every provider file. The adapter may use its in-memory metadata
    /// index to avoid reparsing files that have not changed.
    case full(allowAppServer: Bool = true)
    /// Examine only paths reported by the filesystem monitor. Paths outside a
    /// provider's roots are ignored by that provider.
    case changed(paths: [URL], allowAppServer: Bool = false)

    public var changedPaths: [URL]? {
        guard case .changed(let paths, _) = self else { return nil }
        return paths
    }

    public var allowAppServer: Bool {
        switch self {
        case .full(let allowAppServer), .changed(_, let allowAppServer): return allowAppServer
        }
    }
}

public protocol ProviderAdapter: Sendable {
    var kind: ProviderKind { get }
    func discoverSources() async -> [ProviderSource]
    func fetchConversations(since: Date?) async throws -> [ProviderConversation]
    func scanConversations(
        since: Date?,
        yield: @escaping @Sendable (ProviderConversation) async throws -> Void
    ) async throws
    func scanConversations(
        since: Date?,
        scope: ProviderIngestionScope,
        yield: @escaping @Sendable (ProviderConversation) async throws -> Void
    ) async throws
    func fetchConversation(id: String) async throws -> ProviderConversation?
}

public extension ProviderAdapter {
    func scanConversations(
        since: Date?,
        scope: ProviderIngestionScope,
        yield: @escaping @Sendable (ProviderConversation) async throws -> Void
    ) async throws {
        // Existing adapters and test doubles retain their original behavior.
        try await scanConversations(since: since, yield: yield)
    }

    func scanConversations(
        since: Date?,
        yield: @escaping @Sendable (ProviderConversation) async throws -> Void
    ) async throws {
        for conversation in try await fetchConversations(since: since) {
            try Task.checkCancellation()
            try await yield(conversation)
        }
    }
}

/// Decides when a changed conversation is worth uploading. Every upload is a
/// complete snapshot, so publishing each turn of a running session multiplies
/// traffic without helping the other Macs.
public struct SyncPublicationPolicy: Sendable, Hashable {
    public let defersActiveConversations: Bool
    /// A conversation is settled after this long without changes.
    public let quietInterval: TimeInterval
    /// Longest time an active conversation stays behind on other Macs.
    public let maximumDelay: TimeInterval

    public init(
        defersActiveConversations: Bool,
        quietInterval: TimeInterval = 10 * 60,
        maximumDelay: TimeInterval = 60 * 60
    ) {
        self.defersActiveConversations = defersActiveConversations
        self.quietInterval = quietInterval
        self.maximumDelay = maximumDelay
    }

    /// Explicit user requests publish everything.
    public static let immediate = SyncPublicationPolicy(defersActiveConversations: false)
    /// Automatic runs wait for conversations to settle.
    public static let settled = SyncPublicationPolicy(defersActiveConversations: true)
}

public protocol SyncTransport: Sendable {
    var identifier: String { get }
    func push(_ envelopes: [SyncEnvelope]) async throws
    func pull(since cursor: SyncCursor) async throws -> SyncPullResult
    func pull(
        since cursor: SyncCursor,
        onProgress: @escaping @Sendable (SyncTransportProgress) async -> Void
    ) async throws -> SyncPullResult
    func healthCheck() async -> Bool
    /// Tells the transport what the other active Macs can read.
    func updatePeerCapabilities(_ capabilities: SyncPeerCapabilities) async
    func storageUsage() async throws -> SyncStorageUsage?
    /// Removes superseded versions this Mac published. Transports without
    /// append-only history return `nil`.
    func compactOwnHistory(
        knownPublications: [String: String],
        maximumMarkerReads: Int,
        maximumRemovals: Int
    ) async throws -> SyncStorageCompaction?
}

public extension SyncTransport {
    func updatePeerCapabilities(_ capabilities: SyncPeerCapabilities) async {}

    func storageUsage() async throws -> SyncStorageUsage? { nil }

    func compactOwnHistory(
        knownPublications: [String: String],
        maximumMarkerReads: Int,
        maximumRemovals: Int
    ) async throws -> SyncStorageCompaction? { nil }

    func pull(
        since cursor: SyncCursor,
        onProgress: @escaping @Sendable (SyncTransportProgress) async -> Void
    ) async throws -> SyncPullResult {
        let result = try await pull(since: cursor)
        await onProgress(SyncTransportProgress(
            activity: .reading,
            completedItemCount: result.envelopes.count,
            totalItemCount: result.remainingItemCount.map {
                result.envelopes.count + $0
            },
            completedByteCount: Int64(result.envelopes.reduce(0) {
                $0 + $1.encryptedPayload.count
            }),
            totalByteCount: result.remainingByteCount.map {
                $0 + Int64(result.envelopes.reduce(0) { $0 + $1.encryptedPayload.count })
            }
        ))
        return result
    }
}

public protocol ConversationStore: Sendable {
    func migrate() async throws
    func loadProviderIngestCursor(provider: ProviderKind) async throws -> Date?
    func saveProviderIngestCursor(_ cursor: Date, provider: ProviderKind) async throws
    func upsertIfChanged(_ conversation: ProviderConversation) async throws -> Bool
    func runIntegrityCheckIfDue() async throws -> String?
    func loadSyncCursor(transportIdentifier: String) async throws -> SyncCursor
    func saveSyncCursor(_ cursor: SyncCursor, transportIdentifier: String) async throws
    func upsert(_ conversation: ProviderConversation) async throws
    func listConversations(query: String?, provider: ProviderKind?, favoritesOnly: Bool) async throws -> [ConversationSummary]
    func listConversations(query: String?, provider: ProviderKind?, favoritesOnly: Bool, limit: Int?) async throws -> [ConversationSummary]
    func conversation(id: String) async throws -> ConversationDetail?
    func setFavorite(_ favorite: Bool, conversationID: String) async throws
    func setNotes(_ notes: String, conversationID: String) async throws
    func pendingEnvelopes(limit: Int) async throws -> [SyncEnvelope]
    func pendingEnvelopes(limit: Int, maximumBytes: Int) async throws -> [SyncEnvelope]
    func pendingEnvelopes(
        limit: Int,
        maximumBytes: Int,
        policy: SyncPublicationPolicy,
        now: Date
    ) async throws -> [SyncEnvelope]
    /// Conversation identifiers of delivered snapshots, by envelope identifier.
    func publishedConversationIDsByEnvelope() async throws -> [String: String]
    /// Queues fresh snapshots of conversations this Mac owns, replacing
    /// published versions that use an older storage format.
    func requeueForRepublication(conversationIDs: [String], limit: Int) async throws -> Int
    func markEnvelopesAcknowledged(ids: [String]) async throws
    func applyRemote(_ envelopes: [SyncEnvelope]) async throws
    func applyRemoteBatch(
        _ envelopes: [SyncEnvelope],
        onProgress: @escaping @Sendable (RemoteApplyResult) async -> Void
    ) async throws -> RemoteApplyResult
    func healthSnapshot() async throws -> HealthSnapshot
}

public extension ConversationStore {
    func applyRemoteBatch(
        _ envelopes: [SyncEnvelope],
        onProgress: @escaping @Sendable (RemoteApplyResult) async -> Void = { _ in }
    ) async throws -> RemoteApplyResult {
        try await applyRemote(envelopes)
        let result = RemoteApplyResult(processedEnvelopeCount: envelopes.count)
        await onProgress(result)
        return result
    }

    func listConversations(
        query: String?,
        provider: ProviderKind?,
        favoritesOnly: Bool,
        limit: Int?
    ) async throws -> [ConversationSummary] {
        let all = try await listConversations(query: query, provider: provider, favoritesOnly: favoritesOnly)
        return limit.map { Array(all.prefix(max(0, $0))) } ?? all
    }

    func loadProviderIngestCursor(provider: ProviderKind) async throws -> Date? { nil }

    func saveProviderIngestCursor(_ cursor: Date, provider: ProviderKind) async throws {}

    func upsertIfChanged(_ conversation: ProviderConversation) async throws -> Bool {
        try await upsert(conversation)
        return true
    }

    func runIntegrityCheckIfDue() async throws -> String? { nil }

    func loadSyncCursor(transportIdentifier: String) async throws -> SyncCursor { SyncCursor() }

    func saveSyncCursor(_ cursor: SyncCursor, transportIdentifier: String) async throws {}

    func pendingEnvelopes(
        limit: Int,
        maximumBytes: Int,
        policy: SyncPublicationPolicy,
        now: Date
    ) async throws -> [SyncEnvelope] {
        try await pendingEnvelopes(limit: limit, maximumBytes: maximumBytes)
    }

    func publishedConversationIDsByEnvelope() async throws -> [String: String] { [:] }

    func requeueForRepublication(conversationIDs: [String], limit: Int) async throws -> Int { 0 }

    func pendingEnvelopes(
        limit: Int,
        maximumBytes: Int
    ) async throws -> [SyncEnvelope] {
        let candidates = try await pendingEnvelopes(limit: limit)
        return try SyncEnvelopeBatcher.prefix(
            candidates,
            maximumCount: limit,
            maximumBytes: maximumBytes
        )
    }
}

public enum ThreadlineError: LocalizedError, Sendable {
    case unavailable(String)
    case incompatibleProvider(String)
    case invalidPayload(String)
    case database(String)
    case encryption(String)
    case cloud(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let message),
             .incompatibleProvider(let message),
             .invalidPayload(let message),
             .database(let message),
             .encryption(let message),
             .cloud(let message): message
        }
    }
}
