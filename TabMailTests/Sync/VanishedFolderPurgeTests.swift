/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

// INVARIANT (#1067): a folder the server's complete folder list no longer holds
// (deleted on the server, renamed by another client, a Gmail label removed) keeps
// no mail on the device, so search cannot find it. The rows go after the pass's own
// reads, so that pass's new mail is never behind the purge, and a trigger arriving
// during the purge is never dropped. A row a queued action names stays (fail closed),
// and a message held under another label or folder stays there.

@Suite("A folder that vanishes from the server's list leaves no mail behind", .serialized, .processGlobalState)
struct VanishedFolderPurgeTests {

    // MARK: - Shared

    /// Records the order of `messageHeader` inserts and deletes as they commit, and
    /// can hold the writer at the first committed delete, i.e. mid-purge, until
    /// released.
    final class HeaderEvents: TransactionObserver, Sendable {
        struct State {
            var events: [String] = []
            var pendingDelete = false
            var held = false
        }
        let state = Mutex(State())
        let holdAtFirstDelete: Bool
        let release = DispatchSemaphore(value: 0)

        init(holdAtFirstDelete: Bool = false) { self.holdAtFirstDelete = holdAtFirstDelete }

        var events: [String] { state.withLock { $0.events } }
        var held: Bool { state.withLock { $0.held } }

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            eventKind.tableName == "messageHeader"
        }

        func databaseDidChange(with event: DatabaseEvent) {
            state.withLock { state in
                switch event.kind {
                case .insert: state.events.append("insert")
                case .delete: state.events.append("delete"); state.pendingDelete = true
                case .update: break
                }
            }
        }

        func databaseDidCommit(_ db: Database) {
            let hold = state.withLock { state -> Bool in
                defer { state.pendingDelete = false }
                guard holdAtFirstDelete, state.pendingDelete, !state.held else { return false }
                state.held = true
                return true
            }
            // Bounded: a test that stops early never wedges the writer for good.
            if hold { _ = release.wait(timeout: .now() + 10) }
        }

        func databaseDidRollback(_ db: Database) {
            state.withLock { $0.pendingDelete = false }
        }
    }

    /// The fixture rows' own RFC ids (`FolderEpochTestFixture.insertHeaders`), so a
    /// listed UID names the same message the device holds.
    private static func info(uid: String) -> MessageHeaderInfo {
        MessageHeaderInfo(
            messageId: uid, rfc822MessageId: "epoch-fixture-\(uid)@example.com", inReplyTo: nil,
            references: [], threadId: nil, subject: "vanished \(uid)", from: "Sender",
            fromAddress: "sender@example.com", to: "recipient@example.com",
            cc: "", bcc: "", replyTo: nil,
            date: Date().addingTimeInterval(-86_400), snippet: "vanished",
            isRead: false, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil)
    }

    // MARK: - Full sync (IMAP)

    private static let accountId = "vanished-purge"

    /// INBOX holds UID 1; Projects, which the server deleted, holds 10, 11 and 12.
    /// The server's INBOX has new mail, UID 2.
    private static func fullSyncWorld(projectsUids: [Int] = [10, 11, 12]) async throws -> (pool: DatabasePool, dir: URL, previous: AppDatabase?, account: Account, mock: MockEmailProvider) {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "Projects", role: .custom, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: accountId, path: "INBOX", uids: [1], pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: accountId, path: "Projects", uids: projectsUids, pool: pool)
        let mock = MockEmailProvider(staleWindowMode: .uid)
        await mock.setFetchFoldersResult([
            FolderInfo(name: "INBOX", path: "INBOX", role: .inbox, unreadCount: 1,
                       totalCount: 2, uidNext: 3, uidValidity: 4242),
        ])
        await mock.setFetchMessagesResult([info(uid: "1"), info(uid: "2")])
        return (pool, dir, previous, account, mock)
    }

    private static func messageIds(_ pool: DatabasePool, _ path: String) throws -> Set<String> {
        try pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT messageId FROM messageHeader WHERE folderId = ?",
                                    arguments: ["\(accountId):\(path)"]))
        }
    }

    /// RED without the purge (the rows stay), and RED with the purge before the
    /// listings (the inbox listing finds the rows already gone).
    @Test("A full sync purges a vanished folder's mail after its listings, so new mail comes first")
    func fullSyncPurgesAfterTheListings() async throws {
        let (pool, dir, previous, account, mock) = try await Self.fullSyncWorld()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        let atInboxListing = Mutex<Int?>(nil)
        await mock.setFetchMessagesHook { folder in
            guard folder == "INBOX" else { return }
            let count = try? FolderEpochTestFixture.headerCount(accountId: Self.accountId, path: "Projects", pool: pool)
            atInboxListing.withLock { $0 = $0 ?? count }
        }

        try await SyncEngine().fullSync(account: account, provider: mock)

        let projectsAtListing = atInboxListing.withLock { $0 }
        #expect(projectsAtListing == 3, "the inbox listing ran behind the purge (vanished rows left when it ran: \(String(describing: projectsAtListing)))")
        #expect(try Self.messageIds(pool, "Projects").isEmpty, "the vanished folder's mail stayed on the device")
        #expect(try Self.messageIds(pool, "INBOX") == ["1", "2"], "the inbox lost mail or missed its new mail")
        let folderGone = try await pool.read { db in try Folder.fetchOne(db, key: "\(Self.accountId):Projects") == nil }
        #expect(folderGone, "precondition: the vanished folder's row is deleted")
    }

    /// A folder made again at the same path numbers its mail afresh, so a chat link into the
    /// removed folder would name whatever email takes the old number (#941).
    @Test("A vanished folder's chat links go with it, grey, and stay dead when the folder returns")
    func aVanishedFoldersChatLinksOpenNothing() async throws {
        let (pool, dir, previous, account, mock) = try await Self.fullSyncWorld()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let removed = await ChatIdTranslator.shared.toNumericId("\(Self.accountId):Projects:10")
        let kept = await ChatIdTranslator.shared.toNumericId("\(Self.accountId):INBOX:1")
        // The sync stops at its first listing, long before it purges the folder's mail.
        let linksAtListing = Mutex<[Int]?>(nil)
        await mock.setFetchMessagesHook { _ in
            let stored = try? await pool.read { db in try Int.fetchAll(db, sql: "SELECT numericId FROM chatIdMapping") }
            linksAtListing.withLock { $0 = $0 ?? stored }
            withUnsafeCurrentTask { $0?.cancel() }
        }

        _ = try? await SyncEngine().fullSync(account: account, provider: mock)

        let atListing = linksAtListing.withLock { $0 }
        #expect(atListing == [kept], "a sync that stops here leaves the removed folder's link: \(String(describing: atListing))")

        // The folder is back, and another email has the old number.
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM messageHeader WHERE folderId = ?", arguments: ["\(Self.accountId):Projects"])
        }
        try FolderEpochTestFixture.insertFolder(accountId: Self.accountId, path: "Projects", role: .custom, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: Self.accountId, path: "Projects", uids: [10], pool: pool)
        let relaunched = ChatIdTranslator()
        for (name, translator) in [("running", ChatIdTranslator.shared), ("relaunched", relaunched)] {
            let opened = await translator.resolveEmailDetail(removed)
            #expect(opened == nil, "\(name): the old link opens the new folder's email")
            let grey = await translator.isRetiredPill(removed)
            #expect(grey, "\(name): the dead link does not look unavailable")
            let inbox = await translator.toRealId(kept)
            #expect(inbox == "\(Self.accountId):INBOX:1", "\(name): another folder's link was dropped")
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
    }

    /// The app stops after the links went and before the folder row is deleted (here the
    /// delete is refused). The links are dead already, and the next sync removes the folder.
    @Test("A stop between dropping a vanished folder's links and deleting its row leaves no link, and the next sync finishes")
    func aStopBeforeTheFolderRowGoesLeavesNoLink() async throws {
        let (pool, dir, previous, account, mock) = try await Self.fullSyncWorld()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let removed = await ChatIdTranslator.shared.toNumericId("\(Self.accountId):Projects:10")
        try await pool.write { db in
            try db.execute(sql: "CREATE TRIGGER refuse_folder BEFORE DELETE ON folder BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }

        await #expect(throws: (any Error).self) { try await SyncEngine().fullSync(account: account, provider: mock) }

        let projects = "\(Self.accountId):Projects"
        let (folderStays, storedLink) = try await pool.read { db in
            (try Folder.fetchOne(db, key: projects) != nil,
             try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [removed]))
        }
        #expect(folderStays, "setup: the folder row's delete was refused")
        // It was the highest number, so its row stays, as a stand-in that opens nothing (#2445).
        let standIn = ChatIdTranslator.retiredRealId(numericId: removed, realId: "\(Self.accountId):Projects:10")
        #expect(storedLink == standIn, "a stop before the folder row goes leaves the link: \(String(describing: storedLink))")

        try await pool.write { db in try db.execute(sql: "DROP TRIGGER refuse_folder") }
        try await SyncEngine().fullSync(account: account, provider: mock)
        let folderGone = try await pool.read { db in try Folder.fetchOne(db, key: projects) == nil }
        #expect(folderGone, "the next sync left the folder")
        #expect(try Self.messageIds(pool, "Projects").isEmpty, "the next sync left the folder's mail")
        await ChatIdTranslator.shared.reloadFromDBForTesting()
    }

    /// Until the purge, a search still finds the folder's mail, so a chat can link to it.
    @Test("A link a chat makes into a vanished folder during the sync goes with the folder's mail")
    func aLinkMadeDuringTheSyncGoesToo() async throws {
        let (pool, dir, previous, account, mock) = try await Self.fullSyncWorld()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let made = Mutex<Int?>(nil)
        await mock.setFetchMessagesHook { _ in
            let number = await ChatIdTranslator.shared.toNumericId("\(Self.accountId):Projects:10")
            made.withLock { $0 = number }
        }

        try await SyncEngine().fullSync(account: account, provider: mock)

        let link = try #require(made.withLock { $0 }, "setup: the link was made during the listing")
        let opens = await ChatIdTranslator.shared.toRealId(link)
        #expect(opens == nil, "the link made during the sync outlived the folder's mail")
        await ChatIdTranslator.shared.reloadFromDBForTesting()
    }

    /// RED if the purge skipped the removal path's protections.
    @Test("A row a queued action names stays; the folder's other rows go")
    func queuedActionKeepsItsRow() async throws {
        let (pool, dir, previous, account, mock) = try await Self.fullSyncWorld()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        try await pool.write { db in
            var op = PendingOperation(type: .markRead, messageIds: ["11"], accountId: Self.accountId, folderPath: "Projects")
            try op.insert(db)
        }

        try await SyncEngine().fullSync(account: account, provider: mock)

        #expect(try Self.messageIds(pool, "Projects") == ["11"], "the purge ignored a queued action, or left unprotected rows")
    }

    /// RED if the purge handled only its first chunk: a real deleted folder often holds
    /// more than one chunk of rows, and nothing revisits the ones left behind.
    @Test("A vanished folder larger than one chunk is purged whole, with protections in every chunk")
    func purgeCoversEveryChunk() async throws {
        let rowCount = SyncConfig.sqlChunkSize * 2 + 1
        let (pool, dir, previous, account, mock) = try await Self.fullSyncWorld(projectsUids: Array(1000..<(1000 + rowCount)))
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        // The row the purge reaches in its second chunk, in the purge's own read order.
        let ordered = try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT messageId FROM messageHeader WHERE folderId = ?",
                                arguments: ["\(Self.accountId):Projects"])
        }
        #expect(ordered.count == rowCount, "precondition: every seeded row is in the vanished folder")
        guard ordered.count == rowCount else { return }
        let secondChunkId = ordered[SyncConfig.sqlChunkSize + 5]
        try await pool.write { db in
            var op = PendingOperation(type: .markRead, messageIds: [secondChunkId], accountId: Self.accountId, folderPath: "Projects")
            try op.insert(db)
        }

        try await SyncEngine().fullSync(account: account, provider: mock)

        let left = try Self.messageIds(pool, "Projects")
        #expect(left == [secondChunkId], "rows past the first chunk stayed, or the second chunk ignored a queued action (\(left.count) rows left)")
    }

    // MARK: - Change pass (Gmail labels)

    private typealias W = ChangeApplyTests.World

    /// A Gmail world with a user label "Projects": message g1 is in INBOX and
    /// under Projects, g2 only under Projects. The next change read brings new mail
    /// g3 to INBOX and a complete label list without Projects.
    private static func labelRemovedWorld(_ w: W) async throws {
        try await w.pool.write { db in
            try Folder(name: "Projects", path: "Projects", role: .custom, accountId: w.accountId).insert(db)
        }
        let projectsId = "\(w.accountId):Projects"
        try w.insertRow("g1", in: w.inboxId, path: "INBOX")
        try w.insertRow("g1", in: projectsId, path: "Projects")
        try w.insertRow("g2", in: projectsId, path: "Projects")
        let inboxId = w.inboxId
        let list = [
            FolderInfo(name: "INBOX", path: "INBOX", role: .inbox, unreadCount: 0, totalCount: 0),
            FolderInfo(name: "Archive", path: "Archive", role: .archive, unreadCount: 0, totalCount: 0),
            FolderInfo(name: "Drafts", path: "Drafts", role: .drafts, unreadCount: 0, totalCount: 0),
        ]
        await w.script([{ _, request in
            ChangeSet(account: .set("200"), folderList: .complete(list), folders: request.folders
                .filter { $0.id != projectsId }
                .map {
                    FolderChanges(folderId: $0.id, status: .tracked,
                                  records: $0.id == inboxId ? [ChangeRecord(header: ChangeApplyTests.info("g3"))] : [])
                })
        }])
    }

    /// RED without the purge in the change apply (g2 and Projects' g1 stay), and RED
    /// with the purge before the folders' writes (a delete commits before g3's insert).
    @Test("A change read that drops a label purges its rows after the new mail; the message stays under its other labels")
    func changePassPurgesAfterTheNewMail() async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.labelRemovedWorld(w)
            let events = HeaderEvents()
            w.pool.add(transactionObserver: events, extent: .observerLifetime)

            try await w.pass()

            let projectsId = "\(w.accountId):Projects"
            let labelG1 = try w.row("g1", in: projectsId), labelG2 = try w.row("g2", in: projectsId)
            let inboxG1 = try w.row("g1", in: w.inboxId), inboxG3 = try w.row("g3", in: w.inboxId)
            #expect(labelG1 == nil && labelG2 == nil, "the removed label's rows stayed on the device")
            #expect(inboxG1 != nil, "the message was removed from INBOX, a label it still has")
            #expect(inboxG3 != nil, "precondition: the read's new mail landed")
            let order = events.events
            let lastInsert = order.lastIndex(of: "insert"), firstDelete = order.firstIndex(of: "delete")
            #expect(lastInsert != nil && firstDelete != nil, "precondition: both the new mail and the purge wrote: \(order)")
            if let lastInsert, let firstDelete {
                #expect(lastInsert < firstDelete, "the new mail was written behind the purge: \(order)")
            }
        }
    }

    /// RED if the purge ran outside the pass's turn (the trigger would read at once
    /// instead of returning), or if a trigger during the pass were dropped (no flag,
    /// no follow-up asked for).
    @Test("A trigger arriving during the purge returns at once and is never dropped: one follow-up is owed")
    func triggerDuringThePurgeIsNeverDropped() async throws {
        try await ChangeApplyTests.withWorld { w in
            try await Self.labelRemovedWorld(w)
            let events = HeaderEvents(holdAtFirstDelete: true)
            w.pool.add(transactionObserver: events, extent: .observerLifetime)
            defer { events.release.signal() }
            let asks = Mutex<[String]>([])
            let engine = SyncEngine(syncFollowUp: { id in asks.withLock { $0.append(id) } })
            let account = try w.account()
            let mock = w.mock
            let pass = Task {
                try await engine.oneSyncAtATime(accountId: account.id) {
                    _ = try await engine.performChangePass(account: account, provider: mock)
                }
            }

            let midPurge = await OneSyncAtATimeTests.eventually(seconds: 10) { events.held }
            #expect(midPurge, "precondition: the pass reached its purge")
            let trigger = await engine.oneSyncAtATimeOrFollowUp(accountId: account.id) { "read" }
            let wanted = await engine.followUpWanted(accountId: account.id)
            let asked = asks.withLock { $0 }
            #expect(trigger == nil, "a trigger during the purge did not find the account's turn held")
            #expect(wanted, "the trigger set no follow-up flag")
            #expect(asked == [account.id], "the trigger asked for no follow-up")

            events.release.signal()
            try await pass.value
            let stillWanted = await engine.followUpWanted(accountId: account.id)
            let purged = try w.row("g2", in: "\(w.accountId):Projects")
            #expect(stillWanted, "the follow-up was dropped when the purging pass ended, before any stage 2 ran")
            #expect(purged == nil, "the purge did not finish after the hold")
            await engine.remove(accountId: account.id)
        }
    }
}
