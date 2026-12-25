/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The IMAP older-mail walk stops INSIDE a folder once its time is up or the
/// storage target is reached (#1115), as the page walk does between two pages:
/// - the range under way is finished, no connection starts another one;
/// - the saved place claims only what was loaded, and the next call goes on
///   from it with no gap and nothing asked twice;
/// - a folder whose last range is under way at the stop still completes;
/// - new mail is read while the walk stops;
/// - under a storage limit, the walk and the storage prune do not undo each other.
///
/// `.serialized, .processGlobalState`: replaces `AppDatabase.shared`, sets the
/// storage limit in the standard defaults, and binds a listening socket.
@Suite("Backfill walk — it stops inside a large folder", .serialized, .processGlobalState,
       .timeLimit(imapMissingByUIDTestTimeLimit))
struct BackfillStopInsideFolderTests {
    private typealias F = BackfillPageWalkFixture
    private typealias Storage = StoragePruneTargetTests

    /// What ends the walk.
    enum Stop: String, CaseIterable, Sendable {
        case timeIsUp
        case storageTargetReached
    }

    private static let epoch = 718_205
    private static let path = "Archive"
    /// `FakeIMAPServer.defaultCapabilities` minus `UIDPLUS`, as in `BackfillRefusedRangeTests`.
    private static let capabilities = ["IMAP4rev1", "AUTH=PLAIN", "LITERAL+", "ID", "NAMESPACE", "MOVE", "IDLE"]
    /// The time a walk that runs out of it gets. The first ranges must load
    /// within it (a setup check says when they did not); the walk is then held
    /// until it is over.
    private static let shortTimeSeconds: TimeInterval = 5
    /// More ranges than the connections can have under way at the stop.
    private static let manyRanges = 80

    // MARK: - The space used, as the walk measures it

    private static let targetBytes =
        Int64(Storage.budgetMB) * 1024 * 1024 * Int64(SyncConfig.storagePruneTargetPercent) / 100

    /// The walk's measure: the databases hold `used` bytes and nothing else counts.
    private static func space(_ used: Storage.Box<Int64>) -> StorageEstimator.SpaceSource {
        StorageEstimator.SpaceSource(
            reportedBytes: { 0 }, databaseFileBytes: { 0 },
            pageTotals: { StorageEstimator.PageTotals(allBytes: used.current, emptyBytes: 0) })
    }

    // MARK: - One folder, one connection

    /// A folder of `ranges` ranges with the same number of messages in each, walked from the top by
    /// ONE worker: the server allows a single folder connection, so the ranges
    /// load one after the other and the place at the stop is exact.
    private struct World {
        let pool: DatabasePool
        let account: Account
        let server: FakeIMAPServer
        let engine: SyncEngine
        let chunk: Int
        let ranges: Int

        var folderId: String { "\(account.id):\(BackfillStopInsideFolderTests.path)" }
        /// One UID in the middle of each range, the highest first.
        var uids: [Int] { BackfillStopInsideFolderTests.uids(ranges: ranges, chunk: chunk) }
        func row() throws -> Folder {
            try #require(try F.folder(account.id, BackfillStopInsideFolderTests.path, pool: pool))
        }
        func local() throws -> Set<Int> {
            Set(try F.messageIds(account.id, BackfillStopInsideFolderTests.path, pool: pool).compactMap { Int($0) })
        }
    }

    /// `perRange` UIDs in the middle of each of `ranges` ranges, the highest range first.
    private static func uids(ranges: Int, chunk: Int, perRange: Int = 1) -> [Int] {
        (0..<ranges).reversed().flatMap { range in (0..<perRange).map { range * chunk + chunk / 2 + $0 } }
    }

    /// Every range of the folder once, from the top, as the walk searches them.
    private static func everyRange(_ world: World) -> [ClosedRange<Int>] {
        (0..<world.ranges).reversed().map { ($0 * world.chunk + 1)...(($0 + 1) * world.chunk) }
    }

    /// The UID ranges the walk searched, in the order the server got them.
    private static func searchedRanges(_ commands: ArraySlice<String>) -> [ClosedRange<Int>] {
        commands.compactMap { command in
            let words = command.uppercased().split(separator: " ")
            guard let at = words.firstIndex(of: "SEARCH"), at > 0, words[at - 1] == "UID",
                  let uid = words[at...].firstIndex(of: "UID"), uid + 1 < words.count else { return nil }
            let bounds = words[uid + 1].split(separator: ":").compactMap { Int($0) }
            guard bounds.count == 2, bounds[0] <= bounds[1] else { return nil }
            return bounds[0]...bounds[1]
        }
    }

    private static func withWorld(
        _ name: String, ranges: Int, perRange: Int = 1, _ body: (World) async throws -> Void
    ) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        let engine = SyncEngine()
        let chunk = await engine.getBackfillProfile().backfillChunkSize
        // The provider keeps the limit it learned by host and username, so this
        // world's own username keeps it from every other test.
        let username = "stop-inside-\(UUID().uuidString.lowercased())"
        let server = FakeIMAPServer(
            username: username, capabilities: capabilities,
            mailboxes: ["INBOX": [], path: uids(ranges: ranges, chunk: chunk, perRange: perRange).map(IMAPMissingByUIDTests.message)])
        server.setUidValidity(epoch, for: path)
        try server.start()
        defer { server.stop() }
        let account = try FolderEpochTestFixture.makeAccount(id: "stop-inside-\(name)", provider: .imap, pool: pool)
        try await pool.write { db in
            var folder = Folder(name: path, path: path, role: .archive, accountId: account.id)
            folder.backfillComplete = false
            folder.backfillUidCursor = ranges * chunk
            folder.lastKnownUidValidity = epoch
            try folder.insert(db)
        }
        IMAPProvider.persistServerLimit(2, host: "127.0.0.1", username: username)
        let imap = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        let workers = await imap.poolMaxConnections()
        try #require(workers == 1, "setup: the walk has \(workers) workers, not one")
        try await imap.connect()
        await engine.register(
            accountId: account.id, provider: imap,
            workQueue: ProviderWorkQueue(provider: imap, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
        defer { F.clearWalkCheckpoints() }
        try await body(World(pool: pool, account: account, server: server, engine: engine, chunk: chunk, ranges: ranges))
        try? await imap.disconnect()
    }

    /// One walk call that `stop` ends while its `range`th range (from 1) is
    /// under way: fetched, not yet written.
    private static func walk(_ world: World, endedBy stop: Stop, duringRange range: Int) async throws -> Bool {
        let reachedInTime = Storage.Box(false)
        let used = Storage.Box<Int64>(0)
        let deadline: Date
        switch stop {
        case .timeIsUp:
            let end = Date().addingTimeInterval(shortTimeSeconds)
            deadline = end
            F.atCheckpoint(range, .beforeInsertingFetchedChunk(folderId: world.folderId)) {
                reachedInTime.set(Date() < end)
                while Date() < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            }
        case .storageTargetReached:
            deadline = F.deadline()
            F.atCheckpoint(range, .beforeInsertingFetchedChunk(folderId: world.folderId)) {
                reachedInTime.set(true)
                used.set(targetBytes)
            }
        }
        let didWork = await Storage.withLimit(stop == .storageTargetReached ? Storage.budgetMB : nil) {
            await world.engine.runBackfillWalk(account: world.account, deadline: deadline, space: space(used))
        }
        try #require(reachedInTime.current, "setup: range \(range) was not under way before the walk had to stop")
        return didWork
    }

    @Test("The walk stops inside a folder when its time is up or the storage target is reached; the next call goes on from the saved place with no gap",
          arguments: Stop.allCases)
    func theWalkStopsInsideAFolder(_ stop: Stop) async throws {
        try await Self.withWorld("middle-\(stop.rawValue)", ranges: 6) { world in
            let loadedRanges = 2
            let didWork = try await Self.walk(world, endedBy: stop, duringRange: loadedRanges)

            let loaded = try world.local(), stopped = try world.row()
            #expect(loaded == Set(world.uids.prefix(loadedRanges)),
                    "\(stop): the walk loaded \(loaded.sorted()), not the \(loadedRanges) ranges begun before the stop")
            #expect(!stopped.backfillComplete, "\(stop): the folder completed with ranges left")
            #expect(stopped.backfillUidCursor == (world.ranges - loadedRanges) * world.chunk,
                    "\(stop): the saved place is \(String(describing: stopped.backfillUidCursor))")
            #expect(didWork, "\(stop): the call loaded mail and reports no work")

            _ = await world.engine.runBackfillWalk(account: world.account, deadline: F.deadline())
            let all = try world.local(), finished = try world.row()
            #expect(all == Set(world.uids), "\(stop): UIDs \(Set(world.uids).subtracting(all).sorted()) never loaded")
            #expect(finished.backfillComplete, "\(stop): the next call did not finish the folder")
            let searched = Self.searchedRanges(world.server.recordedCommands()[...])
            let expected = Self.everyRange(world)
            #expect(searched == expected, "\(stop): the two calls searched \(searched), not every range once from the top")
        }
    }

    @Test("A folder whose last range is under way when the walk has to stop is complete", arguments: Stop.allCases)
    func theLastRangeCompletesTheFolder(_ stop: Stop) async throws {
        try await Self.withWorld("last-\(stop.rawValue)", ranges: 2) { world in
            _ = try await Self.walk(world, endedBy: stop, duringRange: world.ranges)
            let loaded = try world.local(), row = try world.row()
            #expect(loaded == Set(world.uids), "\(stop): UIDs \(Set(world.uids).subtracting(loaded).sorted()) did not load")
            #expect(row.backfillComplete, "\(stop): every range is loaded and the folder is not complete")
            #expect(row.backfillUidCursor == nil)
        }
    }

    @Test("With no time limit, and no storage limit or room left under it, one call walks the folder to its end", arguments: [false, true])
    func theWalkRunsToTheEnd(underAStorageLimit: Bool) async throws {
        try await Self.withWorld("end-\(underAStorageLimit)", ranges: 6) { world in
            let used = Storage.Box(Self.targetBytes - 1)
            _ = await Storage.withLimit(underAStorageLimit ? Storage.budgetMB : nil) {
                await world.engine.runBackfillWalk(account: world.account, space: Self.space(used))
            }
            let loaded = try world.local()
            #expect(loaded == Set(world.uids), "UIDs \(Set(world.uids).subtracting(loaded).sorted()) did not load")
            #expect(try world.row().backfillComplete)
        }
    }

    // MARK: - A message that never loads

    /// SwiftMail's deadline for a header FETCH, the time one timeout costs.
    private static let fetchTimeoutSeconds: TimeInterval = 10
    /// What each range behind the slow message costs the first time.
    private static let newRangeSeconds: TimeInterval = 1
    /// A call's time once its first timeout is over: enough for a few new ranges, not for all.
    private static let timeBehindTheSlowOne = newRangeSeconds * 3.5

    /// The highest range holds a message whose FETCH always times out. The saved place stays above it,
    /// so every call meets it first, and then the ranges the calls before it loaded.
    @Test("A message that never loads does not keep the mail behind it from a walk with an end time: each call gets further")
    func aMessageThatNeverLoadsDoesNotHoldTheRest() async throws {
        try await Self.withWorld("never-loads", ranges: 10) { world in
            let slow = try #require(world.uids.first)
            let behind = Set(world.uids.dropFirst())
            for _ in 0..<40 {
                world.server.stallNextCommandWatchingClient(
                    containing: "FETCH \(slow) ", seconds: Self.fetchTimeoutSeconds * 2)
            }
            for uid in behind {
                world.server.stallNextCommand(containing: "FETCH \(uid) ", seconds: Self.newRangeSeconds)
            }

            var loadedAfterCall = [0]
            while try !behind.isSubset(of: world.local()) {
                _ = await world.engine.runBackfillWalk(
                    account: world.account,
                    deadline: Date().addingTimeInterval(Self.fetchTimeoutSeconds + Self.timeBehindTheSlowOne))
                let loaded = try world.local().count, before = loadedAfterCall.last ?? 0
                loadedAfterCall.append(loaded)
                try #require(loaded > before, "a call got no further; messages loaded after each call: \(loadedAfterCall)")
            }
            #expect(loadedAfterCall.count > 2, "setup: one call loaded everything behind the slow message")
            let row = try world.row(), local = try world.local()
            #expect(!local.contains(slow), "setup: the slow message loaded")
            #expect(!row.backfillComplete, "the folder completed without the slow message")
            #expect((row.backfillUidCursor ?? 0) >= slow, "the saved place \(String(describing: row.backfillUidCursor)) is below the slow message \(slow)")
        }
    }

    /// Too large fails at once, so the halving down to the one message costs no time here.
    @Test("What shares a range with a message that never loads comes after the mail behind it in a walk with an end time, before it in one without, in the same call",
          arguments: [true, false])
    func theRestOfASplitRange(hasEndTime: Bool) async throws {
        try await Self.withWorld("halves-last", ranges: 4) { world in
            let bad = try #require(world.uids.first), beside = bad + 10
            let messages = world.server.messages(in: Self.path)
            world.server.setMessages(messages + [IMAPMissingByUIDTests.message(beside)], in: Self.path)
            for fragment in ["FETCH \(bad) ", "FETCH \(bad),\(beside) "] {
                world.server.failEveryCommand(containing: fragment, message: "PayloadTooLargeError from the fixture")
            }

            _ = await world.engine.runBackfillWalk(account: world.account, deadline: hasEndTime ? F.deadline() : nil)

            let expected = Set(world.uids.dropFirst()).union([beside]), local = try world.local()
            #expect(local == expected, "loaded \(local.sorted()), expected \(expected.sorted())")
            let commands = world.server.recordedCommands().map { $0.uppercased() }
            let besideAt = commands.firstIndex { $0.contains("FETCH \(beside) ") }
            let behindAt = world.uids.dropFirst().compactMap { uid in commands.firstIndex { $0.contains("FETCH \(uid) ") } }
            let first = try #require(behindAt.min()), last = try #require(behindAt.max()), at = try #require(besideAt)
            #expect(hasEndTime ? at > last : at < first, "the split range's half was asked at \(at), the mail behind it at \(first) to \(last)")
            let row = try world.row()
            #expect(!row.backfillComplete)
            #expect(row.backfillUidCursor == bad, "the saved place is \(String(describing: row.backfillUidCursor)), expected \(bad)")
        }
    }

    // MARK: - The walk and the storage prune

    /// The space used grows, the overnight prune takes it back down to the target,
    /// and the walk goes on, again and again until the folder is complete. The space
    /// is modelled on the rows held: `rowsAtTarget` rows are just enough to reach the target.
    @Test("After each prune the walk loads at most one more range, then neither loads nor removes anything until the space used grows again, and no range is asked twice")
    func theWalkAndThePruneDoNotUndoEachOther() async throws {
        let perRange = 25, rowsAtTarget = 200, ranges = 12
        // Enough to pass the overnight prune's start (90%, 225 rows).
        let growth = 30
        try await Self.withWorld("prune", ranges: ranges, perRange: perRange) { world in
            let pool = world.pool, accountId = world.account.id
            // Rounded up, so that `rowsAtTarget` rows reach the target.
            let bytesPerRow = Self.targetBytes / Int64(rowsAtTarget) + 1
            let otherRows = Storage.Box(0)
            let space = StorageEstimator.SpaceSource(
                reportedBytes: { 0 }, databaseFileBytes: { 0 },
                pageTotals: {
                    guard let held = try? await pool.read({ db in try MessageHeader.fetchCount(db) }) else { return nil }
                    return StorageEstimator.PageTotals(allBytes: Int64(held + otherRows.current) * bytesPerRow, emptyBytes: 0)
                })
            func searches() -> Int { Self.searchedRanges(world.server.recordedCommands()[...]).count }
            func usedRows() throws -> Int { try world.local().count + otherRows.current }
            func walk() async {
                _ = await world.engine.runBackfillWalk(account: world.account, deadline: F.deadline(), space: space)
            }
            func prune(_ gate: StorageEstimator.PruneGate) async {
                await SyncEngine.runPruneIfOverBudget(
                    dbPool: PrioritizedDatabase(pool: pool, priority: .background),
                    pruneOrder: [accountId: .uid], gate: gate, space: space, afterEachBatch: {})
            }

            try await Storage.withLimit(Storage.budgetMB) {
                await walk()
                #expect(try usedRows() == rowsAtTarget, "the first walk did not stop at the target")
                #expect(searches() == rowsAtTarget / perRange)

                for round in 1...(ranges - rowsAtTarget / perRange) {
                    otherRows.set(otherRows.current + growth)
                    let beforePrune = try world.local().count
                    await prune(.overnight)
                    let afterPrune = try world.local().count
                    try #require(afterPrune < beforePrune, "setup: round \(round): the prune removed nothing")

                    let asked = searches()
                    await walk()
                    let loaded = try world.local(), used = try usedRows()
                    #expect(searches() - asked == 1, "round \(round): the walk asked \(searches() - asked) ranges, with one connection")
                    #expect(used >= rowsAtTarget && used < rowsAtTarget + perRange,
                            "round \(round): the walk left the space used at \(used) rows, the target is \(rowsAtTarget)")

                    // Nothing has grown since: neither side has anything to do.
                    let settled = searches()
                    for gate in [StorageEstimator.PruneGate.foreground, .overnight] {
                        await prune(gate)
                        await walk()
                    }
                    #expect(try world.local() == loaded, "round \(round): mail was removed or loaded with nothing new")
                    #expect(searches() == settled, "round \(round): the walk asked again with nothing new")
                }
            }
            #expect(try world.row().backfillComplete, "the walk did not reach the end of the folder")
            let searched = Self.searchedRanges(world.server.recordedCommands()[...])
            #expect(searched == Self.everyRange(world), "the walk asked \(searched), not every range once from the top")
        }
    }

    // MARK: - Many connections

    /// The storage target is reached while every connection is loading a range,
    /// one of them held before its write. New mail arrives then.
    @Test("With many connections, each finishes at most the range it has begun, the place has no gap, and new mail is read while the walk stops")
    @MainActor
    func manyConnectionsStopAndNewMailIsRead() async throws {
        let chunk = await SyncEngine().getBackfillProfile().backfillChunkSize
        let older = Self.uids(ranges: Self.manyRanges, chunk: chunk)
        let top = Self.manyRanges * chunk
        let window = Array((top + 1)...(top + 5)), arriving = top + 6
        try await IMAPMissingByUIDTests.withWorld(
            "stop-inside-many", server: older + window, local: window, tracked: true, olderMailCursor: top
        ) { w in
            let workers = await w.provider.poolMaxConnections()
            let used = Storage.Box<Int64>(0)
            let stopping = Storage.Box(false), release = Storage.Box(false)
            F.atCheckpoint(1, .beforeInsertingFetchedChunk(folderId: w.folderId)) {
                used.set(Self.targetBytes)
                stopping.set(true)
                while !release.current, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            }
            defer { release.set(true); F.clearWalkCheckpoints() }
            let walkStart = w.server.recordedCommands().count
            func searches() -> [ClosedRange<Int>] {
                Self.searchedRanges(w.server.recordedCommands().dropFirst(walkStart)).filter { $0.upperBound <= top }
            }

            let engine = w.engine, account = try w.account()
            // The limit is in force while the walk reads it, at its start, and
            // not for the sync below, whose maintenance would measure the real
            // storage folder against it.
            let walk = await Storage.withLimit(Storage.budgetMB) { () -> Task<Bool, Never> in
                let walk = Task { await engine.runBackfillWalk(account: account, deadline: F.deadline(), space: Self.space(used)) }
                let givesUp = F.deadline()
                while !stopping.current, Date() < givesUp { try? await Task.sleep(for: .milliseconds(5)) }
                return walk
            }
            try #require(stopping.current, "setup: no range was under way")
            let begun = searches().count
            try #require(begun + workers < Self.manyRanges, "setup: \(begun) of \(Self.manyRanges) ranges begun before the stop, with \(workers) workers")

            let archive = IMAPMissingByUIDTests.path
            w.server.setMessages(w.server.messages(in: archive) + [IMAPMissingByUIDTests.message(arriving)], in: archive)
            try await w.foregroundSync()
            #expect(try w.held().contains(arriving), "new mail was not read while the walk was stopping")

            release.set(true)
            _ = await walk.value
            let searched = searches()
            #expect(searched.count <= begun + workers,
                    "\(searched.count) ranges searched, \(begun) of them when the target was reached, with \(workers) workers")
            let row = try w.folder(), held = Set(try w.held())
            #expect(!row.backfillComplete, "the folder completed with ranges left")
            // The new mail moves the folder's change bookmark, and a range read before
            // that is not inserted (#755): it stays pending. The place is the top of
            // the highest range with mail left to load, whichever that is.
            let missing = older.filter { !held.contains($0) }.max() ?? 0
            let place = top - (top - missing) / chunk * chunk
            #expect(row.backfillUidCursor == place,
                    "the saved place is \(String(describing: row.backfillUidCursor)), the highest message left to load is \(missing)")
            let claim = F.uidPositionClaimsMissingMail(row, local: held, server: older)
            #expect(claim == nil, "\(claim ?? "")")

            _ = await engine.runBackfillWalk(account: account, deadline: F.deadline())
            #expect(try w.folder().backfillComplete, "the next call did not finish the folder")
            try w.expectHeldExactly(older + window + [arriving], "after the next call")
        }
    }
}
