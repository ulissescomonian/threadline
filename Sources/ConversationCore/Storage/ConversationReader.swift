import Foundation

/// Serves the interface from its own connection. The write-ahead log lets it
/// read the last committed state while an import or a synchronization keeps
/// the store busy, so opening a conversation never waits for a transaction.
actor ConversationReader {
    private let path: String
    private var connection: SQLiteConnection?

    init(path: String) {
        self.path = path
    }

    func read<T: Sendable>(_ body: @Sendable (SQLiteConnection) throws -> T) throws -> T {
        let connection = try openConnection()
        // Related queries must describe the same moment.
        return try connection.readSnapshot { try body(connection) }
    }

    /// Opened on first use, after the store has migrated the schema.
    private func openConnection() throws -> SQLiteConnection {
        if let connection { return connection }
        let opened = try SQLiteConnection(path: path)
        try opened.execute("PRAGMA query_only = ON")
        try opened.execute("PRAGMA cache_size = -16384")
        try opened.execute("PRAGMA temp_store = MEMORY")
        connection = opened
        return opened
    }
}

/// Read-only queries shared by the reader and the store's own connection.
enum ConversationQueries {
    static func list(
        in database: SQLiteConnection,
        query: String?,
        provider: ProviderKind?,
        favoritesOnly: Bool,
        limit: Int?
    ) throws -> [ConversationSummary] {
        var joins = " LEFT JOIN projects p ON p.id = c.project_id"
        var clauses: [String] = []
        var bindings: [SQLiteValue] = []

        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            joins += """
             JOIN (
               SELECT DISTINCT conversation_id FROM (
                 SELECT conversation_id FROM conversation_fts WHERE conversation_fts MATCH ?
                 UNION ALL
                 SELECT conversation_id FROM conversation_fts_delta WHERE conversation_fts_delta MATCH ?
               )
             ) f ON f.conversation_id = c.id
            """
            let expression = SQLiteConversationStore.ftsExpression(query)
            bindings.append(.text(expression))
            bindings.append(.text(expression))
        }
        if let provider {
            clauses.append("c.provider = ?")
            bindings.append(.text(provider.rawValue))
        }
        if favoritesOnly { clauses.append("c.is_favorite = 1") }

        let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        if let limit { bindings.append(.integer(Int64(max(0, limit)))) }
        let rows = try database.rows(
            SQLiteConversationStore.summarySelect + joins + whereClause + " ORDER BY c.updated_at DESC, c.id ASC"
                + (limit == nil ? "" : " LIMIT ?"),
            bindings: bindings
        )
        return try rows.map(SQLiteConversationStore.decodeSummary)
    }

    static func detail(in database: SQLiteConnection, id: String) throws -> ConversationDetail? {
        let rows = try database.rows(
            SQLiteConversationStore.summarySelect + " LEFT JOIN projects p ON p.id = c.project_id WHERE c.id = ?",
            bindings: [.text(id)]
        )
        guard let row = rows.first else { return nil }
        let summary = try SQLiteConversationStore.decodeSummary(row)

        let eventRows = try database.rows(
            """
            SELECT id, conversation_id, sequence, timestamp, kind, role, text,
                   metadata_json, raw_payload, content_hash, source_device_id
            FROM events WHERE conversation_id = ? ORDER BY sequence ASC, timestamp ASC, id ASC
            """,
            bindings: [.text(id)]
        )
        let events = try eventRows.map(SQLiteConversationStore.decodeEvent)
        let detailRow = try database.rows(
            "SELECT notes, branch_id, parent_branch_id FROM conversations WHERE id = ?",
            bindings: [.text(id)]
        ).first ?? []
        return ConversationDetail(
            summary: summary,
            events: events,
            notes: detailRow[safe: 0]?.string ?? "",
            branchID: detailRow[safe: 1]?.string ?? "main",
            parentBranchID: detailRow[safe: 2]?.string
        )
    }

    static func health(in database: SQLiteConnection) throws -> HealthSnapshot {
        let pendingCount = try database.scalarInt(
            "SELECT COUNT(*) FROM sync_outbox WHERE acknowledged_at IS NULL"
        )
        let pendingBytes = try database.scalarInt(
            "SELECT COALESCE(SUM(length(encrypted_payload)), 0) FROM sync_outbox WHERE acknowledged_at IS NULL"
        )
        let conversationCount = try database.scalarInt("SELECT COUNT(*) FROM conversations")
        let quarantineCount = try database.scalarInt("SELECT COUNT(*) FROM sync_quarantine")
        let codexAvailable = try database.scalarInt(
            "SELECT COUNT(*) FROM conversations WHERE provider = 'codex' LIMIT 1"
        ) > 0
        let claudeAvailable = try database.scalarInt(
            "SELECT COUNT(*) FROM conversations WHERE provider = 'claude' LIMIT 1"
        ) > 0
        let integrity = try integrityResult(in: database)
        var issues: [HealthIssue] = []
        if let integrity, integrity != "ok" {
            issues.append(HealthIssue(
                id: "database-integrity",
                severity: .error,
                title: "Database integrity check failed",
                detail: integrity,
                recoverySuggestion: "Restore the local index from synchronized conversation data."
            ))
        }
        if pendingCount > 10_000 {
            issues.append(HealthIssue(
                id: "large-sync-backlog",
                severity: .warning,
                title: "Large synchronization backlog",
                detail: "\(pendingCount) objects are waiting to be acknowledged.",
                recoverySuggestion: "Check iCloud connectivity and account status."
            ))
        }
        if quarantineCount > 0 {
            issues.append(HealthIssue(
                id: "sync-quarantine",
                severity: .error,
                title: "Some synchronized objects need attention",
                detail: "\(quarantineCount) encrypted object(s) could not be safely applied and were quarantined.",
                recoverySuggestion: "Keep Threadline updated. Quarantined payloads are retried at startup without blocking the rest of the library."
            ))
        }

        return HealthSnapshot(
            lastIngestAt: try date(in: database, key: "last_ingest_at"),
            lastSyncAt: try date(in: database, key: "last_sync_at"),
            pendingObjectCount: Int(pendingCount),
            pendingByteCount: pendingBytes,
            indexedConversationCount: Int(conversationCount),
            codexAvailable: codexAvailable,
            claudeAvailable: claudeAvailable,
            cloudAvailable: false,
            issues: issues
        )
    }

    private static func date(in database: SQLiteConnection, key: String) throws -> Date? {
        try database.rows("SELECT real_value FROM store_metadata WHERE key = ?", bindings: [.text(key)])
            .first?.first?.double.map(Date.init(timeIntervalSince1970:))
    }

    /// Written in the same transaction as the check that produced it.
    private static func integrityResult(in database: SQLiteConnection) throws -> String? {
        try database.rows(
            "SELECT text_value FROM store_metadata WHERE key = ?",
            bindings: [.text(SQLiteConversationStore.integrityCheckResultMetadataKey)]
        ).first?.first?.string
    }
}
