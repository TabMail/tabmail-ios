/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

// Memory search hybrid FTS5 + sqlite-vec pipeline for chatHistory turns.
// Per-turn granularity (v3). Sibling to `SearchIndex` (email). Separate
// `DatabasePool` at memory.db. Isolated from tabmail.sqlite — no ATTACH,
// no cross-file references.
//
// Design / scope: ADR-IOS-034.
//
// Rules:
// - chatHistory (tabmail.sqlite) is the authoritative source of truth.
//   memory.db is a derived index — can be nuked and rebuilt from chatHistory
//   via `MemorySelfHealDriver.runStageA()` at any time.
// - One memory_meta row per chatHistory turn, keyed by `chatHistoryId`.
//   memory_fts / memory_vec share rowid with memory_meta.
// - indexEpoch race stamp survives SQLite rowid reuse; keyed on chatHistoryId
//   (not rowid) because stringly-stable across re-writes.
// - `embeddingComplete = 0` partial index keeps Stage B repopulate O(pending).

/// Result type for per-turn hybrid memory search.
struct MemoryHit: Sendable, Hashable {
    let chatHistoryId: String
    let sessionId: String?
    let role: String
    let dateMs: Int64
    let content: String
    let snippet: String     // FTS5 snippet when matched, empty string for vec-only/listing hits
    let textScore: Double
    let vectorScore: Double
    let finalScore: Double
}

actor MemoryIndex {
    static let shared = MemoryIndex()

    enum MemoryIndexError: Error {
        case unavailable
    }

    private var dbPool: DatabasePool?
    private var isInitialized = false

    /// Schema version stored in `PRAGMA user_version`. Bumping this triggers a
    /// drop-and-rebuild of all memory_* tables on next launch. memory.db is a
    /// derived index — Stage A refills from chatHistory.
    /// v4: tokenizer drops tokenchars '-_.@' (lockstep with SearchConfig.ftsTokenize)
    /// so email-ish text indexes as matchable parts.
    private static let schemaVersion: Int32 = 4

    // MARK: - Init

    private func ensureReady() {
        guard !isInitialized else { return }
        do {
            try initialize()
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] Lazy initialization failed: \(error)")
        }
    }

    private func initialize() throws {
        guard !isInitialized else { return }

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("TabMail/tabmail_memory", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let dbPath = dir.appendingPathComponent("memory.db").path
        BackgroundSyncLogger.logDebug("[MemoryIndex] Opening memory database at \(dbPath)")

        var config = Configuration()
        // Smaller reader pool than SearchIndex (email) — memory search has much
        // lower read volume. 16 is plenty.
        config.maximumReaderCount = 16
        // 0xdead10cc defense (ADR-IOS-041). WAL (PRAGMA below) → reads stay
        // available while suspended; aborted writes self-heal via Stage A.
        config.observesSuspensionNotifications = true
        config.prepareDatabase { db in
            // Register sqlite-vec vec0 module on this connection.
            // tabmail_register_sqlite_vec_on_db is idempotent per-connection
            // (sqlite_vec_register.c:12-13), so it's safe to call alongside
            // SearchIndex's registration on a separate pool.
            if let sqliteConn = db.sqliteConnection {
                let rc = tabmail_register_sqlite_vec_on_db(UnsafeMutableRawPointer(sqliteConn))
                if rc != 0 /* SQLITE_OK */ {
                    if DebugModeManager.isLoggingEnabled() {
                        print("[MemoryIndex] WARNING: sqlite-vec registration returned \(rc)")
                    }
                }
            }

            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
            try db.execute(sql: "PRAGMA cache_size = \(SearchConfig.cacheSizeKiB)")
            try db.execute(sql: "PRAGMA busy_timeout = \(SearchConfig.busyTimeoutMs)")
        }

        let pool = try DatabasePool(path: dbPath, configuration: config)
        dbPool = pool

        // Schema-version gate. If we detect a pre-v3 schema (v0 on first launch
        // after upgrade, or a leftover v2 memory.db), drop every memory_* table
        // and let Stage A refill. chatHistory is unaffected.
        try pool.write { db in
            let currentVersion: Int32 = try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            if currentVersion < Self.schemaVersion {
                if DebugModeManager.isLoggingEnabled() {
                    print("[MemoryIndex] Schema v\(currentVersion) < v\(Self.schemaVersion) — dropping old memory_* tables")
                }
                try db.execute(sql: "DROP TABLE IF EXISTS memory_vec")
                try db.execute(sql: "DROP TABLE IF EXISTS memory_meta")
                try db.execute(sql: "DROP TABLE IF EXISTS memory_fts")
            }
        }

        try createSchema()

        try pool.write { db in
            try db.execute(sql: "PRAGMA user_version = \(Self.schemaVersion)")
        }

        isInitialized = true

        // Init-time census: table counts, scope breakdown, orphan detection.
        if DebugModeManager.isLoggingEnabled() {
            do {
                let (metaC, ftsC, vecC, completeC, scopeBreakdown) = try pool.read { db -> (Int, Int, Int, Int, [(String, Int)]) in
                    let m = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_meta") ?? 0
                    let f = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_fts") ?? 0
                    let v = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_vec") ?? 0
                    let c = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_meta WHERE embeddingComplete = 1") ?? 0
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT CASE
                            WHEN sessionId LIKE 'thread:%' THEN 'thread'
                            WHEN sessionId LIKE 'msg:%' THEN 'msg'
                            WHEN sessionId LIKE 'compose:%' THEN 'compose'
                            WHEN sessionId IS NULL THEN 'null'
                            ELSE 'inbox'
                        END AS scope, COUNT(*) AS n
                        FROM memory_meta GROUP BY scope
                        """)
                    let breakdown = rows.map { (($0["scope"] as String?) ?? "?", ($0["n"] as Int?) ?? 0) }
                    return (m, f, v, c, breakdown)
                }
                BackgroundSyncLogger.logDebug("[MemoryIndex] Initialized meta=\(metaC) fts=\(ftsC) vec=\(vecC) embedComplete=\(completeC) scope=\(scopeBreakdown)")
                if vecC > metaC {
                    BackgroundSyncLogger.logDebug("[MemoryIndex] WARNING: vec has \(vecC - metaC) orphan row(s) (vec > meta)")
                }
                if ftsC > metaC {
                    BackgroundSyncLogger.logDebug("[MemoryIndex] WARNING: fts has \(ftsC - metaC) orphan row(s) (fts > meta)")
                }
            } catch {
                BackgroundSyncLogger.logDebug("[MemoryIndex] Count snapshot failed: \(error)")
            }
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
            // memory_fts: single-column FTS5 table. The content column is at index 0,
            // which is why our snippet() call uses col_index=0 (TB's schema has 4 FTS
            // columns and uses col_index=2; do NOT copy that constant).
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(
                    content,
                    tokenize = "\(SearchConfig.ftsTokenize)",
                    prefix = '2 3 4'
                )
                """)

            // Per-turn metadata. `chatHistoryId` is the stable cross-table reference
            // to `chatHistory.id`. `indexEpoch` catches reindex races (see
            // `storeEmbeddings`). Turn-level model means one row per chatHistory turn.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS memory_meta (
                    rowid INTEGER PRIMARY KEY,
                    chatHistoryId TEXT UNIQUE NOT NULL,
                    sessionId TEXT,
                    role TEXT NOT NULL,
                    dateMs INTEGER NOT NULL,
                    indexEpoch INTEGER NOT NULL DEFAULT 1,
                    embeddingComplete INTEGER NOT NULL DEFAULT 0
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_memory_meta_dateMs ON memory_meta(dateMs)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_memory_meta_sessionId ON memory_meta(sessionId)")
            // Composite index for `readByTimestamp`'s session-bounded window walk.
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_memory_meta_session_date ON memory_meta(sessionId, dateMs)")
            // Partial index — only "needs embed" rows. Steady-state near-empty.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_memory_meta_embeddingComplete
                ON memory_meta(embeddingComplete)
                WHERE embeddingComplete = 0
                """)

            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS memory_vec USING vec0(
                    embedding FLOAT[\(SearchConfig.embeddingDims)] distance_metric=cosine
                )
                """)
        }
    }

    // MARK: - Text Extraction

    /// Per-turn searchable text. Single source of truth used by both write-time
    /// (`ChatStore.appendTurn`) and catch-up time (`MemorySelfHealDriver`).
    ///
    /// For user turns, prefer `userMessage` over `content` — `content` is the
    /// template name ("chat_converse"), not human text. The v2 session-end hook
    /// had a separate ChatTurn-based extractor that read `renderedContent`; v3
    /// operates on ChatHistoryTurn only (always post-dereference), so the
    /// dual-path complexity is gone.
    ///
    /// Returns nil for non-allowlisted turns (type != "normal", unknown roles,
    /// or empty text after extraction). Nil signals "skip indexing".
    static func memoryText(for turn: ChatHistoryTurn) -> String? {
        guard turn.type == "normal" else { return nil }
        let text: String
        switch turn.role {
        case "user":
            if let userMessage = turn.userMessage, !userMessage.isEmpty {
                text = userMessage
            } else {
                text = turn.content
            }
        case "assistant":
            text = turn.content
        default:
            return nil
        }
        return text.isEmpty ? nil : text
    }

    // MARK: - Indexing

    /// Idempotent upsert of a single turn. Called synchronously after the
    /// chatHistory write commits. Non-throwing — logs errors internally; Stage A
    /// self-heal (A−B direction) picks up any write that fails here.
    ///
    /// A demo turn is written only while its demo run admits it
    /// (`DemoModeStore.admits`), checked inside the write: a demo's cleanup
    /// revokes the run before its memory purge, so the turn is either written
    /// before the purge and deleted by it, or refused (#231).
    func indexTurn(chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64, text: String, admission: DemoModeStore.Admission? = nil) {
        ensureReady()
        guard let dbPool else { return }
        do {
            let written = try dbPool.write { db -> Bool in
                guard DemoModeStore.admits(sessionId: sessionId, admission: admission) else { return false }
                try Self.writeTurn(db: db, chatHistoryId: chatHistoryId, sessionId: sessionId, role: role, dateMs: dateMs, text: text)
                return true
            }
            guard written else {
                BackgroundSyncLogger.logDebug("[MemoryIndex] indexTurn REFUSED id=\(chatHistoryId.prefix(20)): its demo has ended")
                return
            }
            if DebugModeManager.isLoggingEnabled() {
                let head = String(text.prefix(80)).replacingOccurrences(of: "\n", with: "\\n")
                BackgroundSyncLogger.logDebug("[MemoryIndex] indexTurn WRITE id=\(chatHistoryId.prefix(20)) sid=\(sessionId?.prefix(30) ?? "nil") role=\(role) chars=\(text.count) head=\(head)")
            }
        } catch {
            // Suspension abort (ADR-IOS-041) is benign — Stage A re-indexes the
            // missing turn on the next wake's set-diff. Don't log it as a failure.
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logDebug("[MemoryIndex] indexTurn(\(chatHistoryId.prefix(20))) failed: \(error)")
            }
        }
    }

    /// Bulk variant for Stage A self-heal. One transaction covers all turns.
    func indexTurns(_ entries: [(chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64, text: String)]) {
        ensureReady()
        guard let dbPool, !entries.isEmpty else { return }
        do {
            try dbPool.write { db in
                for e in entries {
                    try Self.writeTurn(db: db, chatHistoryId: e.chatHistoryId, sessionId: e.sessionId, role: e.role, dateMs: e.dateMs, text: e.text)
                }
            }
            BackgroundSyncLogger.logDebug("[MemoryIndex] indexTurns WRITE count=\(entries.count)")
        } catch {
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logDebug("[MemoryIndex] indexTurns(count=\(entries.count)) failed: \(error)")
            }
        }
    }

    /// Single-turn write inside a GRDB write transaction. Idempotent:
    /// on existing `chatHistoryId` → bump epoch, delete prior fts/meta/vec,
    /// insert fresh fts/meta with `embeddingComplete = 0`.
    ///
    /// `nonisolated static` so it runs on the caller's (GRDB write-queue's)
    /// executor without hopping isolation — required because Swift 6 forbids
    /// `self.method(...)` calls from inside a `@Sendable` write closure.
    private nonisolated static func writeTurn(
        db: Database,
        chatHistoryId: String,
        sessionId: String?,
        role: String,
        dateMs: Int64,
        text: String
    ) throws {
        var nextEpoch: Int64 = 1
        if let row = try Row.fetchOne(
            db,
            sql: "SELECT rowid, indexEpoch FROM memory_meta WHERE chatHistoryId = ?",
            arguments: [chatHistoryId]
        ) {
            let oldRowid: Int64 = row["rowid"]
            let oldEpoch: Int64 = row["indexEpoch"]
            nextEpoch = oldEpoch &+ 1
            // DELETE vec first so no dangling vec row points at a freed rowid.
            try db.execute(sql: "DELETE FROM memory_vec WHERE rowid = ?", arguments: [oldRowid])
            try db.execute(sql: "DELETE FROM memory_meta WHERE rowid = ?", arguments: [oldRowid])
            try db.execute(sql: "DELETE FROM memory_fts WHERE rowid = ?", arguments: [oldRowid])
        }

        try db.execute(sql: "INSERT INTO memory_fts(content) VALUES (?)", arguments: [text])
        let newRowid = db.lastInsertedRowID
        try db.execute(sql: """
            INSERT INTO memory_meta(rowid, chatHistoryId, sessionId, role, dateMs, indexEpoch, embeddingComplete)
            VALUES (?, ?, ?, ?, ?, ?, 0)
            """, arguments: [newRowid, chatHistoryId, sessionId, role, dateMs, nextEpoch])
    }

    // MARK: - Delete

    /// Idempotent delete by chatHistoryId. Called from `ChatStore.deleteTurns` /
    /// `deleteHistoryTurns` after the chatHistory delete succeeds, and from
    /// Stage A self-heal's orphan (B−A) direction.
    func deleteTurns(chatHistoryIds: [String]) {
        ensureReady()
        guard let dbPool, !chatHistoryIds.isEmpty else { return }
        do {
            var deletedCount = 0
            try dbPool.write { db in
                let placeholders = Array(repeating: "?", count: chatHistoryIds.count).joined(separator: ",")
                let rowids = try Int64.fetchAll(
                    db,
                    sql: "SELECT rowid FROM memory_meta WHERE chatHistoryId IN (\(placeholders))",
                    arguments: StatementArguments(chatHistoryIds)
                )
                guard !rowids.isEmpty else { return }
                deletedCount = rowids.count
                let rowidPlaceholders = Array(repeating: "?", count: rowids.count).joined(separator: ",")
                // Order: vec → meta → fts (matches writeTurn's DELETE order on reindex).
                try db.execute(sql: "DELETE FROM memory_vec WHERE rowid IN (\(rowidPlaceholders))", arguments: StatementArguments(rowids))
                try db.execute(sql: "DELETE FROM memory_meta WHERE rowid IN (\(rowidPlaceholders))", arguments: StatementArguments(rowids))
                try db.execute(sql: "DELETE FROM memory_fts WHERE rowid IN (\(rowidPlaceholders))", arguments: StatementArguments(rowids))
            }
            BackgroundSyncLogger.logDebug("[MemoryIndex] deleteTurns requested=\(chatHistoryIds.count) deleted=\(deletedCount)")
        } catch {
            // Background-reachable (Stage A orphan prune). A suspension abort
            // (ADR-IOS-041) is benign — the prune re-runs on the next wake.
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logDebug("[MemoryIndex] deleteTurns failed: \(error)")
            }
        }
    }

    /// Wipe everything — called by `ChatStore.clearAll`. Users expect "Clear
    /// History" to remove memory as well; otherwise `memory_search` keeps
    /// surfacing cleared content, which is a privacy regression.
    func deleteAll() {
        do {
            try deleteAllThrowing()
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] deleteAll failed: \(error)")
        }
    }

    /// Throwing variant for destructive Settings/factory-reset paths that must
    /// never report success while the local-only memory index still contains
    /// deleted conversations.
    func deleteAllThrowing() throws {
        if !isInitialized { try initialize() }
        guard let dbPool else { throw MemoryIndexError.unavailable }
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM memory_vec")
            try db.execute(sql: "DELETE FROM memory_meta")
            try db.execute(sql: "DELETE FROM memory_fts")
        }
        BackgroundSyncLogger.logDebug("[MemoryIndex] Cleared all memory turns")
    }

    /// Purge memory rows whose `sessionId` starts with the given prefix.
    /// Demo Mode uses session IDs prefixed `"demo:"` so this scopes the wipe
    /// to demo content only — production memory survives.
    /// Throws unless every matching row is gone, so a caller can refuse to go on
    /// (a demo start does) while the rows stay searchable.
    func purgeForSessionPrefix(_ prefix: String) throws {
        ensureReady()
        guard let dbPool else { throw MemoryIndexError.unavailable }
        do {
            try dbPool.write { db in
                let pattern = "\(prefix)%"
                let rowids = try Int64.fetchAll(
                    db,
                    sql: "SELECT rowid FROM memory_meta WHERE sessionId LIKE ?",
                    arguments: [pattern]
                )
                for rowid in rowids {
                    try db.execute(sql: "DELETE FROM memory_vec WHERE rowid = ?", arguments: [rowid])
                    try db.execute(sql: "DELETE FROM memory_fts WHERE rowid = ?", arguments: [rowid])
                }
                try db.execute(
                    sql: "DELETE FROM memory_meta WHERE sessionId LIKE ?",
                    arguments: [pattern]
                )
            }
            BackgroundSyncLogger.logDebug("[MemoryIndex] purgeForSessionPrefix(\(prefix)) done")
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] purgeForSessionPrefix failed: \(error)")
            throw error
        }
    }

    /// Moves the memory rows of each followed chat session to its new id, both
    /// stored forms (`ChatStore.storedForms`): the session follows its email
    /// (`ChatStore.followRekeyedEmails` moved the turns and history in the
    /// re-key's transaction; this database is a separate file, so its copy
    /// moves after that commit). Bounded by `idx_memory_meta_sessionId`.
    func followSessions(_ sessions: [(old: String, new: String)]) {
        guard !sessions.isEmpty else { return }
        ensureReady()
        guard let dbPool else { return }
        do {
            try dbPool.write { db in
                for session in sessions {
                    for (oldForm, newForm) in zip(
                        ChatStore.storedForms(ofSessionId: session.old),
                        ChatStore.storedForms(ofSessionId: session.new)) {
                        try db.execute(
                            sql: "UPDATE memory_meta SET sessionId = ? WHERE sessionId = ?",
                            arguments: [newForm, oldForm])
                    }
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] followSessions failed for \(sessions.count) session(s): \(error)")
        }
    }

    // MARK: - Self-heal introspection

    /// All chatHistory IDs known to memory.db. Used by Stage A self-heal's
    /// set-diff (both directions: A−B for missing, B−A for orphan).
    func knownChatHistoryIds() -> Set<String> {
        ensureReady()
        guard let dbPool else { return [] }
        do {
            let ids = try dbPool.read { db in
                try String.fetchAll(db, sql: "SELECT chatHistoryId FROM memory_meta")
            }
            BackgroundSyncLogger.logDebug("[MemoryIndex] knownChatHistoryIds returning \(ids.count) ids")
            return Set(ids)
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] knownChatHistoryIds failed: \(error)")
            return []
        }
    }

    // MARK: - Queue-facing helpers

    /// Queue's `repopulateFromDatabase` probe. Uses partial index
    /// `idx_memory_meta_embeddingComplete` (WHERE embeddingComplete = 0) —
    /// O(pending), not O(corpus).
    func pendingEmbeddingChatHistoryIds(limit: Int) -> [String] {
        ensureReady()
        guard let dbPool else { return [] }
        do {
            let ids = try dbPool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT chatHistoryId FROM memory_meta
                    WHERE embeddingComplete = 0
                    ORDER BY dateMs DESC
                    LIMIT ?
                    """, arguments: [limit])
            }
            if DebugModeManager.isLoggingEnabled() {
                let preview = ids.prefix(5).map { $0.prefix(20) }.joined(separator: ",")
                BackgroundSyncLogger.logDebug("[MemoryIndex] pendingEmbeddingChatHistoryIds(limit=\(limit)) returning \(ids.count) ids [\(preview)\(ids.count > 5 ? ",..." : "")]")
            }
            return ids
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] pendingEmbeddingChatHistoryIds failed: \(error)")
            return []
        }
    }

    /// Bulk read of FTS content + rowid + indexEpoch for the embedding queue's
    /// `processBatch`. One JOIN against `chatHistoryId` unique index — no scan.
    func ftsContentWithEpochs(chatHistoryIds: [String]) -> [String: (rowid: Int64, indexEpoch: Int64, content: String)] {
        ensureReady()
        guard let dbPool, !chatHistoryIds.isEmpty else { return [:] }
        do {
            let result = try dbPool.read { db -> [String: (rowid: Int64, indexEpoch: Int64, content: String)] in
                let placeholders = Array(repeating: "?", count: chatHistoryIds.count).joined(separator: ",")
                let sql = """
                    SELECT meta.chatHistoryId, meta.rowid, meta.indexEpoch, fts.content
                    FROM memory_fts fts
                    JOIN memory_meta meta ON fts.rowid = meta.rowid
                    WHERE meta.chatHistoryId IN (\(placeholders))
                    """
                var out: [String: (rowid: Int64, indexEpoch: Int64, content: String)] = [:]
                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(chatHistoryIds))
                for row in rows {
                    guard let cid = row["chatHistoryId"] as String? else { continue }
                    let rid: Int64 = row["rowid"]
                    let epoch: Int64 = row["indexEpoch"]
                    let content: String = row["content"]
                    out[cid] = (rowid: rid, indexEpoch: epoch, content: content)
                }
                return out
            }
            if DebugModeManager.isLoggingEnabled() {
                let missing = chatHistoryIds.filter { result[$0] == nil }.count
                BackgroundSyncLogger.logDebug("[MemoryIndex] ftsContentWithEpochs requested=\(chatHistoryIds.count) returned=\(result.count) missing=\(missing)")
            }
            return result
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] ftsContentWithEpochs failed: \(error)")
            return [:]
        }
    }

    /// Bulk store embeddings with epoch-stamp race check. For each pair:
    /// - Re-read current (rowid, indexEpoch) from memory_meta by chatHistoryId.
    /// - If current epoch != observedEpoch → turn was re-indexed mid-flight;
    ///   skip the write and return the id in `skippedRace`.
    /// - Else DELETE stale vec, INSERT new vec, UPDATE embeddingComplete = 1.
    /// Returns (committed, skippedRace). Queue marks skippedRace items
    /// shouldRetry:true so the next drain picks up fresh content.
    func storeEmbeddings(_ pairs: [(chatHistoryId: String, observedEpoch: Int64, embedding: [Float])]) -> (committed: [String], skippedRace: [String]) {
        ensureReady()
        guard let dbPool, !pairs.isEmpty else { return ([], []) }
        var committed: [String] = []
        var skippedRace: [String] = []
        var missing: [String] = []
        do {
            try dbPool.write { db in
                for pair in pairs {
                    guard let row = try Row.fetchOne(
                        db,
                        sql: "SELECT rowid, indexEpoch FROM memory_meta WHERE chatHistoryId = ?",
                        arguments: [pair.chatHistoryId]
                    ) else {
                        missing.append(pair.chatHistoryId)
                        continue
                    }
                    let currentRowid: Int64 = row["rowid"]
                    let currentEpoch: Int64 = row["indexEpoch"]
                    if currentEpoch != pair.observedEpoch {
                        skippedRace.append(pair.chatHistoryId)
                        continue
                    }
                    let blob = pair.embedding.withUnsafeBytes { Data($0) }
                    try db.execute(sql: "DELETE FROM memory_vec WHERE rowid = ?", arguments: [currentRowid])
                    try db.execute(
                        sql: "INSERT INTO memory_vec(rowid, embedding) VALUES (?, ?)",
                        arguments: [currentRowid, blob]
                    )
                    try db.execute(
                        sql: "UPDATE memory_meta SET embeddingComplete = 1 WHERE rowid = ?",
                        arguments: [currentRowid]
                    )
                    committed.append(pair.chatHistoryId)
                }
            }
            BackgroundSyncLogger.logDebug("[MemoryIndex] storeEmbeddings pairs=\(pairs.count) committed=\(committed.count) skippedRace=\(skippedRace.count) missing=\(missing.count)")
        } catch {
            // Background embedding write. A suspension abort (ADR-IOS-041) is
            // benign — these turns stay embeddingComplete=0 and re-embed next wake.
            if !error.isDatabaseSuspensionAbort {
                BackgroundSyncLogger.logDebug("[MemoryIndex] storeEmbeddings failed: \(error)")
            }
        }
        return (committed, skippedRace)
    }

    // MARK: - Listing (ChatHistoryView default view)

    /// Reverse-chronological listing used by the ChatHistoryView default view.
    /// Returns per-turn rows with empty `snippet` (the UI uses `content`
    /// directly when no search is active). Caller groups by `sessionId` for
    /// rendering.
    func listTurns(limit: Int) -> [MemoryHit] {
        ensureReady()
        return recentTurns(limit: limit, fromMs: nil, toMs: nil, demoActive: nil)
    }

    /// The newest turns first, up to `limit`, within the optional dateMs window;
    /// `demoActive` scopes them as a search is scoped (ADR-IOS-038), nil lists
    /// every turn (the ChatHistoryView listing).
    private func recentTurns(limit: Int, fromMs: Int64?, toMs: Int64?, demoActive: Bool?) -> [MemoryHit] {
        guard let dbPool else { return [] }
        do {
            return try dbPool.read { db in
                var sql = """
                    SELECT meta.chatHistoryId, meta.sessionId, meta.role, meta.dateMs, fts.content
                    FROM memory_meta meta
                    JOIN memory_fts fts ON fts.rowid = meta.rowid
                    WHERE 1 = 1
                    """
                var args: [DatabaseValueConvertible?] = []
                if let demoActive {
                    sql += " AND \(Self.demoScopeSQL(demoActive: demoActive, alias: "meta"))"
                }
                if let fromMs {
                    sql += " AND meta.dateMs >= ?"
                    args.append(fromMs)
                }
                if let toMs {
                    sql += " AND meta.dateMs <= ?"
                    args.append(toMs)
                }
                sql += " ORDER BY meta.dateMs DESC LIMIT ?"
                args.append(limit)
                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
                return rows.map { row in
                    MemoryHit(
                        chatHistoryId: row["chatHistoryId"],
                        sessionId: row["sessionId"] as String?,
                        role: row["role"],
                        dateMs: row["dateMs"],
                        content: row["content"],
                        snippet: "",
                        textScore: 0,
                        vectorScore: 0,
                        finalScore: 0
                    )
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] recentTurns failed: \(error)")
            return []
        }
    }

    // MARK: - Search (hybrid FTS + vec, per-turn)

    /// SQL predicate scoping memory rows per demo state (ADR-IOS-038). Demo
    /// chat turns carry the `demo:` sessionId prefix: demo mode searches ONLY
    /// them; normal mode never sees them (NULL sessionId = legacy real rows).
    /// Index-friendly half-open range form; static + pure for tests.
    nonisolated static func demoScopeSQL(demoActive: Bool, alias: String) -> String {
        demoActive
            ? "\(alias).sessionId >= 'demo:' AND \(alias).sessionId < 'demo;'"
            : "(\(alias).sessionId IS NULL OR \(alias).sessionId < 'demo:' OR \(alias).sessionId >= 'demo;')"
    }

    /// Hybrid memory search with FTS5 + sqlite-vec, returning per-turn hits.
    /// Each `MemoryHit` corresponds to a single chatHistory turn. A session
    /// with three matching turns produces three independently-ranked hits.
    ///
    /// - `fromMs` / `toMs`: optional dateMs window.
    /// - `limit`: post-merge cap; per-leg candidate expansion = limit × SearchConfig.candidateMultiplier.
    /// - `demoActive`: the demo scope (ADR-IOS-038), read once by the caller so
    ///   both legs, and the caller's cache, use the same one.
    /// - `ids`: keyed ids the keyword leg also matches, each as a whole word, ORed with the query's words: an
    ///   assistant turn is stored with each hidden value as its id, so a search for the value searches its ids too. An
    ///   empty query ignores them (the listing).
    func search(query: String, ids: [String] = [], fromMs: Int64? = nil, toMs: Int64? = nil, limit: Int, demoActive: Bool) -> [MemoryHit] {
        ensureReady()
        guard dbPool != nil else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // No query lists the most recent turns, newest first, as the native-fts
        // helper TB uses does for an empty query ("what have we discussed").
        guard !trimmed.isEmpty else {
            return recentTurns(limit: limit, fromMs: fromMs, toMs: toMs, demoActive: demoActive)
        }

        // Query embedding — graceful nil on any failure (the search then answers by keyword).
        var queryEmbedding: [Float]?
        if let embedService = EmbeddingService.shared {
            do {
                queryEmbedding = try embedService.embed(trimmed)
            } catch {
                BackgroundSyncLogger.logDebug("[MemoryIndex] Query embedding failed: \(error)")
            }
        }
        return hybridSearch(query: trimmed, ids: ids, queryEmbedding: queryEmbedding, fromMs: fromMs, toMs: toMs, limit: limit,
                            demoActive: demoActive)
    }

    /// The hybrid part of `search`, given the trimmed query and its embedding (nil: no vector leg).
    /// Call it through `search`, which answers an empty query with the recent turns.
    func hybridSearch(query trimmed: String, ids: [String] = [], queryEmbedding: [Float]?, fromMs: Int64?, toMs: Int64?, limit: Int,
                      demoActive: Bool) -> [MemoryHit] {
        ensureReady()
        guard let dbPool else { return [] }
        let candidateLimit = limit * SearchConfig.candidateMultiplier

        // FTS5 candidates — ORDER BY rank ASC, meta.dateMs DESC.
        var ftsCandidates: [(rowid: Int64, rank: Double, snippet: String, content: String, chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64)] = []
        do {
            ftsCandidates = try dbPool.read { db in
                var sql = """
                    SELECT fts.rowid, fts.content, meta.chatHistoryId, meta.sessionId, meta.role, meta.dateMs,
                           snippet(memory_fts, 0, '\(SearchConfig.snippetMarkOpen)', '\(SearchConfig.snippetMarkClose)', '…', \(SearchConfig.snippetTokens)) AS snippet,
                           bm25(memory_fts) AS rank
                    FROM memory_fts fts
                    JOIN memory_meta meta ON fts.rowid = meta.rowid
                    WHERE memory_fts MATCH ?
                      AND \(Self.demoScopeSQL(demoActive: demoActive, alias: "meta"))
                    """
                var args: [DatabaseValueConvertible?] = [ftsQuery(trimmed, ids: ids)]
                if let fromMs {
                    sql += " AND meta.dateMs >= ?"
                    args.append(fromMs)
                }
                if let toMs {
                    sql += " AND meta.dateMs <= ?"
                    args.append(toMs)
                }
                sql += " ORDER BY rank ASC, meta.dateMs DESC LIMIT ?"
                args.append(candidateLimit)

                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
                return rows.map { row in
                    (
                        rowid: row["rowid"],
                        rank: (row["rank"] as Double?) ?? 0.0,
                        snippet: (row["snippet"] as String?) ?? "",
                        content: (row["content"] as String?) ?? "",
                        chatHistoryId: (row["chatHistoryId"] as String?) ?? "",
                        sessionId: row["sessionId"] as String?,
                        role: (row["role"] as String?) ?? "",
                        dateMs: (row["dateMs"] as Int64?) ?? 0
                    )
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] FTS candidate fetch failed: \(error)")
        }

        // Vector candidates within the dates; empty without a query embedding.
        var vecCandidates: [(Int64, Double)] = []
        if let queryEmbedding {
            vecCandidates = searchVecCandidates(queryEmbedding: queryEmbedding, limit: candidateLimit, demoActive: demoActive,
                                                fromMs: fromMs, toMs: toMs)
        }

        if DebugModeManager.isLoggingEnabled() {
            let ftsMatchArg = ftsQuery(trimmed)
            // Snapshot current table sizes for diagnostics.
            var vecTableSize = -1
            var metaTableSize = -1
            _ = try? dbPool.read { db in
                vecTableSize = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_vec") ?? -1
                metaTableSize = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_meta") ?? -1
            }
            BackgroundSyncLogger.logDebug("[MemoryIndex] search q='\(trimmed.prefix(60))' ftsMatchArg=\(ftsMatchArg) ftsCands=\(ftsCandidates.count) vecCands=\(vecCandidates.count) vecTableSize=\(vecTableSize) metaTableSize=\(metaTableSize) fromMs=\(fromMs.map(String.init) ?? "nil") toMs=\(toMs.map(String.init) ?? "nil") limit=\(limit) candLimit=\(candidateLimit) embedSvc=\(EmbeddingService.shared != nil)")
        }

        // Both-legs-empty short-circuit.
        if ftsCandidates.isEmpty && vecCandidates.isEmpty {
            BackgroundSyncLogger.logDebug("[MemoryIndex] search RESULT 0 hits (both legs empty)")
            return []
        }

        // FTS-only fallback when no vector lies within the dates (or the vec table is
        // empty: steady state during initial backfill, or when EmbeddingService is unavailable).
        if vecCandidates.isEmpty {
            let hits = assembleFTSOnly(Array(ftsCandidates.prefix(limit)))
            BackgroundSyncLogger.logDebug("[MemoryIndex] search RESULT \(hits.count) hits (FTS-only fallback)")
            return hits
        }

        // Merge via HybridMerge with memory weights; equal matches newer first. The merge needs each
        // candidate's date: vector-only ones are read in one query. A failed read leaves them out, as a
        // failed `fetchMetaForRowids` below does.
        let textPairs: [(Int64, Double)] = ftsCandidates.map { ($0.rowid, $0.rank) }
        var dates = Dictionary(ftsCandidates.map { ($0.rowid, $0.dateMs) }, uniquingKeysWith: { first, _ in first })
        let vectorOnly = vecCandidates.map(\.0).filter { dates[$0] == nil }
        do {
            dates.merge(try dbPool.read { db in try SearchIndex.fetchDates(db, metaTable: "memory_meta", rowids: vectorOnly) },
                        uniquingKeysWith: { first, _ in first })
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] date lookup of \(vectorOnly.count) vector-only candidates failed: \(error)")
        }
        let merged = HybridMerge.mergeResults(
            textResults: textPairs,
            vectorResults: vecCandidates,
            dates: dates,
            vectorWeight: SearchConfig.memoryVectorWeight,
            textWeight: SearchConfig.memoryTextWeight,
            sort: .relevance,
            limit: limit
        )
        BackgroundSyncLogger.logDebug("[MemoryIndex] search merged=\(merged.count) (hybrid via HybridMerge)")

        // Assemble results. FTS hits carry full payload already; vec-only hits need
        // a batched JOIN lookup on rowid.
        var ftsMap: [Int64: (content: String, chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64, snippet: String)] = [:]
        for c in ftsCandidates {
            ftsMap[c.rowid] = (c.content, c.chatHistoryId, c.sessionId, c.role, c.dateMs, c.snippet)
        }

        var vecOnlyRowids: [Int64] = []
        for r in merged where ftsMap[r.rowid] == nil {
            vecOnlyRowids.append(r.rowid)
        }
        let vecOnlyMap = vecOnlyRowids.isEmpty ? [:] : fetchMetaForRowids(vecOnlyRowids)

        var results: [MemoryHit] = []
        for r in merged {
            if let fts = ftsMap[r.rowid] {
                results.append(MemoryHit(
                    chatHistoryId: fts.chatHistoryId,
                    sessionId: fts.sessionId,
                    role: fts.role,
                    dateMs: fts.dateMs,
                    content: fts.content,
                    snippet: fts.snippet,
                    textScore: r.textScore,
                    vectorScore: r.vectorScore,
                    finalScore: r.finalScore
                ))
            } else if let meta = vecOnlyMap[r.rowid] {
                results.append(MemoryHit(
                    chatHistoryId: meta.chatHistoryId,
                    sessionId: meta.sessionId,
                    role: meta.role,
                    dateMs: meta.dateMs,
                    content: meta.content,
                    snippet: "",
                    textScore: r.textScore,
                    vectorScore: r.vectorScore,
                    finalScore: r.finalScore
                ))
            }
        }
        if DebugModeManager.isLoggingEnabled() {
            let ftsOnlyCount = results.filter { $0.vectorScore == 0 }.count
            let vecOnlyCount = results.filter { $0.textScore == 0 }.count
            let bothCount = results.count - ftsOnlyCount - vecOnlyCount
            BackgroundSyncLogger.logDebug("[MemoryIndex] search RESULT \(results.count) hits (fts-only=\(ftsOnlyCount) vec-only=\(vecOnlyCount) both=\(bothCount))")
        }
        return results
    }

    private func assembleFTSOnly(_ cands: [(rowid: Int64, rank: Double, snippet: String, content: String, chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64)]) -> [MemoryHit] {
        cands.map { c in
            let textScore = HybridMerge.bm25RankToScore(c.rank)
            let finalScore = SearchConfig.memoryTextWeight * textScore
            return MemoryHit(
                chatHistoryId: c.chatHistoryId,
                sessionId: c.sessionId,
                role: c.role,
                dateMs: c.dateMs,
                content: c.content,
                snippet: c.snippet,
                textScore: textScore,
                vectorScore: 0,
                finalScore: finalScore
            )
        }
    }

    /// Batched lookup of `(content, chatHistoryId, sessionId, role, dateMs)` for vec-only hits.
    private func fetchMetaForRowids(_ rowids: [Int64]) -> [Int64: (content: String, chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64)] {
        guard let dbPool, !rowids.isEmpty else { return [:] }
        do {
            return try dbPool.read { db in
                let placeholders = Array(repeating: "?", count: rowids.count).joined(separator: ",")
                let sql = """
                    SELECT fts.rowid, fts.content, meta.chatHistoryId, meta.sessionId, meta.role, meta.dateMs
                    FROM memory_fts fts
                    JOIN memory_meta meta ON fts.rowid = meta.rowid
                    WHERE fts.rowid IN (\(placeholders))
                    """
                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(rowids))
                var out: [Int64: (content: String, chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64)] = [:]
                for row in rows {
                    let rid: Int64 = row["rowid"]
                    out[rid] = (
                        content: (row["content"] as String?) ?? "",
                        chatHistoryId: (row["chatHistoryId"] as String?) ?? "",
                        sessionId: row["sessionId"] as String?,
                        role: (row["role"] as String?) ?? "",
                        dateMs: (row["dateMs"] as Int64?) ?? 0
                    )
                }
                return out
            }
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] fetchMetaForRowids failed: \(error)")
            return [:]
        }
    }

    /// Vector KNN query. Uses writer connection to avoid sqlite-vec vtab lifecycle issues
    /// (matches `SearchIndex.searchVecCandidates`). With dates (either bound, each inclusive),
    /// sqlite-vec searches only the turns dated within them (`rowid IN`), so nearer turns outside
    /// them never take the `limit` places. Mirrors tabmail-native-fts#26 (ADR-NF-016).
    /// Internal (not private) so tests can exercise the KNN-subquery + meta
    /// JOIN shape against a real vec0 table — a planner rejection here would
    /// otherwise degrade to FTS-only silently (do/catch → []).
    func searchVecCandidates(queryEmbedding: [Float], limit: Int, demoActive: Bool,
                             fromMs: Int64? = nil, toMs: Int64? = nil) -> [(Int64, Double)] {
        guard let dbPool else { return [] }
        let blob = queryEmbedding.withUnsafeBytes { Data($0) }
        let withinDates = fromMs == nil && toMs == nil
            ? ""
            : " AND rowid IN (SELECT rowid FROM memory_meta WHERE dateMs >= ? AND dateMs <= ?)"
        var arguments: StatementArguments = [blob, limit]
        if !withinDates.isEmpty {
            arguments += [fromMs ?? Int64.min, toMs ?? Int64.max]
        }
        do {
            let (pairs, distances) = try dbPool.writeWithoutTransaction { db -> ([(Int64, Double)], [Double]) in
                // KNN runs in the inner select (vec0 MATCH + k constraint);
                // the demo scope filters the k results via a meta join. Demo
                // isolation over recall: out-of-scope KNN hits are dropped
                // rather than backfilled.
                let rows = try Row.fetchAll(db, sql: """
                    SELECT v.rowid AS rowid, v.distance AS distance
                    FROM (SELECT rowid, distance FROM memory_vec WHERE embedding MATCH ? AND k = ?\(withinDates)) v
                    JOIN memory_meta meta ON meta.rowid = v.rowid
                    WHERE \(Self.demoScopeSQL(demoActive: demoActive, alias: "meta"))
                    """, arguments: arguments)
                var pairs: [(Int64, Double)] = []
                var ds: [Double] = []
                for row in rows {
                    guard let rowid = row["rowid"] as Int64?,
                          let distance = row["distance"] as Double? else { continue }
                    pairs.append((rowid, distance))
                    ds.append(distance)
                }
                return (pairs, ds)
            }
            if DebugModeManager.isLoggingEnabled() {
                let minD = distances.min().map { String(format: "%.3f", $0) } ?? "nil"
                let maxD = distances.max().map { String(format: "%.3f", $0) } ?? "nil"
                BackgroundSyncLogger.logDebug("[MemoryIndex] searchVecCandidates k=\(limit) returned=\(pairs.count) distRange=[\(minD)…\(maxD)]")
            }
            return pairs
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] Vec search failed: \(error)")
            return []
        }
    }

    /// Normalize user query for FTS5 MATCH.
    ///
    /// Split the input into alphanumeric tokens, lowercase, append `*` for prefix
    /// matching against the `prefix='2 3 4'` index. Joined by spaces (implicit AND).
    /// Phrase quotes `"token"` DO NOT consult the prefix index — confirmed against
    /// `logmain.log` 2026-04-22 where `"mel"`→0 but `mel*`→hits.
    private func ftsQuery(_ query: String, ids: [String] = []) -> String {
        let tokens = query
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !$0.isEmpty }
        let words = tokens.isEmpty ? "\"\"" : tokens.map { "\($0)*" }.joined(separator: " ")
        // A keyed id is lower-case letters and digits only (the tokenizer splits a token at its brackets and `_`), so
        // quoting it cannot break the query.
        let matched = ids.filter { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) } }
        guard !matched.isEmpty else { return words }
        return "(\(words))" + matched.map { " OR \"\($0)\"" }.joined()
    }

    // MARK: - Read (TB-parity: session-bounded context window)

    /// Return a contiguous window of turns centered on the turn whose `dateMs`
    /// is closest to `timestampMs` within `± toleranceMs`. If the matched turn
    /// has a non-nil `sessionId`, the window is bounded to that session (using
    /// `idx_memory_meta_session_date`). If the matched turn has NULL
    /// `sessionId` (legacy pre-v11 rows), fall back to a pure time-window walk
    /// bounded by tolerance.
    ///
    /// Returns empty `[]` when no turn is within tolerance — the caller
    /// (`MemoryReadTool`) converts this to the TB-parity literal string.
    func readByTimestamp(timestampMs: Int64, toleranceMs: Int64, maxTurns: Int) -> [MemoryHit] {
        ensureReady()
        guard let dbPool else { return [] }
        // A window edge past Int64's range leaves that side unbounded.
        let (lower, lowerPast) = timestampMs.subtractingReportingOverflow(toleranceMs)
        let (upper, upperPast) = timestampMs.addingReportingOverflow(toleranceMs)
        let lowerBound = lowerPast ? Int64.min : lower
        let upperBound = upperPast ? Int64.max : upper
        // Demo isolation: the matched turn (and therefore the session window)
        // must come from the current mode's rows only.
        let scope = Self.demoScopeSQL(demoActive: DemoModeStore.isDemoActive, alias: "memory_meta")
        BackgroundSyncLogger.logDebug("[MemoryIndex] readByTimestamp target=\(timestampMs) tolMs=\(toleranceMs) maxTurns=\(maxTurns) window=[\(lowerBound), \(upperBound)]")

        do {
            return try dbPool.read { db in
                // Step 1: find the matched turn (closest dateMs to target within tolerance).
                // ORDER BY abs(dateMs - target) isn't SQLite-natural; use two ranked queries
                // (<= target and >= target) and pick the closer one.
                let beforeRow = try Row.fetchOne(db, sql: """
                    SELECT rowid, chatHistoryId, sessionId, role, dateMs
                    FROM memory_meta
                    WHERE dateMs >= ? AND dateMs <= ? AND \(scope)
                    ORDER BY dateMs DESC LIMIT 1
                    """, arguments: [lowerBound, timestampMs])
                let afterRow = try Row.fetchOne(db, sql: """
                    SELECT rowid, chatHistoryId, sessionId, role, dateMs
                    FROM memory_meta
                    WHERE dateMs > ? AND dateMs <= ? AND \(scope)
                    ORDER BY dateMs ASC LIMIT 1
                    """, arguments: [timestampMs, upperBound])

                let matched: Row?
                switch (beforeRow, afterRow) {
                case (let b?, let a?):
                    let bd: Int64 = b["dateMs"]
                    let ad: Int64 = a["dateMs"]
                    matched = abs(bd - timestampMs) <= abs(ad - timestampMs) ? b : a
                case (let b?, nil):
                    matched = b
                case (nil, let a?):
                    matched = a
                default:
                    matched = nil
                }

                guard let matched else {
                    BackgroundSyncLogger.logDebug("[MemoryIndex] readByTimestamp MATCH none (empty window)")
                    return []
                }

                let matchedSid = matched["sessionId"] as String?
                let matchedDate: Int64 = matched["dateMs"]

                // Step 2: window fetch.
                let windowRows: [Row]
                if let sid = matchedSid {
                    // Session-bounded: fetch up to maxTurns/2 before + maxTurns/2 after within the session.
                    let half = maxTurns / 2
                    let beforeTurns = try Row.fetchAll(db, sql: """
                        SELECT meta.chatHistoryId, meta.sessionId, meta.role, meta.dateMs, fts.content
                        FROM memory_meta meta
                        JOIN memory_fts fts ON fts.rowid = meta.rowid
                        WHERE meta.sessionId = ? AND meta.dateMs <= ?
                        ORDER BY meta.dateMs DESC LIMIT ?
                        """, arguments: [sid, matchedDate, half + 1])   // +1 to include matched turn
                    let afterTurns = try Row.fetchAll(db, sql: """
                        SELECT meta.chatHistoryId, meta.sessionId, meta.role, meta.dateMs, fts.content
                        FROM memory_meta meta
                        JOIN memory_fts fts ON fts.rowid = meta.rowid
                        WHERE meta.sessionId = ? AND meta.dateMs > ?
                        ORDER BY meta.dateMs ASC LIMIT ?
                        """, arguments: [sid, matchedDate, maxTurns - (beforeTurns.count)])
                    // Merge chronologically.
                    windowRows = beforeTurns.reversed() + afterTurns
                } else {
                    // NULL sessionId: fall back to pure time-window walk
                    // (same demo scope — the window must not straddle modes).
                    windowRows = try Row.fetchAll(db, sql: """
                        SELECT meta.chatHistoryId, meta.sessionId, meta.role, meta.dateMs, fts.content
                        FROM memory_meta meta
                        JOIN memory_fts fts ON fts.rowid = meta.rowid
                        WHERE meta.dateMs >= ? AND meta.dateMs <= ?
                          AND \(Self.demoScopeSQL(demoActive: DemoModeStore.isDemoActive, alias: "meta"))
                        ORDER BY meta.dateMs ASC LIMIT ?
                        """, arguments: [lowerBound, upperBound, maxTurns])
                }

                let hits = windowRows.map { row in
                    MemoryHit(
                        chatHistoryId: row["chatHistoryId"],
                        sessionId: row["sessionId"] as String?,
                        role: row["role"],
                        dateMs: row["dateMs"],
                        content: row["content"],
                        snippet: "",
                        textScore: 0,
                        vectorScore: 0,
                        finalScore: 0
                    )
                }
                BackgroundSyncLogger.logDebug("[MemoryIndex] readByTimestamp MATCH sid=\(matchedSid?.prefix(30) ?? "nil") matchedDate=\(matchedDate) window=\(hits.count) turns")
                return hits
            }
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryIndex] readByTimestamp failed: \(error)")
            return []
        }
    }
}

// MARK: - Test hooks
//
// Some test scenarios need to inject a pool against an in-memory database or a tmp
// path. Exposed as internal-visibility methods so unit tests can override without
// going through the main `initialize` path. NEVER call from production code.
extension MemoryIndex {
    /// Replace the internal pool with a test-provided one and run schema creation
    /// against it. After this call, `ensureReady` is a no-op. Tests should supply
    /// a pool configured with `tabmail_register_sqlite_vec_on_db` in prepareDatabase.
    func _testInstallPool(_ pool: DatabasePool) async throws {
        dbPool = pool
        try createSchema()
        _ = try await pool.write { db in
            try db.execute(sql: "PRAGMA user_version = \(Self.schemaVersion)")
        }
        isInitialized = true
    }

    /// Test-only: install pool AND run the v3 schema-version gate. Mirrors what
    /// production `initialize()` does (version check → drop stale tables → create
    /// v3 schema → stamp user_version). Use when the test seeds a pre-v3 schema
    /// on the pool and needs to verify the drop-and-rebuild works.
    func _testInstallPoolWithGate(_ pool: DatabasePool) async throws {
        dbPool = pool
        _ = try await pool.write { db in
            let currentVersion: Int32 = try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            if currentVersion < Self.schemaVersion {
                try db.execute(sql: "DROP TABLE IF EXISTS memory_vec")
                try db.execute(sql: "DROP TABLE IF EXISTS memory_meta")
                try db.execute(sql: "DROP TABLE IF EXISTS memory_fts")
            }
        }
        try createSchema()
        _ = try await pool.write { db in
            try db.execute(sql: "PRAGMA user_version = \(Self.schemaVersion)")
        }
        isInitialized = true
    }

    /// Reset to uninitialized state for teardown between tests.
    func _testReset() async {
        dbPool = nil
        isInitialized = false
    }

    /// Test introspection: row count in memory_meta.
    func _testMetaRowCount() -> Int {
        guard let dbPool else { return 0 }
        return (try? dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_meta") ?? 0
        }) ?? 0
    }

    /// Test introspection: row count in memory_vec.
    func _testVecRowCount() -> Int {
        guard let dbPool else { return 0 }
        return (try? dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_vec") ?? 0
        }) ?? 0
    }

    /// Test introspection: pull a snapshot of a memory_meta row by chatHistoryId.
    func _testMetaRow(chatHistoryId: String) -> (rowid: Int64, chatHistoryId: String, sessionId: String?, role: String, dateMs: Int64, indexEpoch: Int64, embeddingComplete: Int64)? {
        guard let dbPool else { return nil }
        return try? dbPool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT rowid, chatHistoryId, sessionId, role, dateMs, indexEpoch, embeddingComplete FROM memory_meta WHERE chatHistoryId = ?",
                arguments: [chatHistoryId]
            ) else { return nil }
            return (
                rowid: row["rowid"],
                chatHistoryId: row["chatHistoryId"],
                sessionId: row["sessionId"] as String?,
                role: row["role"],
                dateMs: row["dateMs"],
                indexEpoch: row["indexEpoch"],
                embeddingComplete: row["embeddingComplete"]
            )
        }
    }

    /// Test helper: fetch the FTS content for a chatHistoryId.
    func _testFTSContent(chatHistoryId: String) -> String? {
        guard let dbPool else { return nil }
        return try? dbPool.read { db in
            try String.fetchOne(db, sql: """
                SELECT fts.content FROM memory_fts fts
                JOIN memory_meta meta ON fts.rowid = meta.rowid
                WHERE meta.chatHistoryId = ?
                """, arguments: [chatHistoryId])
        }
    }

    /// Test helper: the schema version actually set on the memory.db file.
    func _testSchemaVersion() -> Int32 {
        guard let dbPool else { return -1 }
        return (try? dbPool.read { db in
            try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? -1
        }) ?? -1
    }
}
