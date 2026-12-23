/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A Gmail or Outlook move that retired with no provider result leaves its row
/// in the destination under the SOURCE folder's key (those providers record no
/// epoch, so nothing puts it back). The source's older-mail walk and catch-up
/// list the same message id below the listing window. The properties asserted:
/// the load is never stopped by that row (its chunk lands), the message is held
/// once, in the folder the server lists it in, and a row a newer queued move
/// of the user's still names is left where the user put it.
@Suite("A stuck row on Gmail and Outlook", .serialized, .processGlobalState)
struct StuckRowDateProvidersTests {
    private typealias F = BackfillPageWalkFixture
    private typealias O = OutlookCatchUpTests

    /// A row the user's move left in `path` under `keyPath`'s key.
    private static func insertStuckRow(
        _ messageId: String, keyPath: String, in path: String, accountId: String, rfc822: String, pool: DatabasePool
    ) throws {
        try pool.write { db in
            var stuck = MessageHeader(
                messageId: messageId, subject: "stuck \(messageId)", from: "Sender",
                fromAddress: "sender@example.com", to: "recipient@example.com",
                date: F.daysAgo(2), snippet: "stuck",
                folderId: "\(accountId):\(path)", accountId: accountId, folderPath: path,
                isInInbox: false)
            stuck.id = MessageIdentity.headerId(accountId: accountId, folderPath: keyPath, messageId: messageId)
            stuck.rfc822MessageId = rfc822
            stuck.headerComplete = true
            try stuck.insert(db)
        }
    }

    private static func rows(_ messageId: String, accountId: String, pool: DatabasePool) throws -> [MessageHeader] {
        try pool.read { db in
            try MessageHeader.filter(Column("accountId") == accountId && Column("messageId") == messageId).fetchAll(db)
        }
    }

    private static func gmailInbox(
        _ accountId: String, m2: StatefulGmailActionServer.Seed = F.gmailSeed("m2", label: "INBOX", daysAgo: 2),
        pool: DatabasePool
    ) throws -> (StatefulGmailActionServer, Account) {
        let server = StatefulGmailActionServer(messages: [
            F.gmailSeed("m1", label: "INBOX", daysAgo: 1),
            m2,
            F.gmailSeed("m3", label: "INBOX", daysAgo: 3),
        ], userLabels: ["Label_7": "Receipts"])
        server.servePagedListings(pageSize: F.pageSize)
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "Receipts", role: .custom, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "Archive", role: .archive, pool: pool)
        // Only INBOX is walked: the other folders' walks are done.
        try pool.write { db in
            try db.execute(
                sql: "UPDATE folder SET backfillComplete = 1 WHERE accountId = ? AND path != 'INBOX'",
                arguments: [accountId])
        }
        return (server, account)
    }

    // MARK: - Gmail: the older-mail walk

    /// The user moved m2 from INBOX to Receipts; the server refused it until
    /// the move retired. The row sits in Receipts under INBOX's key, and the
    /// server still lists m2 in INBOX.
    @Test("Gmail: the walk over a stuck row lands its page, and the message is held once, in INBOX")
    func gmailWalkOverAStuckRow() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let accountId = "gm-stuck-walk"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        try Self.insertStuckRow(
            "m2", keyPath: "INBOX", in: "Receipts", accountId: accountId, rfc822: "m2@example.com", pool: pool)
        // The message's local data: its body, an AI summary and a chat pill naming it.
        let stuckId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "m2")
        try await pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET summaryBlurb = 'the summary' WHERE id = ?", arguments: [stuckId])
            try MessageBody(contentKey: ContentKey(rawValue: stuckId), htmlContent: "the body").insert(db)
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (9401, ?)", arguments: [stuckId])
        }
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        let inbox = try F.messageIds(accountId, "INBOX", pool: pool)
        let complete = try #require(try F.folder(accountId, "INBOX", pool: pool)).backfillComplete
        #expect(inbox == ["m1", "m2", "m3"], "the walk's page did not land: \(inbox.sorted())")
        #expect(complete, "the walk never got past the stuck row's page")
        let held = try Self.rows("m2", accountId: accountId, pool: pool)
        #expect(held.count == 1 && held.first?.folderPath == "INBOX",
                "m2 is not held once, in INBOX: \(held.map(\.folderPath))")
        // Gmail proves the message is the same one, so nothing of it is lost.
        let (body, mapped) = try await pool.read { db in
            (try MessageBody.fetchOne(db, key: ContentKey(rawValue: stuckId)),
             try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = 9401"))
        }
        #expect(held.first?.id == stuckId && held.first?.summaryBlurb == "the summary", "the row and its summary were not kept")
        #expect(body?.htmlContent == "the body", "the body was not kept")
        #expect(mapped == stuckId, "the chat pill no longer names the message: \(String(describing: mapped))")
    }

    /// As above, with m2 unread on the server, under a user label, with a
    /// subject of its own and no Message-ID header. The row taken back is
    /// INBOX's in every place that reads it: the inbox flag, search (its entry
    /// named Receipts before), the unread counts of both folders and its label.
    /// The Message-ID stored for it is kept, as the server sends none.
    @Test("Gmail: a row taken back is in INBOX for search, unread counts and labels, and keeps its Message-ID")
    func gmailWalkTakenBackRowIsInboxEverywhere() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let accountId = "gm-stuck-everywhere"
        let m2 = StatefulGmailActionServer.Seed(
            rfc822MessageId: "", providerMessageId: "m2", labels: ["INBOX", "UNREAD", "Label_7"],
            internalDate: F.daysAgo(2), headers: ["Subject": "zebracrossing notice"])
        let (server, account) = try Self.gmailInbox(accountId, m2: m2, pool: pool)
        defer { server.close() }
        try Self.insertStuckRow(
            "m2", keyPath: "INBOX", in: "Receipts", accountId: accountId, rfc822: "m2@example.com", pool: pool)
        let stuckId = MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "m2")
        let inboxId = "\(accountId):INBOX", receiptsId = "\(accountId):Receipts"
        // Where the row sat before: counted unread in Receipts, and indexed there.
        try await pool.write { db in
            try db.execute(sql: "UPDATE folder SET unreadCount = 1 WHERE id = ?", arguments: [receiptsId])
        }
        _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
            contentKey: ContentKey(rawValue: stuckId), headerId: stuckId, messageId: "m2",
            subject: "stuck m2", from: "Sender", to: "recipient@example.com", cc: "", bcc: "",
            dateMs: Int64(F.daysAgo(2).timeIntervalSince1970 * 1000), folderId: receiptsId)])
        let provider = server.provider()
        // The user-label catalog, loaded as the app's folder refresh loads it.
        _ = try await provider.fetchFolders()
        let engine = await F.registeredEngine(accountId: accountId, provider: provider)

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        let held = try Self.rows("m2", accountId: accountId, pool: pool)
        #expect(held.count == 1 && held.first?.id == stuckId && held.first?.folderPath == "INBOX",
                "m2 was not taken back into INBOX: \(held.map(\.folderPath))")
        let row = try #require(held.first)
        #expect(row.isInInbox, "the row taken back into INBOX is not marked as in the inbox")
        #expect(row.rfc822MessageId == "m2@example.com",
                "the stored Message-ID was replaced: \(String(describing: row.rfc822MessageId))")
        let labels = try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT userLabelId FROM messageUserLabel WHERE messageId = ?", arguments: [stuckId])
        }
        #expect(labels.contains { $0.hasSuffix("Label_7") }, "the server's label was not recorded: \(labels)")
        let hits = try await SearchIndex.shared.keywordSearch(query: "zebracrossing", folderIds: [inboxId])
        #expect(hits.contains { $0.contentKey == ContentKey(rawValue: stuckId) },
                "search does not find the row in INBOX: \(hits.map(\.contentKey))")
        var counts: (inbox: Int?, receipts: Int?) = (nil, nil)
        for _ in 0..<100 {
            await UnreadCountManager.shared.awaitIdleForTesting()
            counts = try await pool.read { db in
                (try Int.fetchOne(db, sql: "SELECT unreadCount FROM folder WHERE id = ?", arguments: [inboxId]),
                 try Int.fetchOne(db, sql: "SELECT unreadCount FROM folder WHERE id = ?", arguments: [receiptsId]))
            }
            if counts.inbox == 1 && counts.receipts == 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(counts.inbox == 1 && counts.receipts == 0,
                "unread counts do not follow the row: INBOX \(String(describing: counts.inbox)), Receipts \(String(describing: counts.receipts))")
        await UnreadCountManager.shared.awaitIdleForTesting()
        try? await SearchIndex.shared.removeMessagesForAccount(accountId: accountId)
    }

    /// As above, but the user has since moved the stuck row again, from
    /// Receipts to Archive, and that move is still queued. The walk must not
    /// undo it: the row stays in Archive, and the rest of the page lands.
    @Test("Gmail: a stuck row a queued move still names stays where the user put it; the rest of the page lands")
    func gmailWalkLeavesARowANewerMoveNames() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let accountId = "gm-stuck-queued"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        try Self.insertStuckRow(
            "m2", keyPath: "INBOX", in: "Archive", accountId: accountId, rfc822: "m2@example.com", pool: pool)
        try await pool.write { db in
            var move = PendingOperation(
                type: .move, messageIds: ["m2"], accountId: accountId, folderPath: "Receipts",
                destinationPath: "Archive")
            try move.insert(db)
        }
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        let inbox = try F.messageIds(accountId, "INBOX", pool: pool)
        #expect(inbox.isSuperset(of: ["m1", "m3"]), "the rest of the page did not land: \(inbox.sorted())")
        let held = try Self.rows("m2", accountId: accountId, pool: pool)
        #expect(held.count == 1 && held.first?.folderPath == "Archive",
                "the user's queued move was undone: \(held.map(\.folderPath))")
    }

    // MARK: - Gmail: the listing

    /// The same newer move, read by the folder's own listing. The row stays in
    /// Archive while the move is queued. With no move of this account's queued,
    /// the same listing takes it back into INBOX.
    @Test("Gmail: a listing leaves a stuck row where a queued move from another folder put it, and takes it back once no move is queued")
    func gmailListingLeavesARowANewerMoveNames() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        let accountId = "gm-stuck-listing"
        let (server, _) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        try Self.insertStuckRow(
            "m2", keyPath: "INBOX", in: "Archive", accountId: accountId, rfc822: "m2@example.com", pool: pool)
        try ReleaseBoundaryRecheckTests.queue(
            pool, .move, ids: ["m2"], accountId: accountId, from: "Receipts", to: "Archive")
        let inbox = try #require(try F.folder(accountId, "INBOX", pool: pool))

        _ = try await SyncEngine.runListing(
            for: inbox, provider: server.provider(), limit: 50, dbPool: PrioritizedDatabase(pool: pool)).requireResult()

        let listed = try F.messageIds(accountId, "INBOX", pool: pool)
        // The server's first page is m1 and m2 (`F.pageSize`).
        #expect(listed == ["m1"], "the rest of the page did not land: \(listed.sorted())")
        let waiting = try Self.rows("m2", accountId: accountId, pool: pool)
        #expect(waiting.count == 1 && waiting.first?.folderPath == "Archive",
                "the user's queued move was undone: \(waiting.map(\.folderPath))")

        // Another account's queued move of the same id does not hold the row.
        _ = try await pool.write { db in try PendingOperation.deleteAll(db) }
        try ReleaseBoundaryRecheckTests.queue(
            pool, .move, ids: ["m2"], accountId: "another-account", from: "Receipts", to: "Archive")
        _ = try await SyncEngine.runListing(
            for: inbox, provider: server.provider(), limit: 50, dbPool: PrioritizedDatabase(pool: pool)).requireResult()

        let settled = try Self.rows("m2", accountId: accountId, pool: pool)
        #expect(settled.count == 1 && settled.first?.folderPath == "INBOX",
                "with no move of this account queued, m2 is not held once, in INBOX: \(settled.map(\.folderPath))")
    }

    // MARK: - Outlook: the catch-up's direct load

    /// The user moved o-1 from Archive to Inbox; the server refused it (Graph
    /// keeps the id), and the move retired. The row sits in Inbox under
    /// Archive's key; o-1 is older than Archive's held range, so only the
    /// catch-up loads it.
    @Test("Outlook: the catch-up over a stuck row loads the message, held once, in Archive")
    func outlookCatchUpOverAStuckRow() async throws {
        let c = O.Clock()
        try await O.withWorld(seeds: [
            O.seed("r-1", in: O.archive, at: c.daysAgo(2)), O.seed("o-1", in: O.archive, at: c.daysAgo(400)),
        ]) { w, engine in
            try w.insertRow("r-1", in: w.archive, date: c.daysAgo(2))
            try Self.insertStuckRow(
                "o-1", keyPath: w.archive, in: w.inbox, accountId: w.accountId, rfc822: "o-1@example.com", pool: w.pool)
            try await w.baselineAll()

            #expect(try await O.untilListed(w, engine, w.archive) != nil)

            let held = try Self.rows("o-1", accountId: w.accountId, pool: w.pool)
            #expect(held.count == 1 && held.first?.folderPath == w.archive,
                    "o-1 is not held once, in Archive: \(held.map(\.folderPath))")
        }
    }
}
