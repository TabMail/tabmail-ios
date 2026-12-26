/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Darwin
import Foundation
import GRDB
import Testing
@testable import TabMail

/// The write-side proof for stored AI text kept with its hidden-value entries, through the `DBProof` harness on the
/// large proof database (all migrations). Each old variant runs what the code before the entries ran (old main's
/// statements, kept here as the oracle) on plain text; each new variant runs the production writers on the same rows
/// holding the stored form (each value its token) with two entries:
/// - an answer stored: the queue's summary write, the header and its cache entry (`MessageAICache.writeThrough`);
/// - the staged merge: the header's summary update and the cache entry's upsert, plus the entries' merge
///   (`NSEDataBridge.keepStagedValues`) on both;
/// - memory indexing: the turns' text into the memory full-text table (its production definition);
/// - deletes: account removal (`AccountManager.removeAccountRowsTxn`) and one batch of the AI cache purge;
/// and, against an absolute bar, the memory tool result's entries read (20 turns by key, decoded) and the
/// notification extension's per-message staging (time and memory).
/// Writes `<TABMAIL_DB_PROOF_DIR>/ios-privacy-encoded-storage/{writes,deletes}/report.txt` and `absolute.txt`.
/// Runs only when the test runner sets `TABMAIL_DB_PROOF_DIR`.
@Suite("Stored hidden-value entries, write side: old against new on the proof database", .serialized, .enabled(if: DBProof.outputDirectory != nil))
struct PrivacyValuesWriteProofTests {

    static let unit = "ios-privacy-encoded-storage"
    /// Emails written per timed run: one write is under the timer's noise, so each run writes this many.
    static let batch = 100
    /// The memory tool's result size.
    static let memoryHits = 20
    static let memoryTurns = 2_000
    /// The smallest proof account (iCloud, 3,000 emails), so each removal run stays short.
    static let removedAccount = 3
    static let expired = "2000-01-01 00:00:00.000"

    static let entries = PrivacyValuesReadProofTests.entriesJSON
    static let encoded = PrivacyValuesReadProofTests.encodedBlurb
    static let plain = PrivacyValuesReadProofTests.plainBlurb
    static let encodedTodos = "Reply with [CODE_h318hm4q7z] by Friday."
    static let plainTodos = "Reply with 482193 by Friday."

    struct Target: Sendable {
        let id: String
        let accountId: String
        let folderPath: String
        let rfc822MessageId: String
        var cacheKey: String { "\(accountId):\(folderPath):\(rfc822MessageId)" }
    }

    // MARK: Old main's writers (the oracle)

    /// `MessageAICache.writeThrough` before the entries: the same fields, no `keepValues`.
    static func oldWriteThrough(_ target: Target, blurb: String, todos: String, db: Database) throws {
        var cache = try MessageAICache.filter(Column("key") == target.cacheKey).fetchOne(db)
            ?? MessageAICache(key: target.cacheKey, rfc822MessageId: target.rfc822MessageId)
        if cache.rfc822MessageId?.isEmpty ?? true { cache.rfc822MessageId = target.rfc822MessageId }
        cache.summaryBlurb = blurb
        cache.summaryTextMessage = blurb
        cache.summaryTodos = todos
        cache.updatedAt = Date()
        try cache.save(db)
    }

    /// The merge's header summary update (unchanged by the entries).
    static let mergeHeaderSQL = """
        UPDATE messageHeader SET
            summaryBlurb = ?, summaryTodos = ?,
            reminderDate = ?, reminderTime = ?, reminderContent = ?,
            summaryTextMessage = ?
        WHERE id = ? AND (
            summaryBlurb IS NOT ? OR summaryTodos IS NOT ?
            OR reminderDate IS NOT ? OR reminderTime IS NOT ?
            OR reminderContent IS NOT ? OR summaryTextMessage IS NOT ?
        )
        """

    /// The merge's cache upsert (`NSEDataBridge.upsertAICacheFromStaging`'s statement, unchanged by the entries).
    static let mergeCacheSQL = """
        INSERT INTO messageAICache
            (key, rfc822MessageId, summaryBlurb, summaryTodos, reminderDate, reminderTime, reminderContent,
             summaryTextMessage, actionTag, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET
            rfc822MessageId = COALESCE(NULLIF(messageAICache.rfc822MessageId, ''), excluded.rfc822MessageId),
            summaryBlurb = excluded.summaryBlurb,
            summaryTodos = excluded.summaryTodos,
            reminderDate = excluded.reminderDate,
            reminderTime = excluded.reminderTime,
            reminderContent = excluded.reminderContent,
            summaryTextMessage = excluded.summaryTextMessage,
            actionTag = COALESCE(messageAICache.actionTag, excluded.actionTag),
            updatedAt = excluded.updatedAt
        WHERE summaryBlurb IS NOT excluded.summaryBlurb
           OR summaryTodos IS NOT excluded.summaryTodos
           OR reminderDate IS NOT excluded.reminderDate
           OR reminderTime IS NOT excluded.reminderTime
           OR reminderContent IS NOT excluded.reminderContent
           OR summaryTextMessage IS NOT excluded.summaryTextMessage
           OR (messageAICache.actionTag IS NULL AND excluded.actionTag IS NOT NULL)
           OR (NULLIF(messageAICache.rfc822MessageId, '') IS NULL
               AND NULLIF(excluded.rfc822MessageId, '') IS NOT NULL)
        """

    // MARK: Bodies

    /// The queue's summary write for each target: the header, then its cache entry.
    static func storeAnswers(_ targets: [Target], encoded: Bool, db: Database) throws -> Int {
        let values = encoded ? PrivacyValues(json: entries) : .empty
        let blurb = encoded ? Self.encoded : plain
        let todos = encoded ? encodedTodos : plainTodos
        for target in targets {
            guard var header = try MessageHeader.fetchOne(db, key: target.id) else { continue }
            header.summaryBlurb = blurb
            header.summaryTodos = todos
            header.summaryTextMessage = blurb
            if encoded {
                header.keepValues(adding: values, patterns: try MessageHeader.storedPatterns())
            }
            try header.save(db)
            if encoded {
                try MessageAICache.writeThrough(
                    accountId: target.accountId, folderPath: target.folderPath, rfc822MessageId: target.rfc822MessageId,
                    summaryBlurb: blurb, summaryTodos: todos, summaryTextMessage: blurb, values: values, db: db)
            } else {
                try oldWriteThrough(target, blurb: blurb, todos: todos, db: db)
            }
        }
        return targets.count
    }

    /// The merge's summary step for each target, the entries merged into the header and the cache entry when staged.
    static func mergeStaged(_ targets: [Target], encoded: Bool, db: Database) throws -> Int {
        let blurb = encoded ? Self.encoded : plain
        let todos = encoded ? encodedTodos : plainTodos
        let now = Date()
        var written = 0
        for target in targets {
            let fields: [DatabaseValueConvertible?] = [blurb, todos, nil, nil, nil, blurb]
            try db.execute(sql: mergeHeaderSQL, arguments: StatementArguments(fields + [target.id as DatabaseValueConvertible?] + fields))
            if db.changesCount > 0 {
                written += 1
                if encoded {
                    try NSEDataBridge.keepStagedValues(MessageHeader.self, key: target.id, staged: entries, db: db)
                }
            }
            try db.execute(sql: mergeCacheSQL, arguments: [
                target.cacheKey, target.rfc822MessageId, blurb, todos, nil, nil, nil, blurb, "reply", now,
            ])
            if encoded {
                try NSEDataBridge.keepStagedValues(MessageAICache.self, key: target.cacheKey, staged: entries, db: db)
            }
        }
        return written
    }

    /// One batch of the AI cache purge, as `SyncEngine.expireAICacheBatch` runs it.
    static func purgeBatch(_ db: Database) throws -> Int {
        let now = Date()
        let cutoff = Calendar.current.date(byAdding: .day, value: -SyncConfig.aiCacheOrphanGraceDays, to: now) ?? Date.distantPast
        let chunkSize = SyncConfig.pruneChunkSize
        let rows = try Row.fetchAll(db, sql: SyncEngine.aiCacheExpiredBatchSQL, arguments: [cutoff, chunkSize + 1])
        var handled = 0
        for row in rows.prefix(chunkSize) {
            let key: String = row["key"]
            let rfc822MessageId: String? = row["rfc822MessageId"]
            if try SyncEngine.aiCacheEntryHasEmail(key: key, rfc822MessageId: rfc822MessageId, db: db) {
                try db.execute(sql: "UPDATE messageAICache SET updatedAt = ? WHERE key = ?", arguments: [now, key])
            } else {
                try db.execute(sql: "DELETE FROM messageAICache WHERE key = ?", arguments: [key])
            }
            handled += 1
        }
        return handled
    }

    /// The rows a variant changed, for a body whose own count is not one.
    static func changes(_ db: Database, _ body: () throws -> Void) throws -> Int {
        let before = db.totalChangesCount
        try body()
        return db.totalChangesCount - before
    }

    // MARK: Setup

    /// Every fifth header holds a summary, and its cache entry exists, expired (so the purge has work); every fifth
    /// from the next one has an orphan cache entry (no email holds its Message-ID). With entries (new) or plain (old).
    static func cacheRows(encoded: Bool) -> [String] {
        let text = encoded ? Self.encoded : plain
        let values = encoded ? "'\(entries)'" : "NULL"
        return [
            "UPDATE messageHeader SET summaryBlurb = '\(text)', privacyValues = \(values) WHERE rowid % 5 = 0",
            """
            INSERT INTO messageAICache (key, rfc822MessageId, summaryBlurb, summaryTextMessage, updatedAt, privacyValues)
            SELECT accountId || ':' || folderPath || ':' || rfc822MessageId, rfc822MessageId, '\(text)', '\(text)',
                   '\(expired)', \(values)
            FROM messageHeader WHERE rowid % 5 = 0 AND rfc822MessageId IS NOT NULL AND rfc822MessageId != ''
            """,
            """
            INSERT INTO messageAICache (key, rfc822MessageId, summaryBlurb, summaryTextMessage, updatedAt, privacyValues)
            SELECT accountId || ':' || folderPath || ':orphan-' || rfc822MessageId, 'orphan-' || rfc822MessageId,
                   '\(text)', '\(text)', '\(expired)', \(values)
            FROM messageHeader WHERE rowid % 5 = 1 AND rfc822MessageId IS NOT NULL AND rfc822MessageId != ''
            """,
        ]
    }

    /// The memory full-text table, as `MemoryIndex.createSchema` defines it.
    static let memoryFTS = """
        CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(
            content,
            tokenize = "\(SearchConfig.ftsTokenize)",
            prefix = '2 3 4'
        )
        """

    static func memoryText(_ index: Int, encoded: Bool) -> String {
        (encoded ? Self.encoded : plain) + " Turn \(index). " + PrivacyValuesReadProofTests.chatFiller
    }

    static func targets(_ base: URL) throws -> [Target] {
        let queue = try DatabaseQueue(path: base.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, accountId, folderPath, rfc822MessageId FROM messageHeader
                WHERE accountId = ? AND rfc822MessageId IS NOT NULL AND rfc822MessageId != ''
                ORDER BY rowid LIMIT ?
                """, arguments: [DBProof.accountId(0), batch]).map {
                Target(id: $0["id"], accountId: $0["accountId"], folderPath: $0["folderPath"], rfc822MessageId: $0["rfc822MessageId"])
            }
        }
    }

    // MARK: Absolute rows

    /// The process's physical footprint, in bytes (what the extension's memory limit counts).
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    static func stagingMetadata(_ index: Int, prefix: String = "proof") -> NSEMessageMetadata {
        NSEMessageMetadata(
            messageId: "\(prefix)-\(index)", threadId: "t-\(prefix)-\(index)", rfc822MessageId: "\(prefix)-\(index)@example.com",
            senderName: "Sender", senderEmail: "sender@example.com",
            to: "recipient@example.com", cc: "", bcc: "", replyTo: nil,
            inReplyTo: nil, references: [], subject: "proof \(index)", snippet: "s",
            dateString: "", date: Date(), isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, providerLabels: ["INBOX"], folderPath: "INBOX")
    }

    /// One run of the extension's staging for `batch` messages: the header, the summary (with its entries when
    /// encoded), and the cached result a repeated push reads. Returns the per-message milliseconds and the largest
    /// footprint growth over the run.
    static func stagingRun(in root: URL, encoded: Bool) throws -> (perMessageMs: Double, peakGrowth: Int) {
        let dir = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        let queue = try #require(NSEStagingDB.open(path: path))
        defer { try? queue.close() }
        let blurb = encoded ? Self.encoded : plain
        let todos = encoded ? encodedTodos : plainTodos
        let start = footprint()
        var peak = start
        let began = DispatchTime.now().uptimeNanoseconds
        for index in 0..<batch {
            let meta = stagingMetadata(index)
            NSEStagingDB.stageHeader(db: queue, accountId: "acc1", accountEmail: "user@example.com",
                                     provider: "gmail", message: meta, historyId: "1")
            NSEStagingDB.stageSummary(db: queue, accountId: "acc1", message: meta,
                                      summaryBlurb: blurb, summaryTodos: todos, reminderDate: nil, reminderTime: nil,
                                      reminderContent: nil, summaryTextMessage: blurb,
                                      privacyValues: encoded ? entries : nil)
            _ = NSEStagingDB.getCachedResult(db: queue, accountId: "acc1", message: meta)
            peak = max(peak, footprint())
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
        return (elapsed / Double(batch), peak - start)
    }

    // MARK: The proof

    @Test("An answer stored, the staged merge, memory indexing, deletes, the memory tool result and the extension: old against new")
    func proof() throws {
        guard let output = DBProof.outputDirectory else { return }
        let root = output.appendingPathComponent(Self.unit, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = root.appendingPathComponent("proof-base.sqlite")
        try DBProof.build(at: base, shape: .large, anchor: Date())

        let targets = try Self.targets(base)
        #expect(targets.count == Self.batch)

        let turns = (0..<200).map { $0 }
        let writes = [
            DBProof.Mode(
                name: "an answer stored, \(Self.batch) summaries",
                kind: .write,
                old: DBProof.Variant(run: { db in try Self.storeAnswers(targets, encoded: false, db: db) }),
                new: DBProof.Variant(run: { db in try Self.storeAnswers(targets, encoded: true, db: db) })),
            DBProof.Mode(
                name: "the staged merge, \(Self.batch) summarised emails",
                kind: .write,
                old: DBProof.Variant(run: { db in try Self.mergeStaged(targets, encoded: false, db: db) }),
                new: DBProof.Variant(run: { db in try Self.mergeStaged(targets, encoded: true, db: db) })),
            DBProof.Mode(
                name: "memory indexing, \(turns.count) turns",
                kind: .write,
                old: DBProof.Variant(setupSQL: [Self.memoryFTS], run: { db in
                    for index in turns {
                        try db.execute(sql: "INSERT INTO memory_fts(content) VALUES (?)", arguments: [Self.memoryText(index, encoded: false)])
                    }
                    return turns.count
                }),
                new: DBProof.Variant(setupSQL: [Self.memoryFTS], run: { db in
                    for index in turns {
                        try db.execute(sql: "INSERT INTO memory_fts(content) VALUES (?)", arguments: [Self.memoryText(index, encoded: true)])
                    }
                    return turns.count
                })),
        ]
        let writeResults = try DBProof.compare(unit: "\(Self.unit)/writes", modes: writes, base: base, in: output)
        #expect(!writeResults.isEmpty)

        let removed = DBProof.accountId(Self.removedAccount)
        let deletes = [
            DBProof.Mode(
                name: "account removal, the \(Self.removedAccount + 1)th proof account",
                kind: .write,
                old: DBProof.Variant(setupSQL: Self.cacheRows(encoded: false), run: { db in
                    try Self.changes(db) { try AccountManager.removeAccountRowsTxn(db, accountId: removed, wasPrimary: false) }
                }),
                new: DBProof.Variant(setupSQL: Self.cacheRows(encoded: true), run: { db in
                    try Self.changes(db) { try AccountManager.removeAccountRowsTxn(db, accountId: removed, wasPrimary: false) }
                })),
            DBProof.Mode(
                name: "the AI cache purge, one batch",
                kind: .write,
                old: DBProof.Variant(setupSQL: Self.cacheRows(encoded: false), run: { db in try Self.purgeBatch(db) }),
                new: DBProof.Variant(setupSQL: Self.cacheRows(encoded: true), run: { db in try Self.purgeBatch(db) })),
        ]
        let deleteResults = try DBProof.compare(unit: "\(Self.unit)/deletes", modes: deletes, base: base, in: output)
        #expect(!deleteResults.isEmpty)

        // The memory tool result: its turns' entries read by key (`ChatStore.loadHistoryTurns(ids:)`'s statement) and
        // each turn decoded with them. Code before the entries read nothing here, so the bar is the added time.
        let memoryFile = root.appendingPathComponent("memory-turns.sqlite")
        let memorySetup = ["""
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < \(Self.memoryTurns - 1))
            INSERT INTO chatHistory (id, timestamp, role, content, userMessage, sessionId, chars, type, privacyValues)
            SELECT 'proof-history-' || i, 1700000000000 + i * 1000, CASE i % 2 WHEN 0 THEN 'user' ELSE 'assistant' END,
                   '\(Self.encoded) ' || i, NULL, 'proof-session-' || (i / 50), 80, 'normal', '\(Self.entries)'
            FROM n
            """]
        try DBProof.prepareVariantFile(base: base, setupSQL: memorySetup, statistics: .analyzed, at: memoryFile)
        let hitIds = (0..<Self.memoryHits).map { "proof-history-\($0 * (Self.memoryTurns / Self.memoryHits))" }
        let memoryRead = DBProof.Variant(run: { db in
            let placeholders = Array(repeating: "?", count: hitIds.count).joined(separator: ",")
            let turns = try ChatHistoryTurn.fetchAll(db, sql: "SELECT * FROM chatHistory WHERE id IN (\(placeholders))",
                                                     arguments: StatementArguments(hitIds))
            let shown = turns.map { PrivacyStoredText.decode($0.content, values: PrivacyValues(json: $0.privacyValues)) }
            return shown.count
        })
        _ = try DBProof.measure(memoryRead, kind: .read, file: memoryFile)
        var memoryRuns: [DBProof.RunCost] = []
        for _ in 0..<DBProof.repeats {
            memoryRuns.append(try DBProof.measure(memoryRead, kind: .read, file: memoryFile))
        }
        #expect(memoryRuns.allSatisfy { $0.resultRows == Self.memoryHits })
        let memoryMs = DBProof.Distribution(memoryRuns.map(\.wallMs))

        // The extension: the same staging with and without entries, interleaved so drift hits both.
        _ = try Self.stagingRun(in: root, encoded: false)
        _ = try Self.stagingRun(in: root, encoded: true)
        var oldStaging: [(perMessageMs: Double, peakGrowth: Int)] = []
        var newStaging: [(perMessageMs: Double, peakGrowth: Int)] = []
        for _ in 0..<DBProof.repeats {
            oldStaging.append(try Self.stagingRun(in: root, encoded: false))
            newStaging.append(try Self.stagingRun(in: root, encoded: true))
        }
        let oldPerMessage = DBProof.Distribution(oldStaging.map(\.perMessageMs))
        let newPerMessage = DBProof.Distribution(newStaging.map(\.perMessageMs))
        let peakAdded = (newStaging.map(\.peakGrowth).max() ?? 0) - (oldStaging.map(\.peakGrowth).max() ?? 0)

        let absolute = [
            "Absolute rows (\(DBProof.repeats) runs after one warm-up)",
            "",
            String(format: "Memory tool result: %d turns of %d read by key and decoded: median %.3f ms, p90 %.3f ms (bar: under 2 ms added p90; nothing was read here before), pages read %d.",
                   Self.memoryHits, Self.memoryTurns, memoryMs.median, memoryMs.p90, memoryRuns.last?.pagesRead ?? 0),
            String(format: "Notification extension, per message (header staged, summary staged, cached result read; %d messages a run): old median %.3f ms, p90 %.3f ms; new median %.3f ms, p90 %.3f ms; added p90 %.3f ms (bar: under 5 ms).",
                   Self.batch, oldPerMessage.median, oldPerMessage.p90, newPerMessage.median, newPerMessage.p90, newPerMessage.p90 - oldPerMessage.p90),
            "Notification extension, largest footprint growth over a run of \(Self.batch) messages: old \(oldStaging.map(\.peakGrowth).max() ?? 0) bytes, new \(newStaging.map(\.peakGrowth).max() ?? 0) bytes, added \(peakAdded) bytes (bar: under 1 MB). The entries one message stages: \(Self.entries.utf8.count) bytes.",
        ]
        try absolute.joined(separator: "\n").write(to: root.appendingPathComponent("absolute.txt"), atomically: true, encoding: .utf8)
    }

    // MARK: The whole merge

    /// One whole merge (`NSEDataBridge.performMerge`) of `batch` newly pushed emails the extension staged with their
    /// summary and action, on a fresh clone of the proof database: with entries and the stored form (new) or plain
    /// with no entries (old shape). Returns the merge's milliseconds and the headers it wrote with entries.
    static func wholeMergeRun(base: URL, root: URL, run: String, encoded: Bool) async throws -> (ms: Double, withEntries: Int) {
        let dir = root.appendingPathComponent("merge-\(run)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("app.sqlite")
        try FileManager.default.copyItem(at: base, to: file)
        let pool = try DatabasePool(path: file.path, configuration: AppDatabase.makeConfiguration())
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            try? pool.close()
        }
        let stagingPath = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: stagingPath))
        let staging = try #require(NSEStagingDB.open(path: stagingPath))
        let accountId = DBProof.accountId(0)
        let blurb = encoded ? Self.encoded : plain
        let todos = encoded ? encodedTodos : plainTodos
        for index in 0..<batch {
            let meta = stagingMetadata(index, prefix: "merge-\(run)")
            #expect(NSEStagingDB.persistProcessedMessage(
                db: staging, accountId: accountId, accountEmail: "proof0@example.com", provider: "gmail",
                message: meta, summaryBlurb: blurb, summaryTodos: todos, actionTag: "reply",
                reminderDate: nil, reminderTime: nil, reminderContent: nil, summaryTextMessage: blurb,
                privacyValues: encoded ? entries : nil, historyId: "1", aiCompleted: true, notified: false))
        }
        try staging.close()
        let began = DispatchTime.now().uptimeNanoseconds
        await NSEDataBridge.performMerge(stagingPathOverride: stagingPath)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
        let (merged, withEntries) = try await pool.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageHeader WHERE messageId LIKE ? AND summaryBlurb IS NOT NULL",
                              arguments: ["merge-\(run)-%"]) ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageHeader WHERE messageId LIKE ? AND privacyValues IS NOT NULL",
                              arguments: ["merge-\(run)-%"]) ?? 0)
        }
        #expect(merged == batch, "every staged email merged with its summary")
        return (ms, withEntries)
    }

    @Test("The whole merge of the extension's staged emails: old shape against new", .processGlobalState)
    func wholeMerge() async throws {
        guard let output = DBProof.outputDirectory else { return }
        let root = output.appendingPathComponent(Self.unit, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = root.appendingPathComponent("merge-base.sqlite")
        try DBProof.build(at: base, shape: .large, anchor: Date())
        defer { try? DBProof.removeDatabaseFiles(at: base) }

        _ = try await Self.wholeMergeRun(base: base, root: root, run: "warm-old", encoded: false)
        _ = try await Self.wholeMergeRun(base: base, root: root, run: "warm-new", encoded: true)
        var old: [Double] = []
        var new: [Double] = []
        var newEntries: [Int] = []
        for run in 0..<DBProof.repeats {
            old.append(try await Self.wholeMergeRun(base: base, root: root, run: "old-\(run)", encoded: false).ms)
            let result = try await Self.wholeMergeRun(base: base, root: root, run: "new-\(run)", encoded: true)
            new.append(result.ms)
            newEntries.append(result.withEntries)
        }
        #expect(newEntries.allSatisfy { $0 == Self.batch }, "the new runs kept every email's entries")
        let oldMs = DBProof.Distribution(old)
        let newMs = DBProof.Distribution(new)
        let report = [
            "The whole merge (NSEDataBridge.performMerge) of \(Self.batch) newly pushed emails, each staged with its summary and action, on a fresh clone of the large proof database per run (\(DBProof.repeats) runs a side after one warm-up, interleaved).",
            "Old shape: plain texts, no entries staged. New: the stored form with two entries each. Both run this build, so the entries lookup (keepStagedValues) runs on both sides; the old-main cost is the new time less that step's own measured cost (writes/report.txt, the staged merge row).",
            String(format: "old shape: median %.1f ms, p90 %.1f ms, spread %.1f ms", oldMs.median, oldMs.p90, oldMs.spread),
            String(format: "new:       median %.1f ms, p90 %.1f ms (p90 %+.1f%% of old shape)", newMs.median, newMs.p90, (newMs.p90 / oldMs.p90 - 1) * 100),
            "headers merged with entries in each new run: \(newEntries.map(String.init).joined(separator: ", "))",
        ]
        try report.joined(separator: "\n").write(to: root.appendingPathComponent("whole-merge.txt"), atomically: true, encoding: .utf8)
    }
}
