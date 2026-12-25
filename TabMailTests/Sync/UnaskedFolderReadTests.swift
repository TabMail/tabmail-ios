/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// An Outlook sync whose time ends before it has asked every folder (#2205). What
/// it did not ask, it did not read: a sync whose every asked folder failed has
/// failed, and in the foreground it reads once more at once, as after any lost
/// connection. One that asked no folder is no success.
///
/// Each test asserts what the user sees (rows, the account's sync time) and how
/// many reads the server got. The time ends exactly between two requests: the
/// engine's clock follows the requests the fake server has received.
@Suite("Folders a sync had no time to ask", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
struct UnaskedFolderReadTests {
    typealias Outlook = OutlookChangeReadingTests

    /// The engine's change-read clock. It stands still, and jumps one whole read
    /// budget at each counted request, at most `jumps` times.
    final class BudgetClock: Sendable {
        let start = Date()
        private let state = Mutex<(jumps: Int, requests: @Sendable () -> Int)>((0, { 0 }))

        func endBudget(times jumps: Int, atEach requests: @escaping @Sendable () -> Int) {
            state.withLock { $0 = (jumps, requests) }
        }

        func read() -> Date {
            let (jumps, requests) = state.withLock { $0 }
            let ended = min(jumps, requests())
            return start.addingTimeInterval(Double(ended) * SyncConfig.changeReadBudgetSeconds)
        }
    }

    static let longAgo = Date(timeIntervalSinceNow: -3_600)

    static func setLastSynced(_ pool: DatabasePool, _ accountId: String) async throws {
        try await pool.write { db in
            _ = try Account.filter(Column("id") == accountId).updateAll(
                db, Column("lastSyncedAt").set(to: longAgo), Column("lastFullSyncAt").set(to: Date()))
        }
    }

    static func countsAsSynced(_ pool: DatabasePool, _ accountId: String) async throws -> Bool {
        let account = try await pool.read { db in try Account.fetchOne(db, key: accountId) }
        return (account?.lastSyncedAt).map { $0.timeIntervalSince(longAgo) > 60 } ?? false
    }

    // MARK: - Outlook

    /// Every folder tracks; the Inbox and the Archive each have one new message.
    /// `pages` counts the folders asked since then.
    static func withOutlook(
        _ body: (Outlook.World, SyncEngine, BudgetClock, _ pages: @escaping @Sendable () -> Int) async throws -> Void
    ) async throws {
        try await Outlook.withWorld { w in
            try await w.baselineAll()
            w.server.deliver(Outlook.seed("new-inbox", in: Outlook.inbox, daysAgo: 0))
            w.server.deliver(Outlook.seed("new-archive", in: Outlook.archive, daysAgo: 0))
            try await setLastSynced(w.pool, w.accountId)
            let server = w.server
            let before = count(server, "/messages/delta")
            let clock = BudgetClock()
            let engine = SyncEngine(changeReadClock: { clock.read() })
            await engine.register(
                accountId: w.accountId, provider: w.provider,
                workQueue: ProviderWorkQueue(provider: w.provider, maxConcurrency: 1))
            do {
                try await body(w, engine, clock) { count(server, "/messages/delta") - before }
            } catch {
                await engine.remove(accountId: w.accountId)
                throw error
            }
            await engine.remove(accountId: w.accountId)
        }
    }

    static func count(_ server: StatefulExchangeActionServer, _ path: String) -> Int {
        server.http.recordedCalls().filter { $0.url.contains(path) }.count
    }

    /// RED before #2205: the folders never asked counted as read, so the sync was
    /// a success and the new mail waited for the next one.
    @Test("Outlook, foreground: the one folder asked fails and time ends; the sync reads again at once and brings the new mail")
    func everyAskedFolderFailedReadsAgainAtOnce() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            clock.endBudget(times: 1, atEach: pages)
            w.server.failDeltaPages([.transportError(.networkConnectionLost)])

            _ = try await engine.sync(account: try w.account())
            #expect(w.server.deltaPageFailuresServed() == 1, "precondition: the first folder asked failed")
            #expect(try w.row("new-inbox", in: w.inbox) != nil, "the new mail waited for the next sync")
            #expect(try w.row("new-archive", in: w.archive) != nil, "the second read left a folder out")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(synced)
        }
    }

    @Test("Outlook, foreground: both reads fail on their only asked folder; the sync has failed, and reads no third time")
    func bothReadsFailedIsAFailedSync() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            clock.endBudget(times: 10, atEach: pages)
            w.server.failDeltaPages(Array(repeating: .transportError(.networkConnectionLost), count: 10))
            let account = try w.account()
            await #expect(throws: (any Error).self, "a sync whose every asked folder failed fails") {
                _ = try await engine.sync(account: account)
            }
            #expect(pages() == 2, "one read, and one more")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(!synced, "a sync that read nothing was recorded as one")
        }
    }

    @Test("Outlook, background: the one folder asked fails and time ends; the sync has failed and asks nothing more")
    func backgroundFailureAsksNothingMore() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            clock.endBudget(times: 1, atEach: pages)
            w.server.failDeltaPages([.transportError(.networkConnectionLost)])
            let deadline = clock.start.addingTimeInterval(SyncConfig.backgroundPerAccountTimeoutSeconds)
            let read = try await engine.backgroundDeltaSync(account: try w.account(), deadline: deadline)
            #expect(read?.failure != nil, "a sync whose every asked folder failed was a success")
            #expect(read?.readMail == false)
            #expect(pages() == 1, "the background sync read again")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(!synced, "a sync that read nothing was recorded as one")
        }
    }

    @Test("Outlook: a sync cancelled while its only asked folder fails asks nothing more, and is no success")
    func cancelledSyncAsksNothingMore() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            let running = Mutex<Task<Bool, any Error>?>(nil)
            clock.endBudget(times: 1) {
                let asked = pages()
                if asked > 0 { running.withLock { $0?.cancel() } }
                return asked
            }
            w.server.failDeltaPages([.transportError(.networkConnectionLost)])
            let account = try w.account()
            let sync = running.withLock { stored in
                let task = Task { try await engine.sync(account: account) }
                stored = task
                return task
            }
            await #expect(throws: (any Error).self, "a cancelled sync ended as a success") { _ = try await sync.value }
            #expect(pages() == 1, "the cancelled sync read again")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(!synced, "a sync that read nothing was recorded as one")
        }
    }

    /// The extra read is no way out: one that asks no folder leaves the first failure standing.
    @Test("Outlook, foreground: the one folder asked fails, and the folder list uses up the second read's time; the sync has failed")
    func secondReadThatAsksNoFolderIsAFailedSync() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            let server = w.server
            let before = Self.count(server, "/mailFolders/delta")
            let lists: @Sendable () -> Int = { Self.count(server, "/mailFolders/delta") - before }
            // The first read's time ends at its folder, the second one's at its folder list.
            clock.endBudget(times: 2) { pages() + max(0, lists() - 1) }
            w.server.failDeltaPages([.transportError(.networkConnectionLost)])
            let account = try w.account()
            await #expect(throws: (any Error).self, "the second read hid the first one's failure") {
                _ = try await engine.sync(account: account)
            }
            #expect(lists() == 2, "precondition: the sync read a second time")
            #expect(pages() == 1, "precondition: the second read asked no folder")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(!synced, "a sync that read nothing was recorded as one")
        }
    }

    /// The folder list alone uses up the time. `listFails`: it fails too, so the account's own bookmark
    /// stays as it is.
    @Test("Outlook: no folder is asked; the sync is no success, asks nothing more, and the next one brings the new mail",
          arguments: [true, false], [false, true])
    func noFolderAsked(foreground: Bool, listFails: Bool) async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            let server = w.server
            let before = Self.count(server, "/mailFolders/delta")
            clock.endBudget(times: 1) { Self.count(server, "/mailFolders/delta") - before }
            let bookmark = try w.account().lastHistoryId
            if listFails { server.refuseFolderDeltaLinks(status: 403) }
            if foreground {
                _ = try await engine.sync(account: try w.account())
            } else {
                let deadline = clock.start.addingTimeInterval(SyncConfig.backgroundPerAccountTimeoutSeconds)
                let read = try await engine.backgroundDeltaSync(account: try w.account(), deadline: deadline)
                #expect(read?.reason == "noTime")
                #expect(read?.readMail == false && read?.failure == nil)
            }
            #expect(pages() == 0, "the sync asked a folder after its time")
            let lists = Self.count(server, "/mailFolders/delta") - before
            #expect(lists == 1, "the number of reads")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(!synced, "a sync that asked no folder was recorded as one")
            let kept = try w.account().lastHistoryId == bookmark
            #expect(kept == listFails, "precondition: only a folder list that was read moves the account's bookmark")

            server.refuseFolderDeltaLinks(status: nil)
            _ = try await engine.sync(account: try w.account())
            #expect(try w.row("new-inbox", in: w.inbox) != nil, "the next sync left the new mail out")
        }
    }

    @Test("Outlook: one folder is read and the others are not asked; the sync succeeds with one read, the others keep their place, and the next sync reads them")
    func oneFolderReadIsASuccess() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            clock.endBudget(times: 1, atEach: pages)
            let archiveBefore = try w.folder(w.archive)

            _ = try await engine.sync(account: try w.account())
            #expect(pages() == 1, "the sync read again although a folder was read")
            #expect(try w.row("new-inbox", in: w.inbox) != nil)
            #expect(try w.row("new-archive", in: w.archive) == nil, "precondition: the Archive was not asked")
            let archiveAfter = try w.folder(w.archive)
            #expect(archiveAfter.changeCursor == archiveBefore.changeCursor, "the unasked folder's bookmark moved")
            #expect(archiveAfter.changeState == archiveBefore.changeState, "the unasked folder's marks moved")
            let synced = try await Self.countsAsSynced(w.pool, w.accountId)
            #expect(synced)

            _ = try await engine.sync(account: try w.account())
            #expect(try w.row("new-archive", in: w.archive) != nil, "the next sync left the unasked folder out")
        }
    }

    /// Not asked is not a failure of the folder: its finished first round still counts, so the full sync that
    /// lists it lets its bookmark cover it.
    @Test("Outlook: a folder that is not asked, its first round done, is still covered by its bookmark once the due full sync lists it")
    func unaskedFolderIsStillCovered() async throws {
        try await Self.withOutlook { w, engine, clock, pages in
            clock.endBudget(times: 1, atEach: pages)
            let archive = try w.folder(w.archive)
            var state = FolderChangeState(raw: archive.changeState)
            state.tracking = false
            let uncovered = state.encoded, accountId = w.accountId
            try await w.pool.write { db in
                _ = try Folder.filter(Column("id") == archive.id).updateAll(db, Column("changeState").set(to: uncovered))
                _ = try Account.filter(Column("id") == accountId).updateAll(db, Column("lastFullSyncAt").set(to: Self.longAgo))
            }

            _ = try await engine.sync(account: try w.account())
            #expect(pages() == 1, "precondition: the Archive was not asked")
            let after = try w.folder(w.archive)
            let covered = FolderChangeState(raw: after.changeState).tracking
            #expect(covered, "the full sync listed the folder, but its bookmark does not cover it")
            #expect(after.changeCursor == archive.changeCursor, "the unasked folder's bookmark moved")
        }
    }
}
