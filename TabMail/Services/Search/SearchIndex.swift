/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

// Core FTS5 + vector database manager.
// Uses GRDB DatabasePool with WAL mode. Shared actor — all calls serialized.

/// A record to be indexed into FTS5.
///
/// 🚨 **THIS RECORD CARRIES TWO DIFFERENT IDS ON PURPOSE.** It used to carry one
/// `headerId` doing two unrelated jobs — keying the FTS row *and* naming the
/// `messageHeader` row whose `headerComplete` / `bodyComplete` flag the indexing
/// pipeline flips afterwards. That worked only because the two were the same
/// string. When the content key moves off the provider id (`ContentKeySpace`),
/// feeding the FTS key to `UPDATE messageHeader … WHERE id IN (…)` matches
/// **nothing**: headers never flip to complete, and the inbox query gates on
/// `headerComplete == true`, so the user's mail never becomes visible. Keep them
/// apart; the types now say which is which.
struct FTSHeaderRecord: Sendable {
    /// The FTS row's own key — written to `message_ids.headerId` and
    /// `message_meta.headerId`. **Never** a `messageHeader.id` predicate.
    let contentKey: ContentKey
    /// The `messageHeader.id` this record was built from. Use this — and only
    /// this — for `WHERE messageHeader.id …`.
    let headerId: String
    let messageId: String
    let subject: String
    let from: String
    let to: String
    let cc: String
    let bcc: String
    let dateMs: Int64
    let folderId: String

    // MARK: - The identity stamp (ADR-IOS-066)
    //
    // Four values that answer ONE question at the upsert: *is the entry already
    // sitting at this content key the SAME message this record describes?* They are
    // EVIDENCE, never a key — `contentKey` alone addresses the row. Reading the RFC
    // 822 Message-ID here is not a return to RFC keying: on `v3` the RFC id is never
    // mutation authority for a durable ACTION (D4 keys those by native provider id),
    // but it remains the strongest available proof of *which message this is*, which
    // is exactly the question a content-store write has to answer.
    //
    // 🚨 **A NULL IDENTITY STAMP MEANS RE-FETCH, NEVER DESTROY.** Every one of these
    // is OPTIONAL and defaults to `nil` — "this producer did not state it" — and a
    // `nil` can only ever make the write MORE conservative (preserve the existing
    // body and embedding, adopt the new header fields). The nil default is therefore
    // fail-SAFE in the direction its only consumer reads it: a dropped injection
    // costs a re-index, never a destroyed body. See
    // `SearchIndex.identityWriteDisposition`.

    /// The message's raw RFC 822 Message-ID, unvalidated —
    /// `MessageIdentity.comparableRfc822Identity` normalizes it at the compare.
    let rfc822MessageId: String?
    /// The mailbox's `UIDVALIDITY` epoch (`Folder.lastKnownUidValidity`) — `nil`
    /// for a provider that does not have one, and for a folder whose epoch is
    /// still unknown (`nil` there means UNKNOWN, never "fresh").
    let uidValidity: Int?
    /// A monotonic marker for the generation this record was read in, ordering two
    /// writers against each other.
    ///
    /// ⚠ NO `v3` PRODUCER SUPPLIES THIS TODAY, by an explicit design decision
    /// recorded on `Folder.uidValidityResetPendingAt`: *"`v2final`'s companion
    /// column `lastUidValidityResetAt` is deliberately NOT ported — its sole purpose
    /// there is to be the monotonic authority sidecar producers compare against, and
    /// v3 has no such producer."* The parameter is carried so the refusal arm exists
    /// and is exercisable the day one does.
    ///
    /// ⚑ ALL-OR-NOTHING PER FOLDER. `resetMarkerOrder` reads a stored marker with no
    /// incoming one as `.incomingOlder` (the reference's semantics, ported
    /// verbatim), so the first producer to start stamping a folder makes every
    /// producer that does NOT stamp that same folder get REFUSED. Whoever wires the
    /// first one must wire them all.
    let resetAtMs: Int64?
    /// Which identity space this provider's content rows draw their key tail from —
    /// bridge in through `AccountProvider.contentKeySpace`. `nil` is "unstated",
    /// which is NOT the same as `.uidAddressed`.
    let contentKeySpace: ContentKeySpace?

    init(contentKey: ContentKey, headerId: String, messageId: String, subject: String,
         from: String, to: String, cc: String = "", bcc: String = "",
         dateMs: Int64, folderId: String = "",
         rfc822MessageId: String? = nil, uidValidity: Int? = nil,
         resetAtMs: Int64? = nil, contentKeySpace: ContentKeySpace? = nil) {
        self.contentKey = contentKey
        self.headerId = headerId
        self.messageId = messageId
        self.subject = subject
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.dateMs = dateMs
        self.folderId = folderId
        self.rfc822MessageId = rfc822MessageId
        self.uidValidity = uidValidity
        self.resetAtMs = resetAtMs
        self.contentKeySpace = contentKeySpace
    }
}

/// A search result from the FTS5 index.
///
/// ⚠ `contentKey` is what the FTS index stores; it is NOT guaranteed to be a
/// `messageHeader.id` once the content key moves. Callers resolving a hit back
/// to a header must go through the header lookup that owns that mapping.
struct FTSSearchResult {
    let contentKey: ContentKey
    let messageId: String
    let snippet: String
    let rank: Double
    let dateMs: Int64
    /// The hit's row in the FTS index when the keyword search found it (`ftsRowid`, global across
    /// shards: `message_ids`, `message_meta` and the shard row share it) and the year shard holding
    /// it; nil for a vector-only hit and a date-range scan, which carry no snippet.
    var ftsRowid: Int64? = nil
    var shardYear: Int? = nil
}

actor SearchIndex {
    static let shared = SearchIndex()

    private var dbPool: DatabasePool?
    private var isInitialized = false

    init() {}

    #if DEBUG
    /// Test seam: the folder this index opens its database in instead of Application Support, and a
    /// receiver for the SQL of every statement its connections run. Both nil outside tests.
    private var directoryForTesting: URL?
    private var statementTraceForTesting: (@Sendable (String) -> Void)?

    init(directoryForTesting: URL, statementTraceForTesting: @escaping @Sendable (String) -> Void) {
        self.directoryForTesting = directoryForTesting
        self.statementTraceForTesting = statementTraceForTesting
    }
    #endif

    /// Close the database pool for nuke operation. Must reinitialize after.
    func closeForNuke() {
        dbPool = nil
        isInitialized = false
        knownYears.removeAll()
    }

    // Year-sharded FTS tables: messages_fts_2020, messages_fts_2021, etc.
    private var knownYears: Set<Int> = []

    // Fixed UTC calendar for consistent year derivation across locales/timezones
    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    private func ftsTableName(year: Int) -> String { "messages_fts_\(year)" }

    private func yearFromDateMs(_ dateMs: Int64) -> Int {
        guard dateMs > 0 else { return 2000 } // dateMs=0 or negative → fallback shard
        let date = Date(timeIntervalSince1970: Double(dateMs) / 1000.0)
        return Self.utcCalendar.component(.year, from: date)
    }

    /// Create a year shard FTS table if it doesn't exist yet.
    /// Schema: 7 columns matching TB (msgId, subject, from_, to_, cc, bcc, body).
    private func ensureShard(year: Int, db: Database) throws {
        guard !knownYears.contains(year) else { return }
        let table = ftsTableName(year: year)
        try db.execute(sql: """
            CREATE VIRTUAL TABLE IF NOT EXISTS \(table) USING fts5(
                msgId, subject, from_, to_, cc, bcc, body,
                tokenize = "\(SearchConfig.ftsTokenize)",
                prefix = '\(SearchConfig.ftsPrefixes)')
            """)
        try? db.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES('automerge', \(SearchConfig.ftsAutomerge))")
        try? db.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES('usermerge', 2)")
        knownYears.insert(year)
    }

    /// Load known year shards from sqlite_master.
    private func loadKnownYears(db: Database) throws {
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'messages\\_fts\\_%' ESCAPE '\\'
            """)
        knownYears = Set(tables.compactMap { name -> Int? in
            guard name.hasPrefix("messages_fts_") else { return nil }
            return Int(name.dropFirst("messages_fts_".count))
        })
    }

    /// Resolve (rowid, shardYear) for a content key in a single query.
    private func resolveRowidAndYear(_ contentKey: ContentKey, db: Database) throws -> (rowid: Int64, year: Int)? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT mi.rowid, meta.shardYear
            FROM message_ids mi
            JOIN message_meta meta ON mi.rowid = meta.rowid
            WHERE mi.headerId = ?
            """, arguments: [contentKey]) else { return nil }
        return (rowid: row["rowid"], year: row["shardYear"])
    }

    // MARK: - Initialization

    /// Ensure the FTS database is initialized. Called lazily on first access.
    /// Safe to call multiple times — no-ops after first successful init.
    /// Non-throwing variant for methods that can't propagate errors.
    private func ensureReady() {
        guard !isInitialized else { return }
        do {
            try initialize()
        } catch {
            BackgroundSyncLogger.logDebug("[SearchIndex] Lazy initialization failed: \(error)")
        }
    }

    func initialize() throws {
        guard !isInitialized else { return }

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        #if DEBUG
        let ftsDir = directoryForTesting ?? appSupport.appendingPathComponent("tabmail_fts", isDirectory: true)
        let statementTrace = statementTraceForTesting
        #else
        let ftsDir = appSupport.appendingPathComponent("tabmail_fts", isDirectory: true)
        #endif
        try FileManager.default.createDirectory(at: ftsDir, withIntermediateDirectories: true)

        let dbPath = ftsDir.appendingPathComponent("fts.db").path
        BackgroundSyncLogger.logDebug("[SearchIndex] Opening FTS database at \(dbPath)")

        var config = Configuration()
        // Reader pool size: 64. Matches main AppDatabase pool — FTS is also
        // read heavily (search, snippet fetch, backfill-folderId walk,
        // bulk index check) and hit priority inversion under foreground
        // load. Raised from GRDB default (5). See AppDatabase.swift.
        config.maximumReaderCount = 64
        // 0xdead10cc defense (ADR-IOS-041). GRDB checks the ACTUAL journal mode
        // (PRAGMA WAL set below), so reads stay available while suspended.
        config.observesSuspensionNotifications = true
        config.prepareDatabase { db in
            #if DEBUG
            if let statementTrace {
                db.trace(options: .statement) { event in statementTrace(event.expandedDescription) }
            }
            #endif
            // Register sqlite-vec vec0 module on this connection (belt-and-suspenders
            // alongside sqlite3_auto_extension — ensures vec0 is available on every
            // GRDB reader/writer connection regardless of auto_extension behavior).
            if let sqliteConn = db.sqliteConnection {
                let rc = tabmail_register_sqlite_vec_on_db(UnsafeMutableRawPointer(sqliteConn))
                if rc != 0 /* SQLITE_OK */ {
                    if DebugModeManager.isLoggingEnabled() {
                        print("[SearchIndex] WARNING: sqlite-vec registration returned \(rc)")
                    }
                }
            }

            // A new file starts on `auto_vacuum = INCREMENTAL` (ADR-IOS-121): before
            // WAL mode, which writes the file's first page. Writer only, new file only.
            try DatabaseVacuum.setIncrementalOnNewFile(db)

            // WAL mode + performance pragmas
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
            try db.execute(sql: "PRAGMA cache_size = \(SearchConfig.cacheSizeKiB)")
            try db.execute(sql: "PRAGMA mmap_size = \(SearchConfig.mmapSizeBytes)")
            try db.execute(sql: "PRAGMA busy_timeout = \(SearchConfig.busyTimeoutMs)")
        }

        dbPool = try DatabasePool(path: dbPath, configuration: config)
        try createSchema()
        try migrateSchema()
        try migrateFTSToShards()
        try dbPool!.read { db in try loadKnownYears(db: db) }
        isInitialized = true

        // No document count here: counting reads one index entry per indexed email, on every open.
        if DebugModeManager.isLoggingEnabled() {
            let shardList = knownYears.sorted().map(String.init).joined(separator: ", ")
            BackgroundSyncLogger.logDebug("[SearchIndex] Initialized, shards: [\(shardList)]")
        }

        // Tokenizer migration: rebuild shards created with an outdated tokenize=
        // string, in the background. Init is NOT blocked — searches keep working
        // against old shards until each one is atomically swapped.
        let stale = (try? dbPool!.read { db in try Self.staleTokenizerYears(db: db) }) ?? []
        if !stale.isEmpty {
            Task { await self.rebuildStaleTokenizerShards() }
        }
    }

    /// QUERY COST (keep this note; QueryCostNoteFenceTests checks it): every query,
    /// index, table or column added here, and every query that reads them, must be as
    /// cheap as the data allows. It must not add a new table or index scan unless no
    /// index or plainer query can avoid it; then state why at the query. Prove a query
    /// or index change on a mail-sized database with the DBProof harness
    /// (TabMailTests/Helpers/DBProofHarness.swift).
    private func createSchema() throws {
        guard let dbPool else { return }
        try dbPool.write { db in
            // Note: FTS5 virtual tables are year-sharded (messages_fts_YYYY).
            // Created dynamically by ensureShard() when indexHeaders() encounters a new year.
            // The old monolithic messages_fts table (if present) is migrated by migrateFTSToShards().

            // Metadata table — rowids match FTS5
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS message_meta (
                    rowid INTEGER PRIMARY KEY,
                    headerId TEXT NOT NULL,
                    dateMs INTEGER NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_headerId ON message_meta(headerId)")

            // Dedup table
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS message_ids (
                    headerId TEXT PRIMARY KEY
                )
                """)

            // Vector search via sqlite-vec KNN (matching TB's messages_vec table)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS messages_vec USING vec0(
                    embedding FLOAT[\(SearchConfig.embeddingDims)] distance_metric=cosine
                )
                """)
        }
    }

    /// Migrate FTS schema for new features (runs after createSchema).
    ///
    /// QUERY COST (keep this note; QueryCostNoteFenceTests checks it): every query,
    /// index, table or column added here, and every query that reads them, must be as
    /// cheap as the data allows. It must not add a new table or index scan unless no
    /// index or plainer query can avoid it; then state why at the query. Prove a query
    /// or index change on a mail-sized database with the DBProof harness
    /// (TabMailTests/Helpers/DBProofHarness.swift).
    private func migrateSchema() throws {
        guard let dbPool else { return }
        try dbPool.write { db in
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(message_meta)")
            let columnNames = Set(columns.map { $0["name"] as String })

            // v1: Add accountId to message_meta for per-account progress tracking
            if !columnNames.contains("accountId") {
                try db.execute(sql: "ALTER TABLE message_meta ADD COLUMN accountId TEXT NOT NULL DEFAULT ''")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_accountId ON message_meta(accountId)")
                let emptyCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta WHERE accountId = ''") ?? 0
                if emptyCount > 0 {
                    try db.execute(sql: """
                        UPDATE message_meta
                        SET accountId = SUBSTR(headerId, 1, INSTR(headerId, ':') - 1)
                        WHERE accountId = ''
                        """)
                    if DebugModeManager.isLoggingEnabled() {
                        print("[SearchIndex] Backfilled accountId for \(emptyCount) message_meta rows")
                    }
                }
            }

            // v2: Add hasBody flag for fast progress queries (avoids expensive FTS JOIN)
            if !columnNames.contains("hasBody") {
                try db.execute(sql: "ALTER TABLE message_meta ADD COLUMN hasBody INTEGER NOT NULL DEFAULT 0")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_accountId_hasBody ON message_meta(accountId, hasBody)")
                // Backfill from old monolithic messages_fts if it exists
                let hasOldFts = try Bool.fetchOne(db, sql: """
                    SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='messages_fts'
                    """) ?? false
                if hasOldFts {
                    try db.execute(sql: """
                        UPDATE message_meta SET hasBody = 1
                        WHERE rowid IN (
                            SELECT meta.rowid FROM message_meta meta
                            JOIN messages_fts fts ON fts.rowid = meta.rowid
                            WHERE fts.body != '' AND fts.body != ' '
                        )
                        """)
                    let backfilled = db.changesCount
                    if backfilled > 0 {
                        if DebugModeManager.isLoggingEnabled() {
                            print("[SearchIndex] Backfilled hasBody for \(backfilled) message_meta rows")
                        }
                    }
                }
            }

            // v4: Migrate message_embeddings BLOB table → messages_vec (sqlite-vec KNN)
            let hasOldEmbeddings = try Bool.fetchOne(db, sql: """
                SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='message_embeddings'
                """) ?? false
            if hasOldEmbeddings {
                let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_embeddings") ?? 0
                if count > 0 {
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO messages_vec (rowid, embedding)
                        SELECT rowid, embedding FROM message_embeddings
                        """)
                    if DebugModeManager.isLoggingEnabled() {
                        print("[SearchIndex] Migrated \(count) embeddings from message_embeddings → messages_vec")
                    }
                }
                try db.execute(sql: "DROP TABLE message_embeddings")
                if DebugModeManager.isLoggingEnabled() {
                    print("[SearchIndex] Dropped legacy message_embeddings table")
                }
            }

            // v5: Migrate FTS shards from 5-column (msgId, subject, from_, to_, body) to
            // 7-column schema (+ cc, bcc) matching TB. FTS5 virtual tables can't be ALTERed,
            // so we must drop and recreate. hasBody reset triggers bulkIndexIfNeeded re-index.
            // NOTE: the LIKE pattern also matches FTS5 SHADOW tables
            // (messages_fts_2026_data/_idx/_config/…), which must never be probed
            // or dropped directly (SQLite: "table … may not be dropped"). Filter
            // to real shards: the suffix after "messages_fts_" must be a year.
            let realShardTables = { (names: [String]) -> [String] in
                names.filter { Int($0.dropFirst("messages_fts_".count)) != nil }
            }
            let hasCcColumn = try { () -> Bool in
                // Check if any existing FTS shard has 7 columns (cc, bcc present)
                let tables = realShardTables(try String.fetchAll(db, sql: """
                    SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'messages\\_fts\\_%' ESCAPE '\\'
                    """))
                guard let firstTable = tables.first else { return true } // no shards yet, skip migration
                let cols = try Row.fetchAll(db, sql: "PRAGMA table_info(\(firstTable))")
                let colNames = Set(cols.map { $0["name"] as String })
                return colNames.contains("cc")
            }()
            if !hasCcColumn {
                // Drop all existing FTS shard tables (they have the old 5-column
                // schema). Shadow tables drop automatically with their parent.
                let shardTables = realShardTables(try String.fetchAll(db, sql: """
                    SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'messages\\_fts\\_%' ESCAPE '\\'
                    """))
                for table in shardTables {
                    try db.execute(sql: "DROP TABLE IF EXISTS \(table)")
                    if DebugModeManager.isLoggingEnabled() {
                        print("[SearchIndex] Dropped old 5-column FTS shard: \(table)")
                    }
                }
                // Full reset: clear dedup + meta tables so indexHeaders re-inserts from scratch.
                // Without this, message_ids still has old rowids → indexHeaders skips (thinks
                // already indexed), and updateBody fails (FTS table gone but meta points to it).
                try db.execute(sql: "DELETE FROM message_ids")
                try db.execute(sql: "DELETE FROM message_meta")
                try? db.execute(sql: "DELETE FROM messages_vec")
                let deletedCount = try Int.fetchOne(db, sql: "SELECT changes()") ?? 0
                if DebugModeManager.isLoggingEnabled() {
                    print("[SearchIndex] Cleared dedup/meta/vec tables — bulkIndexIfNeeded will rebuild from GRDB (\(deletedCount) rows)")
                }
            }

            // v3: Add shardYear for FTS year-table routing
            if !columnNames.contains("shardYear") {
                try db.execute(sql: "ALTER TABLE message_meta ADD COLUMN shardYear INTEGER NOT NULL DEFAULT 0")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_shardYear ON message_meta(shardYear)")
                try db.execute(sql: """
                    UPDATE message_meta
                    SET shardYear = CAST(strftime('%Y', dateMs / 1000, 'unixepoch') AS INTEGER)
                    WHERE shardYear = 0 AND dateMs > 0
                    """)
                let backfilled = db.changesCount
                // Handle dateMs=0 edge case — assign year 2000
                try db.execute(sql: "UPDATE message_meta SET shardYear = 2000 WHERE shardYear = 0")
                if backfilled > 0 {
                    if DebugModeManager.isLoggingEnabled() {
                        print("[SearchIndex] Backfilled shardYear for \(backfilled) message_meta rows")
                    }
                }
            }

            // v6: Add folderId for folder-scoped search filtering
            if !columnNames.contains("folderId") {
                try db.execute(sql: "ALTER TABLE message_meta ADD COLUMN folderId TEXT NOT NULL DEFAULT ''")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_meta_folderId ON message_meta(folderId)")
                if DebugModeManager.isLoggingEnabled() {
                    print("[SearchIndex] Added folderId column to message_meta (backfill via SyncEngineFTS)")
                }
            }

            // v7: Add bodyConfirmedEmpty — server confirmed no body content.
            // Prevents infinite retry: hasBody=0 messages that are genuinely empty
            // won't be re-queued by cleanup/backfill/embedding rebuild.
            if !columnNames.contains("bodyConfirmedEmpty") {
                try db.execute(sql: "ALTER TABLE message_meta ADD COLUMN bodyConfirmedEmpty INTEGER NOT NULL DEFAULT 0")
            }

            // v8: the identity stamp the header upsert classifies against
            // (ADR-IOS-066). PORT of `v2final:SearchIndex.migrateSchema`'s v8 block
            // (`486bafd4b`), verbatim including the NULL-able column types.
            //
            // ⚠ THIS IS NOT A GRDB MIGRATION. It is the FTS database's own
            // re-entrant "add the column if `PRAGMA table_info` does not list it"
            // check, which runs on EVERY launch and is idempotent by construction —
            // it carries none of the frozen-name/frozen-body hazard that makes an
            // applied `AppDatabase` migration immutable. A fresh database is created
            // by `createSchema()` without these columns and immediately runs this,
            // so fresh and upgraded databases converge on the identical
            // `message_meta` column set.
            //
            // 🚨 EXISTING ROWS STAY NULL, AND NULL MEANS UNVERIFIED — NEVER
            // "MISMATCHED". A pre-upgrade row is a message whose identity was simply
            // never recorded; a header refresh must preserve its body and embedding
            // and lazily adopt the incoming tuple. Absence of evidence is never a
            // destructive-write permit. NOT NULL defaults are deliberately absent:
            // a default would manufacture exactly the evidence this must not have.
            let identityColumns: [(String, String)] = [
                ("identityTokenVersion", "INTEGER"),
                ("identityRfc822MessageId", "TEXT"),
                ("identityUidValidity", "INTEGER"),
                ("identityResetAtMs", "INTEGER"),
                ("identityStableProvider", "INTEGER"),
            ]
            for (name, type) in identityColumns where !columnNames.contains(name) {
                try db.execute(
                    sql: "ALTER TABLE message_meta ADD COLUMN \(name) \(type)"
                )
            }
        }
    }

    /// One-time migration: copy data from monolithic messages_fts to per-year shard tables.
    private func migrateFTSToShards() throws {
        guard let dbPool else { return }

        let hasOldTable = try dbPool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='messages_fts'
                """) ?? false
        }
        guard hasOldTable else { return }

        BackgroundSyncLogger.logDebug("[SearchIndex] Migrating monolithic FTS to year-sharded tables...")
        let startTime = Date()

        let years = try dbPool.read { db in
            try Int.fetchAll(db, sql: "SELECT DISTINCT shardYear FROM message_meta WHERE shardYear > 0")
        }

        var totalMigrated = 0
        for year in years {
            // Create shard table
            try dbPool.write { [self] db in try ensureShard(year: year, db: db) }

            let table = ftsTableName(year: year)
            var offset = 0
            let chunkSize = SearchConfig.shardMigrationChunkSize
            while true {
                let currentOffset = offset
                let migrated = try dbPool.write { db -> Int in
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT fts.rowid, fts.msgId, fts.subject, fts.from_, fts.to_, fts.body
                        FROM messages_fts fts
                        JOIN message_meta meta ON fts.rowid = meta.rowid
                        WHERE meta.shardYear = ?
                        ORDER BY fts.rowid
                        LIMIT ? OFFSET ?
                        """, arguments: [year, chunkSize, currentOffset])

                    for row in rows {
                        try db.execute(sql: """
                            INSERT OR REPLACE INTO \(table) (rowid, msgId, subject, from_, to_, cc, bcc, body)
                            VALUES (?, ?, ?, ?, ?, '', '', ?)
                            """, arguments: [
                                row["rowid"] as Int64,
                                row["msgId"] as String,
                                row["subject"] as String,
                                row["from_"] as String,
                                row["to_"] as String,
                                row["body"] as String
                            ])
                    }
                    return rows.count
                }

                offset += migrated
                totalMigrated += migrated
                if totalMigrated % 5000 < chunkSize {
                    BackgroundSyncLogger.logDebug("[SearchIndex] Migration progress: \(totalMigrated) rows (\(year): \(offset))")
                }
                if migrated < chunkSize { break }
            }
            BackgroundSyncLogger.logDebug("[SearchIndex] Year \(year): migrated \(offset) rows")
        }

        // Drop old monolithic table
        try dbPool.write { db in
            try db.execute(sql: "DROP TABLE IF EXISTS messages_fts")
        }

        let elapsed = Date().timeIntervalSince(startTime)
        BackgroundSyncLogger.logDebug("[SearchIndex] Migration complete — \(totalMigrated) rows across \(years.count) years in \(String(format: "%.1f", elapsed))s")
    }

    // MARK: - Tokenizer Migration (one-time shard rebuild)

    /// Year shards created with an outdated `tokenize=` string, detected from the
    /// stored CREATE statement in sqlite_master. Current marker: the old scheme
    /// used `tokenchars '-_.@'` (glued addresses into single tokens); the current
    /// `SearchConfig.ftsTokenize` has no tokenchars. A future tokenizer change
    /// needs its own predicate here (or a switch to PRAGMA user_version).
    private static func staleTokenizerYears(db: Database) throws -> [Int] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT name, sql FROM sqlite_master
            WHERE type='table' AND name LIKE 'messages\\_fts\\_%' ESCAPE '\\'
            """)
        return rows.compactMap { row in
            let name: String = row["name"]
            let sql: String = row["sql"] ?? ""
            guard sql.contains("tokenchars") else { return nil }
            return Int(name.dropFirst("messages_fts_".count))
        }
    }

    /// True while a rebuild loop is in flight — makes concurrent entry points
    /// (post-init Task, BGProcessing window) no-op instead of double-converting.
    private var isRebuildingTokenizerShards = false

    /// Whether any shard still awaits tokenizer conversion. Used by the BG
    /// scheduler to decide if a BGProcessing task should be (re)queued.
    func hasStaleTokenizerShards() async -> Bool {
        ensureReady()
        guard let dbPool else { return false }
        let stale = (try? await dbPool.read { db in try Self.staleTokenizerYears(db: db) }) ?? []
        return !stale.isEmpty
    }

    /// Rebuild every stale-tokenizer shard, newest year first (most-searched mail
    /// converts first). Runs behind the scenes (post-init Task, or background
    /// windows after their sync work); searches keep working against
    /// not-yet-converted shards. Resumable and idempotent: detection is stateless
    /// (sqlite_master) and each shard converts atomically, so a kill or
    /// cancellation mid-migration just leaves the remaining shards for the next
    /// run. Checks Task cancellation between shards so a BG expiration winds
    /// down at the next shard boundary.
    /// - Parameter deadline: stop before STARTING a new shard past this instant
    ///   (short background windows pass a small post-sync budget so the
    ///   migration doesn't hog the window; nil = run until done/cancelled).
    func rebuildStaleTokenizerShards(deadline: Date? = nil) async {
        guard let dbPool else { return }
        guard !isRebuildingTokenizerShards else { return }
        isRebuildingTokenizerShards = true
        defer { isRebuildingTokenizerShards = false }

        let stale = ((try? await dbPool.read { db in try Self.staleTokenizerYears(db: db) }) ?? [])
            .sorted(by: >)
        guard !stale.isEmpty else { return }

        BackgroundSyncLogger.logDebug("[SearchIndex] Tokenizer migration: \(stale.count) shard(s) to rebuild: \(stale)")
        let startTime = Date()

        for year in stale {
            guard self.dbPool != nil else { return } // closed for nuke mid-run
            guard !Task.isCancelled else {
                BackgroundSyncLogger.logDebug("[SearchIndex] Tokenizer migration cancelled — resuming on next run")
                return
            }
            if let deadline, Date() >= deadline {
                BackgroundSyncLogger.logDebug("[SearchIndex] Tokenizer migration window budget reached — resuming later")
                return
            }
            do {
                try await rebuildShardForTokenizer(year: year)
            } catch is CancellationError {
                // BG expiration / push-deadline watchdog cancelled us mid-shard.
                // GRDB aborts the write at the next statement boundary and ROLLS
                // BACK, so the shard stays old and is redone next run — wind down.
                BackgroundSyncLogger.logDebug("[SearchIndex] Tokenizer migration cancelled mid-shard \(year) (rolled back) — resuming on next run")
                return
            } catch {
                BackgroundSyncLogger.logDebug("[SearchIndex] ERROR: tokenizer rebuild failed for shard \(year): \(error)")
            }
        }

        let elapsed = Date().timeIntervalSince(startTime)
        BackgroundSyncLogger.logDebug("[SearchIndex] Tokenizer migration complete in \(String(format: "%.1f", elapsed))s")
    }

    /// Rebuild a single year shard with the current tokenizer. ONE write
    /// transaction: WAL readers (search) see the old shard until commit; writers
    /// queue behind it for the seconds the copy takes. rowids are preserved —
    /// message_meta / messages_vec alignment is untouched. Reads are chunked
    /// (keyset pagination) per the bounded-memory rule.
    private func rebuildShardForTokenizer(year: Int) async throws {
        guard let dbPool else { return }
        let table = ftsTableName(year: year)
        let tmpTable = "\(table)_retok"
        let start = Date()
        let copied = try await dbPool.write { db -> Int in
            try db.execute(sql: "DROP TABLE IF EXISTS \(tmpTable)") // leftover from a crashed run
            try db.execute(sql: """
                CREATE VIRTUAL TABLE \(tmpTable) USING fts5(
                    msgId, subject, from_, to_, cc, bcc, body,
                    tokenize = "\(SearchConfig.ftsTokenize)",
                    prefix = '\(SearchConfig.ftsPrefixes)')
                """)
            var lastRowid: Int64 = -1
            var copied = 0
            while true {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT rowid, msgId, subject, from_, to_, cc, bcc, body
                    FROM \(table) WHERE rowid > ? ORDER BY rowid LIMIT ?
                    """, arguments: [lastRowid, SearchConfig.shardMigrationChunkSize])
                guard !rows.isEmpty else { break }
                for row in rows {
                    try db.execute(sql: """
                        INSERT INTO \(tmpTable)(rowid, msgId, subject, from_, to_, cc, bcc, body)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [
                            row["rowid"] as Int64,
                            row["msgId"] as String,
                            row["subject"] as String,
                            row["from_"] as String,
                            row["to_"] as String,
                            row["cc"] as String,
                            row["bcc"] as String,
                            row["body"] as String
                        ])
                }
                copied += rows.count
                lastRowid = rows.last!["rowid"]
            }
            try db.execute(sql: "DROP TABLE \(table)")
            try db.execute(sql: "ALTER TABLE \(tmpTable) RENAME TO \(table)")
            // Re-apply the write tuning ensureShard sets on creation
            try? db.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES('automerge', \(SearchConfig.ftsAutomerge))")
            try? db.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES('usermerge', 2)")
            return copied
        }
        let elapsed = Date().timeIntervalSince(start)
        BackgroundSyncLogger.logDebug("[SearchIndex] Re-tokenized \(table): \(copied) rows in \(String(format: "%.1f", elapsed))s")
    }

    // MARK: - Test Support (tokenizer migration)

    /// TEST ONLY: seed a year shard created with an arbitrary (legacy) tokenizer,
    /// with one row aligned across message_ids / shard / message_meta exactly the
    /// way indexHeaders writes them. Returns the rowid.
    func testSeedLegacyShard(year: Int, tokenize: String, contentKey: ContentKey, msgId: String,
                             subject: String, from: String, body: String, dateMs: Int64) async throws -> Int64 {
        ensureReady()
        guard let dbPool else { return -1 }
        let table = ftsTableName(year: year)
        let rowid = try await dbPool.write { db -> Int64 in
            try db.execute(sql: "INSERT OR IGNORE INTO message_ids (headerId) VALUES (?)",
                           arguments: [contentKey])
            let rowid = try Int64.fetchOne(db, sql: "SELECT rowid FROM message_ids WHERE headerId = ?",
                                           arguments: [contentKey])!
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS \(table) USING fts5(
                    msgId, subject, from_, to_, cc, bcc, body,
                    tokenize = "\(tokenize)",
                    prefix = '\(SearchConfig.ftsPrefixes)')
                """)
            try db.execute(
                sql: "INSERT INTO \(table) (rowid, msgId, subject, from_, to_, cc, bcc, body) VALUES (?, ?, ?, ?, '', '', '', ?)",
                arguments: [rowid, msgId, subject, from, body]
            )
            let accountId = String(contentKey.rawValue.prefix(while: { $0 != ":" }))
            try db.execute(
                sql: "INSERT OR IGNORE INTO message_meta (rowid, headerId, dateMs, accountId, shardYear, folderId) VALUES (?, ?, ?, ?, ?, '')",
                arguments: [rowid, contentKey, dateMs, accountId, year]
            )
            return rowid
        }
        knownYears.insert(year)
        return rowid
    }

    #if DEBUG
    /// TEST ONLY: the columns the unchanged check of `indexHeaders(_:skippingUnchanged:)`
    /// compares (`HeaderEntryWrite`): the shard row's, then the `message_meta` row's.
    static var unchangedCheckColumnsForTesting: (shard: [String], meta: [String]) {
        let key = ContentKey(rawValue: "account:INBOX:1")
        let record = FTSHeaderRecord(contentKey: key, headerId: key.rawValue, messageId: "1",
                                     subject: "", from: "", to: "", dateMs: 0)
        let write = HeaderEntryWrite(record, year: 2000, body: "")
        return (write.shard.map(\.name), write.meta.map(\.name))
    }
    #endif

    /// TEST ONLY: the stored CREATE statement for a year shard.
    func testShardCreateSQL(year: Int) async throws -> String? {
        guard let dbPool else { return nil }
        let table = ftsTableName(year: year)
        return try await dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name = ?",
                                arguments: [table])
        }
    }

    /// TEST ONLY: message_meta rowid for a content key.
    func testRowidForHeader(_ contentKey: ContentKey) async throws -> Int64? {
        guard let dbPool else { return nil }
        return try await dbPool.read { db in
            try Int64.fetchOne(db, sql: "SELECT rowid FROM message_meta WHERE headerId = ?",
                               arguments: [contentKey])
        }
    }

    /// TEST ONLY: strip a content key's `message_meta`, shard and vector rows while
    /// LEAVING its `message_ids` entry — the exact orphan shape an earlier
    /// partially-failed folder purge leaves behind, and the state
    /// `removeMessagesForFolder`'s H-2 sweep exists to clear. No production API can
    /// produce it (every removal path goes through `deleteEntry`, which drops all
    /// four together), so the invariant has no other way to be exercised.
    func testOrphanContentKey(_ contentKey: ContentKey) throws {
        ensureReady()
        guard let dbPool else { return }
        try dbPool.write { [self] db in
            guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { return }
            try db.execute(sql: "DELETE FROM \(ftsTableName(year: resolved.year)) WHERE rowid = ?",
                           arguments: [resolved.rowid])
            try db.execute(sql: "DELETE FROM message_meta WHERE rowid = ?",
                           arguments: [resolved.rowid])
            try? db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?",
                            arguments: [resolved.rowid])
        }
    }

    /// TEST ONLY: whether `message_ids` still mints this content key, independent of
    /// whether a `message_meta` row backs it. The two questions differ exactly on an
    /// orphan, and `contentKeysMissingFromFTS` only answers the second.
    func testContentKeyIsMinted(_ contentKey: ContentKey) throws -> Bool {
        guard let dbPool else { return false }
        return try dbPool.read { db in
            try Bool.fetchOne(db, sql: "SELECT COUNT(*) > 0 FROM message_ids WHERE headerId = ?",
                              arguments: [contentKey]) ?? false
        }
    }

    /// TEST ONLY: drop a year shard table and forget the year.
    func testDropShard(year: Int) async throws {
        guard let dbPool else { return }
        let table = ftsTableName(year: year)
        try await dbPool.write { db in
            try db.execute(sql: "DROP TABLE IF EXISTS \(table)")
        }
        knownYears.remove(year)
    }

    // MARK: - Document Count

    /// Count FTS documents belonging to a specific account.
    /// Header IDs use format "accountId:folderPath:messageId", so the account's
    /// entries are exactly the `message_ids` keys in `accountHeaderIdRange`.
    func documentCountForAccount(accountId: String) throws -> Int {
        guard let dbPool else { return 0 }
        return try dbPool.read { db in try Self.accountDocumentCount(db, accountId: accountId) }
    }

    /// The read behind `documentCountForAccount`, on a connection to the index's database.
    nonisolated static func accountDocumentCount(_ db: Database, accountId: String) throws -> Int {
        let range = accountHeaderIdRange(accountId: accountId)
        return try Int.fetchOne(
            db,
            sql: accountDocumentCountSQL,
            arguments: [range.lower, range.upper]
        ) ?? 0
    }

    /// Counts one account's `message_ids` entries by a key range on the table's
    /// primary key, so the count reads only that account's index entries. A
    /// `headerId LIKE '<accountId>:%'` prefix cannot use that index (SQLite's
    /// `LIKE` is case-insensitive and the key is BINARY): it read the whole
    /// table, every other account's entries included, after every sync.
    static let accountDocumentCountSQL =
        "SELECT COUNT(*) FROM message_ids WHERE headerId >= ? AND headerId < ?"

    /// The `[lower, upper)` key range, in BINARY order, holding exactly the
    /// header ids of one account (`"<accountId>:<folderPath>:<messageId>"`):
    /// every key that starts with `"<accountId>:"`, and no other. `upper` raises
    /// the prefix's last character, `:` (0x3A), to the next one, `;` (0x3B).
    static func accountHeaderIdRange(accountId: String) -> (lower: String, upper: String) {
        (accountId + ":", accountId + ";")
    }

    /// Remove all FTS entries for a given account (used during account removal).
    /// Header IDs use format "accountId:folderPath:messageId".
    func removeMessagesForAccount(accountId: String) throws {
        ensureReady()
        guard let dbPool else { return }
        let prefix = accountId + ":%"
        try dbPool.write { [self] db in
            // Fetch rowid + shardYear for all messages in this account
            let rows = try Row.fetchAll(db, sql: """
                SELECT mi.rowid, meta.shardYear
                FROM message_ids mi
                JOIN message_meta meta ON mi.rowid = meta.rowid
                WHERE mi.headerId LIKE ?
                """, arguments: [prefix])

            // Group by year for batch FTS deletes
            var rowidsByYear: [Int: [Int64]] = [:]
            for row in rows {
                let rowid: Int64 = row["rowid"]
                let year: Int = row["shardYear"]
                rowidsByYear[year, default: []].append(rowid)
            }

            for (year, rowids) in rowidsByYear {
                let table = ftsTableName(year: year)
                for rowid in rowids {
                    try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowid])
                }
            }

            // Delete from global tables
            for row in rows {
                let rowid: Int64 = row["rowid"]
                try db.execute(sql: "DELETE FROM message_meta WHERE rowid = ?", arguments: [rowid])
                try? db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?", arguments: [rowid])
            }
            if !rows.isEmpty {
                try db.execute(sql: "DELETE FROM message_ids WHERE headerId LIKE ?", arguments: [prefix])
            }
        }
    }

    /// Remove every FTS entry belonging to ONE folder (T4.S6 — the UIDVALIDITY
    /// purge-and-resync reaction's step 4).
    ///
    /// ⚑ A **QUERY** delete, never a captured-id list. The reaction's step 3 has
    /// already deleted the `messageHeader` rows by the time this runs, so a
    /// re-drive after an interrupted attempt would hand a captured list of ZERO
    /// ids and silently leave old-epoch FTS rows behind forever — which is exactly
    /// the state that lets a search hit resolve to a reused UID under the new
    /// epoch. Recomputable from the folder alone, it stays correct on every
    /// re-drive. (`v2final:AccountManagerUidValidityReset.swift` makes the same
    /// point for `BodyAssetStore` — "manifest-QUERY delete (never a captured-id
    /// list, P1b F5)".)
    ///
    /// PORT (`v2final:SearchIndex.removeMessagesForFolder`): `message_meta.folderId`
    /// is the authoritative folder relation. It cannot confuse a colon-bearing
    /// message-id tail with an IMAP child folder, and remains queryable after the
    /// main-database headers have already been deleted.
    func removeMessagesForFolder(accountId: String, folderPath: String) throws {
        ensureReady()
        guard let dbPool else { return }
        let folderId = MessageIdentity.folderId(accountId: accountId, folderPath: folderPath)
        let likePrefix = MessageIdentity.escapedHeaderIdLikePrefix(
            accountId: accountId, folderPath: folderPath) + "%"
        let rawPrefix = MessageIdentity.headerIdPrefix(accountId: accountId, folderPath: folderPath)
        let noDeeperColonSQL = MessageIdentity.headerIdLikeNoDeeperColonSQLFragment(column: "headerId")
        try dbPool.write { [self] db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT mi.rowid, meta.shardYear
                FROM message_ids mi
                JOIN message_meta meta ON mi.rowid = meta.rowid
                WHERE meta.folderId = ?
                """, arguments: [folderId])

            var rowidsByYear: [Int: [Int64]] = [:]
            for row in rows {
                let rowid: Int64 = row["rowid"]
                let year: Int = row["shardYear"]
                rowidsByYear[year, default: []].append(rowid)
            }
            for (year, rowids) in rowidsByYear {
                let table = ftsTableName(year: year)
                for rowid in rowids {
                    try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowid])
                }
            }
            for row in rows {
                let rowid: Int64 = row["rowid"]
                try db.execute(sql: "DELETE FROM message_meta WHERE rowid = ?", arguments: [rowid])
                try? db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?", arguments: [rowid])
                try db.execute(
                    sql: "DELETE FROM message_ids WHERE rowid = ?",
                    arguments: [rowid]
                )
            }

            // H-2 — PORT of the reference's `message_ids` sweep
            // (`v2final:SearchIndex.removeMessagesForFolder`, ADR-IOS-061 item H).
            // `message_ids` carries no `folderId` column, so a pre-existing ORPHAN
            // id — one whose `message_meta` / shard rows are already gone, e.g. from
            // an earlier partially-failed purge — never appears in `rows` above and
            // therefore survives every folder-relation delete. It is NOT inert: a
            // surviving id is a live claim on a content key by a folder that has
            // been purged, so it keeps that key minted for an account/folder pair
            // that no longer holds it and every later census
            // (`documentCountForAccount`, `purgeForAccount`'s prefix delete) counts
            // it. Recomputable from the folder alone ⇒ idempotent on a crash
            // re-drive, exactly like the query above.
            //
            // ⚑ CORRECTED BY T5.2 (ADR-IOS-066), AND THE CORRECTION MATTERS. The
            // original rationale here was that `indexHeaders` is `INSERT OR IGNORE`
            // plus skip-if-unchanged, so a surviving id turned the resync's re-index
            // of that very key into a silent no-op. That half is no longer true:
            // `upsertHeader` finds no `message_meta` row behind the orphan, falls to
            // `insertHeader`, and its `INSERT OR IGNORE` ADOPTS the orphan's rowid,
            // so the message does become searchable again. This sweep is therefore
            // no longer the only thing standing between an orphan and unsearchable
            // mail — but it is still required for the reason restated above, and the
            // assertion that discriminates its presence is
            // `testContentKeyIsMinted(...) == false`, not the re-index count.
            //
            // SUBTRACT — a deliberate NARROWING of the reference, which deletes every
            // prefix match unconditionally. The `NOT EXISTS` term leaves alone any id
            // whose `message_meta` row is still LIVE but records a different folder
            // (a legacy row still awaiting `backfillFolderIdsIfNeeded`, or the window
            // between a `rekeyHeaders` and its `updateFolderIds`). Two folder
            // relations disagreeing is precisely when a purge must fail closed:
            // deleting the id alone would strand a searchable `message_meta` + shard
            // row with no id, and the next index of that key would then mint a SECOND
            // rowid whose stale twin keeps answering searches. A surviving id is a
            // nuisance; a half-deleted entry is a wrong-occupant search hit.
            //
            // Scoped by the composite-key prefix PLUS the no-deeper-colon guard, so a
            // ':'-delimiter IMAP server's nested child (`acct:Drafts:Sub:77`, which
            // shares `acct:Drafts:`) is never swept by its parent's purge; LIKE-escaped
            // because a folder path may legitimately contain `%` or `_`. Never relax
            // either term — see `MessageIdentity.usableRfc822Tail`; the fix for a
            // colon-bearing tail is at the mint.
            try db.execute(
                sql: """
                    DELETE FROM message_ids
                    WHERE headerId LIKE ? ESCAPE '\\'
                      AND \(noDeeperColonSQL)
                      AND NOT EXISTS (
                          SELECT 1 FROM message_meta meta WHERE meta.rowid = message_ids.rowid
                      )
                    """,
                arguments: [likePrefix, rawPrefix]
            )
        }
    }

    // MARK: - Indexing

    /// The identity-tuple shape `message_meta`'s `identity*` columns are written in.
    /// A stored value that is not this is a tuple written by a version whose meaning
    /// is unknown here, and is treated as UNVERIFIED — see decision 1 of
    /// `identityWriteDisposition`.
    private static let identityTokenVersion = 1

    /// The `accountId` an FTS row belongs to, taken from its content key's leading
    /// field (`"<accountId>:<folderPath>:<tail>"`). The same derivation the v1
    /// `accountId` backfill does in SQL, and the one `indexHeaders` has always used.
    private nonisolated static func accountId(of contentKey: ContentKey) -> String {
        String(contentKey.rawValue.prefix(while: { $0 != ":" }))
    }

    /// What one header write did to the entry at its content key.
    private enum HeaderUpsertResult {
        case inserted
        case updated
        /// The entry already held every value the write sets, and the caller asked
        /// to leave such an entry alone (`indexHeaders(_:skippingUnchanged:)`).
        case unchanged
        case refusedOlderGeneration
    }

    /// The columns `upsertHeader` sets on an entry already at its content key, each
    /// with the value it sets. The shard and `message_meta` writes are built from
    /// these two lists, and the unchanged check compares the stored rows with the
    /// same lists, so it checks every column the write sets.
    /// `SearchIndexHeaderSkipTests` fails if the upsert sets any other column.
    private struct HeaderEntryWrite {
        typealias Column = (name: String, value: DatabaseValue)

        /// The shard row's columns, the body included.
        let shard: [Column]
        /// The `message_meta` row's columns.
        let meta: [Column]

        /// What the upsert writes for `record` into the shard of `year`, with `body`
        /// (the stored body it keeps, or the empty body it clears to).
        init(_ record: FTSHeaderRecord, year: Int, body: String) {
            shard = [
                ("msgId", record.messageId.databaseValue),
                ("subject", record.subject.databaseValue),
                ("from_", record.from.databaseValue),
                ("to_", record.to.databaseValue),
                ("cc", record.cc.databaseValue),
                ("bcc", record.bcc.databaseValue),
                ("body", body.databaseValue),
            ]
            meta = [
                ("dateMs", record.dateMs.databaseValue),
                ("accountId", SearchIndex.accountId(of: record.contentKey).databaseValue),
                ("shardYear", year.databaseValue),
                ("folderId", record.folderId.databaseValue),
                ("identityTokenVersion", SearchIndex.identityTokenVersion.databaseValue),
                ("identityRfc822MessageId", record.rfc822MessageId.databaseValue),
                ("identityUidValidity", record.uidValidity.databaseValue),
                ("identityResetAtMs", record.resetAtMs.databaseValue),
                ("identityStableProvider",
                 record.contentKeySpace.map { $0 == .stableProviderId }.databaseValue),
            ]
        }

        /// `name = ?` for each column, comma-separated, for an UPDATE's SET.
        static func assignments(_ columns: [Column]) -> String {
            columns.map { "\($0.name) = ?" }.joined(separator: ", ")
        }

        /// Whether `shardRow` and `metaRow` already hold every value this write sets.
        func isStored(shardRow: Row, metaRow: Row) -> Bool {
            Self.holds(shardRow, shard) && Self.holds(metaRow, meta)
        }

        /// Whether `row` holds each of `columns` exactly as the write would store it.
        /// A column the row lacks counts as different.
        private static func holds(_ row: Row, _ columns: [Column]) -> Bool {
            columns.allSatisfy { column in
                guard row.hasColumn(column.name) else { return false }
                let stored: DatabaseValue = row[column.name]
                return sameStoredValue(stored, column.value)
            }
        }

        /// Equal only when SQLite holds the same value: the same storage class, and
        /// text compared byte for byte. (`DatabaseValue`'s `==` compares text with
        /// Swift's `String` equality, which also treats two Unicode forms of the same
        /// text as equal; skipping on that would keep the stored form where the write
        /// stores the other.)
        private static func sameStoredValue(_ stored: DatabaseValue, _ written: DatabaseValue) -> Bool {
            switch (stored.storage, written.storage) {
            case (.null, .null):
                return true
            case let (.int64(lhs), .int64(rhs)):
                return lhs == rhs
            case let (.double(lhs), .double(rhs)):
                return lhs == rhs
            case let (.string(lhs), .string(rhs)):
                return lhs.utf8.elementsEqual(rhs.utf8)
            case let (.blob(lhs), .blob(rhs)):
                return lhs == rhs
            default:
                return false
            }
        }
    }

    /// What a header write may do to the CONTENT (indexed body + embedding) already
    /// sitting at a content key. The header FIELDS are rewritten either way — that
    /// is the whole point of the upsert; only the expensive-to-rebuild content is
    /// arbitrated here.
    private enum IdentityWriteDisposition {
        case preserveAndAdopt
        case clearAndAdopt
        case refuseOlderGeneration
    }

    /// Ordering of two reset markers.
    ///
    /// PORT of `v2final:MessageIdentity.ResetMarkerOrder` + `resetMarkerOrder`
    /// (`486bafd4b`), RELOCATED into this file: on `v3` the shared
    /// `MessageIdentity` has no such helper and the FTS index is its only would-be
    /// consumer. If a second consumer appears, promote it back to
    /// `Shared/Keys/MessageIdentity.swift` rather than growing a second copy.
    private enum ResetMarkerOrder {
        case same
        case incomingNewer
        case incomingOlder
    }

    /// PORT (`v2final:MessageIdentity.resetMarkerOrder`, `486bafd4b`) — verbatim,
    /// INCLUDING the asymmetry that a stored marker with no incoming one reads as
    /// `.incomingOlder`. See `FTSHeaderRecord.resetAtMs`'s all-or-nothing note.
    private nonisolated static func resetMarkerOrder(
        existingMs: Int64?,
        incomingMs: Int64?
    ) -> ResetMarkerOrder {
        switch (existingMs, incomingMs) {
        case (.none, .none):
            return .same
        case (.none, .some):
            return .incomingNewer
        case (.some, .none):
            return .incomingOlder
        case let (.some(existing), .some(incoming)) where incoming > existing:
            return .incomingNewer
        case let (.some(existing), .some(incoming)) where incoming < existing:
            return .incomingOlder
        default:
            return .same
        }
    }

    /// Batch index message headers into FTS5, keyed by content key.
    /// Returns count of newly inserted documents — an entry that was REFRESHED in
    /// place is not counted, which is the same meaning the previous
    /// `INSERT OR IGNORE` form returned.
    ///
    /// ⚠ Reads `record.contentKey` and never `record.headerId` — the FTS row is
    /// keyed by content. See `FTSHeaderRecord`'s two-id note.
    ///
    /// PORT (`v2final:SearchIndex.indexLiveHeaders` → `upsertLiveHeader`,
    /// `486bafd4b`). This is what closes D-A: the previous form was
    /// `INSERT OR IGNORE` plus an explicit skip-if-present, so a `message_meta`
    /// record left behind by a PREVIOUS occupant of a reused content key could never
    /// be corrected — after a UIDVALIDITY reset, search returned the NEW message
    /// carrying the OLD message's subject and sender, permanently. An existing entry
    /// is now REFRESHED in place instead of ignored.
    ///
    /// SUBTRACT — the reference's entry point re-reads every searchable field and
    /// identity value out of GRDB while holding its writer transaction across the
    /// FTS write, and flips `messageHeader.headerComplete` for what it indexed. None
    /// of that is ported: on `v3` every production producer already builds its
    /// records inside its own GRDB read and owns the `headerComplete` flip, so
    /// re-reading here would duplicate their work, cross a second database's writer
    /// inside this one, and change a signature they all depend on. The identity
    /// tuple travels ON the record instead — see `FTSHeaderRecord`.
    ///
    /// CENSUS as of this change — nine `FTSHeaderRecord(` construction sites across
    /// seven files, enumerated by grepping the TYPE rather than any one call shape:
    /// `SyncEngineFTS` ×2, `NSEDataBridge` ×2, `SyncEngineFullSync`,
    /// `SyncEngineBackfillDeep`, `AccountManagerActions`, `AccountManagerOutbox`,
    /// `DemoModeService`. All nine pass a real `folderId`, which is why the meta
    /// UPDATE below may refresh that column without blanking a correct one.
    ///
    /// `skippingUnchanged`: leave alone an entry that already holds every value the
    /// write would set (`HeaderEntryWrite`), with its body and embedding kept. The
    /// index ends exactly as the write would leave it, without rewriting the entry.
    /// Only the bulk index walk asks for it: it re-indexes every header of an
    /// account, nearly all of them held already (`SyncEngine.bulkIndexWritePage`).
    func indexHeaders(_ records: [FTSHeaderRecord], skippingUnchanged: Bool = false) throws -> Int {
        ensureReady()
        guard let dbPool, !records.isEmpty else { return 0 }

        return try dbPool.write { [self] db in
            var inserted = 0

            // LOOP VARIANT: the number of elements of `records` not yet visited,
            // which strictly decreases by exactly one per iteration and is bounded
            // below by 0. `continue` advances to the next element like any other
            // arm — no arm re-enters an element, and none of the four results can
            // extend the sequence — so the refusal arm cannot hang the loop.
            for record in records {
                switch try upsertHeader(record, skippingUnchanged: skippingUnchanged, db: db) {
                case .inserted:
                    inserted += 1
                case .updated, .unchanged:
                    break
                case .refusedOlderGeneration:
                    continue
                }
            }

            return inserted
        }
    }

    /// Write one header record over whatever occupies its content key, arbitrating
    /// the existing body and embedding through `identityWriteDisposition`.
    ///
    /// PORT (`v2final:SearchIndex.upsertLiveHeader`, `486bafd4b`), keyed by
    /// `ContentKey` rather than the reference's raw `headerId` string.
    ///
    /// Both reads take the whole row (`meta.*`, `*`): the unchanged check compares
    /// every column the write sets, and each row is read by key either way.
    private func upsertHeader(
        _ record: FTSHeaderRecord,
        skippingUnchanged: Bool,
        db: Database
    ) throws -> HeaderUpsertResult {
        guard let mapping = try Row.fetchOne(
            db,
            sql: """
                SELECT mi.rowid, meta.*
                FROM message_ids mi
                JOIN message_meta meta ON meta.rowid = mi.rowid
                WHERE mi.headerId = ?
                """,
            arguments: [record.contentKey]
        ) else {
            try insertHeader(record, db: db)
            return .inserted
        }

        let rowid: Int64 = mapping["rowid"]
        let oldYear: Int = mapping["shardYear"]
        let oldTable = ftsTableName(year: oldYear)
        guard let oldFTS = try Row.fetchOne(
            db,
            sql: "SELECT * FROM \(oldTable) WHERE rowid = ?",
            arguments: [rowid]
        ) else {
            // Dangling mapping — id + meta rows with no shard row behind them.
            // There is no content to arbitrate, so rebuild the entry outright.
            try db.execute(
                sql: "DELETE FROM message_meta WHERE rowid = ?",
                arguments: [rowid]
            )
            try db.execute(
                sql: "DELETE FROM message_ids WHERE headerId = ?",
                arguments: [record.contentKey]
            )
            try? db.execute(
                sql: "DELETE FROM messages_vec WHERE rowid = ?",
                arguments: [rowid]
            )
            try insertHeader(record, db: db)
            return .inserted
        }

        let disposition = identityWriteDisposition(record, stored: mapping)
        let body: String
        switch disposition {
        case .preserveAndAdopt:
            // ⚠ CARRIES THE FULL INDEXED BODY ACROSS, never a prefix of it. The
            // stored copy is what search reads; nothing here shortens it.
            body = oldFTS["body"]
        case .clearAndAdopt:
            body = ""
        case .refuseOlderGeneration:
            return .refusedOlderGeneration
        }

        let newYear = yearFromDateMs(record.dateMs)
        let write = HeaderEntryWrite(record, year: newYear, body: body)
        // Only a kept entry is skipped: clearing also deletes the embedding, which
        // the column lists do not cover. A kept entry's body is the stored body, so
        // only its header columns and its meta row can differ.
        if skippingUnchanged, case .preserveAndAdopt = disposition,
           write.isStored(shardRow: oldFTS, metaRow: mapping) {
            return .unchanged
        }

        if newYear == oldYear {
            try db.execute(
                sql: "UPDATE \(oldTable) SET \(HeaderEntryWrite.assignments(write.shard)) WHERE rowid = ?",
                arguments: StatementArguments(write.shard.map(\.value) + [rowid.databaseValue])
            )
        } else {
            try ensureShard(year: newYear, db: db)
            let newTable = ftsTableName(year: newYear)
            let names = write.shard.map(\.name).joined(separator: ", ")
            let placeholders = Array(repeating: "?", count: write.shard.count).joined(separator: ", ")
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(newTable) (rowid, \(names)) VALUES (?, \(placeholders))",
                arguments: StatementArguments([rowid.databaseValue] + write.shard.map(\.value))
            )
            try db.execute(
                sql: "DELETE FROM \(oldTable) WHERE rowid = ?",
                arguments: [rowid]
            )
        }

        if case .clearAndAdopt = disposition {
            // The embedding describes the body just cleared, so it is now a
            // different message's vector sitting at this rowid. `try?` matches
            // every other `messages_vec` write in this file: the table is absent
            // on a device where the `vec0` module failed to register.
            try? db.execute(
                sql: "DELETE FROM messages_vec WHERE rowid = ?",
                arguments: [rowid]
            )
        }

        try db.execute(
            sql: "UPDATE message_meta SET \(HeaderEntryWrite.assignments(write.meta)) WHERE rowid = ?",
            arguments: StatementArguments(write.meta.map(\.value) + [rowid.databaseValue])
        )
        return .updated
    }

    /// Mint a brand-new FTS entry for a content key nothing occupies yet.
    ///
    /// PORT (`v2final:SearchIndex.insertLiveHeader`, `486bafd4b`). The `OR IGNORE` /
    /// `OR REPLACE` conflict clauses are a deliberate widening of the reference's
    /// bare `INSERT`s: `message_ids` can legitimately still hold an ORPHANED key
    /// whose `message_meta` and shard rows are already gone (the state
    /// `removeMessagesForFolder`'s H-2 sweep exists to clear, and the state the
    /// dangling-mapping branch above creates on purpose). The reference throws
    /// there and aborts the whole batch write; adopting the orphan's rowid indexes
    /// the message instead, which is the outcome that sweep is trying to reach.
    private func insertHeader(_ record: FTSHeaderRecord, db: Database) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO message_ids (headerId) VALUES (?)",
            arguments: [record.contentKey]
        )
        let rowid = try Int64.fetchOne(
            db,
            sql: "SELECT rowid FROM message_ids WHERE headerId = ?",
            arguments: [record.contentKey]
        )!
        let year = yearFromDateMs(record.dateMs)
        try ensureShard(year: year, db: db)
        let table = ftsTableName(year: year)
        // Body empty — filled later via updateBody/updateBodies.
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO \(table)
                    (rowid, msgId, subject, from_, to_, cc, bcc, body)
                VALUES (?, ?, ?, ?, ?, ?, ?, '')
                """,
            arguments: [
                rowid, record.messageId, record.subject, record.from,
                record.to, record.cc, record.bcc,
            ]
        )
        // Flags (bodyComplete, bodyEmptyConfirmed) live in GRDB only.
        let stableProvider: Bool? = record.contentKeySpace.map {
            $0 == .stableProviderId
        }
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO message_meta (
                    rowid, headerId, dateMs, accountId, shardYear, folderId,
                    identityTokenVersion, identityRfc822MessageId,
                    identityUidValidity, identityResetAtMs, identityStableProvider
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                rowid, record.contentKey, record.dateMs,
                Self.accountId(of: record.contentKey), year, record.folderId,
                Self.identityTokenVersion, record.rfc822MessageId,
                record.uidValidity, record.resetAtMs, stableProvider,
            ]
        )
    }

    /// 🚨 **A NULL IDENTITY STAMP MEANS RE-FETCH, NEVER DESTROY.**
    ///
    /// Classifies a header write without turning MISSING evidence into a delete.
    /// Reset markers ORDER two writers (an older one is refused; a newer one may
    /// adopt); body and embedding are cleared ONLY on a POSITIVE identity
    /// disagreement — two values that are both present and differ. Legacy,
    /// unstamped or incomplete tuples are preserved and lazily adopted.
    ///
    /// ⚑ THE REFERENCE ITSELF GOT THIS WRONG, WHICH IS WHY THE RULE IS SPELLED OUT
    /// RATHER THAN LEFT TO THE READER: it guarded this WRITE with a rule meant for
    /// READS and unrecoverably wiped the FTS body of every pre-upgrade row. The
    /// corrected form is what is ported here (`486bafd4b`'s own commit message lists
    /// that regression first). Every arm that returns `.clearAndAdopt` below is
    /// reached only from two non-nil values that disagree; there is no arm where the
    /// ABSENCE of a value clears anything.
    ///
    /// PORT (`v2final:SearchIndex.liveIdentityWriteDisposition`, `486bafd4b`).
    private nonisolated func identityWriteDisposition(
        _ record: FTSHeaderRecord,
        stored: Row
    ) -> IdentityWriteDisposition {
        // DECISION 1 — a tuple this version does not recognise (including the NULL
        // a pre-upgrade row carries) is UNVERIFIED, not mismatched. PRESERVE.
        let version: Int? = stored["identityTokenVersion"]
        guard version == Self.identityTokenVersion else { return .preserveAndAdopt }

        let oldResetAtMs: Int64? = stored["identityResetAtMs"]
        let resetOrder = Self.resetMarkerOrder(
            existingMs: oldResetAtMs,
            incomingMs: record.resetAtMs
        )
        if resetOrder == .incomingOlder {
            return .refuseOlderGeneration
        }

        // DECISION 2 — a NULL stored `identityStableProvider`. PRESERVE.
        let oldStableInt: Int? = stored["identityStableProvider"]
        guard let oldStableInt else { return .preserveAndAdopt }
        let oldStable = oldStableInt == 1
        // NARROWED from the reference, which reads the incoming side as a plain
        // `Bool` and so cannot tell "this provider is uid-addressed" from "this
        // producer did not say". On `v3` the incoming value is optional and unstated
        // at every producer today, so the reference's literal form would clear on
        // MANUFACTURED evidence the moment one producer starts stating it. An
        // unstated incoming value skips this branch entirely and falls through to
        // the RFC/epoch evidence below; it never clears on its own.
        if let newStable = record.contentKeySpace.map({ $0 == .stableProviderId }),
           oldStable || newStable {
            return oldStable == newStable
                ? .preserveAndAdopt
                : .clearAndAdopt
        }

        // DECISION 3 — CLEAR only when BOTH RFC ids are non-nil AND differ.
        let oldRfc = MessageIdentity.comparableRfc822Identity(
            stored["identityRfc822MessageId"] as String?
        )
        let newRfc = MessageIdentity.comparableRfc822Identity(
            record.rfc822MessageId
        )
        if let oldRfc, let newRfc {
            return oldRfc == newRfc
                ? .preserveAndAdopt
                : .clearAndAdopt
        }

        // A reset marker may only CLEAR when the stored side actually has one. The
        // `.incomingNewer` case is produced by `resetMarkerOrder` for BOTH
        // `(.some, .some)` where incoming is newer AND `(.none, .some)` — and that
        // second shape is the ABSENCE of a stored marker, not a disagreement with
        // one. Without the `oldResetAtMs != nil` requirement a stored row carrying
        // NO marker was cleared by an incoming record that merely stated one,
        // emptying the indexed body and deleting the embedding on missing evidence
        // — the exact write ADR-IOS-072's PRESERVE RULE forbids ("a NULL identity
        // stamp means RE-FETCH, NEVER DESTROY — only a positive mismatch clears
        // anything") and the exact claim this function's own doc block above makes
        // ("there is no arm where the ABSENCE of a value clears anything").
        //
        // 🚨 NARROW THE CONSUMER, NOT `resetMarkerOrder`. That mapping is a verbatim
        // port and `(.none, .some) ⇒ .incomingNewer` is CORRECT for the
        // `.incomingOlder` refusal above, which relies on the symmetric
        // `(.some, .none) ⇒ .incomingOlder`. Changing it there would break the
        // refusal arm.
        if resetOrder == .incomingNewer, oldResetAtMs != nil {
            return .clearAndAdopt
        }

        // DECISION 4 — CLEAR only when BOTH epochs are non-nil AND differ.
        let oldEpoch: Int? = stored["identityUidValidity"]
        if let oldEpoch, let newEpoch = record.uidValidity {
            return oldEpoch == newEpoch
                ? .preserveAndAdopt
                : .clearAndAdopt
        }

        // DECISION 5 — the fall-through. No pair of values disagreed, so nothing
        // has been shown to be a different message. PRESERVE.
        return .preserveAndAdopt
    }

    /// Write body text to FTS for a message. Caller sets GRDB flags (bodyComplete, bodyEmptyConfirmed).
    /// Whitespace-only bodies are silently skipped — caller should set bodyEmptyConfirmed in GRDB.
    func updateBody(contentKey: ContentKey, body: String) throws {
        ensureReady()
        guard let dbPool else { return }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        try dbPool.write { [self] db in
            guard let resolved = try resolveRowidAndYear(contentKey, db: db) else {
                if DebugModeManager.isLoggingEnabled() {
                    print("[SearchIndex] updateBody: header \(contentKey.rawValue.prefix(30)) not in FTS yet, deferring")
                }
                return
            }
            let table = ftsTableName(year: resolved.year)
            try db.execute(sql: "UPDATE \(table) SET body = ? WHERE rowid = ?",
                           arguments: [body, resolved.rowid])
        }
    }

    /// One page entry for the orphan-prune cursor walk. A struct (not a
    /// labeled tuple) — tuple arrays crossing the actor boundary trip the
    /// Swift 6 region-isolation checker ("pattern that the region-based
    /// isolation checker does not understand", surfacing as a compile error
    /// in unrelated call sites of this actor).
    struct ContentKeyPageEntry: Sendable {
        let rowid: Int64
        let contentKey: ContentKey
        /// The account the row was indexed under, straight out of
        /// `message_meta.accountId`. Carried BESIDE the key so the orphan sweep's
        /// recovery leg never has to parse the key to find it — see
        /// `MessageContentStore.tail(of:folderId:)` for why parsing is wrong.
        /// Empty when no `message_meta` row exists for this rowid.
        let accountId: String
        /// `"<accountId>:<folderPath>"` from `message_meta.folderId`. Empty for rows
        /// indexed before that column existed (`backfillFolderIdsIfNeeded` fills
        /// those in).
        let folderId: String
    }

    /// Cursor page of entries from message_ids, ordered by rowid — pagination for
    /// the FTS→GRDB orphan prune. OFFSET-free so cost stays O(page) regardless of
    /// position in a large index.
    ///
    /// LEFT JOINs `message_meta` for the `accountId` / `folderId` the row was
    /// indexed under. Both are already-stored facts, so the sweep can resolve a
    /// content key's account and provider message id without splitting the key on
    /// `':'` — a `folderPath` may legitimately contain one.
    func contentKeyPage(afterRowid: Int64, limit: Int) throws -> [ContentKeyPageEntry] {
        guard let dbPool else { return [] }
        return try dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT i.rowid AS rowid, i.headerId AS headerId,
                           COALESCE(m.accountId, '') AS accountId,
                           COALESCE(m.folderId, '') AS folderId
                    FROM message_ids i
                    LEFT JOIN message_meta m ON m.rowid = i.rowid
                    WHERE i.rowid > ? ORDER BY i.rowid LIMIT ?
                    """,
                arguments: [afterRowid, limit]
            ).map {
                ContentKeyPageEntry(
                    rowid: $0["rowid"] as Int64,
                    contentKey: $0["headerId"] as ContentKey,
                    accountId: $0["accountId"] as String,
                    folderId: $0["folderId"] as String
                )
            }
        }
    }

    /// Returns content keys from the input that are NOT in FTS message_meta.
    /// Used by backfill self-heal to find GRDB headers missing from FTS.
    func contentKeysMissingFromFTS(_ contentKeys: [ContentKey]) throws -> [ContentKey] {
        guard let dbPool, !contentKeys.isEmpty else { return [] }
        return try dbPool.read { db in
            var existing = Set<ContentKey>()
            for chunk in contentKeys.chunked(into: 500) {
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                let rows = try Row.fetchAll(db,
                    sql: "SELECT headerId FROM message_meta WHERE headerId IN (\(placeholders))",
                    arguments: StatementArguments(chunk))
                for row in rows {
                    existing.insert(row["headerId"] as ContentKey)
                }
            }
            return contentKeys.filter { !existing.contains($0) }
        }
    }

    /// Batch update body text for multiple messages.
    /// Batch write body text to FTS. Caller sets GRDB flags (bodyComplete, bodyEmptyConfirmed).
    /// Whitespace-only bodies are silently skipped — caller should set bodyEmptyConfirmed in GRDB.
    /// Writes in sub-batches, grouped by year shard to minimize table switching.
    /// Returns the set of CONTENT KEYS that were actually written to FTS. Headers not yet
    /// in the FTS index are skipped — caller must NOT set bodyComplete for those.
    ///
    /// ⚠ The returned set is keyed by CONTENT KEY. A caller that flips
    /// `messageHeader.bodyComplete` for the confirmed subset must map each
    /// confirmed key back to its own `messageHeader.id` — the two are not
    /// interchangeable once the content key moves.
    @discardableResult
    func updateBodies(_ updates: [(contentKey: ContentKey, body: String)]) throws -> Set<ContentKey> {
        ensureReady()
        guard let dbPool, !updates.isEmpty else { return [] }

        // Filter out whitespace-only entries — caller handles GRDB flags
        let realUpdates = updates.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !realUpdates.isEmpty else { return [] }

        var writtenIds = Set<ContentKey>()
        let chunkSize = SyncConfig.ftsWriteBatchSize
        for chunkStart in stride(from: 0, to: realUpdates.count, by: chunkSize) {
            let chunk = realUpdates[chunkStart..<min(chunkStart + chunkSize, realUpdates.count)]
            let chunkWritten: [ContentKey] = try dbPool.write { [self] db in
                var updatesByYear: [Int: [(rowid: Int64, body: String, contentKey: ContentKey)]] = [:]
                for (contentKey, body) in chunk {
                    guard let resolved = try resolveRowidAndYear(contentKey, db: db) else {
                        if DebugModeManager.isLoggingEnabled() {
                            print("[SearchIndex] updateBodies: header \(contentKey.rawValue.prefix(30)) not in FTS yet, deferring")
                        }
                        continue
                    }
                    updatesByYear[resolved.year, default: []].append((rowid: resolved.rowid, body: body, contentKey: contentKey))
                }

                var written: [ContentKey] = []
                for (year, yearUpdates) in updatesByYear {
                    let table = ftsTableName(year: year)
                    for (rowid, body, contentKey) in yearUpdates {
                        try db.execute(sql: "UPDATE \(table) SET body = ? WHERE rowid = ?",
                                       arguments: [body, rowid])
                        written.append(contentKey)
                    }
                }
                return written
            }
            writtenIds.formUnion(chunkWritten)
        }
        return writtenIds
    }

    /// Clear body text from FTS for a batch of messages. Caller resets GRDB bodyComplete.
    func clearBodies(contentKeys: [ContentKey]) throws {
        ensureReady()
        guard let dbPool, !contentKeys.isEmpty else { return }
        try dbPool.write { [self] db in
            for contentKey in contentKeys {
                guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { continue }
                let table = ftsTableName(year: resolved.year)
                try db.execute(sql: "UPDATE \(table) SET body = '' WHERE rowid = ?",
                               arguments: [resolved.rowid])
            }
        }
    }

    /// Store an embedding vector for a message in the sqlite-vec KNN table.
    func storeEmbedding(contentKey: ContentKey, embedding: [Float]) throws {
        ensureReady()
        guard let dbPool else { return }
        try dbPool.write { db in
            // Graceful no-op if vec table doesn't exist (vec0 module unavailable)
            let vecTableExists = try Bool.fetchOne(db, sql: """
                SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='messages_vec'
                """) ?? false
            guard vecTableExists else { return }

            guard let rowid = try Int64.fetchOne(
                db,
                sql: "SELECT rowid FROM message_ids WHERE headerId = ?",
                arguments: [contentKey]
            ) else { return }

            let blob = embedding.withUnsafeBytes { Data($0) }
            // vec0 doesn't support INSERT OR REPLACE — delete first, then insert
            try db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?", arguments: [rowid])
            try db.execute(
                sql: "INSERT INTO messages_vec (rowid, embedding) VALUES (?, ?)",
                arguments: [rowid, blob]
            )
        }
    }

    /// Bulk store embeddings in a single FTS write transaction.
    /// Throws when the index cannot be opened: the caller marks the emails as done after this.
    func storeEmbeddings(_ items: [(contentKey: ContentKey, embedding: [Float])]) throws {
        try initialize()
        guard let dbPool, !items.isEmpty else { return }
        try dbPool.write { db in
            let vecTableExists = try Bool.fetchOne(db, sql: """
                SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='messages_vec'
                """) ?? false
            guard vecTableExists else { return }

            for (contentKey, embedding) in items {
                guard let rowid = try Int64.fetchOne(
                    db,
                    sql: "SELECT rowid FROM message_ids WHERE headerId = ?",
                    arguments: [contentKey]
                ) else { continue }

                let blob = embedding.withUnsafeBytes { Data($0) }
                try db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?", arguments: [rowid])
                try db.execute(
                    sql: "INSERT INTO messages_vec (rowid, embedding) VALUES (?, ?)",
                    arguments: [rowid, blob]
                )
            }
        }
    }

    /// Remove messages from all FTS tables (for pruning/account deletion).
    func removeMessages(contentKeys: [ContentKey]) throws {
        ensureReady()
        guard let dbPool, !contentKeys.isEmpty else { return }
        try dbPool.write { [self] db in
            for contentKey in contentKeys {
                guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { continue }
                try deleteEntry(contentKey: contentKey, rowid: resolved.rowid, year: resolved.year, db: db)
            }
        }
    }

    /// Delete one message's full FTS footprint (FTS row + meta + embedding +
    /// id mapping). The single source of truth for removal — used by
    /// `removeMessages` and `rekeyHeaders`' collision branch so the statement
    /// set can't drift between them.
    private func deleteEntry(contentKey: ContentKey, rowid: Int64, year: Int, db: Database) throws {
        let table = ftsTableName(year: year)
        try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowid])
        try db.execute(sql: "DELETE FROM message_meta WHERE rowid = ?", arguments: [rowid])
        try? db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?", arguments: [rowid])
        try db.execute(sql: "DELETE FROM message_ids WHERE headerId = ?", arguments: [contentKey])
    }

    /// Re-key FTS entries to a new header id IN PLACE — the FTS rowid (and
    /// with it the indexed body text and the messages_vec embedding) stays;
    /// only the id mapping moves. Used when sync re-keys a messageHeader PK:
    /// UID remap after IMAP moves, and optimistic-move remnant
    /// canonicalization. `newMessageId` optionally refreshes the FTS msgId
    /// column (UID remaps change the provider message id).
    ///
    /// If the new key already exists in FTS (e.g. a leftover orphan or a
    /// concurrent header-only index), KEEP THE RICHER ENTRY: body presence, then
    /// vector presence, then body length. Two rows must never share a content key
    /// (`message_ids.headerId` is the primary key), so exactly one of the pair is
    /// deleted — but which one is a content question, not an ordering accident.
    /// Dropping the old entry unconditionally discards a fully indexed body and its
    /// embedding merely because a skeletal new-key header landed first, and neither
    /// is recoverable without a full re-fetch of the message.
    /// PORT: `v2final:SearchIndex.rekeyHeaders` + `entryRichness` + `isRicher`
    /// (`a75196398`).
    func rekeyHeaders(_ rekeys: [(oldKey: ContentKey, newKey: ContentKey, newMessageId: String?)]) throws {
        ensureReady()
        guard let dbPool, !rekeys.isEmpty else { return }
        try dbPool.write { [self] db in
            for rekey in rekeys {
                // A self-rekey is already converged. Treat it as an explicit no-op:
                // collision handling would otherwise compare the row with ITSELF,
                // find neither side richer, and delete the entry's FTS body,
                // metadata and embedding outright.
                guard rekey.oldKey != rekey.newKey else { continue }
                guard let resolved = try resolveRowidAndYear(rekey.oldKey, db: db) else { continue }
                let table = ftsTableName(year: resolved.year)
                let newExists = try Bool.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) > 0 FROM message_ids WHERE headerId = ?",
                    arguments: [rekey.newKey]
                ) ?? false
                if newExists {
                    // An id with no `message_meta` row cannot be compared or moved
                    // onto; leave both entries untouched rather than guess.
                    guard let newResolved = try resolveRowidAndYear(rekey.newKey, db: db) else {
                        continue
                    }
                    let oldRichness = try entryRichness(
                        rowid: resolved.rowid, year: resolved.year, db: db)
                    let newRichness = try entryRichness(
                        rowid: newResolved.rowid, year: newResolved.year, db: db)
                    if Self.isRicher(oldRichness, than: newRichness) {
                        if DebugModeManager.isLoggingEnabled() {
                            print("[SearchIndex] rekeyHeaders: preserving richer old entry \(rekey.oldKey.rawValue.prefix(40)) over skeletal \(rekey.newKey.rawValue.prefix(40))")
                        }
                        try deleteEntry(contentKey: rekey.newKey, rowid: newResolved.rowid,
                                        year: newResolved.year, db: db)
                    } else {
                        if DebugModeManager.isLoggingEnabled() {
                            print("[SearchIndex] rekeyHeaders: \(rekey.newKey.rawValue.prefix(40)) already indexed — removing old entry \(rekey.oldKey.rawValue.prefix(40))")
                        }
                        try deleteEntry(contentKey: rekey.oldKey, rowid: resolved.rowid,
                                        year: resolved.year, db: db)
                        continue
                    }
                }
                try db.execute(sql: "UPDATE message_ids SET headerId = ? WHERE headerId = ?",
                               arguments: [rekey.newKey, rekey.oldKey])
                try db.execute(sql: "UPDATE message_meta SET headerId = ? WHERE rowid = ?",
                               arguments: [rekey.newKey, resolved.rowid])
                if let newMessageId = rekey.newMessageId {
                    try db.execute(sql: "UPDATE \(table) SET msgId = ? WHERE rowid = ?",
                                   arguments: [newMessageId, resolved.rowid])
                }
            }
        }
    }

    /// How much indexed CONTENT an FTS entry carries, for the `rekeyHeaders`
    /// collision compare. Ordered by what a re-fetch costs to rebuild: the indexed
    /// body first, then the embedding, then how much body there is.
    ///
    /// PORT (`v2final:SearchIndex.entryRichness`). The reference probes
    /// `sqlite_master` for `messages_vec` because it ships test seams that DROP the
    /// table (`testDropVectorTable` / `testRecreateVectorTable`); v3 has neither, but
    /// keeps the same probe at `storeEmbedding` / `storeEmbeddings` /
    /// `purgeForAccount` for the device where the `vec0` module fails to register, so
    /// the probe is carried here for the same reason rather than the reference's.
    private func entryRichness(
        rowid: Int64,
        year: Int,
        db: Database
    ) throws -> (hasBody: Bool, hasVector: Bool, bodyLength: Int) {
        let table = ftsTableName(year: year)
        let body = try String.fetchOne(
            db,
            sql: "SELECT body FROM \(table) WHERE rowid = ?",
            arguments: [rowid]
        ) ?? ""
        // A lone " " is this index's empty-body SENTINEL, not content — the same
        // reading `rawFTSBody` and `contentKeysWithFTSBody` already apply.
        let hasBody = !body.isEmpty && body != " "
        let vectorTableExists = try Bool.fetchOne(
            db,
            sql: "SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='messages_vec'"
        ) ?? false
        let hasVector: Bool
        if vectorTableExists {
            hasVector = (try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM messages_vec WHERE rowid = ?",
                arguments: [rowid]
            ) ?? 0) > 0
        } else {
            hasVector = false
        }
        // ⚠ MEASURES, never truncates. `body` is the FULL indexed text; only its
        // LENGTH is used, and nothing here writes back to any store.
        return (hasBody, hasVector, body.count)
    }

    /// PORT (`v2final:SearchIndex.isRicher`). Strict — equal richness is NOT
    /// "richer", so a tie keeps the pre-existing new-key entry and the old one is
    /// dropped, exactly as before this compare existed.
    private nonisolated static func isRicher(
        _ lhs: (hasBody: Bool, hasVector: Bool, bodyLength: Int),
        than rhs: (hasBody: Bool, hasVector: Bool, bodyLength: Int)
    ) -> Bool {
        if lhs.hasBody != rhs.hasBody { return lhs.hasBody }
        if lhs.hasVector != rhs.hasVector { return lhs.hasVector }
        return lhs.bodyLength > rhs.bodyLength
    }

    // MARK: - Folder ID Updates

    /// Batch-update folderId for messages (used by backfill and move sync).
    func updateFolderIds(contentKeys: [ContentKey], newFolderId: String) throws {
        ensureReady()
        guard let dbPool, !contentKeys.isEmpty else { return }
        try dbPool.write { [self] db in
            for contentKey in contentKeys {
                guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { continue }
                try db.execute(sql: "UPDATE message_meta SET folderId = ? WHERE rowid = ?",
                               arguments: [newFolderId, resolved.rowid])
            }
        }
    }

    /// Return content keys where folderId is empty (for backfill).
    ///
    /// ⚠️ UNCURSORED — no `ORDER BY`, no `OFFSET`. The caller only ever advances by
    /// SHRINKING the `folderId = ''` set, so it must measure that set with
    /// `emptyFolderIdCount()` rather than assume anything about which rows this
    /// returns or in what order.
    func contentKeysWithEmptyFolderId(limit: Int) throws -> [ContentKey] {
        guard let dbPool else { return [] }
        return try dbPool.read { db in
            try ContentKey.fetchAll(db,
                sql: "SELECT headerId FROM message_meta WHERE folderId = '' LIMIT ?",
                arguments: [limit])
        }
    }

    /// How many entries still have an empty folderId — the backfill sweep's loop
    /// variant. Served by `idx_meta_folderId`, so it is an index range scan over
    /// exactly the rows still awaiting a backfill, not a table scan.
    func emptyFolderIdCount() throws -> Int {
        guard let dbPool else { return 0 }
        return try dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_meta WHERE folderId = ''") ?? 0
        }
    }

    // MARK: - Keyword-Only Search

    /// Year shards sorted newest-first. Used by SearchView for progressive search.
    var sortedShardYears: [Int] { knownYears.sorted(by: >) }

    /// SQL predicate scoping search results by account per demo state
    /// (ADR-IOS-038): demo mode searches ONLY the demo account's rows; normal
    /// mode never sees them. `qualifier` is the table alias prefix (e.g.
    /// "meta." or "" for unaliased message_meta). Uses the indexed
    /// message_meta.accountId column. Static + pure for tests.
    nonisolated static func demoAccountScopeSQL(demoActive: Bool, qualifier: String) -> String {
        demoActive
            ? "\(qualifier)accountId = '\(DemoSeed.demoAccountId)'"
            : "\(qualifier)accountId != '\(DemoSeed.demoAccountId)'"
    }

    /// FTS5-only search across all year shards using a single UNION ALL query, newest first (equal dates
    /// by rowid) for the inbox search screen's typing path. It runs at every key, so it computes no match
    /// score (tabmail-ios#280): every result's `rank` is 0. On purpose not native's `search_fts_only`,
    /// which orders by the search's sort (tabmail-ios#265).
    func keywordSearch(query: String, fromDateMs: Int64? = nil, toDateMs: Int64? = nil,
                       limit: Int = SearchConfig.searchDefaultLimit,
                       folderIds: [String]? = nil) throws -> [FTSSearchResult] {
        ensureReady()
        guard dbPool != nil else { return [] }
        if let ids = folderIds, ids.isEmpty { return [] }

        let ftsQuery = SearchQueryParser.buildFTSMatch(query)
        guard !ftsQuery.isEmpty else { return [] }

        return try searchFTSOnly(ftsQuery: ftsQuery, fromDateMs: fromDateMs, toDateMs: toDateMs, limit: limit,
                                 folderIds: folderIds, sort: .dateDesc, scored: false)
    }

    // MARK: - Hybrid Search

    /// Full hybrid search: FTS5 keyword + vector similarity, merged, in `sort` order before the limit.
    /// Matching TB's search() in db.rs — includes date filtering, UNION ALL,
    /// proper FTS-only fallback, and column-scope filter-first.
    func search(query: String, fromDateMs: Int64? = nil, toDateMs: Int64? = nil,
                limit: Int = SearchConfig.searchDefaultLimit,
                folderIds: [String]? = nil, sort: SearchSort) throws -> [FTSSearchResult] {
        guard dbPool != nil else { return [] }
        if let ids = folderIds, ids.isEmpty { return [] }

        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }

        let ftsQuery = SearchQueryParser.buildFTSMatch(query)
        // Debug-gated: `query` is the user's own typed search text and `ftsQuery`
        // is derived from it, so this line echoes user content on every search.
        // `shardList` is inside the gate because it feeds nothing else.
        if DebugModeManager.isLoggingEnabled() {
            let shardList = knownYears.sorted().map(String.init).joined(separator: ", ")
            BackgroundSyncLogger.logDebug("[SearchIndex] search: raw len=\(query.count) fts len=\(ftsQuery.count) limit=\(limit) shards=[\(shardList)]")
        }

        // When query parses to empty FTS (e.g., "*") but dates are provided,
        // fall back to date-range scan (list all emails in the period)
        if ftsQuery.isEmpty && (fromDateMs != nil || toDateMs != nil) {
            return try scanByDateRange(fromDateMs: fromDateMs, toDateMs: toDateMs, limit: limit, folderIds: folderIds, sort: sort)
        }
        // When query parses to empty FTS and no dates, nothing to search
        if ftsQuery.isEmpty {
            return []
        }

        // Only fields (`from:a@example.com`): nothing for the vector leg to mean, so the answer is by
        // keyword over every match, in sort order. A field names which messages, not how well they
        // match: its matches' keyword scores (each year shard's statistics, the field's length, how often
        // the value is in it) are no measure of relevance, so for relevance they are tied: newest first,
        // and "the latest from X" is exact under the default sort. Mirrors tabmail-native-fts #46.
        if Self.queryIsFieldOnly(ftsQuery) {
            return try searchFTSOnly(ftsQuery: ftsQuery, fromDateMs: fromDateMs, toDateMs: toDateMs, limit: limit,
                                     folderIds: folderIds, sort: sort == .relevance ? .dateDesc : sort)
        }

        // By keyword without the model, and for a query that excludes a sender or a word: the vector leg
        // would return the nearest by meaning, the excluded mail among them (tabmail-ios#301, as
        // tabmail-native-fts #21, ADR-NF-019).
        guard let embeddingService = EmbeddingService.shared, !Self.queryExcludes(ftsQuery) else {
            return try searchFTSOnly(ftsQuery: ftsQuery, fromDateMs: fromDateMs, toDateMs: toDateMs, limit: limit,
                                     folderIds: folderIds, sort: sort)
        }

        return try hybridSearch(ftsQuery: ftsQuery, queryEmbedding: try embeddingService.embed(query),
                                fromDateMs: fromDateMs, toDateMs: toDateMs, limit: limit, folderIds: folderIds, sort: sort)
    }

    /// The hybrid part of `search`, given the query's embedding. Call it through `search`, which
    /// answers an empty folder list, an empty FTS query and a query of only fields before reaching it.
    func hybridSearch(ftsQuery: String, queryEmbedding: [Float], fromDateMs: Int64?, toDateMs: Int64?,
                      limit: Int, folderIds: [String]?, sort: SearchSort) throws -> [FTSSearchResult] {
        guard let dbPool else { return [] }

        // --- Column-scope filter-first: the vector search looks only among the field's rowids ---
        let eligibleRowids: Set<Int64>?
        let filterQuery = Self.extractColumnScopeFilter(ftsQuery)
        if !filterQuery.isEmpty {
            eligibleRowids = try fetchEligibleRowids(filterQuery: filterQuery, db: dbPool)
        } else {
            eligibleRowids = nil
        }

        // Relevance reads one pool of the best candidates of each leg. A date sort walks the dates in
        // windows, so its answer is exact however many messages match (tabmail-ios#294, native-fts #47).
        let found: HybridFound?
        switch sort {
        case .relevance:
            found = try relevanceCandidates(ftsQuery: ftsQuery, queryEmbedding: queryEmbedding, fromDateMs: fromDateMs,
                                            toDateMs: toDateMs, limit: limit, folderIds: folderIds, eligible: eligibleRowids)
        case .dateDesc, .dateAsc:
            found = try dateWindowCandidates(ftsQuery: ftsQuery, queryEmbedding: queryEmbedding, fromDateMs: fromDateMs,
                                             toDateMs: toDateMs, limit: limit, folderIds: folderIds, eligible: eligibleRowids,
                                             sort: sort)
        }

        // Fall back to FTS-only when no vector lies within the dates and the field (or the vec table
        // is empty, e.g. during embedding rebuild). It orders every keyword match, where the merge
        // would order only the keyword leg's candidates.
        guard let found else {
            BackgroundSyncLogger.logDebug("[SearchIndex] No vector candidates (vec table may be empty), falling back to FTS-only search")
            return try searchFTSOnly(ftsQuery: ftsQuery, fromDateMs: fromDateMs, toDateMs: toDateMs, limit: limit,
                                     folderIds: folderIds, sort: sort)
        }
        let ftsCandidates = found.keyword
        let merged = found.merged
        let vectorCount = found.vectorCount

        // --- Assemble results ---
        var ftsMap = [Int64: (contentKey: ContentKey, messageId: String, snippet: String, dateMs: Int64, year: Int)]()
        for c in ftsCandidates {
            ftsMap[c.rowid] = (c.contentKey, c.messageId, c.snippet, c.dateMs, c.shardYear)
        }

        var results = [FTSSearchResult]()
        for hr in merged {
            if let fts = ftsMap[hr.rowid] {
                // FTS result — has snippet
                results.append(FTSSearchResult(
                    contentKey: fts.contentKey, messageId: fts.messageId,
                    snippet: fts.snippet, rank: -hr.finalScore, dateMs: fts.dateMs,
                    ftsRowid: hr.rowid, shardYear: fts.year
                ))
            } else {
                // Vector-only result — fetch metadata (the KNN leg already kept
                // only rows within the dates and the demo scope).
                if let meta = try fetchMeta(rowid: hr.rowid) {
                    results.append(FTSSearchResult(
                        contentKey: meta.contentKey, messageId: meta.messageId,
                        snippet: "", rank: -hr.finalScore, dateMs: meta.dateMs
                    ))
                }
            }
        }

        if DebugModeManager.isLoggingEnabled() {
            let filterInfo = eligibleRowids != nil ? ", filtered to \(eligibleRowids!.count) eligible" : ""
            BackgroundSyncLogger.logDebug("[SearchIndex] Hybrid search: \(results.count) results (FTS: \(ftsCandidates.count), Vec: \(vectorCount)\(filterInfo))")
        }
        return results
    }

    /// A hybrid search's merged matches in sort order (at most its limit), the keyword candidates they
    /// may come from, and how many vector candidates were read.
    private struct HybridFound {
        var merged: [HybridResult] = []
        var keyword: [FTSCandidate] = []
        var vectorCount = 0
    }

    /// A relevance search's candidates: the best `limit` x `candidateMultiplier` of each leg, merged.
    /// `nil` when no vector is within the dates and the field: the caller answers by keyword.
    private func relevanceCandidates(ftsQuery: String, queryEmbedding: [Float], fromDateMs: Int64?, toDateMs: Int64?,
                                     limit: Int, folderIds: [String]?, eligible: Set<Int64>?) throws -> HybridFound? {
        guard let dbPool else { return nil }
        let candidateLimit = limit * SearchConfig.candidateMultiplier

        // --- FTS5 candidates (UNION ALL across all year shards) ---
        let ftsCandidates = try searchFTSCandidates(
            ftsQuery: ftsQuery, fromDateMs: fromDateMs, toDateMs: toDateMs, limit: candidateLimit, folderIds: folderIds,
            sort: .relevance, demoActive: DemoModeStore.isDemoActive)

        // --- Vector candidates via sqlite-vec KNN, within the dates and the field ---
        let vectorCandidates = searchVecCandidates(queryEmbedding: queryEmbedding, limit: candidateLimit,
                                                   fromDateMs: fromDateMs, toDateMs: toDateMs, eligible: eligible,
                                                   demoActive: DemoModeStore.isDemoActive)
        if vectorCandidates.isEmpty { return nil }

        // --- Merge ---
        var dates = Dictionary(ftsCandidates.map { ($0.rowid, $0.dateMs) }, uniquingKeysWith: { first, _ in first })
        let vectorOnly = vectorCandidates.map(\.0).filter { dates[$0] == nil }
        dates.merge(try dbPool.read { db in try Self.fetchDates(db, metaTable: "message_meta", rowids: vectorOnly) },
                    uniquingKeysWith: { first, _ in first })
        let merged = HybridMerge.mergeResults(
            textResults: ftsCandidates.map { ($0.rowid, $0.rank) }, vectorResults: vectorCandidates, dates: dates,
            vectorWeight: SearchConfig.vectorWeight, textWeight: SearchConfig.textWeight,
            sort: .relevance, limit: limit)
        return HybridFound(merged: merged, keyword: ftsCandidates, vectorCount: vectorCandidates.count)
    }

    /// A date-sorted search's first `limit` matches, exact however many matches there are
    /// (tabmail-ios#294; native-fts #47, ADR-NF-023). A match is what the relevance search keeps: every
    /// keyword match, and a match by meaning alone at `SearchConfig.minScore`. The dates are walked in
    /// windows from the end the sort starts at (the newest for `date_desc`, the oldest for `date_asc`);
    /// every match in a window comes before every match in the next, so the walk stops once `limit`
    /// matches are found. A window is merged only when both legs hold all of its candidates:
    /// - keyword: the next `dateSortPool` keyword matches in sort order (date, then rank), the window
    ///   ending where they end. The matches at their last date are left to the next window, as they may
    ///   go on past the pool, so a window never splits a date;
    /// - vector: sqlite-vec's `dateSortPool` nearest within the window hold every match by meaning alone
    ///   in it when fewer answered, or the farthest scores under `minScore` by meaning alone. If not,
    ///   every one of them is a match: every vector's distance within the window is read in one pass
    ///   (more than the limit match, so the walk ends there). A full pool whose farthest scores above
    ///   `vectorScoreThreshold` leaves out vectors a keyword match still counts, so the window's keyword
    ///   matches missing from it are read for their own distances.
    ///
    /// So every candidate's score is its own, whatever window found it. `nil` when no vector is within
    /// the dates and the field, or a vector read failed: the caller answers by keyword.
    private func dateWindowCandidates(ftsQuery: String, queryEmbedding: [Float], fromDateMs: Int64?, toDateMs: Int64?,
                                      limit: Int, folderIds: [String]?, eligible: Set<Int64>?,
                                      sort: SearchSort) throws -> HybridFound? {
        guard let dbPool else { return nil }
        let pool = SearchConfig.dateSortPool
        let newestFirst = sort == .dateDesc
        let demoActive = DemoModeStore.isDemoActive

        // A failed vector read is logged and answers by keyword only (the relevance path's way).
        func vectorsWithin(_ lo: Int64, _ hi: Int64, k: Int, among: Set<Int64>?) -> [(Int64, Double)]? {
            do {
                return try knnCandidates(queryEmbedding: queryEmbedding, limit: k, fromDateMs: lo, toDateMs: hi,
                                         eligible: among, demoActive: demoActive, alwaysScoped: true)
            } catch {
                BackgroundSyncLogger.logDebug("[SearchIndex] Vec search failed, answering by keyword only: \(error)")
                return nil
            }
        }

        // The dates not walked yet, inclusive.
        var lo = fromDateMs ?? Int64.min, hi = toDateMs ?? Int64.max
        var found = HybridFound()
        var windows = 0, vectorSearches = 0
        var walkedAll = false
        while found.merged.count < limit {
            let end = newestFirst ? lo : hi

            // --- Keyword: the next pool of matches; the window ends where they end ---
            let rows = try searchFTSCandidates(ftsQuery: ftsQuery, fromDateMs: lo, toDateMs: hi, limit: pool,
                                               folderIds: folderIds, sort: sort, demoActive: demoActive)
            var edge = end
            var inWindow = rows
            if rows.count >= pool, let first = rows.first?.dateMs, let last = rows.last?.dateMs {
                if first == last {
                    // More than a pool at one millisecond cannot be split: sort that pool.
                    BackgroundSyncLogger.logDebug("[SearchIndex] Date-sorted search: \(pool) keyword matches or more at one date (\(last)), sorting \(pool) of them")
                    edge = last
                } else {
                    // `last` is past `first` in the sort's direction, so one step towards `first` cannot overflow.
                    edge = newestFirst ? last + 1 : last - 1
                    inWindow = rows.filter { $0.dateMs != last }
                }
            }

            // --- Vector: the window's nearest pool, holding every match by meaning alone unless full of them ---
            let (windowLo, windowHi) = newestFirst ? (edge, hi) : (lo, edge)
            guard var vectors = vectorsWithin(windowLo, windowHi, k: pool, among: eligible) else { return nil }
            vectorSearches += 1
            let farthest = vectors.map { HybridMerge.cosineDistanceToScore($0.1) }.min() ?? .infinity
            let full = vectors.count >= pool
            if full && SearchConfig.vectorWeight * HybridMerge.adjustedVectorScore(farthest) >= SearchConfig.minScore {
                // Every one of them is a match, and more may be past them: every vector's own distance
                // within the window, in one pass over its rows.
                do {
                    vectors = try vecDistancesWithin(queryEmbedding: queryEmbedding, fromDateMs: windowLo, toDateMs: windowHi,
                                                     eligible: eligible, demoActive: demoActive)
                } catch {
                    BackgroundSyncLogger.logDebug("[SearchIndex] Vec distance read failed, answering by keyword only: \(error)")
                    return nil
                }
                vectorSearches += 1
            } else if full && farthest > SearchConfig.vectorScoreThreshold {
                // The pool holds every match by meaning alone, but leaves out vectors scoring up to its
                // farthest: a keyword match among them still counts its meaning, so read its own distance
                // (at most a pool of rows).
                let pooled = Set(vectors.map(\.0))
                let missing = Set(inWindow.map(\.rowid)).subtracting(pooled)
                if !missing.isEmpty {
                    guard let own = vectorsWithin(Int64.min, Int64.max, k: missing.count, among: missing) else { return nil }
                    vectorSearches += 1
                    vectors.append(contentsOf: own)
                }
            }

            // --- Merge this window's candidates, after the windows before it ---
            var dates = Dictionary(inWindow.map { ($0.rowid, $0.dateMs) }, uniquingKeysWith: { first, _ in first })
            let vectorOnly = vectors.map(\.0).filter { dates[$0] == nil }
            dates.merge(try dbPool.read { db in try Self.fetchDates(db, metaTable: "message_meta", rowids: vectorOnly) },
                        uniquingKeysWith: { first, _ in first })
            found.merged += HybridMerge.mergeResults(
                textResults: inWindow.map { ($0.rowid, $0.rank) }, vectorResults: vectors, dates: dates,
                vectorWeight: SearchConfig.vectorWeight, textWeight: SearchConfig.textWeight,
                sort: sort, limit: limit - found.merged.count)
            found.keyword += inWindow
            found.vectorCount += vectors.count
            windows += 1

            // --- The dates left ---
            let (next, overflow) = newestFirst ? edge.subtractingReportingOverflow(1) : edge.addingReportingOverflow(1)
            if overflow || edge == end {
                walkedAll = true
                break
            }
            if newestFirst { hi = next } else { lo = next }
        }
        BackgroundSyncLogger.logDebug("[SearchIndex] Date-sorted search walked \(windows) date windows with \(vectorSearches) vector searches")

        // No vector in the windows walked: answer by keyword when none is within the dates at all, as a
        // relevance search does.
        if found.vectorCount == 0 {
            if walkedAll { return nil }
            guard let any = vectorsWithin(fromDateMs ?? Int64.min, toDateMs ?? Int64.max, k: 1, among: eligible),
                  !any.isEmpty else { return nil }
        }
        return found
    }

    // MARK: - Internal Search Helpers

    /// FTS candidate for hybrid merge — includes rowid for matching with vector results.
    private struct FTSCandidate {
        let rowid: Int64
        let shardYear: Int
        let contentKey: ContentKey
        let messageId: String
        let snippet: String
        let rank: Double
        let dateMs: Int64
    }

    /// Get FTS5 candidates with metadata for hybrid merge using a single UNION ALL query.
    /// Matching TB's search_fts_candidates() — sorts by rank ASC (best BM25 first).
    private func searchFTSCandidates(ftsQuery: String, fromDateMs: Int64?, toDateMs: Int64?,
                                      limit: Int, folderIds: [String]? = nil, sort: SearchSort,
                                      demoActive: Bool) throws -> [FTSCandidate] {
        guard let dbPool, !knownYears.isEmpty else { return [] }

        return try dbPool.read { [self] db in
            // Build UNION ALL across all year shards with shared bind params.
            // ?1 = ftsQuery (reused in every subquery), optional ?2/?3 = dates, folder placeholders, ?N = limit.
            var nextParam = 2
            let nonEmptyFolderIds = folderIds.flatMap { $0.isEmpty ? nil : $0 }
            let fromParam: Int? = fromDateMs != nil ? { let p = nextParam; nextParam += 1; return p }() : nil
            let toParam: Int? = toDateMs != nil ? { let p = nextParam; nextParam += 1; return p }() : nil
            let folderParamStart: Int? = nonEmptyFolderIds != nil ? { let p = nextParam; nextParam += nonEmptyFolderIds!.count; return p }() : nil
            let limitParam = nextParam

            let folderPlaceholders = nonEmptyFolderIds.map { ids in ids.indices.map { "?\(folderParamStart! + $0)" }.joined(separator: ", ") }

            let subqueries = knownYears.sorted().map { year -> String in
                let table = ftsTableName(year: year)
                var sq = """
                    SELECT fts.rowid, \(year) AS shardYear, meta.headerId, fts.msgId, meta.dateMs,
                        snippet(\(table), -1, '\(SearchConfig.snippetMarkOpen)', '\(SearchConfig.snippetMarkClose)', '\u{2026}', \(SearchConfig.snippetTokens)) AS snippet,
                        bm25(\(table), \(SearchConfig.bm25Weights)) AS rank
                    FROM \(table) fts
                    JOIN message_meta meta ON fts.rowid = meta.rowid
                    WHERE \(table) MATCH ?1
                      AND \(Self.demoAccountScopeSQL(demoActive: demoActive, qualifier: "meta."))
                    """
                if let p = fromParam { sq += " AND meta.dateMs >= ?\(p)" }
                if let p = toParam { sq += " AND meta.dateMs <= ?\(p)" }
                if let fp = folderPlaceholders { sq += " AND meta.folderId IN (\(fp))" }
                return sq
            }

            var args: [DatabaseValueConvertible] = [ftsQuery]
            if let from = fromDateMs { args.append(from) }
            if let to = toDateMs { args.append(to) }
            if let ids = nonEmptyFolderIds { args.append(contentsOf: ids) }
            args.append(limit)

            // In `searchFTSOnly`'s order (relevance: equal ranks newer first): every keyword candidate is
            // a result (#304, native-fts #51), so the pool decides which tied matches are answered.
            // A date sort takes the first pool in date order, the window's pool (#294).
            let sql = subqueries.joined(separator: " UNION ALL ") +
                " ORDER BY \(Self.keywordOrder(sort)) LIMIT ?\(limitParam)"

            // Gated. This arm is the HYBRID path (`search()` ← `EmailSearchTool`), not the
            // per-keystroke typing path — that one is `keywordSearch` → `searchFTSOnly`
            // below. Same defect either way: `\(args)` interpolates the WHOLE
            // bind-argument array — every scoped folder id, some of them long provider
            // ids — so ungated it built and discarded that string on every search in
            // production. Kept, not deleted (debug code is preserved here); the gate is
            // the fix.
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[SearchIndex] FTS candidates args=\(args.count)")
            }

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[SearchIndex] FTS candidates returned \(rows.count) rows")
            }
            return rows.map { row in
                FTSCandidate(
                    rowid: row["rowid"], shardYear: row["shardYear"], contentKey: row["headerId"],
                    messageId: row["msgId"], snippet: row["snippet"],
                    rank: row["rank"], dateMs: row["dateMs"]
                )
            }
        }
    }

    /// The SQL order of keyword matches in `sort`: relevance, the best keyword match first and ties newer
    /// first; a date, ties the better keyword match first.
    nonisolated static func keywordOrder(_ sort: SearchSort) -> String {
        switch sort {
        case .relevance: "rank ASC, dateMs DESC"
        case .dateDesc: "dateMs DESC, rank ASC"
        case .dateAsc: "dateMs ASC, rank ASC"
        }
    }

    /// FTS-only search across all year shards using a single UNION ALL query, every match in `sort`
    /// order before the limit. Matching TB's search_fts_only(): relevance is rank, then newer first;
    /// a date sort is by date, then the better rank. Without `scored` (a date sort only) no match is
    /// scored: equal dates go by rowid.
    func searchFTSOnly(ftsQuery: String, fromDateMs: Int64?, toDateMs: Int64?, limit: Int,
                       folderIds: [String]? = nil, sort: SearchSort, scored: Bool = true) throws -> [FTSSearchResult] {
        guard let dbPool, !knownYears.isEmpty, !ftsQuery.isEmpty else { return [] }

        return try dbPool.read { [self] db in
            let nonEmptyFolderIds = folderIds.flatMap { $0.isEmpty ? nil : $0 }
            var nextParam = 2
            let fromParam: Int? = fromDateMs != nil ? { let p = nextParam; nextParam += 1; return p }() : nil
            let toParam: Int? = toDateMs != nil ? { let p = nextParam; nextParam += 1; return p }() : nil
            let folderParamStart: Int? = nonEmptyFolderIds != nil ? { let p = nextParam; nextParam += nonEmptyFolderIds!.count; return p }() : nil
            let limitParam = nextParam

            let folderPlaceholders = nonEmptyFolderIds.map { ids in ids.indices.map { "?\(folderParamStart! + $0)" }.joined(separator: ", ") }

            // PHASE 1 — rank and order the candidates WITHOUT computing `snippet()`.
            //
            // `snippet()` and `bm25()` are FTS5 auxiliary functions: SQLite evaluates them
            // once per row that reaches the result set of each UNION ALL arm, i.e. once per
            // *candidate*, long before the trailing `ORDER BY … LIMIT ?` has discarded all
            // but `limit` of them. On a 260k-document / 6-shard index a scoped `project*`
            // matched 33,335 candidates and paid for 33,335 snippets to return 50.
            //
            // `bm25()` MUST stay here for a scored search: it is the `rank` the ORDER BY sorts on,
            // so it is genuinely needed for every candidate. `snippet()` is display-only and nothing
            // in the ordering depends on it, so it is deferred to phase 2 below and computed
            // only for the rows that actually survive the LIMIT.
            //
            // `fts.rowid` + the shard year are carried through so phase 2 can address the
            // survivors; the rowid space is global (allocated by `message_ids`), but the pair
            // is used as the key anyway so the mapping cannot be confused by a shard whose
            // rowids were ever allocated independently.
            let subqueries = knownYears.sorted().map { year -> String in
                let table = ftsTableName(year: year)
                let rank = scored ? "bm25(\(table), \(SearchConfig.bm25Weights))" : "0.0"
                var sq = """
                    SELECT meta.headerId, fts.msgId, meta.dateMs,
                        fts.rowid AS ftsRowid, \(year) AS shardYear,
                        \(rank) AS rank
                    FROM \(table) fts
                    JOIN message_meta meta ON fts.rowid = meta.rowid
                    WHERE \(table) MATCH ?1
                      AND \(Self.demoAccountScopeSQL(demoActive: DemoModeStore.isDemoActive, qualifier: "meta."))
                    """
                if let p = fromParam { sq += " AND meta.dateMs >= ?\(p)" }
                if let p = toParam { sq += " AND meta.dateMs <= ?\(p)" }
                if let fp = folderPlaceholders { sq += " AND meta.folderId IN (\(fp))" }
                return sq
            }

            var args: [DatabaseValueConvertible] = [ftsQuery]
            if let from = fromDateMs { args.append(from) }
            if let to = toDateMs { args.append(to) }
            if let ids = nonEmptyFolderIds { args.append(contentsOf: ids) }
            args.append(limit)

            let sql = subqueries.joined(separator: " UNION ALL ") +
                " ORDER BY \(Self.keywordOrder(sort))\(scored ? "" : ", ftsRowid ASC") LIMIT ?\(limitParam)"

            // Gated for the same reason as `searchFTSCandidates` above: this is THE
            // per-keystroke path (it is the query the Archive-search stall episode was
            // logged from), and ungated it interpolated a 300-char SQL prefix plus the
            // whole bind-argument array on every search in production. Kept, not deleted.
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[SearchIndex] FTS-only SQL: \(sql.prefix(300))")
                BackgroundSyncLogger.logDebug("[SearchIndex] FTS-only args=\(args.count)")
            }
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[SearchIndex] FTS-only returned \(rows.count) rows")
            }

            // PHASE 2 — snippets for the survivors only.
            //
            // Deliberately inside the SAME `dbPool.read` closure as phase 1. GRDB gives one
            // `read` block a single consistent snapshot; a second `read` would be a second
            // snapshot, and a concurrent indexer that deleted or rewrote one of these rows in
            // between would leave a returned row with no snippet at all. Keeping both phases
            // on one snapshot makes "every returned row has the snippet the one-phase query
            // would have produced" true by construction rather than by luck.
            let snippets = try snippetsForSurvivors(rows, ftsQuery: ftsQuery, db: db)

            return rows.map { row in
                let year: Int = row["shardYear"]
                let ftsRowid: Int64 = row["ftsRowid"]
                // `?? ""` completes a total function; it is NOT a fallback path, because
                // one read snapshot makes a miss unreachable — phase 2 re-runs the same
                // MATCH against the same shard for rowids phase 1 just matched.
                //
                // ⚠️ It must NOT throw here, and the reason is the CONSUMER's direction,
                // not this function's. The only production caller of `keywordSearch` is
                // `SearchView`'s debounced typing path, and it reads
                // `try? await …keywordSearch(…)` as no hits — so a throw would not surface,
                // would not log, and would silently discard the WHOLE ranked result set
                // for that keystroke. That turns a cosmetic one-row defect into an
                // invisible zero-results one. The row itself is still correct: the match
                // is real and the body is intact, and an empty snippet is a display
                // representation, explicitly not a data-integrity concern (global rule 11).
                // So: degrade the one row, and make the anomaly observable instead.
                let snippet = snippets[year]?[ftsRowid]
                if snippet == nil, DebugModeManager.isLoggingEnabled() {
                    BackgroundSyncLogger.logDebug("[SearchIndex] FTS-only: no deferred snippet for shard \(year) rowid \(ftsRowid) — returning the row with an empty snippet")
                }
                return FTSSearchResult(
                    contentKey: row["headerId"], messageId: row["msgId"],
                    snippet: snippet ?? "", rank: row["rank"], dateMs: row["dateMs"],
                    ftsRowid: ftsRowid, shardYear: year
                )
            }
        }
    }

    /// Computes `snippet()` for the rows that survived `searchFTSOnly`'s `ORDER BY … LIMIT`.
    ///
    /// Grouped by shard so each shard costs one statement. FTS5 answers a `rowid IN (…)`
    /// constraint with a rowid-EQ seek per value (`SCAN … VIRTUAL TABLE INDEX 0:=M7`), so the
    /// work is bounded by the number of survivors — `SearchConfig.searchDefaultLimit` (100) on
    /// the keystroke path — instead of by the candidate count.
    ///
    /// Returns `[shardYear: [ftsRowid: snippet]]`. Must be called on `db` from the same read
    /// closure that produced `rows`; see the phase-2 comment in `searchFTSOnly`.
    private func snippetsForSurvivors(_ rows: [Row], ftsQuery: String,
                                      db: Database) throws -> [Int: [Int64: String]] {
        guard !rows.isEmpty else { return [:] }

        var rowidsByShard: [Int: [Int64]] = [:]
        for row in rows {
            let year: Int = row["shardYear"]
            let ftsRowid: Int64 = row["ftsRowid"]
            rowidsByShard[year, default: []].append(ftsRowid)
        }

        var snippets: [Int: [Int64: String]] = [:]
        for (year, rowids) in rowidsByShard {
            let table = ftsTableName(year: year)
            let placeholders = rowids.map { _ in "?" }.joined(separator: ", ")
            // Identical `snippet()` arguments to the ones phase 1 used to carry inline —
            // same delimiters, same ellipsis, same `SearchConfig.snippetTokens` — so the
            // returned text is the text the one-phase query produced.
            let sql = """
                SELECT rowid AS ftsRowid,
                    snippet(\(table), -1, '\(SearchConfig.snippetMarkOpen)', '\(SearchConfig.snippetMarkClose)', '\u{2026}', \(SearchConfig.snippetTokens)) AS snippet
                FROM \(table)
                WHERE \(table) MATCH ? AND rowid IN (\(placeholders))
                """
            var args: [DatabaseValueConvertible] = [ftsQuery]
            args.append(contentsOf: rowids)
            var shardSnippets: [Int64: String] = [:]
            for row in try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)) {
                let ftsRowid: Int64 = row["ftsRowid"]
                shardSnippets[ftsRowid] = row["snippet"]
            }
            snippets[year] = shardSnippets
        }

        if DebugModeManager.isLoggingEnabled() {
            print("[SearchIndex] FTS-only snippets: \(rows.count) survivors across \(rowidsByShard.count) shard(s)")
        }
        return snippets
    }

    /// Date-range-only scan when FTS query is empty (e.g., "*" with date params).
    /// Returns messages in the date range, oldest first for `.dateAsc` and otherwise newest first (no
    /// text matching, so nothing to rank by).
    private func scanByDateRange(fromDateMs: Int64?, toDateMs: Int64?,
                                  limit: Int, folderIds: [String]? = nil, sort: SearchSort) throws -> [FTSSearchResult] {
        guard let dbPool else { return [] }
        return try dbPool.read { db in
            var sql = "SELECT headerId, dateMs FROM message_meta WHERE "
                + Self.demoAccountScopeSQL(demoActive: DemoModeStore.isDemoActive, qualifier: "")
            var args: [DatabaseValueConvertible] = []
            if let from = fromDateMs { sql += " AND dateMs >= ?"; args.append(from) }
            if let to = toDateMs { sql += " AND dateMs <= ?"; args.append(to) }
            if let ids = folderIds, !ids.isEmpty {
                let placeholders = ids.map { _ in "?" }.joined(separator: ", ")
                sql += " AND folderId IN (\(placeholders))"
                args.append(contentsOf: ids)
            }
            sql += sort == .dateAsc ? " ORDER BY dateMs ASC LIMIT ?" : " ORDER BY dateMs DESC LIMIT ?"
            args.append(limit)
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            return rows.map { row in
                // `message_meta` holds no message id; it is the key's last part. A moved Gmail or Outlook email is
                // looked up by it (`SearchView.localFTSResolution`). A new draft's stand-in id has ":" in it, so
                // its last part finds nothing.
                let key: String = row["headerId"]
                return FTSSearchResult(
                    contentKey: ContentKey(rawValue: key), messageId: key.components(separatedBy: ":").last ?? "",
                    snippet: "", rank: 0, dateMs: row["dateMs"]
                )
            }
        }
    }

    // MARK: - KNN Vector Search

    /// Query sqlite-vec KNN index for nearest neighbors.
    /// Returns array of (rowid, cosineDistance) sorted by distance ascending.
    /// Gracefully returns empty if the vec table doesn't exist (e.g., during rebuild).
    ///
    /// With dates (either bound, each inclusive) or a field's rowids, sqlite-vec searches only the
    /// rows of `message_meta` dated within the dates and among those rowids (`rowid IN`), so nearer
    /// rows outside them never take the `limit` places. Mirrors tabmail-native-fts#26 (ADR-NF-016).
    /// Demo scope (ADR-IOS-038): the KNN results are joined to `message_meta` and only the current
    /// mode's account is kept, as `MemoryIndex.searchVecCandidates` does, so an out-of-scope row never
    /// reaches the merge and never takes a place the merge keeps for the limit (tabmail-ios#265).
    ///
    /// Uses the writer connection (not reader pool) to avoid sqlite-vec vtab lifecycle
    /// crash — vec0 caches prepared statements per connection, and reader pool
    /// connection recycling can cause SIGABRT in vec0_free_resources on disconnect.
    /// Internal (not private) so tests can check that nearer rows outside the dates or
    /// the field fill the unfiltered `limit`.
    func searchVecCandidates(queryEmbedding: [Float], limit: Int, fromDateMs: Int64?, toDateMs: Int64?,
                             eligible: Set<Int64>?, demoActive: Bool) -> [(Int64, Double)] {
        do {
            return try knnCandidates(queryEmbedding: queryEmbedding, limit: limit, fromDateMs: fromDateMs, toDateMs: toDateMs,
                                     eligible: eligible, demoActive: demoActive, alwaysScoped: false)
        } catch {
            // Graceful fallback — vec table may not exist yet (matching TB's unwrap_or_default)
            BackgroundSyncLogger.logDebug("[SearchIndex] Vec search failed (table may not exist): \(error)")
            return []
        }
    }

    /// `searchVecCandidates` that throws. `alwaysScoped` searches only the rows of `message_meta` dated
    /// within the dates, among `eligible` and of the demo mode's accounts (`rowid IN`) even with no dates
    /// and no field, so the answer holds `limit` rows whenever that many are in scope: a date-sorted
    /// search decides a window is complete from the count answered (tabmail-ios#294). Otherwise the
    /// demo mode is applied to the `limit` nearest, which the relevance search merges as before.
    func knnCandidates(queryEmbedding: [Float], limit: Int, fromDateMs: Int64?, toDateMs: Int64?,
                       eligible: Set<Int64>?, demoActive: Bool, alwaysScoped: Bool) throws -> [(Int64, Double)] {
        guard let dbPool else { return [] }
        let blob = queryEmbedding.withUnsafeBytes { Data($0) }
        let scope = Self.demoAccountScopeSQL(demoActive: demoActive, qualifier: "")
        let knn: String
        let arguments: StatementArguments
        if !alwaysScoped && fromDateMs == nil && toDateMs == nil && eligible == nil {
            knn = "SELECT rowid, distance FROM messages_vec WHERE embedding MATCH ? AND k = ?"
            arguments = [blob, limit]
        } else {
            knn = """
                SELECT rowid, distance FROM messages_vec WHERE embedding MATCH ? AND k = ? AND rowid IN
                (SELECT rowid FROM message_meta WHERE dateMs >= ? AND dateMs <= ?
                 AND \(alwaysScoped ? scope : "1")
                 AND (? IS NULL OR rowid IN (SELECT value FROM json_each(?))))
                """
            let eligibleJSON = eligible.map { "[" + $0.map(String.init).joined(separator: ",") + "]" }
            arguments = [blob, limit, fromDateMs ?? Int64.min, toDateMs ?? Int64.max, eligibleJSON, eligibleJSON]
        }
        let sql = """
            SELECT v.rowid AS rowid, v.distance AS distance FROM (\(knn)) v
            JOIN message_meta meta ON meta.rowid = v.rowid
            WHERE \(Self.demoAccountScopeSQL(demoActive: demoActive, qualifier: "meta."))
            ORDER BY v.distance
            """
        return try dbPool.writeWithoutTransaction { db in
            try Row.fetchAll(db, sql: sql, arguments: arguments)
            .compactMap { row -> (Int64, Double)? in
                guard let rowid = row["rowid"] as Int64?,
                      let distance = row["distance"] as Double? else { return nil }
                return (rowid, distance)
            }
        }
    }

    /// Every email vector's cosine distance to the query within the dates, among `eligible` and of the
    /// demo mode's accounts, in one pass over their rows: where a date-sorted search needs more than
    /// sqlite-vec's `k` nearest (tabmail-ios#294, native-fts `vec_distances_within`). Sorted nearest first.
    /// Uses the writer connection for the reason `knnCandidates` does.
    func vecDistancesWithin(queryEmbedding: [Float], fromDateMs: Int64?, toDateMs: Int64?,
                            eligible: Set<Int64>?, demoActive: Bool) throws -> [(Int64, Double)] {
        guard let dbPool else { return [] }
        let blob = queryEmbedding.withUnsafeBytes { Data($0) }
        let eligibleJSON = eligible.map { "[" + $0.map(String.init).joined(separator: ",") + "]" }
        let sql = """
            SELECT rowid, vec_distance_cosine(embedding, ?) AS distance FROM messages_vec WHERE rowid IN
            (SELECT rowid FROM message_meta WHERE dateMs >= ? AND dateMs <= ?
             AND \(Self.demoAccountScopeSQL(demoActive: demoActive, qualifier: ""))
             AND (? IS NULL OR rowid IN (SELECT value FROM json_each(?))))
            """
        return try dbPool.writeWithoutTransaction { db in
            try Row.fetchAll(db, sql: sql, arguments: [blob, fromDateMs ?? Int64.min, toDateMs ?? Int64.max, eligibleJSON, eligibleJSON])
                .compactMap { row -> (Int64, Double)? in
                    guard let rowid = row["rowid"] as Int64?, let distance = row["distance"] as Double? else { return nil }
                    return (rowid, distance)
                }
                .sorted { $0.1 < $1.1 }
        }
    }

    // MARK: - Column Scope Detection & Filtering

    /// Column-scope prefixes in the FTS5 queries `SearchQueryParser.buildFTSMatch` writes.
    private static let columnScopePrefixes = ["from_:", "to_:", "subject:", "cc:", "bcc:", "body:"]

    /// The vector filter of a processed FTS5 query: the rows its fields allow, its free terms matching
    /// anything (a query with a NOT never gets here: it answers by keyword). Each alternative between
    /// ORs keeps its own fields: `from_:"a@example.com" OR from_:"b@example.com" "budget"*` gives
    /// `from_:"a@example.com" OR from_:"b@example.com"`. An alternative with no field allows every row,
    /// so there is no filter (""), as for a query without fields. As tabmail-native-fts
    /// `extract_column_scope_filter` (ADR-NF-019).
    static func extractColumnScopeFilter(_ ftsQuery: String) -> String {
        let alternatives = splitColumnScope(ftsQuery).alternatives
        if alternatives.contains(where: \.isEmpty) {
            return ""
        }
        // FTS5 takes no implicit AND beside a group.
        return alternatives.map { $0.joined(separator: " AND ") }.joined(separator: " OR ")
    }

    /// Whether a processed FTS5 query is only column-scoped terms, with operators between them: no free
    /// word, phrase or group (`from:alice@example.com`, `from:a@example.com OR to:a@example.com`).
    static func queryIsFieldOnly(_ ftsQuery: String) -> Bool {
        let split = splitColumnScope(ftsQuery)
        return split.alternatives.contains { !$0.isEmpty } && !split.hasFreeText
    }

    /// Whether a processed FTS5 query excludes something (a kept NOT): `lunch NOT from_:"erin@example.com"`,
    /// `"vacation"* NOT "itinerary"*`. A search by meaning can't exclude, so such a search answers by
    /// keyword (tabmail-ios#301, as tabmail-native-fts `query_excludes`).
    static func queryExcludes(_ ftsQuery: String) -> Bool {
        splitColumnScope(ftsQuery).excludes
    }

    /// A processed FTS5 query's column-scoped terms in each alternative between its ORs (FTS5's OR binds
    /// loosest), whether it has any other term than an operator, and whether it keeps a NOT, as
    /// tabmail-native-fts `split_column_scope`. Every free word, phrase and group
    /// `SearchQueryParser.buildFTSMatch` writes starts with a quote or a parenthesis, so an operator is
    /// the only bare word outside them.
    /// Reads the query's UTF-8 bytes, as native-fts does, and cuts only at ASCII bytes, so every slice
    /// is whole UTF-8. A walk over Characters missed string boundaries: a quote followed by a combining
    /// mark, or a Prepend character (U+0600) followed by a quote, is one Character, and the filter then
    /// cut inside a string FTS5 refused.
    private static func splitColumnScope(_ ftsQuery: String) -> (alternatives: [[String]], hasFreeText: Bool, excludes: Bool) {
        let bytes = Array(ftsQuery.utf8)
        let prefixes = columnScopePrefixes.map { Array($0.utf8) }
        let quote = UInt8(ascii: "\""), star = UInt8(ascii: "*"), open = UInt8(ascii: "("), close = UInt8(ascii: ")")
        // Rust `u8::is_ascii_whitespace`: space, tab, line feed, form feed, carriage return.
        let isWhitespace = { (b: UInt8) in b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D }
        var alternatives: [[String]] = [[]]
        var hasFreeText = false
        var excludes = false
        var i = 0

        while i < bytes.count {
            // Skip whitespace
            if isWhitespace(bytes[i]) {
                i += 1
                continue
            }

            // Check if current position starts with a column scope prefix
            if let prefix = prefixes.first(where: { bytes[i...].starts(with: $0) }) {
                let start = i
                i += prefix.count

                if i < bytes.count && bytes[i] == quote {
                    // Quoted value: field:"value" or prefix form field:"value"*
                    i += 1
                    while i < bytes.count && bytes[i] != quote {
                        i += 1
                    }
                    if i < bytes.count {
                        i += 1 // closing quote
                    }
                    if i < bytes.count && bytes[i] == star {
                        i += 1 // prefix star — keep so the filter query preserves the main
                        // query's prefix semantics
                    }
                } else if i < bytes.count && bytes[i] == open {
                    // Both spellings of a value: field:("o'brien"* OR "obrien"*); neither holds a
                    // parenthesis, as an apostrophe is their only punctuation.
                    while i < bytes.count && bytes[i - 1] != close {
                        i += 1
                    }
                } else {
                    // Unquoted value: field:value*
                    while i < bytes.count && !isWhitespace(bytes[i]) {
                        i += 1
                    }
                }

                alternatives[alternatives.count - 1].append(String(decoding: bytes[start..<i], as: UTF8.self))
            } else {
                // Non-scoped token — skip it
                hasFreeText = hasFreeText || bytes[i] == quote || bytes[i] == open
                if bytes[i] == quote {
                    // Quoted phrase
                    i += 1
                    while i < bytes.count && bytes[i] != quote {
                        i += 1
                    }
                    if i < bytes.count { i += 1 }
                } else if bytes[i] == open {
                    // Parenthesized group (synonym or spelling OR group)
                    var depth = 1
                    i += 1
                    while i < bytes.count && depth > 0 {
                        if bytes[i] == open { depth += 1 }
                        if bytes[i] == close { depth -= 1 }
                        i += 1
                    }
                } else {
                    // Operator (AND, OR, NOT)
                    let start = i
                    while i < bytes.count && !isWhitespace(bytes[i]) {
                        i += 1
                    }
                    switch String(decoding: bytes[start..<i], as: UTF8.self) {
                    case "NOT": excludes = true
                    case "OR": alternatives.append([])
                    default: break
                    }
                }
            }
        }

        return (alternatives, hasFreeText, excludes)
    }

    /// Each rowid's `dateMs` from `metaTable`, in one query; a rowid with no row is left out.
    /// Shared with `MemoryIndex` (`memory_meta`).
    nonisolated static func fetchDates(_ db: Database, metaTable: String, rowids: [Int64]) throws -> [Int64: Int64] {
        guard !rowids.isEmpty else { return [:] }
        let json = "[" + rowids.map(String.init).joined(separator: ",") + "]"
        let rows = try Row.fetchAll(db, sql: """
            SELECT rowid, dateMs FROM \(metaTable) WHERE rowid IN (SELECT value FROM json_each(?))
            """, arguments: [json])
        return Dictionary(rows.map { ($0["rowid"] as Int64, $0["dateMs"] as Int64) }, uniquingKeysWith: { first, _ in first })
    }

    /// Fetch all rowids matching a column-scope filter query across all year shards.
    /// Used to pre-filter vector candidates so only messages matching the column
    /// constraint (e.g., from a specific sender) are included in hybrid results.
    private func fetchEligibleRowids(filterQuery: String, db dbPool: DatabasePool) throws -> Set<Int64> {
        try dbPool.read { [self] db in
            var rowids = Set<Int64>()
            for year in knownYears {
                let table = ftsTableName(year: year)
                let ids = try Int64.fetchAll(db, sql: """
                    SELECT fts.rowid FROM \(table) fts WHERE \(table) MATCH ?
                    """, arguments: [filterQuery])
                rowids.formUnion(ids)
            }
            return rowids
        }
    }

    // MARK: - Helpers

    private func fetchMeta(rowid: Int64) throws -> (contentKey: ContentKey, messageId: String, dateMs: Int64)? {
        guard let dbPool else { return nil }
        return try dbPool.read { [self] db in
            guard let metaRow = try Row.fetchOne(db, sql: """
                SELECT headerId, dateMs, shardYear FROM message_meta WHERE rowid = ?
                """, arguments: [rowid]) else { return nil }
            let year: Int = metaRow["shardYear"]
            let table = ftsTableName(year: year)
            let msgId = try String.fetchOne(db, sql: "SELECT msgId FROM \(table) WHERE rowid = ?",
                                            arguments: [rowid]) ?? ""
            return (metaRow["headerId"], msgId, metaRow["dateMs"])
        }
    }

    /// Check if a content row is already indexed.
    func isIndexed(contentKey: ContentKey) throws -> Bool {
        guard let dbPool else { return false }
        return try dbPool.read { db in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM message_ids WHERE headerId = ?",
                arguments: [contentKey]
            ) ?? 0
            return count > 0
        }
    }

    /// Optimize FTS5 index (merge segments) across all year shards.
    func optimize() throws {
        guard let dbPool else { return }
        try dbPool.write { [self] db in
            for year in knownYears {
                let table = ftsTableName(year: year)
                try db.execute(sql: "INSERT INTO \(table)(\(table)) VALUES('optimize')")
            }
        }
        BackgroundSyncLogger.logDebug("[SearchIndex] FTS shards optimized: \(knownYears.count) tables")
    }

    /// Drop all tables and recreate the schema. Used for one-time clean resets.
    /// Drop the entire FTS database file and reinitialize from scratch.
    /// Much faster than row-by-row SQL deletes — just removes the file.
    /// After this, `bulkIndexIfNeeded` will re-populate from GRDB on next sync.
    func resetAll() throws {
        // 1. Drop vec0 table BEFORE closing pool — vec0Destroy properly finalizes
        // prepared statements, preventing SIGABRT in vec0_free_resources during
        // pool deinit → connection close path.
        if let pool = dbPool {
            try? pool.write { db in
                try db.execute(sql: "DROP TABLE IF EXISTS messages_vec")
            }
        }

        // 2. Close existing database pool (safe now — no vec0 instances)
        dbPool = nil
        isInitialized = false
        knownYears.removeAll()

        // 3. Delete the entire FTS directory (fts.db + WAL/SHM files)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let ftsDir = appSupport.appendingPathComponent("tabmail_fts", isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: ftsDir.path) {
            try fm.removeItem(at: ftsDir)
            BackgroundSyncLogger.logDebug("[SearchIndex] Deleted FTS directory: \(ftsDir.path)")
        }

        // 4. Reinitialize — creates fresh directory, schema, and empty database
        try initialize()
        BackgroundSyncLogger.logDebug("[SearchIndex] Reset complete — fresh database ready")
    }


    /// Purge all FTS rows that belong to a single account from every
    /// year-sharded table. Used by demo mode (`accountId == "demo-account"`)
    /// to clear demo entries on exit without nuking the entire FTS db.
    ///
    /// Walks `message_meta`, deletes matching `messages_fts_YYYY` rows by
    /// rowid (per shard year), then deletes the metadata rows and any vec0
    /// embedding rows. No-op when SearchIndex is uninitialized.
    func purgeForAccount(_ accountId: String) {
        guard let dbPool else { return }
        do {
            try dbPool.write { db in
                struct ShardRow: FetchableRecord, Decodable {
                    let rowid: Int64
                    let shardYear: Int
                }
                let rows = try ShardRow.fetchAll(
                    db,
                    sql: "SELECT rowid, shardYear FROM message_meta WHERE accountId = ?",
                    arguments: [accountId]
                )
                if rows.isEmpty {
                    return
                }
                let byYear = Dictionary(grouping: rows, by: { $0.shardYear })
                for (year, group) in byYear {
                    let table = "messages_fts_\(year)"
                    // Verify table exists (older years may not be created yet).
                    let exists = try Bool.fetchOne(
                        db,
                        sql: "SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name=?",
                        arguments: [table]
                    ) ?? false
                    if !exists { continue }
                    for row in group {
                        try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [row.rowid])
                    }
                }
                // Delete vec0 embeddings (table may not exist).
                let vecExists = try Bool.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='messages_vec'"
                ) ?? false
                if vecExists {
                    for row in rows {
                        try? db.execute(sql: "DELETE FROM messages_vec WHERE rowid = ?", arguments: [row.rowid])
                    }
                }
                // Finally clear metadata + dedup ids.
                try db.execute(sql: "DELETE FROM message_meta WHERE accountId = ?", arguments: [accountId])
                try db.execute(sql: "DELETE FROM message_ids WHERE headerId LIKE ?", arguments: ["\(accountId):%"])
            }
            BackgroundSyncLogger.logDebug("[SearchIndex] purgeForAccount(\(accountId)) done")
        } catch {
            BackgroundSyncLogger.logDebug("[SearchIndex] purgeForAccount failed: \(error)")
        }
    }

    /// Reclaim disk space after bulk deletes (`DatabaseVacuum.vacuum`, which also
    /// leaves the database on `auto_vacuum = INCREMENTAL`).
    func vacuum() throws {
        guard let dbPool else { return }
        try dbPool.writeWithoutTransaction { db in
            try DatabaseVacuum.vacuum(db)
        }
        BackgroundSyncLogger.logDebug("[SearchIndex] VACUUM complete")
    }

    // MARK: The one-time upgrade and giving empty pages back (ADR-IOS-121,
    // `SyncEngine.runDatabaseUpgrade`, `SyncEngine.runOvernightSpaceReturn`)
    //
    // Each write below goes through GRDB's awaited write, so it does not hold this
    // actor while it runs. During the upgrade's `VACUUM`, though, any of this actor's
    // synchronous writes (`indexHeaders`, `updateBody`, `storeEmbeddings` and the
    // others) would wait for it and hold the actor while it waits; the upgrade pauses
    // their callers first (`DatabaseUpgrade`'s upgrade mode).

    /// The search database file's path, for the device's free-space read before its
    /// upgrade to INCREMENTAL. nil when the database cannot be opened.
    func databasePath() -> String? {
        ensureReady()
        return dbPool?.path
    }

    /// The search database's `auto_vacuum` mode and pages; nil when the database
    /// cannot be opened or read.
    func spaceState() -> DatabaseVacuum.SpaceState? {
        ensureReady()
        guard let dbPool else { return nil }
        return (try? dbPool.read { db in try DatabaseVacuum.SpaceState.read(db) }) ?? nil
    }

    /// The one-time upgrade of the search database to INCREMENTAL
    /// (`DatabaseVacuum.switchToIncremental`). Throws when the database is not open,
    /// when the `VACUUM` threw (it then rolled back), or when `shouldRun`, asked again
    /// once the write has the writer, says no (`SpaceReturnDeferred.mayNotRun`): the
    /// write can wait behind the database's other writes.
    func switchToIncrementalVacuum(shouldRun: @escaping @Sendable () -> Bool) async throws {
        ensureReady()
        guard let dbPool else { throw SyncEngine.SpaceReturnDeferred.notOpen }
        try await dbPool.writeWithoutTransaction { db in
            guard shouldRun() else { throw SyncEngine.SpaceReturnDeferred.mayNotRun }
            try DatabaseVacuum.switchToIncremental(db)
        }
    }

    /// One step of `DatabaseVacuum.giveBackEmptyPages`. Returns the empty pages
    /// left. SQLite's own autocheckpoint bounds this database's WAL.
    func giveBackEmptyPages(upTo pages: Int) async throws -> Int {
        ensureReady()
        guard let dbPool else { throw SyncEngine.SpaceReturnDeferred.notOpen }
        return try await dbPool.writeWithoutTransaction { db in
            try DatabaseVacuum.giveBackEmptyPages(db, upTo: pages)
        }
    }

    /// A TRUNCATE checkpoint of the search database. A failure is left to its next
    /// checkpoint.
    func truncateWAL() async {
        guard let dbPool else { return }
        _ = try? await dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// The search database's pages and empty pages (`StorageEstimator.PageTotals`),
    /// whose data the Email Index Limit's measure counts together with the email
    /// database's (#1437). nil when the database cannot be opened or read.
    func pageTotals() -> StorageEstimator.PageTotals? {
        ensureReady()
        guard let dbPool else { return nil }
        return (try? dbPool.read { db in try StorageEstimator.PageTotals.read(db) }) ?? nil
    }

    /// The allocated size of the search database file and its WAL file, in bytes
    /// (#1437): the storage measure counts the database's data instead
    /// (`StorageEstimator.SpaceMeter`), as it does the email database's.
    func databaseFileBytes() -> Int64 {
        ensureReady()
        guard let dbPool else { return 0 }
        return StorageEstimator.databaseFileBytes(ofDatabaseAt: dbPool.path)
    }



    /// Whether the FTS database pool is initialized and ready for queries.
    var isReady: Bool { dbPool != nil }

    /// The seven FTS columns of a search hit (`msgId`, `subject`, `from_`, `to_`, `cc`, `bcc`, `body`, in
    /// the shard's order): the texts `snippet(…, -1, …)` takes a hit's window from.
    struct HitColumns: Sendable, Equatable {
        let columns: [String]
    }

    /// Each keyword hit's seven FTS columns, read by its rowid in its year shard in one read
    /// transaction (at most one page of hits, `hits.count`). A hit is answered only when the row at
    /// its rowid is still its email (`message_ids.headerId` there equals the hit's content key: one
    /// rowid is shared by `message_ids`, `message_meta` and the shard row) and its columns together
    /// hold at most `maxUTF16Units` UTF-16 units; a hit with no FTS row (vector-only), a reseated row
    /// and an over-size row are absent from the result. A row is read whatever its body, so a hit
    /// indexed before its body was fetched still answers with its header columns.
    ///
    /// The SQL `length()` sum is a pre-filter only: it counts code points (at most the UTF-16 count)
    /// and stops at an early U+0000, so it skips only rows the exact count would refuse; the exact
    /// check is the columns' `utf16.count` here. `coalesce` keeps a NULL column from dropping the row.
    func hitColumns(_ hits: [FTSSearchResult], maxUTF16Units: Int) throws -> [Int64: HitColumns] {
        ensureReady()
        guard let dbPool else { return [:] }
        var byShard: [Int: [(rowid: Int64, contentKey: ContentKey)]] = [:]
        for hit in hits {
            guard let rowid = hit.ftsRowid, let year = hit.shardYear else { continue }
            byShard[year, default: []].append((rowid, hit.contentKey))
        }
        guard !byShard.isEmpty else { return [:] }
        return try dbPool.read { [self] db in
            var result: [Int64: HitColumns] = [:]
            for (year, shardHits) in byShard {
                let table = ftsTableName(year: year)
                let expected = Dictionary(shardHits.map { ($0.rowid, $0.contentKey) }, uniquingKeysWith: { first, _ in first })
                let placeholders = shardHits.map { _ in "?" }.joined(separator: ", ")
                let sql = """
                    SELECT f.rowid AS ftsRowid, ids.headerId, f.msgId, f.subject, f.from_, f.to_, f.cc, f.bcc, f.body
                    FROM \(table) f JOIN message_ids ids ON ids.rowid = f.rowid
                    WHERE f.rowid IN (\(placeholders))
                      AND coalesce(length(f.msgId), 0) + coalesce(length(f.subject), 0) + coalesce(length(f.from_), 0)
                        + coalesce(length(f.to_), 0) + coalesce(length(f.cc), 0) + coalesce(length(f.bcc), 0)
                        + coalesce(length(f.body), 0) <= ?
                    """
                var args: [DatabaseValueConvertible] = shardHits.map(\.rowid)
                args.append(maxUTF16Units)
                for row in try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)) {
                    let rowid: Int64 = row["ftsRowid"]
                    let headerId: String = row["headerId"]
                    guard expected[rowid]?.rawValue == headerId else { continue }
                    let columns: [String] = ["msgId", "subject", "from_", "to_", "cc", "bcc", "body"].map { row[$0] ?? "" }
                    guard columns.reduce(0, { $0 + $1.utf16.count }) <= maxUTF16Units else { continue }
                    result[rowid] = HitColumns(columns: columns)
                }
            }
            return result
        }
    }

    /// Diagnostic: returns a human-readable reason why bodyText() would return nil.
    /// Used by AI queue to log root cause of missing FTS body.
    func bodyTextDiagnostic(contentKey: ContentKey) -> String {
        ensureReady()
        guard let dbPool else { return "dbPoolNil" }
        do {
            return try dbPool.read { [self] db in
                guard let resolved = try resolveRowidAndYear(contentKey, db: db) else {
                    return "notInFtsIndex"
                }
                let table = ftsTableName(year: resolved.year)
                let body = try String.fetchOne(db, sql: "SELECT body FROM \(table) WHERE rowid = ?",
                                               arguments: [resolved.rowid])
                if body == nil { return "rowMissingInShard(\(table))" }
                if body == " " { return "sentinelSpace" }
                if body?.isEmpty == true { return "emptyString" }
                return "bodyPresent(len=\(body!.count))"
            }
        } catch {
            return "readError(\(error.localizedDescription))"
        }
    }

    /// Get body text for a header (for snippet derivation from existing FTS data).
    func bodyText(contentKey: ContentKey) throws -> String? {
        ensureReady()
        guard let dbPool else { return nil }
        return try dbPool.read { [self] db in
            guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { return nil }
            let table = ftsTableName(year: resolved.year)
            let body = try String.fetchOne(db, sql: "SELECT body FROM \(table) WHERE rowid = ?",
                                           arguments: [resolved.rowid])
            guard let body, !body.isEmpty, body != " " else { return nil }
            return body
        }
    }

    /// Bulk read body texts for multiple headers in a single FTS transaction.
    /// Throws when the index cannot be opened: a missing entry means an email without text.
    func bodyTexts(contentKeys: [ContentKey]) throws -> [ContentKey: String] {
        try initialize()
        guard let dbPool, !contentKeys.isEmpty else { return [:] }
        return try dbPool.read { [self] db in
            var result: [ContentKey: String] = [:]
            for contentKey in contentKeys {
                guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { continue }
                let table = ftsTableName(year: resolved.year)
                let body = try String.fetchOne(db, sql: "SELECT body FROM \(table) WHERE rowid = ?",
                                               arguments: [resolved.rowid])
                guard let body, !body.isEmpty, body != " " else { continue }
                result[contentKey] = body
            }
            return result
        }
    }

    /// Which of the given headers have REAL body text indexed in FTS.
    /// Length-only probe (never materializes body text — the one-time
    /// bodyComplete restore feeds this thousands of ids at once). A length-1
    /// body is treated as absent: it's either the " " sentinel or too short to
    /// distinguish from one — conservative callers refetch it once.
    func contentKeysWithFTSBody(_ contentKeys: [ContentKey]) throws -> Set<ContentKey> {
        ensureReady()
        guard let dbPool, !contentKeys.isEmpty else { return [] }
        return try dbPool.read { [self] db in
            var result = Set<ContentKey>()
            for contentKey in contentKeys {
                guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { continue }
                let table = ftsTableName(year: resolved.year)
                let length = try Int.fetchOne(db, sql: "SELECT length(body) FROM \(table) WHERE rowid = ?",
                                              arguments: [resolved.rowid])
                if let length, length > 1 {
                    result.insert(contentKey)
                }
            }
            return result
        }
    }

    /// Raw FTS body without sentinel filtering — used by self-heal to distinguish
    /// sentinel values (e.g. " ") from truly empty bodies.
    func rawFTSBody(contentKey: ContentKey) throws -> String? {
        guard let dbPool else { return nil }
        return try dbPool.read { [self] db in
            guard let resolved = try resolveRowidAndYear(contentKey, db: db) else { return nil }
            let table = ftsTableName(year: resolved.year)
            return try String.fetchOne(db, sql: "SELECT body FROM \(table) WHERE rowid = ?",
                                       arguments: [resolved.rowid])
        }
    }

}
