/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// ios#2019: a move that Gmail or Outlook refuses every time, between folders read
/// through changes.
///
/// THE SYSTEM PROPERTY pinned here: once the queue gives the move up (the retry limit),
/// the device does not keep showing the email where the server never put it. The next
/// pass holds the email once, in the folder the server holds it in, although the server's
/// copy never changed and so its change report never names it. No folder is listed for
/// it, and the inbox warns once for each move given up. A newer move of the same email,
/// made before the first was given up, is never undone when the server takes it.
@Suite("A Gmail or Outlook move the server refused for good is read again", .serialized, .processGlobalState)
struct RefusedMoveReReadTests {
    typealias Gmail = GmailDeltaApplyInvariantTests
    typealias Outlook = OutlookChangeReadingTests
    typealias Boundary = ReleaseBoundaryRecheckTests

    /// The folder path of every row held for the email.
    static func held(_ pool: DatabasePool, _ email: String) throws -> [String] {
        try pool.read { db in
            try MessageHeader.filter(Column("rfc822MessageId").like("%\(email)@example.com%")).fetchAll(db)
        }.map(\.folderPath)
    }

    /// A newer delete of the same email, queued behind the refused archive.
    enum NewerDelete: CaseIterable { case none, taken, refusedToo }

    /// Makes the next refusal of every queued move its last counted one.
    static func oneRefusalFromTheLimit(_ pool: DatabasePool) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE pendingOperation SET retryCount = ?",
                           arguments: [SyncConfig.pendingOperationServerRefusalRetryLimit - 1])
        }
    }

    static func drain(_ pool: DatabasePool, accountId: String, provider: any EmailProvider) async throws {
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        for _ in 0..<300 {
            let empty = try await pool.read { db in try PendingOperation.fetchCount(db) == 0 }
            let quiet = await AccountManager.shared.pendingQueueIsQuiescentForTesting()
            if empty && quiet { break }
            if quiet { await AccountManager.shared.drainPendingQueue() }
            try await Task.sleep(for: .milliseconds(10))
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
        let left = try await pool.read { db in try PendingOperation.fetchCount(db) }
        #expect(left == 0, "setup: the queue is empty")
        // The next pass runs after a completed action's protection has lapsed.
        await AccountManager.shared.clearRecentlyCompletedForTesting()
    }

    /// Runs `body` with an empty warning store. The store is the app's own: no warning is left
    /// for the live test host's inbox.
    static func withNoWarnings(_ body: () async throws -> Void) async throws {
        await RefusedMailChangeStore.shared.removeAllForTesting()
        do { try await body() } catch {
            await RefusedMailChangeStore.shared.removeAllForTesting()
            throw error
        }
        await RefusedMailChangeStore.shared.removeAllForTesting()
    }

    static func expectWarned(accountId: String, subject: String, moves: Int) async {
        let warned = await RefusedMailChangeStore.shared.accounts
        #expect(warned.map(\.id) == [accountId], "one bar, for the account")
        #expect(warned.first?.changes.first == RefusedMailChange(action: "move", subject: subject, emailCount: 1),
                "the refused archive is named with its subject")
        #expect(warned.first?.changes.count == moves, "one line for each move given up")
    }

    @Test("Gmail: a refused archive shows the email in the Inbox again after the next pass; a newer delete the server takes stands",
          arguments: NewerDelete.allCases)
    func gmail(newer: NewerDelete) async throws {
        try await Self.withNoWarnings { try await Gmail.withWorld(seeds: [Gmail.seed("rm-1", labels: ["INBOX"])]) { w in
            try await w.foregroundPassWithFullSyncDue()
            #expect(try Boundary.tracking(w.pool, folderId: w.inbox.id), "setup: the Inbox is tracked")
            #expect(try Boundary.tracking(w.pool, folderId: w.allMail.id), "setup: All Mail is tracked")
            let row = try #require(try w.row("rm-1", in: w.inbox), "setup: listed")
            if newer == .refusedToo {
                w.server.injectTransient503OnModify(providerMessageId: "rm-1")
            } else {
                w.server.injectTransient503OnNextModify(providerMessageId: "rm-1")
            }
            await AccountManager.shared.move([row], to: w.allMail.path)
            #expect(try Self.held(w.pool, "rm-1") == [w.allMail.path], "setup: the device shows the move")
            if newer != .none {
                let moved = try #require(try w.rows("rm-1").first)
                await AccountManager.shared.move([moved], to: "TRASH")
                #expect(try w.pendingOps().count == 2, "setup: the delete waits behind the archive")
            }
            try Self.oneRefusalFromTheLimit(w.pool)
            try await Self.drain(w.pool, accountId: w.accountId, provider: w.provider)
            #expect(w.server.transient503OnModifyServedCount() == (newer == .refusedToo ? 2 : 1), "setup: the refusals")
            let expected = newer == .taken ? "TRASH" : "INBOX"
            let labels = try #require(w.server.snapshot(providerMessageId: "rm-1")).labels
            #expect(labels.contains(expected), "setup: where the server holds it: \(labels)")
            await Self.expectWarned(accountId: w.accountId, subject: row.subject, moves: newer == .refusedToo ? 2 : 1)

            let listings = GmailChangeReadingTests.windowListings(w)
            try await w.foregroundPassWithFullSyncDue()
            #expect(try Self.held(w.pool, "rm-1") == [expected],
                    "held once, where the server holds it")
            #expect(GmailChangeReadingTests.windowListings(w) == listings, "no window listing")
            #expect(try Boundary.recheck(w.pool, folderId: w.inbox.id).isEmpty, "the Inbox's list is answered")
            #expect(try Boundary.recheck(w.pool, folderId: w.allMail.id).isEmpty, "All Mail's list is answered")
        } }
    }

    @Test("Outlook: a refused archive shows the email in the Inbox again after the next pass; a newer delete the server takes stands",
          arguments: NewerDelete.allCases)
    func outlook(newer: NewerDelete) async throws {
        try await Self.withNoWarnings { try await Outlook.withWorld(seeds: [Outlook.seed("rm-2", in: Outlook.inbox, daysAgo: 1)]) { w in
            try await w.foregroundPass()
            try await w.foregroundPass()
            #expect(try Boundary.tracking(w.pool, folderId: w.folderId(w.inbox)), "setup: the Inbox is tracked")
            #expect(try Boundary.tracking(w.pool, folderId: w.folderId(w.archive)), "setup: the Archive is tracked")
            let row = try #require(try w.row("rm-2", in: w.inbox), "setup: listed")
            if newer == .refusedToo { w.server.failAllMutations(true) } else { w.server.failMoveOnce(providerMessageId: "rm-2") }
            await AccountManager.shared.move([row], to: w.archive)
            #expect(try Self.held(w.pool, "rm-2") == [w.archive], "setup: the device shows the move")
            if newer != .none {
                let moved = try #require(try w.row("rm-2", in: w.archive))
                await AccountManager.shared.move([moved], to: Outlook.trash)
                let queued = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
                #expect(queued == 2, "setup: the delete waits behind the archive")
            }
            try Self.oneRefusalFromTheLimit(w.pool)
            try await Self.drain(w.pool, accountId: w.accountId, provider: w.provider)
            let expected = newer == .taken ? Outlook.trash : w.inbox
            #expect(w.server.snapshots(rfc822MessageId: "rm-2@example.com").map(\.folderId) == [expected],
                    "setup: where the server holds it")
            await Self.expectWarned(accountId: w.accountId, subject: row.subject, moves: newer == .refusedToo ? 2 : 1)

            let listings = Boundary.outlookListings(w)
            try await w.foregroundPass()
            #expect(try Self.held(w.pool, "rm-2") == [expected], "held once, where the server holds it")
            #expect(Boundary.outlookListings(w) == listings, "no folder listing")
            #expect(try w.recheck(w.inbox).isEmpty, "the Inbox's list is answered")
            #expect(try w.recheck(w.archive).isEmpty, "the Archive's list is answered")
        } }
    }

    /// The email leaves the Inbox before the re-read, so its id names nothing any more: only
    /// the folder the refused move was going to can tell that the row it still holds is gone.
    @Test("Outlook: an email moved on the web after its archive was given up does not stay in the Archive")
    func outlookMovedOnTheWebBeforeTheReRead() async throws {
        try await Self.withNoWarnings { try await Outlook.withWorld(seeds: [Outlook.seed("rm-3", in: Outlook.inbox, daysAgo: 1)]) { w in
            try await w.foregroundPass()
            try await w.foregroundPass()
            #expect(try Boundary.tracking(w.pool, folderId: w.folderId(w.inbox)), "setup: the Inbox is tracked")
            #expect(try Boundary.tracking(w.pool, folderId: w.folderId(w.archive)), "setup: the Archive is tracked")
            let row = try #require(try w.row("rm-3", in: w.inbox), "setup: listed")
            w.server.failMoveOnce(providerMessageId: "rm-3")
            await AccountManager.shared.move([row], to: w.archive)
            try Self.oneRefusalFromTheLimit(w.pool)
            try await Self.drain(w.pool, accountId: w.accountId, provider: w.provider)
            #expect(try Self.held(w.pool, "rm-3") == [w.archive], "setup: the given-up move left the row in the Archive")
            #expect(try w.recheck(w.inbox) == ["rm-3"], "the Inbox is asked about it")
            #expect(try w.recheck(w.archive) == ["rm-3"], "so is the Archive")

            let movedId = try #require(w.server.moveFromOtherClient(providerMessageId: "rm-3", to: Outlook.trash))
            #expect(movedId != "rm-3", "setup: the move gave the email a new id")
            try await w.foregroundPass()
            #expect(try w.row("rm-3", in: w.archive) == nil, "the Archive no longer shows it")
            #expect(try Self.held(w.pool, "rm-3").allSatisfy { $0 == Outlook.trash }, "shown nowhere but where the server holds it")
        } }
    }

    /// IMAP puts a given-up move's rows back instead (`IMAPRetiredMovePutBackTests`), and a
    /// UID names nothing in another folder.
    @Test("Given up at the retry limit: read, flag and label changes are read again on every account, moves on Gmail and Outlook only",
          arguments: [AccountProvider.imap, .gmail, .outlook])
    func kindsReadAgain(provider: AccountProvider) throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let account = Account(emailAddress: "someone@example.com", displayName: "Kinds", provider: provider)
        let changes: Set<OperationType> = [.markRead, .markUnread, .markFlagged, .markUnflagged, .addUserLabel, .removeUserLabel]
        let moves: Set<OperationType> = [.archive, .delete, .move]
        let kinds: [OperationType] = [
            .archive, .delete, .move, .markRead, .markUnread, .markFlagged, .markUnflagged, .addUserLabel, .removeUserLabel,
            .setTag, .removeTag, .markReplied, .markForwarded, .saveDraft, .deleteDraft,
        ]
        let read = try pool.write { db in
            try account.insert(db)
            return try kinds.filter {
                try AccountOperationExecutor.readsAgainWhenRetired(
                    PendingOperation(type: $0, messageIds: ["1"], accountId: account.id, folderPath: "INBOX"), db: db)
            }
        }
        #expect(Set(read) == (provider == .imap ? changes : changes.union(moves)))
    }
}
