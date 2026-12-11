/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// THE PROPERTY: one sync at a time per account. A delta and a full sync of one
/// account are never in flight together, whichever entry point started them; a
/// pass that arrives while another runs waits its turn and then runs (a sync
/// trigger instead sets the follow-up flag and returns: `SyncFollowUpTests`);
/// and a pass that throws still hands the turn on. Passes waiting their turn each run, one
/// at a time, in arrival order, and the turn is per account. A pass never acts on
/// account sync state its caller read before its turn: a pass that waited never
/// clears or overwrites a cursor a pass ahead of it wrote, and never runs a full
/// sync that pass already ran. A foreground pass is gated by the account's two
/// clocks alone: it reads changes, and runs the full sync whenever it is due, even
/// right after a change read.
///
/// The first two drive production `SyncEngine.sync(account:)` end to end on
/// `FakeHTTP` with a
/// real `GmailProvider`, a real `DatabasePool` and Gmail's real work-queue width,
/// so the work queue's own slots cannot serialize anything. The delta's
/// `history` request and the full sync's Inbox window listing are parked so that,
/// without the semaphore, the first pass reaches its full sync while the second
/// pass's delta is still waiting for its answer. The last two drive the turn
/// itself (`SyncEngine.oneSyncAtATime`) with passes that hold it until released.
@Suite("One sync at a time per account", .serialized, .processGlobalState)
struct OneSyncAtATimeTests {
    static let accountId = "one-sync-gmail"
    /// How long a parked request waits for the event it is parked on.
    private static let parkCap: DispatchTimeInterval = .seconds(1)

    /// What the fake server saw: requests of each kind in flight, and whether a
    /// request of one kind arrived while the other kind was in flight. A full
    /// sync is seen by its Inbox window listing (`isWindowListing`): the change
    /// read also asks for the label list, so `labels` no longer marks one.
    /// `labelsRequests` counts them all: one per change read of every folder and
    /// one per full sync's folder discovery, which runs even when the Inbox
    /// window listing is skipped because the Inbox is tracked.
    final class Wire: Sendable {
        struct State {
            var historyRequests = 0
            var listingRequests = 0
            var labelsRequests = 0
            var historyInFlight = 0
            var listingsInFlight = 0
            var overlapped = false
            var historyAfterFirstListing = false
        }
        let state = Mutex(State())
        /// Signalled when the second `history` request arrives.
        let secondHistory = DispatchSemaphore(value: 0)
        /// Signalled when a window listing (a full sync) arrives.
        let listing = DispatchSemaphore(value: 0)

        var snapshot: State { state.withLock { $0 } }
    }

    static func withAppDB(_ body: (DatabasePool) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        try await body(pool)
    }

    /// A Gmail account with a cursor and, by default, no full sync yet, so every
    /// foreground pass runs its delta and then its full sync.
    static func makeAccount(
        pool: DatabasePool, lastFullSyncAt: Date? = nil, lastSyncedAt: Date? = nil
    ) throws -> Account {
        var account = Account(emailAddress: "\(accountId)@example.com", displayName: "One sync", provider: .gmail)
        account.id = accountId
        account.lastHistoryId = "1000"
        account.lastFullSyncAt = lastFullSyncAt
        account.lastSyncedAt = lastSyncedAt
        let toInsert = account
        try pool.write { db in
            try toInsert.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId).insert(db)
        }
        return account
    }

    /// The full sync's window listing of the Inbox: an unbounded first page of
    /// the window's size (a catch-up list carries a query, a later page a token,
    /// and the backfill walk's id pages are its own chunk size).
    static func isWindowListing(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return url.lastPathComponent == "messages"
            && items.contains { $0.name == "labelIds" && $0.value == "INBOX" }
            && items.contains { $0.name == "maxResults" && $0.value == String(SyncConfig.syncMessageLimit) }
            && !items.contains { $0.name == "q" || $0.name == "pageToken" }
    }

    /// The first `history` request waits for a second one (another pass's delta)
    /// before it answers; every later one waits for a window listing (a full
    /// sync). Each wait ends at `parkCap`. `historyStatus` answers every
    /// `history` request once its wait ends.
    private static func scenario(wire: Wire, historyStatus: Int = 200) -> FakeHTTP.Scenario {
        let scenario = FakeHTTP.Scenario()
        scenario.register(path: "/history", method: "GET") { _ in
            let order: Int = wire.state.withLock { state in
                state.historyRequests += 1
                if state.listingsInFlight > 0 { state.overlapped = true }
                if state.listingRequests > 0 { state.historyAfterFirstListing = true }
                state.historyInFlight += 1
                return state.historyRequests
            }
            if order == 2 { wire.secondHistory.signal() }
            return .parked {
                _ = (order == 1 ? wire.secondHistory : wire.listing).wait(timeout: .now() + parkCap)
                wire.state.withLock { $0.historyInFlight -= 1 }
                guard historyStatus == 200 else { return .status(historyStatus) }
                return .json(raw: #"{ "historyId": "1000" }"#)
            }
        }
        scenario.register(path: "/labels", method: "GET") { _ in
            wire.state.withLock { $0.labelsRequests += 1 }
            return .json(raw: #"{ "labels": [ { "id": "INBOX", "name": "INBOX", "type": "system" } ] }"#)
        }
        scenario.register(path: "/messages", method: "GET") { request in
            guard Self.isWindowListing(request.url) else { return .json(raw: #"{ "resultSizeEstimate": 0 }"#) }
            wire.state.withLock { state in
                state.listingRequests += 1
                if state.historyInFlight > 0 { state.overlapped = true }
                state.listingsInFlight += 1
            }
            wire.listing.signal()
            return .parked {
                Thread.sleep(forTimeInterval: 0.1)
                wire.state.withLock { $0.listingsInFlight -= 1 }
                return .json(raw: #"{ "resultSizeEstimate": 0 }"#)
            }
        }
        scenario.register(path: "/profile", method: "GET", response: .json(
            raw: #"{ "emailAddress": "one-sync-gmail@example.com", "historyId": "2000" }"#))
        return scenario
    }

    /// The engine of the account, on Gmail's real work-queue width. A test of
    /// the follow-up flag passes its own `syncFollowUp` and read clock.
    static func engine(
        provider: GmailProvider,
        changeReadClock: @escaping @Sendable () -> Date = { Date() },
        syncFollowUp: @escaping @Sendable (_ accountId: String) -> Void = { _ in }
    ) async -> SyncEngine {
        let engine = SyncEngine(changeReadClock: changeReadClock, syncFollowUp: syncFollowUp)
        await engine.register(
            accountId: accountId, provider: provider,
            workQueue: ProviderWorkQueue(provider: provider, maxConcurrency: SyncConfig.gmailWorkQueueConcurrency))
        return engine
    }

    /// Waits, bounded, until the fake server has seen `count` history requests.
    private static func waitForHistoryRequests(_ count: Int, wire: Wire, seconds: Double = 10) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if wire.snapshot.historyRequests >= count { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// RED on main: the work queue let the first pass's full sync run while the
    /// second pass's delta was in flight. A second foreground pass that waits its
    /// turn (Settings, a new account, the epoch rebuild) runs its delta after the
    /// first pass's full sync, and finds, on the row as it is when its turn
    /// starts, that the first pass recorded its full sync, and runs no second one
    /// (RED while it decided on its caller's copy). A sync trigger never waits:
    /// `SyncFollowUpTests`.
    @Test("A second pass waits until the first pass's full sync is done")
    func secondPassWaitsForTheFirst() async throws {
        try await Self.withAppDB { pool in
            let account = try Self.makeAccount(pool: pool)
            let wire = Wire()
            let scenario = Self.scenario(wire: wire)
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            let first = Task { try await engine.sync(account: account) }
            #expect(try await Self.waitForHistoryRequests(1, wire: wire), "precondition: the first pass's delta started")
            let secondTask = Task { _ = try await engine.sync(account: account) }
            // The second pass waits its turn while the first pass is still in its
            // change read, so it is queued behind the whole first pass.
            let queued = await Self.eventually { await engine.syncPassWaiters[Self.accountId]?.count == 1 }
            #expect(queued, "precondition: the second pass waits its turn behind the first")
            _ = try await first.value
            let finished = await Self.eventually {
                let free = await engine.syncPassRunning.isEmpty
                let waiting = await engine.syncPassWaiters[Self.accountId]
                return free && waiting == nil
            }
            #expect(finished, "the second pass never took its turn")
            if finished { try await secondTask.value }

            let seen = wire.snapshot
            #expect(!seen.overlapped, "a delta and a full sync of one account were in flight together")
            #expect(seen.listingRequests == 1, "the first pass ran the full sync, and only it")
            // A second full sync lists no Inbox window (the first one left the
            // Inbox tracked) but still discovers the folders: two change reads
            // and one full sync ask for the label list three times.
            #expect(seen.labelsRequests == 3, "no second full sync: \(seen.labelsRequests) label list requests")
            #expect(seen.historyRequests == 2, "both passes must run their delta (none is skipped or joined)")
            #expect(seen.historyAfterFirstListing, "the second pass's delta must start after the first pass's full sync")
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// A pass that throws must still hand the turn on, or every later pass of
    /// the account waits for ever. The pass throws because its delta fails
    /// (`history` answers 400) and no full sync is due, so no server contact
    /// succeeded. A failed listing no longer fails a pass (#1060): it leaves the
    /// folder unproven and keeps the full sync due.
    @Test("A pass that throws hands the turn to the next pass")
    func throwingPassHandsTheTurnOn() async throws {
        try await Self.withAppDB { pool in
            let account = try Self.makeAccount(pool: pool, lastFullSyncAt: Date())
            let wire = Wire()
            let scenario = Self.scenario(wire: wire, historyStatus: 400)
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            let first = Task { try await engine.sync(account: account) }
            #expect(try await Self.waitForHistoryRequests(1, wire: wire), "precondition: the first pass's delta started")
            // A pass that waits its turn (a sync trigger never waits: `SyncFollowUpTests`).
            let secondTask = Task { _ = try? await engine.sync(account: account) }
            let secondWaits = await Self.eventually { await engine.syncPassWaiters[Self.accountId]?.count == 1 }
            #expect(secondWaits, "precondition: the second pass waits its turn behind the first")

            await #expect(throws: (any Error).self, "precondition: the first pass throws (its delta failed, no full sync due)") {
                _ = try await first.value
            }
            #expect(try await Self.waitForHistoryRequests(2, wire: wire),
                    "the pass waiting behind a pass that threw never ran")
            if wire.snapshot.historyRequests == 2 { await secondTask.value }
            #expect(!wire.snapshot.overlapped)
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// What the fake server saw for the cursor tests below: the `startHistoryId`
    /// of every `history` request, in order, and how many window listings (full
    /// syncs) arrived.
    final class CursorWire: Sendable {
        struct State {
            var historyStarts: [String] = []
            var listingRequests = 0
        }
        let state = Mutex(State())
        /// Released by the test to answer the first window listing.
        let releaseFirstListing = DispatchSemaphore(value: 0)

        var snapshot: State { state.withLock { $0 } }
    }

    /// The server has expired cursor `1000` (its `history` answers 404) and is
    /// at `2000` now (`profile`); a `history` from any other cursor answers
    /// `2001` with no changes. With `parkFirstListing`, the first full sync's
    /// window listing waits for the test to release it. A `history` from
    /// `failingStart` fails (400): a change read that throws.
    /// `failingStart`'s history read gets `failingAnswer` (by default a 400, which
    /// a tracked folder's reader takes as a refusal; a lost connection fails the
    /// read and its retry without one).
    static func cursorScenario(
        wire: CursorWire, parkFirstListing: Bool, failingStart: String? = nil,
        failingAnswer: FakeHTTP.CannedResponse = .status(400)
    ) -> FakeHTTP.Scenario {
        let scenario = FakeHTTP.Scenario()
        scenario.register(path: "/history", method: "GET") { request in
            let start = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "startHistoryId" }?.value ?? ""
            wire.state.withLock { $0.historyStarts.append(start) }
            if start == failingStart { return failingAnswer }
            return start == "1000" ? .status(404) : .json(raw: #"{ "historyId": "2001" }"#)
        }
        scenario.register(path: "/labels", method: "GET", response: .json(
            raw: #"{ "labels": [ { "id": "INBOX", "name": "INBOX", "type": "system" } ] }"#))
        scenario.register(path: "/messages", method: "GET") { request in
            let empty = #"{ "resultSizeEstimate": 0 }"#
            guard Self.isWindowListing(request.url) else { return .json(raw: empty) }
            let order: Int = wire.state.withLock { state in
                state.listingRequests += 1
                return state.listingRequests
            }
            guard parkFirstListing, order == 1 else { return .json(raw: empty) }
            return .parked {
                _ = wire.releaseFirstListing.wait(timeout: .now() + .seconds(10))
                return .json(raw: empty)
            }
        }
        scenario.register(path: "/profile", method: "GET", response: .json(
            raw: #"{ "emailAddress": "one-sync-gmail@example.com", "historyId": "2000" }"#))
        return scenario
    }

    private static func storedCursor(_ pool: DatabasePool) throws -> String? {
        try pool.read { db in try Account.fetchOne(db, key: accountId)?.lastHistoryId }
    }

    /// RED while a pass ran on its caller's copy: a pass queued behind the
    /// launch's full sync carried the expired cursor `1000`, found it expired
    /// again, and cleared the cursor that full sync had just captured, so new
    /// mail waited for the next full sync. The waiting pass is one that waits its
    /// turn (Settings, a new account); a push's delta no longer waits.
    @Test("A pass that waited behind a full sync runs from the cursor that full sync captured")
    func waitingPassKeepsTheFreshCursor() async throws {
        try await Self.withAppDB { pool in
            let account = try Self.makeAccount(pool: pool)
            let wire = CursorWire()
            let scenario = Self.cursorScenario(wire: wire, parkFirstListing: true)
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            let first = Task { try await engine.sync(account: account) }
            let firstListed = await Self.eventually { wire.snapshot.listingRequests == 1 }
            #expect(firstListed, "precondition: the first pass reached its full sync")
            // The caller's copy still names the expired cursor.
            let second = Task { _ = try await engine.sync(account: account) }
            let secondWaits = await Self.eventually { await engine.syncPassWaiters[Self.accountId]?.count == 1 }
            #expect(secondWaits, "precondition: the pass waits its turn behind the full sync")
            wire.releaseFirstListing.signal()

            _ = try await first.value
            try await second.value

            #expect(wire.snapshot.historyStarts == ["1000", "2000"],
                    "the waiting pass must ask from the cursor the full sync captured, not its caller's")
            #expect(try Self.storedCursor(pool) == "2001", "the cursor the full sync captured was cleared")
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// RED while a pass ran on its caller's copy: the epoch rebuild (and
    /// Settings' resync) clears `lastFullSyncAt` to make the full sync due, then
    /// syncs with an account it read before the clear, whose copy still said a
    /// full sync ran a minute ago.
    @Test("A full sync made due after the caller read the account still runs")
    func fullSyncMadeDueAfterTheReadRuns() async throws {
        try await Self.withAppDB { pool in
            let aMinuteAgo = Date().addingTimeInterval(-60)
            let account = try Self.makeAccount(pool: pool, lastFullSyncAt: aMinuteAgo, lastSyncedAt: aMinuteAgo)
            try await pool.write { db in
                _ = try Account.filter(Column("id") == Self.accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: "1500"), Column("lastFullSyncAt").set(to: nil as Date?))
            }
            let wire = CursorWire()
            let scenario = Self.cursorScenario(wire: wire, parkFirstListing: false)
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            _ = try await engine.sync(account: account)

            #expect(wire.snapshot.historyStarts == ["1500"], "the delta must run from the stored cursor")
            #expect(wire.snapshot.listingRequests == 1, "the full sync the row says is due did not run")
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// The full-sync interval the sync timing promises state (promise 5: a full
    /// sync at least every 900 s in the foreground; promise 4: a return runs one
    /// when the last is older). The engine's own constant is not read here, so a
    /// changed interval fails the boundary cases below.
    static let promisedFullSyncInterval: TimeInterval = 900
    /// How far either side of the interval the boundary cases sit: more than a
    /// test's run time, so the pass sees the same side.
    static let boundaryMargin: TimeInterval = 60

    /// When the account's last full sync ran, as the foreground pass finds it.
    enum LastFullSync: String, CaseIterable, Sendable {
        /// Cleared: a release boundary, the epoch rebuild or Settings' resync.
        case never
        /// Longer ago than the full-sync interval.
        case anHourAgo
        /// Within the interval: no full sync is due.
        case aMinuteAgo
        /// Just longer ago than the promised interval: due.
        case justPastTheInterval
        /// Just within the promised interval: not due.
        case justInsideTheInterval

        var date: Date? {
            let interval = OneSyncAtATimeTests.promisedFullSyncInterval
            let margin = OneSyncAtATimeTests.boundaryMargin
            switch self {
            case .never: return nil
            case .anHourAgo: return Date().addingTimeInterval(-3600)
            case .aMinuteAgo: return Date().addingTimeInterval(-60)
            case .justPastTheInterval: return Date().addingTimeInterval(-(interval + margin))
            case .justInsideTheInterval: return Date().addingTimeInterval(-(interval - margin))
            }
        }

        /// The pass runs a full sync.
        var isDue: Bool {
            switch self {
            case .never, .anHourAgo, .justPastTheInterval: true
            case .aMinuteAgo, .justInsideTheInterval: false
            }
        }
    }

    /// RED on main: every foreground return runs a change read (the background
    /// delta) before its poll, and that read stamps `lastSyncedAt`, so the poll's
    /// foreground pass found the account synced moments ago and returned before
    /// the full sync that was due. The pass is gated by the two clocks alone: it
    /// reads changes, and runs the full sync when `lastFullSyncAt` says it is due.
    /// Either way it then starts the older-mail catch-up (the backfill worker,
    /// which stops on its own once a cycle finds nothing to do): the pass is the
    /// only automatic start, so a pass that returned early left the catch-up
    /// stopped for good.
    @Test("A pass right after a change read reads changes, runs the full sync when due, and starts the older-mail catch-up",
          arguments: LastFullSync.allCases)
    func passRightAfterAChangeRead(lastFullSync: LastFullSync) async throws {
        try await Self.withAppDB { pool in
            let anHourAgo = Date().addingTimeInterval(-3600)
            let account = try Self.makeAccount(pool: pool, lastFullSyncAt: lastFullSync.date, lastSyncedAt: anHourAgo)
            try await pool.write { db in
                _ = try Account.filter(Column("id") == Self.accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: "1500"))
            }
            let wire = CursorWire()
            let scenario = Self.cursorScenario(wire: wire, parkFirstListing: false)
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            // The change read a foreground return runs before its poll.
            _ = try await engine.backgroundDeltaSync(account: account)
            let afterRead = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId) }
            let stampedJustNow = afterRead?.lastSyncedAt.map { Date().timeIntervalSince($0) < 15 } == true
            #expect(stampedJustNow, "precondition: the change read stamped the account just now")
            #expect(wire.snapshot.historyStarts == ["1500"], "precondition: the change read ran from the stored cursor")
            #expect(wire.snapshot.listingRequests == 0, "precondition: the change read runs no full sync")
            // Counts every start of the catch-up worker; it never goes down, so a
            // worker that already finished still shows.
            let generationBefore = await engine.backfillGeneration[Self.accountId]
            let catchUpsBefore = generationBefore ?? 0
            #expect(catchUpsBefore == 0, "precondition: the change read starts no older-mail catch-up")
            // Ten seconds back, still moments ago: the pass's own stamp is then
            // seen as a later one.
            let readStamp = try await Self.backdateLastSyncedAt(pool, seconds: 10)

            // The poll's foreground pass.
            _ = try await engine.sync(account: account)

            let afterPass = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId) }
            let generationAfter = await engine.backfillGeneration[Self.accountId]
            let catchUpsAfter = generationAfter ?? 0
            #expect(wire.snapshot.historyStarts == ["1500", "2001"],
                    "the pass must read changes from the cursor the change read left")
            #expect(catchUpsAfter > catchUpsBefore,
                    "the pass did not start the older-mail catch-up, whether or not a full sync was due")
            if lastFullSync.isDue {
                let recorded = afterPass?.lastFullSyncAt.map { Date().timeIntervalSince($0) < 15 } == true
                #expect(wire.snapshot.listingRequests == 1, "the due full sync did not run after the change read")
                #expect(recorded, "the due full sync was not recorded as run")
            } else {
                let unmoved = afterPass?.lastFullSyncAt == afterRead?.lastFullSyncAt
                // No full sync: only the pass's own change read can stamp it.
                let readRecorded = afterPass?.lastSyncedAt.map { $0 > readStamp } == true
                #expect(wire.snapshot.listingRequests == 0, "a full sync ran that was not due")
                #expect(unmoved, "the last full sync time moved")
                #expect(readRecorded, "the pass did not record its own change read")
            }
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// RED on main, as above. The pass's own change read fails: the gate still
    /// runs and records the full sync when `lastFullSyncAt` says it is due, and
    /// the pass ends without an error, since that full sync listed the Inbox
    /// (one that lists no folder fails the pass: `failedReadWhoseFullSyncListsNoFolder`). When none is due, the pass reports the
    /// failed read and runs no full sync.
    @Test("A pass right after a change read runs the due full sync even when its own read fails",
          arguments: LastFullSync.allCases)
    func failedReadRightAfterAChangeRead(lastFullSync: LastFullSync) async throws {
        try await Self.withAppDB { pool in
            let anHourAgo = Date().addingTimeInterval(-3600)
            let account = try Self.makeAccount(pool: pool, lastFullSyncAt: lastFullSync.date, lastSyncedAt: anHourAgo)
            try await pool.write { db in
                _ = try Account.filter(Column("id") == Self.accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: "1500"))
            }
            let wire = CursorWire()
            let scenario = Self.cursorScenario(wire: wire, parkFirstListing: false, failingStart: "2001")
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            _ = try await engine.backgroundDeltaSync(account: account)
            let afterRead = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId) }
            let stampedJustNow = afterRead?.lastSyncedAt.map { Date().timeIntervalSince($0) < 15 } == true
            #expect(stampedJustNow, "precondition: the change read stamped the account just now")
            #expect(wire.snapshot.historyStarts == ["1500"], "precondition: the change read ran from the stored cursor")

            var failed = false
            do {
                _ = try await engine.sync(account: account)
            } catch {
                failed = true
            }

            let afterPass = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId) }
            #expect(wire.snapshot.historyStarts == ["1500", "2001"], "precondition: the pass's own change read ran, and failed")
            if lastFullSync.isDue {
                let recorded = afterPass?.lastFullSyncAt.map { Date().timeIntervalSince($0) < 15 } == true
                #expect(wire.snapshot.listingRequests == 1, "the due full sync did not run after the failed read")
                #expect(recorded, "the due full sync was not recorded as run")
                #expect(!failed, "a pass whose due full sync ran reports no error")
            } else {
                let unmoved = afterPass?.lastFullSyncAt == afterRead?.lastFullSyncAt
                #expect(wire.snapshot.listingRequests == 0, "a full sync ran that was not due")
                #expect(unmoved, "the last full sync time moved")
                #expect(failed, "the failed read is reported when no full sync is due")
            }
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// The pass's own change read loses the connection, and every folder is
    /// tracked (the Inbox and the All Mail folder Gmail's discovery always
    /// adds), so the due full sync runs but lists no folder (a tracked folder
    /// gets no window listing): no mail was read. The pass reports the failed read, stamps no
    /// `lastSyncedAt`, and still records the full sync as run (#1897).
    @Test("A failed read whose due full sync lists no folder fails the pass and stamps no lastSyncedAt")
    func failedReadWhoseFullSyncListsNoFolder() async throws {
        try await Self.withAppDB { pool in
            let anHourAgo = Date().addingTimeInterval(-3600)
            let account = try Self.makeAccount(pool: pool, lastFullSyncAt: nil, lastSyncedAt: anHourAgo)
            try await pool.write { db in
                _ = try Account.filter(Column("id") == Self.accountId)
                    .updateAll(db, Column("lastHistoryId").set(to: "2001"))
                try Folder(name: "All Mail", path: GmailProvider.archivePath, role: .archive, accountId: Self.accountId).insert(db)
                try db.execute(sql: "UPDATE folder SET changeState = ? WHERE accountId = ?",
                               arguments: [FolderChangeState(tracking: true).encoded, Self.accountId])
            }
            let syncedBefore = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId)?.lastSyncedAt }
            let wire = CursorWire()
            let scenario = Self.cursorScenario(
                wire: wire, parkFirstListing: false, failingStart: "2001", failingAnswer: .transportError(.networkConnectionLost))
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)

            var failed = false
            do {
                _ = try await engine.sync(account: account)
            } catch {
                failed = true
            }

            let afterPass = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId) }
            let starts = wire.snapshot.historyStarts
            #expect(!starts.isEmpty && starts.allSatisfy { $0 == "2001" }, "precondition: the change read ran from the bookmark, and lost the connection")
            #expect(afterPass?.lastHistoryId == "2001", "precondition: no refusal cleared the bookmark")
            #expect(wire.snapshot.listingRequests == 0, "precondition: the tracked Inbox got no window listing")
            #expect(afterPass?.lastFullSyncAt != nil, "the due full sync ran and was recorded")
            #expect(failed, "a failed read whose full sync listed no folder reports the failure")
            #expect(afterPass?.lastSyncedAt == syncedBefore, "a full sync that listed no folder stamps no lastSyncedAt")
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// Moves the account's `lastSyncedAt` `seconds` back and returns it as stored.
    private static func backdateLastSyncedAt(_ pool: DatabasePool, seconds: TimeInterval) async throws -> Date {
        let backdated = Date().addingTimeInterval(-seconds)
        try await pool.write { db in
            _ = try Account.filter(Column("id") == Self.accountId)
                .updateAll(db, Column("lastSyncedAt").set(to: backdated))
        }
        let stored = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId)?.lastSyncedAt }
        return try #require(stored, "the stamp was stored")
    }

    /// A foreground pass waits behind a held turn; the account is removed before
    /// its turn starts. It must then do nothing (no request, no write that brings
    /// the row back), report no change, and hand the turn on. A background delta
    /// that arrives during the held turn reads nothing (it sets the follow-up
    /// flag), and one that runs after the removal finds the account gone. Without
    /// the removal, the same passes do sync: that keeps the zero-request check
    /// from passing for some other reason.
    @Test("Passes whose account was removed before their turn do nothing and hand the turn on",
          arguments: [true, false])
    func removedWhileWaitingDoesNothing(removed: Bool) async throws {
        try await Self.withAppDB { pool in
            let account = try Self.makeAccount(pool: pool)
            let wire = CursorWire()
            let scenario = Self.cursorScenario(wire: wire, parkFirstListing: false)
            defer { scenario.close() }
            let provider = GmailProvider(
                userEmail: account.emailAddress, accessToken: { _ in "fake-access-token" }, session: scenario.session)
            let engine = await Self.engine(provider: provider)
            let log = PassLog()
            let held = AsyncStream<Void>.makeStream()
            let holder = Self.heldPass(engine: engine, accountId: Self.accountId, name: "held", log: log, release: held.stream)
            let turnHeld = await Self.eventually { log.snapshot == ["start held"] }
            #expect(turnHeld, "precondition: the turn is held")

            // Every caller passes the copy it read before the wait.
            let foreground = Task { try await engine.sync(account: account) }
            let foregroundWaits = await Self.eventually { await engine.syncPassWaiters[Self.accountId]?.count == 1 }
            #expect(foregroundWaits, "precondition: the foreground pass waits its turn")
            let busyRead = try await engine.backgroundDeltaSync(account: account)
            let busyReadNothing = busyRead == nil
            #expect(busyReadNothing, "a delta during a held turn read instead of setting the follow-up flag")
            if removed {
                _ = try await pool.write { db in try Account.deleteOne(db, key: Self.accountId) }
            }
            held.continuation.yield()
            await holder.value
            let changed = try await foreground.value
            let deltaRead = try await engine.backgroundDeltaSync(account: account)

            if removed {
                let deltaResult = try #require(deltaRead, "the account was free, so the delta ran")
                #expect(!changed, "a pass whose account is gone reported a change")
                #expect(deltaResult.changed == false && deltaResult.reason == "noAccount",
                        "a delta whose account is gone must report no change, for the removed account")
                #expect(scenario.recordedCalls().isEmpty, "a pass whose account is gone made a request")
                let rowGone = try await pool.read { db in try Account.fetchOne(db, key: Self.accountId) } == nil
                #expect(rowGone, "a pass whose account is gone wrote its row back")
            } else {
                #expect(!wire.snapshot.historyStarts.isEmpty, "non-vacuity: the same passes sync when the account is there")
            }
            #expect(await engine.syncPassRunning.isEmpty, "the turn was not handed on")
            #expect(await engine.syncPassWaiters[Self.accountId] == nil)
            await engine.remove(accountId: Self.accountId)
        }
    }

    /// What the passes below did, in order.
    final class PassLog: Sendable {
        let entries = Mutex<[String]>([])
        func append(_ entry: String) { entries.withLock { $0.append(entry) } }
        var snapshot: [String] { entries.withLock { $0 } }
    }

    /// `isolation: isolated (any Actor)? = #isolation` keeps `condition` on the
    /// caller's isolation, so a `@MainActor` test can pass a closure that reads
    /// its own state without sending it across an actor boundary (the target
    /// builds with `SWIFT_STRICT_CONCURRENCY: complete`).
    static func eventually(
        seconds: Double = 10,
        isolation: isolated (any Actor)? = #isolation,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Starts a pass of `accountId` that logs its start, holds its turn until
    /// `release` yields, then logs its end.
    static func heldPass(
        engine: SyncEngine, accountId: String, name: String, log: PassLog, release: AsyncStream<Void>
    ) -> Task<Void, Never> {
        Task {
            await engine.oneSyncAtATime(accountId: accountId) {
                log.append("start \(name)")
                for await _ in release { break }
                log.append("end \(name)")
            }
        }
    }

    /// Passes of one account: one running and two waiting. Handing the turn on
    /// gives it to the OLDEST waiter only and keeps the rest queued; a pass that
    /// arrives while a handed-over pass runs waits too; every pass runs, one at a
    /// time, in arrival order.
    @Test("Passes waiting behind a running pass each run, one at a time, in arrival order")
    func waitingPassesRunOneAtATimeInArrivalOrder() async throws {
        let engine = SyncEngine()
        let log = PassLog()
        let releases = (0..<4).map { _ in AsyncStream<Void>.makeStream() }
        var passes: [Task<Void, Never>] = []
        for index in 0..<3 {
            passes.append(Self.heldPass(
                engine: engine, accountId: Self.accountId, name: "\(index)", log: log, release: releases[index].stream))
            // Each pass arrives only once the one before it is running or queued.
            #expect(await Self.eventually {
                if index == 0 { return log.snapshot == ["start 0"] }
                return await engine.syncPassWaiters[Self.accountId]?.count == index
            }, "precondition: pass \(index) arrived in order")
        }

        releases[0].continuation.yield()
        #expect(await Self.eventually { log.snapshot == ["start 0", "end 0", "start 1"] },
                "the oldest waiter, and only it, takes the turn")
        #expect(await engine.syncPassWaiters[Self.accountId]?.count == 1, "the third pass still waits its turn")

        // A pass arriving while the handed-over pass runs must queue behind the third.
        passes.append(Self.heldPass(
            engine: engine, accountId: Self.accountId, name: "3", log: log, release: releases[3].stream))
        #expect(await Self.eventually { await engine.syncPassWaiters[Self.accountId]?.count == 2 },
                "a pass arriving during a handed-over turn waits")
        #expect(!log.snapshot.contains("start 3"), "a pass arriving during a handed-over turn ran alongside it")

        for index in 1..<4 {
            releases[index].continuation.yield()
            let next = index + 1
            if next < 4 {
                #expect(await Self.eventually { log.snapshot.last == "start \(next)" },
                        "pass \(next) runs once pass \(index) ends")
            }
        }
        let finished = await Self.eventually { log.snapshot.count == 8 }
        #expect(finished)
        #expect(log.snapshot == ["start 0", "end 0", "start 1", "end 1", "start 2", "end 2", "start 3", "end 3"],
                "passes ran one at a time, in arrival order")
        // A stranded pass never returns; only passes that all finished are awaited.
        if finished { for pass in passes { await pass.value } }
        #expect(await engine.syncPassRunning.isEmpty, "the account is free once the last pass ends")
        #expect(await engine.syncPassWaiters[Self.accountId] == nil)
    }

    /// The turn is per account: a pass of another account runs and finishes
    /// while this account's pass holds its turn.
    @Test("Another account's pass does not wait for this account's turn")
    func anotherAccountDoesNotWait() async throws {
        let engine = SyncEngine()
        let log = PassLog()
        let held = AsyncStream<Void>.makeStream()
        let other = AsyncStream<Void>.makeStream()
        let first = Self.heldPass(engine: engine, accountId: Self.accountId, name: "a", log: log, release: held.stream)
        #expect(await Self.eventually { log.snapshot == ["start a"] }, "precondition: this account's pass runs")

        other.continuation.yield()
        let second = Self.heldPass(
            engine: engine, accountId: "\(Self.accountId)-other", name: "b", log: log, release: other.stream)
        let ranAlongside = await Self.eventually { log.snapshot == ["start a", "start b", "end b"] }
        #expect(ranAlongside, "the other account's pass waited for this account's turn")

        held.continuation.yield()
        let finished = await Self.eventually { log.snapshot.count == 4 }
        #expect(finished)
        if finished { await first.value; await second.value }
        #expect(await engine.syncPassRunning.isEmpty)
        #expect(await engine.syncPassWaiters.isEmpty)
    }

    /// The label of the pass holding the turn (`SyncEngine.syncTurnHolders`)
    /// feeds only the debug line `[SyncTurnWait]`, so it is debug-gated like
    /// the line. With debug logging off, a pass that takes the turn records no
    /// label, and none is there once the next pass has it. With it on, the
    /// label is where the running pass was started, then where the next one
    /// was (recorded at the handover and again when that pass starts), and a
    /// free turn has none. With logging switched off while a label is held, the
    /// label is dropped by the time the next pass has the turn, so a later wait
    /// never names a holder that has gone. RED with the label stored whatever
    /// the logging setting, and with a held label kept once logging is off.
    @Test("The turn holder's label is recorded only with debug logging on; a handover names the next holder")
    func turnHolderLabelIsDebugGated() async throws {
        let previous = DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 }
        defer { DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = previous } }
        // (logging while the first pass takes the turn, logging from the handover on)
        for (logging, loggingAtHandover) in [(false, false), (true, true), (true, false)] {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = logging }
            let engine = SyncEngine()
            let accountId = Self.accountId
            let log = PassLog()
            let first = AsyncStream<Void>.makeStream()
            let second = AsyncStream<Void>.makeStream()
            let firstRelease = first.stream
            let secondRelease = second.stream
            let passA = Task {
                await engine.oneSyncAtATime(accountId: accountId, caller: "pass-a", line: 1) {
                    log.append("start a")
                    for await _ in firstRelease { break }
                    log.append("end a")
                }
            }
            let started = await Self.eventually { log.snapshot == ["start a"] }
            let holderA = await engine.syncTurnHolders[accountId]
            let passB = Task {
                await engine.oneSyncAtATime(accountId: accountId, caller: "pass-b", line: 2) {
                    log.append("start b")
                    for await _ in secondRelease { break }
                    log.append("end b")
                }
            }
            let queued = await Self.eventually { await engine.syncPassWaiters[accountId]?.count == 1 }
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = loggingAtHandover }
            first.continuation.yield()
            let handedOver = await Self.eventually { log.snapshot == ["start a", "end a", "start b"] }
            let holderB = await engine.syncTurnHolders[accountId]
            second.continuation.yield()
            let finished = await Self.eventually { log.snapshot.count == 4 }
            if finished { await passA.value; await passB.value }
            let holderAfter = await engine.syncTurnHolders[accountId]

            let mode = "logging \(logging), then \(loggingAtHandover) from the handover"
            #expect(started && queued && handedOver && finished, "precondition: two passes held the turn one after the other (\(mode))")
            let expectedA: String? = logging ? "pass-a:1" : nil
            let expectedB: String? = loggingAtHandover ? "pass-b:2" : nil
            #expect(holderA == expectedA, "the running pass's label (\(mode)): \(String(describing: holderA))")
            #expect(holderB == expectedB, "the label once the next pass has the turn (\(mode)): \(String(describing: holderB))")
            #expect(holderAfter == nil, "a free turn has no holder (\(mode)): \(String(describing: holderAfter))")
        }
    }

    /// THE CLASS, not one site: a turn holder that awaits a task which takes the
    /// same account's turn never finishes. The test harness reports such a wait
    /// once it overruns `SyncConfig.syncTurnWaitTestBoundSeconds`, naming the
    /// account and the waiting caller, and releases it so the run goes on.
    /// Without the watch this test records a deadlock at its own deadline.
    @Test("A turn holder awaiting a detached task that takes the same turn is reported as a stuck wait, not a hung suite")
    func awaitedChildTakingTheTurnIsReported() async throws {
        TestSyncTurnWaitWatch.installIfNeeded()
        let engine = SyncEngine()
        let reports = Mutex<[String]>([])
        let installed = SyncEngine.syncTurnWaitWatch.withLock { $0 }
        SyncEngine.syncTurnWaitWatch.withLock { watch in
            if installed != nil { watch = { accountId, caller in reports.withLock { $0.append("\(accountId) \(caller)") } } }
        }
        defer { SyncEngine.syncTurnWaitWatch.withLock { $0 = installed } }

        let finished = Mutex(false)
        let holder = Task {
            await engine.oneSyncAtATime(accountId: Self.accountId) {
                await Task.detached { await engine.oneSyncAtATime(accountId: Self.accountId) {} }.value
            }
            finished.withLock { $0 = true }
        }
        let deadline = Date().addingTimeInterval(SyncConfig.syncTurnWaitTestBoundSeconds * 2)
        while !finished.withLock({ $0 }), Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(finished.withLock { $0 }, "the holder deadlocked: no stuck-wait report released it")
        guard finished.withLock({ $0 }) else { return }
        await holder.value
        let seen = reports.withLock { $0 }
        #expect(seen.count == 1, "one stuck wait: \(seen)")
        #expect(seen.first?.hasPrefix(Self.accountId) == true)
        #expect(seen.first?.contains("OneSyncAtATimeTests.swift") == true, "the report names the waiting caller: \(seen)")
        #expect(await engine.syncPassRunning.isEmpty)
        #expect(await engine.syncPassWaiters.isEmpty)
    }
}
