/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import os
@testable import TabMail

/// The Gmail and Exchange backfill page walk (`SyncEngine.runBackfill`): how
/// long a page is held while some of its messages keep failing with a failure
/// that is not about that message alone, and what the backfill worker does
/// after a call that only held a page.
///
/// The properties asserted: a held page is never passed over inside the hold
/// bound, wherever the bound is counted from, and is passed over once the
/// bound has run out, so the folder completes. The bound is counted from the
/// first hold of the page the saved token names now: it survives a relaunch,
/// and it starts again when the token has moved (the walk advanced, a reset,
/// a refused token's restart). A token another writer saved meanwhile is kept.
/// A page-list request that gets no answer is retried after the connection
/// backoff in the same call. A call that only held a page did no work, and the
/// worker waits its idle delay before the next one. Each call has a deadline
/// only so a regression ends with failed assertions instead of hanging.
@Suite("Backfill page walk — the hold bound", .serialized, .processGlobalState)
struct BackfillPageWalkHoldBoundTests {
    private typealias F = BackfillPageWalkFixture

    private static var bound: TimeInterval { SyncConfig.backfillPageHoldSeconds }
    /// A step well inside the bound, so "just before" and "just after" it are
    /// unambiguous whatever the bound is configured to.
    private static var margin: TimeInterval { bound / 60 }

    private static func setHoldClock(_ now: Date?) {
        SyncEngine.backfillPageHoldNowForTesting.withLock { $0 = now }
    }

    private static func gmailInbox(
        _ accountId: String, pool: DatabasePool
    ) throws -> (StatefulGmailActionServer, Account) {
        let server = StatefulGmailActionServer(messages: [
            F.gmailSeed("m1", label: "INBOX", daysAgo: 1),
            F.gmailSeed("m2", label: "INBOX", daysAgo: 2),
            F.gmailSeed("m3", label: "INBOX", daysAgo: 3),
        ])
        server.servePagedListings(pageSize: F.pageSize)
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        return (server, account)
    }

    private static func isComplete(_ accountId: String, _ path: String, pool: DatabasePool) throws -> Bool {
        try #require(try F.folder(accountId, path, pool: pool)).backfillComplete
    }

    // MARK: - Which failure decides a page

    /// Page 1's two messages both fail: m2 with an answer about that message
    /// (a 400), m1 with a 503 the server answers later. The per-message
    /// failure reaches the walk first; the page is still held, because one
    /// failure that is not about its message alone holds the page whatever
    /// arrived before it.
    @Test("Gmail: a page whose per-message failure arrives first is still held")
    func gmailPerMessageFailureFirstStillHolds() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let accountId = "gm-per-message-first"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectUnclassified400OnGet(providerMessageId: "m2")
        server.injectGetFailure(providerMessageId: "m1", .status(503), answeredAfter: 0.5)
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(server.unclassified400OnGetServedCount() == 1)
        #expect(server.getFailuresServedCount(providerMessageId: "m1") == 1)
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "a held page was passed over")
        #expect(F.gmailListPageTokens(server, label: "INBOX") == [nil],
                "the walk moved past the held page: \(F.gmailListPageTokens(server, label: "INBOX"))")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool).isEmpty)
    }

    /// The mirror order: page 1's m1 answers 503 at once, and m2 answers 400
    /// (about that message) later, so the per-message failure is the last to
    /// reach the walk. The page is still held: the stricter failure decides,
    /// not the last one. Once the 503 clears, the 400 alone is passed over
    /// and the folder completes without m2.
    @Test("Gmail: a page whose per-message failure arrives last is still held")
    func gmailPerMessageFailureLastStillHolds() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let accountId = "gm-per-message-last"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        server.injectGetFailure(providerMessageId: "m2", .status(400), answeredAfter: 0.5)
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(server.getFailuresServedCount(providerMessageId: "m1") == 1)
        #expect(server.getFailuresServedCount(providerMessageId: "m2") == 1)
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "a held page was passed over because its last failure was per message")
        #expect(F.gmailListPageTokens(server, label: "INBOX") == [nil],
                "the walk moved past the held page: \(F.gmailListPageTokens(server, label: "INBOX"))")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool).isEmpty)

        server.clearGetFailure(providerMessageId: "m1")
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "the 400 alone held the page")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m3"])
    }

    /// The page's last message fails because the token refresh a 401 triggers
    /// fails (what a refused or unreachable sign-in looks like to the walk).
    /// That is not an answer about the message, so the page is held inside
    /// the bound; once sign-in works again the next call loads the message.
    @Test("Gmail: a message whose token refresh fails mid-page holds its page")
    func gmailFailedTokenRefreshMidPageHolds() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-refresh-fails"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m3", .status(401))
        server.failTokenRefresh(true)
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        Self.setHoldClock(start.addingTimeInterval(Self.bound - Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(server.failedTokenRefreshCount() == 2, "refused refreshes: \(server.failedTokenRefreshCount())")
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "a page whose token refresh failed was passed over")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2"])

        server.clearGetFailures()
        server.failTokenRefresh(false)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(try Self.isComplete(accountId, "INBOX", pool: pool))
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2", "m3"])
    }

    // MARK: - Where the bound is counted from

    /// A fresh engine on the same database (a relaunch) counts the bound from
    /// the page's first hold, not from its own first sight of the page: a
    /// relaunch inside the bound still holds, a relaunch past it passes the
    /// message over and completes the folder.
    @Test("Gmail: a relaunch counts the bound from the page's first hold")
    func gmailRelaunchCountsTheBoundFromTheFirstHold() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-relaunch"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m3", .status(503))
        let start = Date()

        Self.setHoldClock(start)
        let first = await F.registeredEngine(accountId: accountId, provider: server.provider())
        _ = await first.runBackfill(account: account, deadline: F.deadline())

        Self.setHoldClock(start.addingTimeInterval(Self.bound - Self.margin))
        let second = await F.registeredEngine(accountId: accountId, provider: server.provider())
        _ = await second.runBackfill(account: account, deadline: F.deadline())
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "a relaunch inside the bound passed the page over")

        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        let third = await F.registeredEngine(accountId: accountId, provider: server.provider())
        // The walk alone past the bound: passing m3 over arms one more check of
        // the folder by its catch-up (#849), whose own load asks for m3 again;
        // that check is pinned in GmailCatchUpTests.walkPassingOverAMessageArmsOneCheck.
        _ = await third.runBackfillWalk(account: account, deadline: F.deadline())

        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "a relaunch restarted the bound: the page stayed held past it")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2"])
        #expect(server.getFailuresServedCount(providerMessageId: "m3") == 3)
    }

    /// Page 1 is held, then loads just before the bound and the walk moves
    /// on; page 2 is then held. Page 2's bound starts at its own first hold:
    /// it is still held after page 1's bound would have run out, and is passed
    /// over only after its own.
    @Test("Gmail: a page held after the walk advanced starts a fresh bound")
    func gmailPageHeldAfterAdvanceStartsAFreshBound() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-fresh-after-advance"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        server.injectGetFailure(providerMessageId: "m3", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()
        let secondHold = start.addingTimeInterval(Self.bound - Self.margin)

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        server.clearGetFailure(providerMessageId: "m1")
        Self.setHoldClock(secondHold)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2"], "precondition: page 1 loaded and the walk moved on")

        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "page 2 inherited page 1's bound and was passed over early")

        Self.setHoldClock(secondHold.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "page 2 stayed held past its own bound")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2"])
    }

    /// The first page is held, then a crawl reset (`resetCrawlState`) starts
    /// the walk over. The page held after the reset starts a fresh bound, even
    /// though it is the same first page with the same (absent) token.
    @Test("Gmail: a page held again after a crawl reset starts a fresh bound")
    func gmailPageHeldAfterResetStartsAFreshBound() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-fresh-after-reset"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()
        let secondHold = start.addingTimeInterval(Self.bound - Self.margin)

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        await engine.resetCrawlState()
        Self.setHoldClock(secondHold)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "the page held after the reset kept the old bound and was passed over early")
        #expect(F.gmailListPageTokens(server, label: "INBOX").allSatisfy { $0 == nil },
                "the walk moved past the held first page: \(F.gmailListPageTokens(server, label: "INBOX"))")

        Self.setHoldClock(secondHold.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "the page stayed held past its fresh bound")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m2", "m3"])
    }

    /// Page 2 is held, then its saved token is refused and the walk restarts
    /// from the top, where page 1 (one of its messages lost locally) is held.
    /// That hold starts a fresh bound: it is still held after page 2's bound
    /// would have run out.
    @Test("Gmail: a page held after a refused token's restart starts a fresh bound")
    func gmailPageHeldAfterRestartStartsAFreshBound() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-fresh-after-restart"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m3", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()
        let secondHold = start.addingTimeInterval(Self.bound - Self.margin)

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try F.folder(accountId, "INBOX", pool: pool)?.backfillPageToken != nil, "precondition: page 2 is held by its saved token")

        server.expireIssuedPageTokens()
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        try await pool.write { db in
            _ = try MessageHeader
                .filter(Column("folderId") == "\(accountId):INBOX" && Column("messageId") == "m1")
                .deleteAll(db)
        }
        Self.setHoldClock(secondHold)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(server.rejectedPageTokenCount() == 1, "precondition: the saved token was refused once")

        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "the page held after the restart kept the old bound")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m2"], "the restarted page was passed over early")

        server.clearGetFailures()
        Self.setHoldClock(secondHold.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try Self.isComplete(accountId, "INBOX", pool: pool))
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2", "m3"])
    }

    /// Page 1 is held on m1, then m1 arrives by another path (scrolling to
    /// older mail inserts it), so the next call finds every id on page 1
    /// already loaded and moves on without fetching; page 2 is then held.
    /// Page 2's bound starts at its own first hold, not page 1's.
    @Test("Gmail: a page held after an already-loaded page was moved past starts a fresh bound")
    func gmailPageHeldAfterAllExistAdvanceStartsAFreshBound() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-fresh-after-all-exist"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        server.injectGetFailure(providerMessageId: "m3", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()
        let secondHold = start.addingTimeInterval(Self.bound - Self.margin)

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        try F.insertHeader("m1", accountId: accountId, path: "INBOX", pool: pool)
        Self.setHoldClock(secondHold)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(server.getFailuresServedCount(providerMessageId: "m1") == 1,
                "precondition: page 1 was moved past with every id already loaded, not fetched again")
        #expect(server.getFailuresServedCount(providerMessageId: "m3") == 1, "precondition: page 2 is held")

        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "page 2 inherited page 1's bound and was passed over early")

        Self.setHoldClock(secondHold.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "page 2 stayed held past its own bound")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2"])
    }

    /// The two user gestures that start a folder's walk over from the top.
    enum WalkRestartingWipe: String, CaseIterable, Sendable {
        /// Reset Message Data on one account (`SyncEngine.resetMessageDataTxn`).
        case accountReset
        /// Delete All Email Index Data in Settings (`SyncEngine.localIndexWipeTxn`).
        case settingsWipe
    }

    /// The first page is held, then the user resets the account's message
    /// data or wipes the local index. Both clear the saved token and the
    /// page's first hold, so the page held after the wipe starts a fresh
    /// bound even though it is the same first page with the same (absent)
    /// token.
    @Test("Gmail: a page held again after an account reset or the Settings wipe starts a fresh bound",
          arguments: WalkRestartingWipe.allCases)
    func gmailPageHeldAfterWipeStartsAFreshBound(_ wipe: WalkRestartingWipe) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-fresh-after-\(wipe.rawValue)"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()
        let secondHold = start.addingTimeInterval(Self.bound - Self.margin)

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try F.folder(accountId, "INBOX", pool: pool)?.backfillPageHeldSince != nil, "precondition: page 1 is held")
        try await pool.write { db in
            switch wipe {
            case .accountReset: try SyncEngine.resetMessageDataTxn(db, accountId: accountId)
            case .settingsWipe: try SyncEngine.localIndexWipeTxn(db)
            }
        }
        let wiped = try #require(try F.folder(accountId, "INBOX", pool: pool))
        #expect(wiped.backfillPageToken == nil && wiped.backfillPageHeldSince == nil,
                "the wipe left the walk's position behind: token \(String(describing: wiped.backfillPageToken)), first hold \(String(describing: wiped.backfillPageHeldSince))")

        Self.setHoldClock(secondHold)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "the page held after the wipe kept the old bound and was passed over early")
        #expect(F.gmailListPageTokens(server, label: "INBOX").allSatisfy { $0 == nil },
                "the walk moved past the held first page: \(F.gmailListPageTokens(server, label: "INBOX"))")

        Self.setHoldClock(secondHold.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "the page stayed held past its fresh bound")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m2", "m3"])
    }

    // MARK: - Another writer, and a page list with no answer

    /// While the walk's request with its saved token is in flight, another
    /// writer saves a newer token and hold time for the folder; then the
    /// provider refuses the walk's token. The walk's restart drops only the
    /// token it listed with: the newer token and its hold time are kept.
    @Test("Gmail: a refused token's restart keeps a token another writer saved meanwhile")
    func gmailRestartKeepsAConcurrentlySavedToken() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-sibling-token"
        let folderId = "\(accountId):INBOX"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m3", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()
        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        let listedToken = try #require(try F.folder(accountId, "INBOX", pool: pool)?.backfillPageToken)

        let siblingToken = "sibling-page-token"
        let siblingHeldSince = Date(timeIntervalSince1970: (start.timeIntervalSince1970 - Self.margin).rounded())
        let siblingWrote = OSAllocatedUnfairLock(initialState: false)
        server.onRejectedPageToken { refused in
            guard refused == listedToken, !siblingWrote.withLock({ $0 }) else { return }
            // Another writer moves the folder on while this request is in flight.
            try? pool.write { db in
                _ = try Folder.filter(Column("id") == folderId).updateAll(db,
                    Column("backfillPageToken").set(to: siblingToken),
                    Column("backfillPageHeldSince").set(to: siblingHeldSince))
            }
            siblingWrote.withLock { $0 = true }
        }
        server.expireIssuedPageTokens()
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(siblingWrote.withLock { $0 }, "precondition: the other writer ran")
        let inbox = try #require(try F.folder(accountId, "INBOX", pool: pool))
        #expect(inbox.backfillPageToken == siblingToken, "the restart dropped a token another writer saved: \(String(describing: inbox.backfillPageToken))")
        #expect(inbox.backfillPageHeldSince.map { abs($0.timeIntervalSince(siblingHeldSince)) < 1 } == true,
                "the restart dropped the other writer's hold time: \(String(describing: inbox.backfillPageHeldSince))")
        #expect(!inbox.backfillComplete)
    }

    /// While page 2's m3 is being fetched (and answers 503), another writer
    /// saves a different token for the folder with an old hold time, one
    /// already past the bound. The walk holds its page for this call without
    /// acting on that writer's state: it neither moves the token on nor takes
    /// over the other page's first hold, so nothing is passed over and the
    /// folder does not complete.
    @Test("Gmail: a page held after another writer moved its token keeps that writer's token and hold time")
    func gmailHoldAfterTheTokenMovedMidFetchKeepsTheOtherWritersState() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "gm-token-moved-mid-fetch"
        let folderId = "\(accountId):INBOX"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m3", .status(503))
        let start = Date()
        let otherToken = "other-writer-page-token"
        let otherHeldSince = Date(timeIntervalSince1970: (start.timeIntervalSince1970 - Self.bound - Self.margin).rounded())
        let otherWrote = OSAllocatedUnfairLock(initialState: false)
        server.onGet(providerMessageId: "m3") {
            guard !otherWrote.withLock({ $0 }) else { return }
            // Another writer moves the folder on while this fetch is in flight.
            try? pool.write { db in
                _ = try Folder.filter(Column("id") == folderId).updateAll(db,
                    Column("backfillPageToken").set(to: otherToken),
                    Column("backfillPageHeldSince").set(to: otherHeldSince))
            }
            otherWrote.withLock { $0 = true }
        }
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(otherWrote.withLock { $0 }, "precondition: the other writer ran")
        #expect(server.getFailuresServedCount(providerMessageId: "m3") == 1)
        let inbox = try #require(try F.folder(accountId, "INBOX", pool: pool))
        #expect(inbox.backfillPageToken == otherToken,
                "the walk overwrote a token another writer saved: \(String(describing: inbox.backfillPageToken))")
        #expect(inbox.backfillPageHeldSince.map { abs($0.timeIntervalSince(otherHeldSince)) < 1 } == true,
                "the walk changed the other writer's hold time: \(String(describing: inbox.backfillPageHeldSince))")
        #expect(!inbox.backfillComplete, "the walk passed the held page over")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2"])
    }

    /// Page 2's listing gets no answer once (the connection drops). That is
    /// not a reason to skip the folder: the walk backs off and lists the same
    /// page again with the same token in the same call, and completes.
    @Test("Gmail: a page list with no answer backs off and is listed again in the same call")
    func gmailPageListWithNoAnswerBacksOffAndRetries() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let accountId = "gm-list-no-answer"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.failListings(transport: .networkConnectionLost, label: "INBOX", onlyWithPageToken: true, times: 1)
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(server.listingFailuresServedCount() == 1)
        let tokens = F.gmailListPageTokens(server, label: "INBOX")
        #expect(tokens.count == 3, "listing requests: \(tokens)")
        guard tokens.count == 3 else { return }
        #expect(tokens[0] == nil)
        #expect(tokens[1] != nil && tokens[2] == tokens[1], "page 2 was not listed again with the same token: \(tokens)")
        #expect(try Self.isComplete(accountId, "INBOX", pool: pool), "a page list with no answer skipped the folder for the call")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m1", "m2", "m3"])
    }

    // MARK: - Exchange

    /// Exchange: the last page's only message answers 500. The page is held
    /// inside the bound (each later call lists only it), then passed over, and
    /// the folder completes without it.
    @Test("Exchange: a message failing with a 5xx holds its page until the bound, then is passed over")
    func exchangeServerErrorHoldsUntilTheBound() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { Self.setHoldClock(nil) }
        let accountId = "ex-hold-bound"
        let folderId = "inbox-folder"
        let server = StatefulExchangeActionServer(messages: (1...3).map {
            F.exchangeSeed("x\($0)", folderId: folderId, daysAgo: Double($0))
        })
        defer { server.close() }
        server.servePagedListings(pageSize: F.pageSize)
        server.injectGetFailure(providerMessageId: "x3", status: 500)
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: folderId, role: .inbox, pool: pool)
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let start = Date()

        Self.setHoldClock(start)
        _ = await engine.runBackfill(account: account, deadline: F.deadline())
        Self.setHoldClock(start.addingTimeInterval(Self.bound - Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(try !Self.isComplete(accountId, folderId, pool: pool), "the page was passed over inside the hold bound")
        #expect(try F.messageIds(accountId, folderId, pool: pool) == ["x1", "x2"])
        #expect(F.graphListRequests(server, folderId: folderId) == 3,
                "the later call re-listed more than the held page: \(F.graphListRequests(server, folderId: folderId))")

        Self.setHoldClock(start.addingTimeInterval(Self.bound + Self.margin))
        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(try Self.isComplete(accountId, folderId, pool: pool), "the page stayed held past the bound")
        #expect(try F.messageIds(accountId, folderId, pool: pool) == ["x1", "x2"])
        #expect(server.getFailuresServedCount(providerMessageId: "x3") == 3)
    }

    /// Exchange: the last page's only message answers 404 (gone). That is an
    /// answer about the message: the walk moves past it and completes the
    /// folder in the same call, having asked for it once.
    @Test("Exchange: a message answering 404 is passed over and the folder completes")
    func exchangeNotFoundAdvancesAndCompletes() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let accountId = "ex-per-message"
        let folderId = "inbox-folder"
        let server = StatefulExchangeActionServer(messages: (1...3).map {
            F.exchangeSeed("x\($0)", folderId: folderId, daysAgo: Double($0))
        })
        defer { server.close() }
        server.servePagedListings(pageSize: F.pageSize)
        server.injectGetFailure(providerMessageId: "x3", status: 404)
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .outlook, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: folderId, role: .inbox, pool: pool)
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        _ = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(try Self.isComplete(accountId, folderId, pool: pool), "a per-message failure kept the folder from completing")
        #expect(try F.messageIds(accountId, folderId, pool: pool) == ["x1", "x2"])
        #expect(server.getFailuresServedCount(providerMessageId: "x3") == 1)
        #expect(F.graphListRequests(server, folderId: folderId) == 2)
    }

    // MARK: - The worker's pace after a call that only held a page

    /// A call that lists a held page again and loads nothing new did no work.
    @Test("A call that only holds a page again reports no work")
    func heldPageCallReportsNoWork() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let accountId = "gm-held-no-work"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())

        let firstDidWork = await engine.runBackfill(account: account, deadline: F.deadline())
        let secondDidWork = await engine.runBackfill(account: account, deadline: F.deadline())

        #expect(firstDidWork, "precondition: the first call loaded m2")
        #expect(!secondDidWork, "a call that only held a page again reported work")
    }

    /// Poll `condition` until it holds or `seconds` pass; whether it held.
    private static func eventually(within seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// The requests `server` received until nine tenths of `idleDelay` after its
    /// second GET of m1 (the walk call that held the page again), read from the
    /// times the server noted, so a test that looks late counts the same; and
    /// how many of them were GETs of m1.
    private static func insideIdleDelay(
        _ server: StatefulGmailActionServer, _ idleDelay: TimeInterval
    ) -> (urls: [String], walkCalls: Int, from: Date, to: Date)? {
        let received = server.http.receivedURLs()
        func isHeldGet(_ url: String) -> Bool { URL(string: url)?.path.hasSuffix("/messages/m1") == true }
        let heldGets = received.filter { isHeldGet($0.url) }
        guard heldGets.count >= 2 else { return nil }
        let from = heldGets[1].at
        let to = from.addingTimeInterval(idleDelay * 0.9)
        let urls = received.filter { $0.at <= to }.map(\.url)
        return (urls, urls.filter(isHeldGet).count, from, to)
    }

    /// The real backfill worker (`startBackfill`) on the fast-sync profile,
    /// whose delay between productive calls is zero. Page 1 is held on m1: the
    /// first call loads m2 and holds, the second only holds again and did no
    /// work. The worker then waits the profile's idle delay before listing
    /// the held page again, instead of listing it at network rate; and it
    /// does list it again once that delay has passed.
    ///
    /// The load on Gmail is counted in full (#766): every request the worker
    /// sends in those two calls, the walk's and the catch-up's that each backfill
    /// call now runs after it, extra GETs included, stays within the named
    /// limits: per call, one page list and one GET per message on the page
    /// (`F.pageSize`) for the walk, and `SyncConfig.catchUpSliceMaxRequests` for
    /// the catch-up slice; plus the one progress read of the account's total. A
    /// walk call is told by its GET of m1, the held message, which every walk
    /// call that lists the held page sends once. *Superseded (#766):* the pace was
    /// read from the INBOX list requests, which now include the catch-up's.
    @Test("On the fast-sync profile the backfill worker lists a held page again only after the idle delay, within the request budget")
    func heldPageWorkerWaitsTheIdleDelay() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let wifiOnlyKey = "backgroundSyncWiFiOnly"
        let savedWifiOnly = UserDefaults.standard.object(forKey: wifiOnlyKey)
        defer { UserDefaults.standard.set(savedWifiOnly, forKey: wifiOnlyKey) }
        UserDefaults.standard.set(false, forKey: wifiOnlyKey)
        let accountId = "gm-held-worker-pace"
        let (server, account) = try Self.gmailInbox(accountId, pool: pool)
        defer { server.close() }
        // The account's total is read once and kept, so the progress reads are one request.
        server.serveProfile()
        server.injectGetFailure(providerMessageId: "m1", .status(503))
        let engine = await F.registeredEngine(accountId: accountId, provider: server.provider())
        let wasFastSync = await MainActor.run { AccountManagerState.shared.fastSyncModeActive }
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive = true }
        let profile = await engine.getBackfillProfile()
        let idleDelay = profile.interCycleIdleDelay
        let walkCalls = { server.getFailuresServedCount(providerMessageId: "m1") }
        let progressReads = 1
        let walkCallBudget = 1 + F.pageSize
        let callBudget = walkCallBudget + SyncConfig.catchUpSliceMaxRequests

        await engine.startBackfill(account: account)
        let heldTwice = await Self.eventually(within: F.safetySeconds) { walkCalls() >= 2 }
        // The third walk call may come no sooner than one idle delay after the
        // second call ended, so nothing may start inside nine tenths of it.
        let listedAgainAfterIt = await Self.eventually(within: idleDelay + F.safetySeconds) { walkCalls() >= 3 }
        let inside = Self.insideIdleDelay(server, idleDelay)
        await engine.remove(accountId: accountId)
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive = wasFastSync }

        #expect(profile == .turbo, "precondition: the worker ran on the fast-sync profile")
        #expect(profile.interCycleActiveDelay == 0, "precondition: the fast-sync profile does not wait between productive calls")
        #expect(heldTwice, "precondition: the worker listed the held page twice; walk calls: \(walkCalls())")
        let walkCallsInsideTheIdleDelay = try #require(inside?.walkCalls)
        let requestsInsideTheIdleDelay = try #require(inside?.urls.count)
        #expect(walkCallsInsideTheIdleDelay == 2,
                "the worker listed a held page again without waiting the idle delay: \(walkCallsInsideTheIdleDelay) walk calls")
        #expect(requestsInsideTheIdleDelay <= progressReads + 2 * callBudget,
                "two backfill calls sent \(requestsInsideTheIdleDelay) requests; the budget is \(progressReads) + 2 × \(callBudget): \(inside?.urls ?? [])")
        #expect(listedAgainAfterIt, "the worker stopped instead of listing the held page again after the idle delay")
        #expect(try !Self.isComplete(accountId, "INBOX", pool: pool), "a held page was passed over")
        #expect(try F.messageIds(accountId, "INBOX", pool: pool) == ["m2"])
    }

    /// Old Inbox mail, one message every eight days from 30 days ago: wider apart
    /// than a catch-up range may span, so each is a range of its own and a listing
    /// of them takes many slices.
    private static func oldInboxMail(_ count: Int) -> [(seed: StatefulGmailActionServer.Seed, date: Date)] {
        (0..<count).map { index in
            let days = 30 + 8 * Double(index)
            return (F.gmailSeed("o\(index)", label: "INBOX", daysAgo: days), F.daysAgo(days))
        }
    }

    private static func insertLocal(
        _ mail: [(seed: StatefulGmailActionServer.Seed, date: Date)], accountId: String, pool: DatabasePool
    ) throws {
        try pool.write { db in
            for (seed, date) in mail {
                let id = seed.providerMessageId
                var header = MessageHeader(
                    messageId: id, subject: "old \(id)", from: "Sender", fromAddress: "sender@example.com",
                    to: "recipient@example.com", date: date, snippet: "",
                    folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX", isInInbox: true,
                    providerDate: date)
                header.rfc822MessageId = seed.rfc822MessageId
                header.headerComplete = true
                try header.insert(db)
            }
        }
    }

    /// Only the walk's own work shortens the worker's wait while a page is held
    /// (ADR-IOS-107, amended 2026-11-12): catch-up progress counts toward the
    /// active delay only once every walk of the account is complete. Three Gmail
    /// accounts on one engine, each with its own worker, on the fast-sync
    /// profile (no delay at all after a productive call):
    /// - A holds a page, and its own catch-up keeps making progress (a listing of
    ///   many ranges, one slice per call);
    /// - C holds a page, and its catch-up has nothing to do;
    /// - B's walk is complete, and its catch-up keeps making progress meanwhile.
    /// Neither A's nor C's held page is listed again inside the idle delay.
    @Test("A held page waits the idle delay while its own account's catch-up, or another account's, keeps making progress")
    func heldPageWaitsWhileCatchUpProgresses() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        Self.setHoldClock(nil)
        let wifiOnlyKey = "backgroundSyncWiFiOnly"
        let savedWifiOnly = UserDefaults.standard.object(forKey: wifiOnlyKey)
        defer { UserDefaults.standard.set(savedWifiOnly, forKey: wifiOnlyKey) }
        UserDefaults.standard.set(false, forKey: wifiOnlyKey)

        // Enough ranges that neither listing completes inside the test: each
        // slice lists at most `catchUpSliceMaxRequests` requests, three per range.
        let old = Self.oldInboxMail(150)
        // A: a held page, and a catch-up listing of the old mail.
        let (serverA, accountA) = try Self.gmailInbox("gm-held-own-progress", pool: pool)
        defer { serverA.close() }
        // C: a held page, and a catch-up with nothing to do (listed just now).
        let (serverC, accountC) = try Self.gmailInbox("gm-held-no-progress", pool: pool)
        defer { serverC.close() }
        for server in [serverA, serverC] {
            server.serveProfile()
            server.injectGetFailure(providerMessageId: "m1", .status(503))
        }
        for mail in old { serverA.addMessage(mail.seed) }
        try Self.insertLocal(old, accountId: accountA.id, pool: pool)
        let listedJustNow = GmailCatchUpState(lastCompletedAt: Date()).encoded()
        try await pool.write { db in
            try db.execute(sql: "UPDATE folder SET catchUpState = ? WHERE accountId = ?", arguments: [listedJustNow, accountC.id])
        }
        // B: walk complete, and a catch-up listing of the old mail.
        let serverB = StatefulGmailActionServer(messages: old.map(\.seed))
        defer { serverB.close() }
        serverB.serveProfile()
        let accountB = try FolderEpochTestFixture.makeAccount(id: "gm-catch-up-progress", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountB.id, path: "INBOX", role: .inbox, pool: pool)
        try Self.insertLocal(old, accountId: accountB.id, pool: pool)
        try await pool.write { db in
            try db.execute(sql: "UPDATE folder SET backfillComplete = 1 WHERE accountId = ?", arguments: [accountB.id])
        }

        let engine = SyncEngine()
        for (account, server) in [(accountA, serverA), (accountB, serverB), (accountC, serverC)] {
            let provider = server.provider()
            await engine.register(
                accountId: account.id, provider: provider,
                workQueue: ProviderWorkQueue(provider: provider, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
        }
        let wasFastSync = await MainActor.run { AccountManagerState.shared.fastSyncModeActive }
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive = true }
        let profile = await engine.getBackfillProfile()
        let idleDelay = profile.interCycleIdleDelay
        let walkCallsA = { serverA.getFailuresServedCount(providerMessageId: "m1") }
        let walkCallsC = { serverC.getFailuresServedCount(providerMessageId: "m1") }
        let catchUpLists = { (server: StatefulGmailActionServer) in
            server.http.recordedCalls().filter { $0.url.contains("after") }.count
        }

        for account in [accountA, accountB, accountC] { await engine.startBackfill(account: account) }
        let heldTwice = await Self.eventually(within: F.safetySeconds) { walkCallsA() >= 2 && walkCallsC() >= 2 }
        let catchUpListsAAtStart = catchUpLists(serverA)
        // The next walk call of A or C may come no sooner than one idle delay
        // after its second call ended, so none may start inside nine tenths of it.
        // The servers' own times tell, however late this test wakes up.
        try? await Task.sleep(for: .seconds(idleDelay * 0.9))
        let insideA = Self.insideIdleDelay(serverA, idleDelay)
        let insideC = Self.insideIdleDelay(serverC, idleDelay)
        let listsB = serverB.http.receivedURLs().filter { $0.url.contains("after") }.map(\.at)
        let listingA = GmailCatchUpState.decode(try F.folder(accountA.id, "INBOX", pool: pool)?.catchUpState)?.listing
        let listingB = GmailCatchUpState.decode(try F.folder(accountB.id, "INBOX", pool: pool)?.catchUpState)?.listing
        for account in [accountA, accountB, accountC] { await engine.remove(accountId: account.id) }
        await MainActor.run { AccountManagerState.shared.fastSyncModeActive = wasFastSync }

        #expect(profile == .turbo, "precondition: the workers ran on the fast-sync profile")
        #expect(profile.interCycleActiveDelay == 0, "precondition: the fast-sync profile does not wait between productive calls")
        #expect(heldTwice, "precondition: both workers listed their held page twice (A \(walkCallsA()), C \(walkCallsC()))")
        let waitA = try #require(insideA), waitC = try #require(insideC)
        let walkCallsAInside = waitA.walkCalls
        let walkCallsCInside = waitC.walkCalls
        let catchUpListsBInside = listsB.filter { $0 > waitC.from && $0 <= waitC.to }.count
        #expect(catchUpListsAAtStart >= 1, "precondition: A's own catch-up made progress before the wait")
        #expect(listingA != nil, "precondition: A's catch-up listing still had progress to make")
        #expect(catchUpListsBInside >= 1, "precondition: B's catch-up kept making progress during the wait")
        #expect(listingB != nil, "precondition: B's catch-up listing still had progress to make")
        #expect(walkCallsAInside == 2,
                "A listed its held page again inside the idle delay while its own catch-up progressed: \(walkCallsAInside) walk calls")
        #expect(walkCallsCInside == 2,
                "C listed its held page again inside the idle delay while B's catch-up progressed: \(walkCallsCInside) walk calls")
    }
}
