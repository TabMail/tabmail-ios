/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// A write chunk of the IMAP backfill insert (`SyncEngine.insertBackfillBatch`,
/// the premised overload) that fails is reported to both of its callers, and
/// neither moves on past the messages it did not write:
/// - the IMAP UID walk keeps its cursor above them, so the walk's position
///   never claims them, and the next call loads them;
/// - self-heal leaves its pass open, so the next sync's self-heal loads them
///   rather than leaving them missing for the rest of the hour.
///
/// The failure is a real one inside the insert's transaction: a test-only
/// trigger aborts every insert of one UID's row, which rolls back the whole
/// write chunk holding it, as a full disk or a suspended database would.
///
/// `.serialized, .processGlobalState` — replaces `AppDatabase.shared`, changes
/// the account's self-heal stamp in `UserDefaults`, and binds a listening
/// socket via `FakeIMAPServer`.
@Suite("Backfill insert — a failed write chunk keeps the IMAP walk's cursor and self-heal's pass open", .serialized, .processGlobalState)
struct BackfillInsertFailureTests {
    private typealias F = BackfillPageWalkFixture

    /// The UIDVALIDITY the server reports and the folder is stamped with.
    private static let epoch = 975_603
    /// The UIDs on the server: two below the walk's cursor, one above it.
    private static let serverUIDs = [3, 7, 20]
    /// Where the walk resumes: UID 20 above it is loaded, 3 and 7 below it are not.
    private static let resumedCursor = 10
    /// The UID whose row's insert fails; UID 3 shares its write chunk.
    private static let failingUID = 7
    /// Backfill calls the convergence check allows.
    private static let convergenceCalls = 3
    /// `FakeIMAPServer.defaultCapabilities` minus `UIDPLUS`, as in `BackfillOnlyFolderEpochTests`.
    private static let capabilities = ["IMAP4rev1", "AUTH=PLAIN", "LITERAL+", "ID", "NAMESPACE", "MOVE", "IDLE"]

    private static func message(uid: Int) -> FakeIMAPServer.Message {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let date = formatter.string(from: Date().addingTimeInterval(-Double(uid) * 3_600))
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
            From: Test Sender <sender@example.com>\r
            To: Recipient <recipient@example.com>\r
            Subject: insert failure \(uid)\r
            Date: \(date)\r
            Message-ID: <insert-failure-\(uid)@example.com>\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            insert failure fixture body.\r

            """)
    }

    /// An IMAP account with one folder at `path`, stamped with the server's
    /// epoch, holding the rows of `localUIDs`, on the shared test database, and
    /// a registered engine.
    private struct World {
        let pool: DatabasePool
        let account: Account
        let server: FakeIMAPServer
        let imap: IMAPProvider
        let engine: SyncEngine
        let path: String

        func row() throws -> Folder {
            try #require(try F.folder(account.id, path, pool: pool))
        }

        func local() throws -> Set<Int> {
            Set(try F.messageIds(account.id, path, pool: pool).compactMap { Int($0) })
        }
    }

    private static func makeWorld(
        accountId: String, path: String, role: FolderRole, cursor: Int?, pool: DatabasePool
    ) async throws -> World {
        let server = FakeIMAPServer(
            capabilities: capabilities,
            mailboxes: path == "INBOX"
                ? ["INBOX": serverUIDs.map(message(uid:))]
                : ["INBOX": [], path: serverUIDs.map(message(uid:))])
        server.setUidValidity(epoch, for: path)
        try server.start()
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        try await pool.write { db in
            var folder = Folder(name: path, path: path, role: role, accountId: accountId)
            folder.isFavorite = false
            folder.backfillComplete = false
            folder.backfillUidCursor = cursor
            folder.lastKnownUidValidity = epoch
            try folder.insert(db)
        }
        try FolderEpochTestFixture.insertHeaders(
            accountId: accountId, path: path, uids: serverUIDs.filter { $0 > resumedCursor }, pool: pool)
        let imap = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await imap.connect()
        let engine = SyncEngine()
        await engine.register(
            accountId: accountId, provider: imap,
            workQueue: ProviderWorkQueue(provider: imap, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
        return World(pool: pool, account: account, server: server, imap: imap, engine: engine, path: path)
    }

    private static func tearDown(_ world: World) {
        let imap = world.imap
        Task { try? await imap.disconnect() }
        world.server.stop()
    }

    /// Make every insert of the row for `uid` fail inside its transaction.
    private static func failInserts(of uid: Int, pool: DatabasePool) throws {
        try pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_failInsert BEFORE INSERT ON messageHeader
                WHEN NEW.messageId = '\(uid)'
                BEGIN SELECT RAISE(ABORT, 'injected insert failure'); END
                """)
        }
    }

    private static func stopFailingInserts(pool: DatabasePool) throws {
        try pool.write { db in try db.execute(sql: "DROP TRIGGER test_failInsert") }
    }

    /// Whether `command` (as `FakeIMAPServer` records it, without its tag) is
    /// a `UID FETCH` whose UID set names `uid`.
    private static func isUIDFetch(_ command: String, naming uid: Int) -> Bool {
        let words = command.split(separator: " ")
        guard words.count >= 3, words[0].uppercased() == "UID", words[1].uppercased() == "FETCH" else { return false }
        return words[2].split(separator: ",").contains { item in
            let bounds = item.split(separator: ":").compactMap { Int($0) }
            guard let low = bounds.min(), let high = bounds.max() else { return false }
            return (low...high).contains(uid)
        }
    }

    // MARK: - A row an earlier build left stuck

    /// **A stuck row below the walk's cursor never stops the walk (ios#1931,
    /// IOS-MOVE-002).** An earlier build that retired a move without a
    /// provider result left the row in the destination under its SOURCE key.
    /// The walk's existence check reads by folder, so it misses that row,
    /// fetches the UID, and the insert of the same key used to fail and roll
    /// back the whole chunk on every call: the range stayed failed, the
    /// cursor never moved and the older mail of that folder never loaded. The
    /// invariant: every message the server holds in the folder ends up held
    /// there once, and the walk completes.
    @Test("A row an earlier build left stuck below the cursor: the walk completes and every message is held once, in its folder")
    func stuckRowBelowTheCursorDoesNotStopTheWalk() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }

        let world = try await Self.makeWorld(
            accountId: "insert-stuck-row", path: "Receipts", role: .custom, cursor: Self.resumedCursor, pool: pool)
        defer { Self.tearDown(world) }
        let accountId = world.account.id
        let stuckUID = Self.failingUID
        try await pool.write { db in
            var archive = Folder(name: "Archive", path: "Archive", role: .archive, accountId: accountId)
            archive.isFavorite = false
            try archive.insert(db)
            // The Receipts key, in Archive, with no numbering and no queued
            // operation: what the retirement left behind.
            var stuck = MessageHeader(
                messageId: "\(stuckUID)", subject: "insert failure \(stuckUID)", from: "Test Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com", date: Date(), snippet: "stuck",
                folderId: "\(accountId):Archive", accountId: accountId, folderPath: "Archive", isInInbox: false)
            stuck.id = MessageIdentity.headerId(accountId: accountId, folderPath: "Receipts", messageId: "\(stuckUID)")
            stuck.rfc822MessageId = "<insert-failure-\(stuckUID)@example.com>"
            try stuck.insert(db)
        }

        for _ in 0..<Self.convergenceCalls {
            if try world.row().backfillComplete { break }
            _ = await world.engine.runBackfill(account: world.account, deadline: F.deadline())
        }
        #expect(try world.row().backfillComplete, "the walk never got past the stuck row's chunk")
        let missing = Set(Self.serverUIDs).subtracting(try world.local())
        #expect(missing.isEmpty, "the walk never loaded UIDs \(missing.sorted())")
        let held = try await pool.read { db in
            try MessageHeader
                .filter(Column("accountId") == accountId && Column("subject") == "insert failure \(stuckUID)")
                .fetchAll(db)
        }
        #expect(held.count == 1, "held \(held.count) times")
        #expect(held.first?.folderPath == "Receipts", "held in \(held.first?.folderPath ?? "nowhere"), not where the server holds it")
    }

    /// **A stuck row whose key now names ANOTHER message gives way whole.** The
    /// walk can meet the stuck key on a different message (the source was
    /// renumbered since, so the walk walks the folder again). Replacing only
    /// the header would leave the old message's body under the key, shown for
    /// the new message, and its chat pill opening the new one. The invariant:
    /// the key holds the server's message, nothing of the old one is reachable
    /// through it, and its pill no longer names the key.
    @Test("A stuck row whose key now names another message: the walk's row is the server's, the old body is gone and its chat pill is retired")
    func stuckRowNamingAnotherMessageGivesWayWhole() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }

        let world = try await Self.makeWorld(
            accountId: "insert-stuck-other", path: "Receipts", role: .custom, cursor: Self.resumedCursor, pool: pool)
        defer { Self.tearDown(world) }
        let accountId = world.account.id
        let stuckUID = Self.failingUID
        let stuckId = MessageIdentity.headerId(accountId: accountId, folderPath: "Receipts", messageId: "\(stuckUID)")
        let pill = 9201
        try await pool.write { db in
            var archive = Folder(name: "Archive", path: "Archive", role: .archive, accountId: accountId)
            archive.isFavorite = false
            try archive.insert(db)
            var stuck = MessageHeader(
                messageId: "\(stuckUID)", subject: "the old message", from: "Test Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com", date: Date(), snippet: "stuck",
                folderId: "\(accountId):Archive", accountId: accountId, folderPath: "Archive", isInInbox: false)
            stuck.id = stuckId
            stuck.rfc822MessageId = "<the-old-message@example.com>"
            try stuck.insert(db)
            try MessageBody(contentKey: ContentKey(rawValue: stuckId), htmlContent: "the old message's body").insert(db)
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [pill, stuckId])
        }

        for _ in 0..<Self.convergenceCalls {
            if try world.row().backfillComplete { break }
            _ = await world.engine.runBackfill(account: world.account, deadline: F.deadline())
        }
        #expect(try world.row().backfillComplete, "the walk never got past the stuck row's chunk")
        let (row, body, mapped) = try await pool.read { db in
            (try MessageHeader.fetchOne(db, key: stuckId),
             try MessageBody.fetchOne(db, key: ContentKey(rawValue: stuckId)),
             try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [pill]))
        }
        #expect(row?.folderPath == "Receipts", "held in \(row?.folderPath ?? "nowhere"), not where the server holds it")
        #expect(row?.rfc822MessageId?.contains("insert-failure-\(stuckUID)@example.com") == true,
                "the key holds the server's message: \(String(describing: row?.rfc822MessageId))")
        #expect(body?.htmlContent != "the old message's body", "the old message's body is still under the key")
        #expect(mapped != stuckId && (mapped?.hasPrefix(ChatIdTranslator.retiredRealIdPrefix) ?? false),
                "the old message's chat pill still names the key: \(String(describing: mapped))")
        #expect(world.server.wrongMessageViolations().isEmpty)
    }

    // MARK: - The IMAP UID walk

    @Test("A failed write chunk on the IMAP walk keeps the walk's cursor above it, and the next call loads the messages")
    func walkKeepsItsCursorOverAFailedChunk() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }

        // Custom, not a favourite: ordinary sync never fetches it, so backfill
        // is its only path.
        let world = try await Self.makeWorld(
            accountId: "insert-failure-walk", path: "Receipts", role: .custom, cursor: Self.resumedCursor, pool: pool)
        defer { Self.tearDown(world) }
        try Self.failInserts(of: Self.failingUID, pool: pool)

        _ = await world.engine.runBackfill(account: world.account, deadline: F.deadline())

        // The call leaves the failed range to the next call: each of its
        // workers may take the range once (a failed range is served to the
        // next worker that asks), and then the folder is declined for the rest
        // of the call. Walking it again would retry the failing write at
        // network rate until the deadline.
        let workers = await world.imap.poolMaxConnections()
        let fetchesOfFailedRange = world.server.recordedCommands()
            .filter { Self.isUIDFetch($0, naming: Self.failingUID) }.count
        #expect(fetchesOfFailedRange >= 1 && fetchesOfFailedRange <= workers,
                "the call fetched the failed range \(fetchesOfFailedRange) times with \(workers) workers: it walked the range again instead of leaving it for the next call")

        let afterFailure = try world.row()
        let claim = F.uidPositionClaimsMissingMail(afterFailure, local: try world.local(), server: Self.serverUIDs)
        #expect(claim == nil, "after the call whose write chunk failed, \(claim ?? "")")
        #expect(!afterFailure.backfillComplete && afterFailure.backfillUidCursor == Self.resumedCursor,
                "the walk's position moved past the failed chunk: complete \(afterFailure.backfillComplete), cursor \(String(describing: afterFailure.backfillUidCursor))")
        #expect(!(try world.local()).contains(Self.failingUID), "precondition: the failing row did not land")

        try Self.stopFailingInserts(pool: pool)
        for _ in 0..<Self.convergenceCalls {
            if try world.row().backfillComplete { break }
            _ = await world.engine.runBackfill(account: world.account, deadline: F.deadline())
        }
        #expect(try world.row().backfillComplete, "the walk never completed once the write worked again")
        let missing = Set(Self.serverUIDs).subtracting(try world.local())
        #expect(missing.isEmpty, "backfill never loaded UIDs \(missing.sorted()) after the failed write")
    }
}
