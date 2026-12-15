import Foundation
import GRDB

extension DatabaseManager {
    /// Which row holds the content after an insert. Callers that refresh
    /// history, upload to CloudKit or mark rows synced must use `entry` (the
    /// persisted row), never the entry they passed in: with deduplication on,
    /// the passed-in entry's UUID may never have reached the database.
    public enum InsertOutcome: Equatable, Sendable {
        /// A new row, carrying the passed-in entry's id.
        case inserted(ClipboardEntry)
        /// Folded into an existing row with the same content hash: its
        /// `copyCount` was bumped, its `timestamp` moved to now, and it was
        /// marked pending for upload again so the canonical record carries the
        /// new count. The associated value is that existing row.
        case deduplicated(ClipboardEntry)

        /// The row that actually holds the content.
        public var entry: ClipboardEntry {
            switch self {
            case .inserted(let entry), .deduplicated(let entry): return entry
            }
        }

        public var isNewRow: Bool {
            if case .inserted = self { return true }
            return false
        }
    }

    @discardableResult
    public func insert(_ entry: ClipboardEntry) throws -> InsertOutcome {
        try insert(entry, deduplicate: true)
    }

    /// Inserts an entry, optionally deduplicating by content hash. Returns the
    /// persisted row (see `InsertOutcome`): after a dedup hit the existing
    /// row's UUID is the only one that exists, so history refresh, sync upload
    /// and `markSynced` must all use it (pasta-109: uploading the discarded
    /// UUID created phantom remote records and duplicate history on pull).
    @discardableResult
    public func insert(_ entry: ClipboardEntry, deduplicate: Bool) throws -> InsertOutcome {
        let contentHash = entry.contentHash

        do {
            return try dbWriter.write { db in
                if deduplicate {
                    if let existingID: String = try String.fetchOne(
                        db,
                        // A later capture can have a different iCloud policy for the same content.
                        sql: """
                        SELECT id FROM \(ClipboardEntry.databaseTableName)
                        WHERE contentHash = ? AND cloudSyncAllowed = ? LIMIT 1
                        """,
                        arguments: [contentHash, entry.cloudSyncAllowed]
                    ) {
                        // isSynced = 0: the canonical record's copyCount changed,
                        // so it must be uploaded again.
                        try db.execute(
                            sql: """
                            UPDATE \(ClipboardEntry.databaseTableName)
                            SET copyCount = copyCount + 1, timestamp = ?, isSynced = 0
                            WHERE id = ?
                            """,
                            arguments: [entry.timestamp, existingID]
                        )
                        PastaLogger.database.debug("Updated duplicate entry")
                        guard let existing = try ClipboardEntry.fetchOne(db, key: existingID) else {
                            throw DatabaseError(message: "deduplicated row \(existingID) vanished inside the write transaction")
                        }
                        return .deduplicated(existing)
                    }
                }

                try db.execute(
                    sql: """
                    INSERT INTO \(ClipboardEntry.databaseTableName)
                    (id, content, contentType, rawData, imagePath, timestamp, copyCount, sourceApp, metadata, contentHash, parentEntryId, isPinned, contentTypeMask, isSynced, cloudSyncAllowed, receivedViaTailnet)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        entry.id.uuidString,
                        entry.content,
                        entry.contentType.rawValue,
                        entry.rawData,
                        entry.imagePath,
                        entry.timestamp,
                        entry.copyCount,
                        entry.sourceApp,
                        entry.metadata,
                        contentHash,
                        entry.parentEntryId?.uuidString,
                        entry.isPinned,
                        entry.contentTypeMask,
                        entry.isSynced,
                        entry.cloudSyncAllowed,
                        entry.receivedViaTailnet,
                    ]
                )
                PastaLogger.database.debug("Inserted new entry with type \(entry.contentType.rawValue)")
                return .inserted(entry)
            }
        } catch {
            PastaLogger.logError(error, logger: PastaLogger.database, context: "Failed to insert entry")
            throw error
        }
    }

    /// Outcome of a batched insert.
    public struct BatchInsertResult: Sendable {
        public let inserted: Int
        public let skipped: Int

        public init(inserted: Int, skipped: Int) {
            self.inserted = inserted
            self.skipped = skipped
        }
    }

    /// Rows written per transaction, and IDs per `IN (...)` list. Keeps bound
    /// argument counts well under SQLite's default 999-variable limit while
    /// still amortising transaction (and fsync) overhead across many rows.
    static let batchChunkSize = 500

    /// Inserts many entries using one write transaction per chunk instead of
    /// one transaction (plus one dedup read) per row.
    ///
    /// - Parameter deduplicate: when `true`, entries whose `contentHash`
    ///   already exists are skipped rather than inserted. The lookup happens
    ///   inside the same transaction and uses `idx_clipboard_entries_contentHash`,
    ///   so duplicates *within* the batch are skipped too. This matches the
    ///   importers' previous "check then skip" semantics — unlike
    ///   `insert(_:deduplicate:)`, which bumps `copyCount` on a hash hit.
    @discardableResult
    public func insertBatch(_ entries: [ClipboardEntry], deduplicate: Bool = true) throws -> BatchInsertResult {
        guard !entries.isEmpty else { return BatchInsertResult(inserted: 0, skipped: 0) }

        var inserted = 0
        var skipped = 0

        do {
            for start in stride(from: 0, to: entries.count, by: Self.batchChunkSize) {
                let chunk = entries[start..<min(start + Self.batchChunkSize, entries.count)]

                try dbWriter.write { db in
                    for entry in chunk {
                        let contentHash = entry.contentHash

                        if deduplicate {
                            let existing = try String.fetchOne(
                                db,
                                sql: "SELECT id FROM \(ClipboardEntry.databaseTableName) WHERE contentHash = ? LIMIT 1",
                                arguments: [contentHash]
                            )
                            if existing != nil {
                                skipped += 1
                                continue
                            }
                        }

                        try db.execute(
                            sql: """
                            INSERT INTO \(ClipboardEntry.databaseTableName)
                            (id, content, contentType, rawData, imagePath, timestamp, copyCount, sourceApp, metadata, contentHash, parentEntryId, isPinned, contentTypeMask, isSynced, cloudSyncAllowed, receivedViaTailnet)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            arguments: [
                                entry.id.uuidString,
                                entry.content,
                                entry.contentType.rawValue,
                                entry.rawData,
                                entry.imagePath,
                                entry.timestamp,
                                entry.copyCount,
                                entry.sourceApp,
                                entry.metadata,
                                contentHash,
                                entry.parentEntryId?.uuidString,
                                entry.isPinned,
                                entry.contentTypeMask,
                                entry.isSynced,
                                entry.cloudSyncAllowed,
                                entry.receivedViaTailnet,
                            ]
                        )
                        inserted += 1
                    }
                }
            }
        } catch {
            PastaLogger.logError(error, logger: PastaLogger.database, context: "Failed to insert entry batch")
            throw error
        }

        PastaLogger.database.debug("Batch inserted \(inserted) entries (\(skipped) duplicates skipped)")
        return BatchInsertResult(inserted: inserted, skipped: skipped)
    }

    public func fetchRecent(limit: Int = 50) throws -> [ClipboardEntry] {
        try fetchRecent(contentType: nil, limit: limit)
    }

    /// Newest-first head of the history. Ties on `timestamp` are broken by
    /// rowid so the order agrees with `fetchHistoryPage(after:limit:)`.
    public func fetchRecent(contentType: ContentType?, limit: Int = 50, pinnedOnly: Bool = false) throws -> [ClipboardEntry] {
        try dbWriter.read { db in
            var request = ClipboardEntry
                .order(Column("timestamp").desc, Column.rowID.desc)

            if let contentType {
                request = request.filter(Column("contentType") == contentType.rawValue)
            }
            if pinnedOnly {
                request = request.filter(Column("isPinned") == true)
            }

            return try request
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// Keyset cursor for paging the whole history newest-first without
    /// `OFFSET`. `(timestamp, rowid)` is exactly the key order of
    /// `idx_clipboard_entries_timestamp` (an index on `timestamp` is stored
    /// as `(timestamp, rowid)`), so each page is a single index seek plus
    /// `limit` steps instead of a re-walk of every skipped row.
    public struct HistoryCursor: Sendable, Equatable {
        public let timestamp: Date
        public let rowID: Int64

        public init(timestamp: Date, rowID: Int64) {
            self.timestamp = timestamp
            self.rowID = rowID
        }
    }

    /// One page of history plus the cursor for the page after it (`nil` once
    /// the page came back empty, i.e. the walk is complete).
    public struct HistoryPage: Sendable {
        public let entries: [ClipboardEntry]
        public let nextCursor: HistoryCursor?

        public init(entries: [ClipboardEntry], nextCursor: HistoryCursor?) {
            self.entries = entries
            self.nextCursor = nextCursor
        }
    }

    /// Fetches one page of entries strictly older than `cursor` (newest first,
    /// ties broken by rowid). Pass `nil` for the first page and feed each
    /// page's `nextCursor` back in until it is `nil`.
    ///
    /// Replaces the old `fetchRecent(limit:offset:)` loop, whose `OFFSET n`
    /// made SQLite walk and discard `n` index entries per page (O(n²/pageSize)
    /// over the full library). Stable while rows are inserted mid-walk: new
    /// rows land at the head, above every cursor already issued.
    ///
    /// Content, raw data and metadata larger than `LazyPayload.thresholdBytes`
    /// stay in the database: the entry keeps a content preview and loads the
    /// full value on first access (see `ClipboardEntry.content`), so a
    /// history with multi-megabyte entries no longer holds them all in memory.
    /// Mac thumbnails need inline image bytes only when there is no file.
    public func fetchHistoryPage(after cursor: HistoryCursor?, limit: Int) throws -> HistoryPage {
        guard limit > 0 else { return HistoryPage(entries: [], nextCursor: cursor) }

        let projection = Self.historyProjection
        return try dbWriter.read { db in
            // The row-value comparison compiles to a single index SEARCH; the
            // equivalent `ts < ? OR (ts = ? AND rowid < ?)` degrades to a SCAN.
            let rows: RowCursor
            if let cursor {
                rows = try Row.fetchCursor(
                    db,
                    sql: """
                    SELECT \(projection) FROM \(ClipboardEntry.databaseTableName)
                    WHERE (timestamp, rowid) < (:ts, :rowid)
                    ORDER BY timestamp DESC, rowid DESC
                    LIMIT :limit
                    """,
                    arguments: ["ts": cursor.timestamp, "rowid": cursor.rowID, "limit": limit]
                )
            } else {
                rows = try Row.fetchCursor(
                    db,
                    sql: """
                    SELECT \(projection) FROM \(ClipboardEntry.databaseTableName)
                    ORDER BY timestamp DESC, rowid DESC
                    LIMIT :limit
                    """,
                    arguments: ["limit": limit]
                )
            }

            return try decodeHistory(rows, capacity: limit)
        }
    }

    // Search highlights and iOS detail views need full text. Neither needs
    // to read large BLOBs just to display a list. length(BLOB) is O(1) even
    // on SQLite versions without octet_length(TEXT).
    static let listProjection = makeProjection(deferText: false)
    private static let historyProjection = makeProjection(deferText: supportsOctetLength)

    private static func makeProjection(deferText: Bool) -> String {
        let threshold = LazyPayload.thresholdBytes
        #if os(iOS)
        let deferRaw = "length(rawData) > \(threshold)"
        #else
        let deferRaw = "length(rawData) > \(threshold) AND (imagePath IS NOT NULL OR contentType NOT IN ('image', 'screenshot'))"
        #endif
        let contentBytes = deferText ? "octet_length(content)" : "NULL"
        let metadataBytes = deferText ? "octet_length(metadata)" : "NULL"
        let content = "\(contentBytes) > \(threshold)"
        let metadata = "\(metadataBytes) > \(threshold)"
        return """
        clipboard_entries.rowid,
        CASE WHEN \(content) THEN \(contentBytes) END,
        CASE WHEN \(deferRaw) THEN length(rawData) END,
        CASE WHEN \(metadata) THEN \(metadataBytes) END,
        CASE WHEN \(content) OR imagePath IS NOT NULL THEN contentHash END,
        id, contentType, imagePath, timestamp, copyCount, sourceApp, parentEntryId,
        isSynced, isPinned, contentTypeMask, cloudSyncAllowed, receivedViaTailnet,
        CASE WHEN \(content) THEN substr(content, 1, \(LazyPayload.previewCharacters)) ELSE content END AS content,
        CASE WHEN \(deferRaw) THEN NULL ELSE rawData END AS rawData,
        CASE WHEN \(metadata) THEN NULL ELSE metadata END AS metadata
        """
    }

    // Decode directly from the cursor; copying every Row first more than
    // doubled the time for a 50k walk. Both projections fix indexes 0-5.
    func decodeHistory(_ rows: RowCursor, capacity: Int = 0) throws -> HistoryPage {
        var entries: [ClipboardEntry] = []
        entries.reserveCapacity(min(capacity, 4096))
        var lastRowID: Int64?
        while let row = try rows.next() {
            var entry = try ClipboardEntry(row: row)
            let contentBytes: Int? = row[1]
            let rawDataBytes: Int? = row[2]
            let metadataBytes: Int? = row[3]
            if contentBytes != nil || rawDataBytes != nil || metadataBytes != nil {
                entry.attachLazyPayload(
                    contentByteCount: contentBytes, rawDataByteCount: rawDataBytes,
                    metadataByteCount: metadataBytes, storedContentHash: row[4],
                    reader: dbWriter, rowKey: row[5]
                )
            }
            entries.append(entry)
            lastRowID = row[0]
        }
        let cursor = entries.last.flatMap { last in
            lastRowID.map { HistoryCursor(timestamp: last.timestamp, rowID: $0) }
        }
        return HistoryPage(entries: entries, nextCursor: cursor)
    }

    /// A single snapshot, including for the companion's unlimited history.
    public func fetchHistoryList(contentType: ContentType? = nil, pinnedOnly: Bool = false, limit: Int = -1) throws -> [ClipboardEntry] {
        var sql = "SELECT \(Self.listProjection) FROM clipboard_entries WHERE 1"
        var arguments: StatementArguments = []
        if let contentType {
            sql += " AND contentType = ?"
            arguments += [contentType.rawValue]
        }
        if pinnedOnly { sql += " AND isPinned = 1" }
        sql += " ORDER BY timestamp DESC, rowid DESC LIMIT ?"
        arguments += [limit]
        return try dbWriter.read { db in
            try decodeHistory(Row.fetchCursor(db, sql: sql, arguments: arguments)).entries
        }
    }

    public func fetchHistoryEntry(id: UUID) throws -> ClipboardEntry? {
        try dbWriter.read { db in
            let rows = try Row.fetchCursor(db, sql: "SELECT \(Self.historyProjection) FROM clipboard_entries WHERE id = ?", arguments: [id.uuidString])
            return try decodeHistory(rows).entries.first
        }
    }

    public func countEntries() throws -> Int {
        try dbWriter.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM \(ClipboardEntry.databaseTableName)"
            ) ?? 0
        }
    }

    /// SQLite's `PRAGMA data_version` on this manager's writer connection.
    ///
    /// The value changes only when ANOTHER connection (e.g. a Settings import
    /// or clear that opens its own `DatabaseManager`) commits to the file;
    /// writes made through this manager leave it unchanged. Callers that keep
    /// their in-memory view current for their own writes can compare two
    /// readings to skip reloads when nothing external happened. It must be
    /// read from the writer: each pool reader keeps its own counter.
    public func dataVersion() throws -> Int {
        try dbWriter.writeWithoutTransaction { db in
            try Int.fetchOne(db, sql: "PRAGMA data_version") ?? 0
        }
    }

    public func fetchAll() throws -> [ClipboardEntry] {
        try dbWriter.read { db in
            try ClipboardEntry
                .order(Column("timestamp").desc)
                .fetchAll(db)
        }
    }

    /// Fetches only primary entries (excluding extracted child entries).
    public func fetchPrimaryEntries() throws -> [ClipboardEntry] {
        try dbWriter.read { db in
            try ClipboardEntry
                .filter(Column("parentEntryId") == nil)
                .order(Column("timestamp").desc)
                .fetchAll(db)
        }
    }

    public func fetch(id: UUID) throws -> ClipboardEntry? {
        try dbWriter.read { db in
            try ClipboardEntry
                .filter(Column("id") == id.uuidString)
                .fetchOne(db)
        }
    }

    /// Fetches all extracted entries for a given parent entry.
    public func fetchExtractedEntries(parentId: UUID) throws -> [ClipboardEntry] {
        try dbWriter.read { db in
            try ClipboardEntry
                .filter(Column("parentEntryId") == parentId.uuidString)
                .order(Column("contentType"))
                .fetchAll(db)
        }
    }

    @discardableResult
    public func delete(id: UUID) throws -> Bool {
        try dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM \(ClipboardEntry.databaseTableName) WHERE id = ?",
                arguments: [id.uuidString]
            )
            return db.changesCount > 0
        }
    }

    /// Deletes many entries in a single write transaction (chunked `IN` lists)
    /// instead of one fetch + one delete transaction per ID.
    ///
    /// Like `delete(id:)`, this ignores `isPinned` — the caller decides what to
    /// select.
    ///
    /// - Returns: the number of rows deleted and the image paths of the deleted
    ///   entries, so the caller can clean up the files.
    @discardableResult
    public func delete(ids: [UUID]) throws -> (count: Int, imagePaths: [String]) {
        guard !ids.isEmpty else { return (0, []) }

        return try dbWriter.write { db in
            var deleted = 0
            var imagePaths: [String] = []

            for start in stride(from: 0, to: ids.count, by: Self.batchChunkSize) {
                let chunk = Array(ids[start..<min(start + Self.batchChunkSize, ids.count)])
                let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
                let arguments = StatementArguments(chunk.map { $0.uuidString })

                imagePaths.append(contentsOf: try String.fetchAll(
                    db,
                    sql: """
                    SELECT imagePath FROM \(ClipboardEntry.databaseTableName)
                    WHERE id IN (\(placeholders)) AND imagePath IS NOT NULL
                    """,
                    arguments: arguments
                ))

                try db.execute(
                    sql: "DELETE FROM \(ClipboardEntry.databaseTableName) WHERE id IN (\(placeholders))",
                    arguments: arguments
                )
                deleted += db.changesCount
            }

            return (deleted, imagePaths)
        }
    }

    /// Efficiently checks if an entry with the given content hash exists.
    public func existsWithHash(_ hash: String) throws -> Bool {
        try dbWriter.read { db in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM \(ClipboardEntry.databaseTableName) WHERE contentHash = ? LIMIT 1",
                arguments: [hash]
            )
            return count != nil
        }
    }
}
