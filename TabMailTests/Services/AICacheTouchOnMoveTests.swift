// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Any movement of an email restarts its AI cache entry's orphan grace (#1833, ADR-IOS-114
/// decision 5): v120's two triggers on `messageHeader` set `updatedAt` = now on the entry under
/// the row's OLD key when the row is deleted, or when its account, folder, Message-ID or Inbox
/// state is written. So an email that leaves the device keeps its AI results for
/// `SyncConfig.aiCacheOrphanGraceDays` from its last movement, not from the last AI write.
///
/// Also proves the two properties the triggers must keep: no write loop (a header write makes
/// one cache write and nothing more), and a TTL that ends (an entry whose email is gone is
/// written by nothing, so the purge deletes it after the grace).
///
/// `.serialized, .processGlobalState`: the path tests swap `AppDatabase.shared`
/// (`ChangeApplyTests.withWorld`).
@Suite("Any movement of an email restarts its AI cache entry's grace", .serialized, .processGlobalState)
struct AICacheTouchOnMoveTests {

    static let accountId = "touch-account"
    static let rfc = "touch-1@example.com"
    static let otherRfc = "touch-2@example.com"
    static let otherAccountId = "touch-other-account"
    static let touchTriggers: Set<String> = [
        "messageHeader_touchAICacheOnDelete",
        "messageHeader_touchAICacheOnMove",
    ]

    /// An entry last written a day inside the grace: a purge two days later deletes it unless
    /// something touched it.
    static var almostExpired: Date {
        Date().addingTimeInterval(-Double(SyncConfig.aiCacheOrphanGraceDays - 1) * 86_400)
    }

    static func days(_ n: Int) -> Date { Date().addingTimeInterval(Double(n) * 86_400) }

    /// Whether `date` was written by this test's own touch, not left at its old time.
    static func isFresh(_ date: Date?) -> Bool {
        guard let date else { return false }
        return abs(date.timeIntervalSinceNow) < 120
    }

    // MARK: - A database with the app's configuration and the whole migration chain

    struct Env {
        let pool: DatabasePool
        let directory: URL
    }

    static func makeEnv() throws -> Env {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-cache-touch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path,
            configuration: AppDatabase.makeConfiguration())
        try AppDatabase.runMigrations(on: pool)
        try pool.write { db in
            var account = Account(emailAddress: "user@example.com", displayName: "User", provider: .imap)
            account.id = accountId
            try account.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId).insert(db)
            try Folder(name: "Archive", path: "Archive", role: .archive, accountId: accountId).insert(db)
            var other = Account(emailAddress: "other@example.com", displayName: "Other", provider: .imap)
            other.id = otherAccountId
            try other.insert(db)
        }
        return Env(pool: pool, directory: directory)
    }

    static func finish(_ env: Env) {
        TestDatabaseTeardown.closeThenUnlinkNow(pool: env.pool, directory: env.directory)
    }

    /// One email's header in `folderPath`, and its AI cache entry under that folder's key, last
    /// written at `updatedAt`. Returns the header id and the entry key.
    @discardableResult
    static func email(_ env: Env, uid: String, rfc: String, folderPath: String = "INBOX",
                      updatedAt: Date = almostExpired) throws -> (id: String, key: String) {
        let key = try #require(MessageAICache.cacheKey(accountId: accountId, folderPath: folderPath, rfc822MessageId: rfc))
        let id = try env.pool.write { db -> String in
            var header = MessageHeader(
                messageId: uid, subject: "s", from: "a@example.com", fromAddress: "a@example.com",
                to: "user@example.com", date: Date(), snippet: "",
                folderId: "\(accountId):\(folderPath)", accountId: accountId, folderPath: folderPath,
                isInInbox: folderPath == "INBOX")
            header.rfc822MessageId = rfc
            try header.insert(db)
            var entry = MessageAICache(key: key, rfc822MessageId: rfc)
            entry.summaryBlurb = "summary"
            entry.updatedAt = updatedAt
            try entry.insert(db)
            return header.id
        }
        return (id, key)
    }

    static func entry(_ env: Env, _ key: String) throws -> MessageAICache? {
        try env.pool.read { try MessageAICache.fetchOne($0, key: key) }
    }

    static func purge(_ env: Env, now: Date) async {
        await SyncEngine.runPurgeOrphanedAICache(
            dbPool: PrioritizedDatabase(pool: env.pool, priority: .background), now: now, checkpointWAL: {})
    }

    /// Counts every row write to `messageHeader` and `messageAICache` on the writer connection,
    /// through TEMP triggers (they live on that connection only, and write a TEMP table).
    static func installWriteCounter(_ db: Database) throws {
        try db.execute(sql: "CREATE TEMP TABLE IF NOT EXISTS writeLog (tableName TEXT NOT NULL)")
        for (table, event) in [("messageHeader", "INSERT"), ("messageHeader", "UPDATE"), ("messageHeader", "DELETE"),
                               ("messageAICache", "INSERT"), ("messageAICache", "UPDATE"), ("messageAICache", "DELETE")] {
            try db.execute(sql: """
                CREATE TEMP TRIGGER IF NOT EXISTS count_\(table)_\(event) AFTER \(event) ON main.\(table)
                BEGIN INSERT INTO writeLog (tableName) VALUES ('\(table)'); END
                """)
        }
        try db.execute(sql: "DELETE FROM writeLog")
    }

    static func writes(_ db: Database) throws -> [String: Int] {
        let rows = try Row.fetchAll(db, sql: "SELECT tableName, COUNT(*) AS n FROM writeLog GROUP BY tableName")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["tableName"] as String, $0["n"] as Int) })
    }

    // MARK: - The schema: no loop is possible

    @Test("After the chain, only the two touch triggers write the AI cache, they write nothing else, no trigger is on the AI cache, and recursive triggers are off")
    func everyChainStopsAfterOneStep() throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        try env.pool.read { db in
            let triggers = try Row.fetchAll(db, sql: "SELECT name, tbl_name, sql FROM sqlite_master WHERE type = 'trigger'")
            let onCache = triggers.filter { ($0["tbl_name"] as String) == "messageAICache" }.map { $0["name"] as String }
            #expect(onCache.isEmpty, "a trigger on messageAICache could write back: \(onCache)")
            let writers = Set(triggers.filter { ($0["sql"] as String).contains("messageAICache") }.map { $0["name"] as String })
            #expect(writers == Self.touchTriggers, "triggers that write the AI cache: \(writers.sorted())")
            for trigger in triggers where Self.touchTriggers.contains(trigger["name"] as String) {
                let sql: String = trigger["sql"]
                #expect(trigger["tbl_name"] as String == "messageHeader")
                let body = sql.components(separatedBy: "BEGIN").dropFirst().joined(separator: "BEGIN")
                #expect(body.contains("UPDATE messageAICache SET updatedAt"), "\(sql)")
                #expect(!body.contains("messageHeader"), "the touch writes the header back: \(sql)")
            }
            let recursive = try Int.fetchOne(db, sql: "PRAGMA recursive_triggers")
            #expect(recursive == 0, "the app's connections run with recursive_triggers off")
        }
    }

    @Test("One header write makes exactly one AI cache write and no further header write", arguments: [false, true])
    func oneWriteOneTouch(delete: Bool) throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        let (id, key) = try Self.email(env, uid: "1", rfc: Self.rfc)
        let counts = try env.pool.write { db -> [String: Int] in
            try Self.installWriteCounter(db)
            if delete {
                _ = try MessageHeader.deleteOne(db, key: id)
            } else {
                try db.execute(sql: "UPDATE messageHeader SET folderPath = 'Archive', isInInbox = 0 WHERE id = ?", arguments: [id])
            }
            return try Self.writes(db)
        }
        #expect(counts["messageHeader"] == 1, "header writes: \(counts)")
        #expect(counts["messageAICache"] == 1, "AI cache writes: \(counts)")
        let touched = try Self.entry(env, key)?.updatedAt
        #expect(Self.isFresh(touched))
    }

    // MARK: - The touch on each kind of movement

    enum Movement: String, CaseIterable, Sendable {
        /// The row is deleted (a server move or delete, a stale removal, the prune, a reset),
        /// here from a folder other than the Inbox.
        case deleted
        /// The phone's own move: folder and Inbox state written together.
        case moved
        /// The row leaves the Inbox with no folder change (a label-based archive).
        case leftTheInbox
        /// Each of the other three columns written alone, on a row outside the Inbox (the
        /// full sync's merge writes the Message-ID alone).
        case folderAlone
        case messageIdAlone
        case accountAlone
        /// A whole-record write that changes none of the four columns: a harmless touch.
        case wholeRecordWrite

        /// The folder the row starts in: outside the Inbox unless the movement is leaving it.
        var startFolder: String {
            switch self {
            case .moved, .leftTheInbox: return "INBOX"
            case .deleted, .folderAlone, .messageIdAlone, .accountAlone, .wholeRecordWrite: return "Archive"
            }
        }
    }

    @Test("The entry under the row's old key is touched", arguments: Movement.allCases)
    func movementTouchesTheOldKey(_ movement: Movement) throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        let (id, key) = try Self.email(env, uid: "1", rfc: Self.rfc, folderPath: movement.startFolder)
        let otherAccountId = Self.otherAccountId
        try env.pool.write { db in
            switch movement {
            case .deleted:
                _ = try MessageHeader.deleteOne(db, key: id)
            case .moved:
                try db.execute(sql: "UPDATE messageHeader SET folderPath = 'Archive', isInInbox = 0 WHERE id = ?", arguments: [id])
            case .leftTheInbox:
                try db.execute(sql: "UPDATE messageHeader SET isInInbox = 0 WHERE id = ?", arguments: [id])
            case .folderAlone:
                try db.execute(sql: "UPDATE messageHeader SET folderPath = 'Projects' WHERE id = ?", arguments: [id])
            case .messageIdAlone:
                try db.execute(sql: "UPDATE messageHeader SET rfc822MessageId = 'touch-new@example.com' WHERE id = ?", arguments: [id])
            case .accountAlone:
                try db.execute(sql: "UPDATE messageHeader SET accountId = ? WHERE id = ?", arguments: [otherAccountId, id])
            case .wholeRecordWrite:
                var row = try #require(try MessageHeader.fetchOne(db, key: id))
                row.isRead.toggle()
                try row.update(db)
            }
        }
        let touched = try Self.entry(env, key)
        #expect(Self.isFresh(touched?.updatedAt), "\(movement): \(String(describing: touched?.updatedAt))")
    }

    @Test("A read or flag change written alone touches nothing")
    func flagChangeTouchesNothing() throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        let (id, key) = try Self.email(env, uid: "1", rfc: Self.rfc)
        let before = try #require(try Self.entry(env, key)).updatedAt
        try env.pool.write { db in
            let original = try #require(try MessageHeader.fetchOne(db, key: id))
            var row = original
            row.isRead.toggle()
            row.isFlagged.toggle()
            _ = try row.updateChanges(db, from: original)
        }
        let after = try Self.entry(env, key)?.updatedAt
        #expect(after == before)
    }

    @Test("The touched time is GRDB's date text, read back through the model and compared by the purge like any other")
    func touchWritesTheModelsDateFormat() throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        let (id, key) = try Self.email(env, uid: "1", rfc: Self.rfc)
        _ = try env.pool.write { try MessageHeader.deleteOne($0, key: id) }
        let (stored, type, grdbText, newer, older) = try env.pool.read { db in
            (try String.fetchOne(db, sql: "SELECT updatedAt FROM messageAICache WHERE key = ?", arguments: [key]),
             try String.fetchOne(db, sql: "SELECT typeof(updatedAt) FROM messageAICache WHERE key = ?", arguments: [key]),
             try String.fetchOne(db, sql: "SELECT ?", arguments: [Date()]),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageAICache WHERE key = ? AND updatedAt > ?",
                              arguments: [key, Date().addingTimeInterval(-120)]),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageAICache WHERE key = ? AND updatedAt < ?",
                              arguments: [key, Date().addingTimeInterval(120)]))
        }
        let text = try #require(stored)
        let reference = try #require(grdbText)
        #expect(type == "text", "a number sorts below every date text (#395)")
        #expect(text.count == reference.count, "\(text) vs GRDB's \(reference)")
        #expect(text.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}$"#, options: .regularExpression) != nil, "\(text)")
        #expect(newer == 1 && older == 1, "a bound Date compares with the touched time")
        let decoded = try Self.entry(env, key)?.updatedAt
        #expect(Self.isFresh(decoded), "the model decodes the touched time")
    }

    // MARK: - The grace counts from the last movement, and still ends

    @Test("A removed email's entry written 29 days ago outlives a purge two days later")
    func removedEmailOutlivesTheOldGrace() async throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        let (id, key) = try Self.email(env, uid: "1", rfc: Self.rfc)
        _ = try await env.pool.write { try MessageHeader.deleteOne($0, key: id) }
        await Self.purge(env, now: Self.days(2))
        let left = try Self.entry(env, key)
        #expect(left != nil, "the entry was purged two days after its email left")
    }

    @Test("A gone email's entry is touched once, written by nothing after, and purged once the grace has passed; the purge writes no header")
    func goneEmailEntryDies() async throws {
        let env = try Self.makeEnv()
        defer { Self.finish(env) }
        let (id, key) = try Self.email(env, uid: "1", rfc: Self.rfc)
        // A second email whose entry the purge keeps (its copy is in the Archive), so the
        // purge's keep branch runs too.
        let keptKey = try #require(MessageAICache.cacheKey(accountId: Self.accountId, folderPath: "INBOX", rfc822MessageId: Self.otherRfc))
        try await env.pool.write { db in
            var entry = MessageAICache(key: keptKey, rfc822MessageId: Self.otherRfc)
            entry.summaryBlurb = "summary"
            entry.updatedAt = Self.almostExpired
            try entry.insert(db)
        }
        try Self.email(env, uid: "2", rfc: Self.otherRfc, folderPath: "Archive", updatedAt: Date())

        let counts = try await env.pool.write { db -> [String: Int] in
            try Self.installWriteCounter(db)
            _ = try MessageHeader.deleteOne(db, key: id)
            return try Self.writes(db)
        }
        #expect(counts["messageAICache"] == 1, "the delete touched the entry once: \(counts)")
        let touched = try #require(try Self.entry(env, key)).updatedAt

        // Inside the grace: kept and not written again (no header names its key).
        await Self.purge(env, now: Self.days(SyncConfig.aiCacheOrphanGraceDays - 1))
        let headerWrites = try await env.pool.write { try Self.writes($0)["messageHeader"] ?? 0 }
        #expect(headerWrites == 1, "the purge wrote a header row (only the delete may): \(headerWrites)")
        let insideGrace = try Self.entry(env, key)?.updatedAt
        #expect(insideGrace == touched, "something wrote the gone email's entry again")

        // Past the grace from the touch: deleted. The kept email's entry stays.
        await Self.purge(env, now: Self.days(SyncConfig.aiCacheOrphanGraceDays + 1))
        let pastGrace = try Self.entry(env, key)
        let kept = try Self.entry(env, keptKey)
        #expect(pastGrace == nil, "the gone email's entry never expires")
        #expect(kept != nil)
        let headerWritesAfter = try await env.pool.write { try Self.writes($0)["messageHeader"] ?? 0 }
        #expect(headerWritesAfter == 1, "the purge wrote a header row: \(headerWritesAfter)")
    }

    // MARK: - Real paths

    /// Ages the email's Inbox entry to a day inside the grace.
    static func ageInboxEntry(_ w: ChangeApplyTests.World) async throws -> String {
        let key = try #require(MessageAICache.cacheKey(
            accountId: w.accountId, folderPath: "INBOX", rfc822MessageId: ArchiveAISummaryTests.rfc))
        let aged = Self.almostExpired
        try await w.pool.write { db in
            try db.execute(sql: "UPDATE messageAICache SET updatedAt = ? WHERE key = ?", arguments: [aged, key])
        }
        return key
    }

    @Test("An email removed from the Inbox on the server, with no copy on the device, keeps its entry past the old grace")
    func serverRemovalTouches() async throws {
        try await ChangeApplyTests.withWorld { w in
            try await ArchiveAISummaryTests.summarizedInboxEmail(w)
            let key = try await Self.ageInboxEntry(w)
            let inboxId = w.inboxId
            await w.script([{ _, request in
                ChangeApplyTests.tracked(request, records: [:], removals: [inboxId: [ArchiveAISummaryTests.inboxMessageId]])
            }])
            try await w.pass()
            let inboxCopy = try w.row(ArchiveAISummaryTests.inboxMessageId, in: w.inboxId)
            #expect(inboxCopy == nil, "the inbox copy is gone")
            let touched = try await w.pool.read { db in try MessageAICache.fetchOne(db, key: key) }
            #expect(Self.isFresh(touched?.updatedAt), "the removal did not touch the entry")
            await SyncEngine.runPurgeOrphanedAICache(
                dbPool: PrioritizedDatabase(pool: w.pool, priority: .background), now: Self.days(2), checkpointWAL: {})
            let left = try await w.pool.read { db in try MessageAICache.fetchOne(db, key: key) }
            #expect(left != nil, "the entry was purged two days after its email left")
        }
    }

    @Test("The phone's own move touches the entry under the Inbox key")
    func phoneMoveTouches() async throws {
        try await ChangeApplyTests.withWorld { w in
            try await ArchiveAISummaryTests.summarizedInboxEmail(w)
            let key = try await Self.ageInboxEntry(w)
            let row = try #require(try w.row(ArchiveAISummaryTests.inboxMessageId, in: w.inboxId))
            await AccountManager.shared.move([row], to: "Archive")
            let folders = try await w.pool.read { db in
                try String.fetchAll(db, sql: "SELECT folderPath FROM messageHeader WHERE rfc822MessageId = ?",
                                    arguments: [ArchiveAISummaryTests.rfc])
            }
            #expect(folders == ["Archive"], "the move did not land: \(folders)")
            let touched = try await w.pool.read { db in try MessageAICache.fetchOne(db, key: key) }
            #expect(Self.isFresh(touched?.updatedAt), "the move did not touch the entry")
        }
    }
}
