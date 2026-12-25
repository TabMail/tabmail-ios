/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Changing the Email Index Limit in Settings (`SyncEngine.changeStorageLimit`,
/// #1151). A higher limit, or none, brings back the older mail the storage prune
/// removed, with no second tap whatever else is running; a lower one only takes
/// effect at the next prune.
///
/// `.serialized, .processGlobalState`: replaces `AppDatabase.shared`, sets the
/// storage limit in the standard defaults, and binds a listening socket.
@Suite("Storage limit — a higher limit brings older mail back", .serialized, .processGlobalState,
       .timeLimit(imapMissingByUIDTestTimeLimit))
struct StorageLimitChangeTests {
    private typealias F = BackfillPageWalkFixture
    private typealias Storage = StoragePruneTargetTests

    enum Server: String, CaseIterable, Sendable {
        case imap
        case gmail
    }

    private static let lowLimitMB = 500
    /// A higher limit, and "Unlimited", as the picker stores them.
    private static let higherLimitsMB = [1024, Int.max]
    private static let epoch = 1_151
    private static let pollInterval = Duration.milliseconds(5)

    // MARK: - One account with one folder

    /// The server holds four messages; the phone holds the newest two, and its
    /// older-mail walk is complete: the prune removed the other two.
    private struct World {
        let pool: DatabasePool
        let account: Account
        let engine: SyncEngine
        let path: String
        /// Every message on the server, newest first.
        let onServer: [String]
        let gmail: StatefulGmailActionServer?

        var folderId: String { "\(account.id):\(path)" }
        var kept: [String] { Array(onServer.prefix(2)) }
        func row() throws -> Folder { try #require(try F.folder(account.id, path, pool: pool)) }
        func held() throws -> Set<String> { try F.messageIds(account.id, path, pool: pool) }

        /// The folder's saved place in the older-mail walk.
        func setWalk(complete: Bool, uidCursor: Int? = nil) async throws {
            let folderId = folderId
            try await pool.write { db in
                try db.execute(sql: "UPDATE folder SET backfillComplete = ?, backfillUidCursor = ? WHERE id = ?",
                               arguments: [complete, uidCursor, folderId])
            }
        }

        /// As the prune does: the rows go, the walk's saved place stays.
        func remove(_ ids: [String]) async throws {
            let folderId = folderId
            try await pool.write { db in
                _ = try MessageHeader
                    .filter(Column("folderId") == folderId && ids.contains(Column("messageId")))
                    .deleteAll(db)
            }
        }

        /// The two emails on the phone have no text to download: one is empty, one too large.
        func markWithoutText() async throws {
            let folderId = folderId, kept = kept
            try await pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET bodyEmptyConfirmed = 1 WHERE folderId = ? AND messageId = ?",
                               arguments: [folderId, kept[0]])
                try db.execute(sql: "UPDATE messageHeader SET bodyMetadataOversized = 1 WHERE folderId = ? AND messageId = ?",
                               arguments: [folderId, kept[1]])
            }
        }

        /// The emails still marked so: the empty one, then the too large one.
        func withoutText() throws -> [String] {
            try pool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT messageId FROM messageHeader
                    WHERE folderId = ? AND (bodyEmptyConfirmed = 1 OR bodyMetadataOversized = 1)
                    ORDER BY bodyEmptyConfirmed DESC
                    """, arguments: [folderId])
            }
        }

        /// The user's choice in Settings. The worker it starts is stopped before it
        /// walks (it settles first): each test runs the walks itself, away from the
        /// machine's own network and power gates. Returns the answer and whether a
        /// worker had been started.
        func choose(limitMB: Int) async -> (applied: Bool, workerStarted: Bool) {
            let applied = await engine.changeStorageLimit(toMB: limitMB, accounts: [account])
            let started = await engine.headerBackfillTasks[account.id] != nil
            await engine.stopBackfillWorkerForTesting(accountId: account.id)
            return (applied, started)
        }

        /// One older-mail walk, with nothing in the storage folder.
        func walk() async {
            _ = await engine.runBackfillWalk(account: account, deadline: F.deadline(), space: .constant(0))
        }
    }

    /// `gmailMessages` on the Gmail server, the newest `gmailHeld` of them on the phone.
    private static func withWorld(
        _ name: String, _ server: Server, gmailMessages: Int = 4, gmailHeld: Int = 2, gmailPageSize: Int = F.pageSize,
        _ body: (World) async throws -> Void
    ) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        defer { F.clearWalkCheckpoints() }
        let accountId = "limit-change-\(name)-\(server.rawValue)"
        switch server {
        case .imap:
            let path = "Archive", uids = [40, 30, 20, 10]
            let fake = FakeIMAPServer(mailboxes: ["INBOX": [], path: uids.reversed().map(IMAPMissingByUIDTests.message)])
            fake.setUidValidity(epoch, for: path)
            try fake.start()
            defer { fake.stop() }
            let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: accountId, path: path, role: .archive, pool: pool,
                                                    lastKnownUidValidity: epoch)
            try FolderEpochTestFixture.insertHeaders(accountId: accountId, path: path, uids: [40, 30], pool: pool)
            let imap = IMAPProvider(
                host: "127.0.0.1", port: fake.port, username: fake.username, password: fake.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await imap.connect()
            let engine = SyncEngine()
            await engine.register(
                accountId: accountId, provider: imap,
                workQueue: ProviderWorkQueue(provider: imap, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
            let world = World(pool: pool, account: account, engine: engine, path: path,
                              onServer: uids.map(String.init), gmail: nil)
            try await world.setWalk(complete: true)
            try await body(world)
            try? await imap.disconnect()
        case .gmail:
            let path = "INBOX", ids = (1...gmailMessages).map { "m\($0)" }
            let fake = StatefulGmailActionServer(messages: ids.enumerated().map { index, id in
                F.gmailSeed(id, label: path, daysAgo: Double(index + 1))
            })
            defer { fake.close() }
            fake.servePagedListings(pageSize: gmailPageSize)
            let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .gmail, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: accountId, path: path, role: .inbox, pool: pool)
            for id in ids.prefix(gmailHeld) { try F.insertHeader(id, accountId: accountId, path: path, pool: pool) }
            let engine = await F.registeredEngine(accountId: accountId, provider: fake.provider())
            let world = World(pool: pool, account: account, engine: engine, path: path, onServer: ids, gmail: fake)
            try await world.setWalk(complete: true)
            try await body(world)
        }
    }

    // MARK: - A higher limit

    @Test("A raised or removed limit brings back the mail the old one removed, and starts the download",
          arguments: Server.allCases, higherLimitsMB)
    func aHigherLimitBringsOlderMailBack(_ server: Server, _ limitMB: Int) async throws {
        try await Self.withWorld("raised-\(limitMB == .max ? "none" : "more")", server) { world in
            try await Storage.withLimit(Self.lowLimitMB) {
                await world.walk()
                let before = try world.held()
                #expect(before == Set(world.kept), "setup: a complete folder was walked")
                try await world.markWithoutText()

                let choice = await world.choose(limitMB: limitMB)
                #expect(choice.applied)
                #expect(choice.workerStarted, "\(server): no download was started")
                #expect(StorageEstimator.budgetMB == limitMB)
                #expect(try world.withoutText() == world.kept, "emails without text would be downloaded again")

                await world.walk()
                let after = try world.held(), row = try world.row()
                #expect(after == Set(world.onServer), "\(server): the removed mail did not come back")
                #expect(row.backfillComplete)
            }
        }
    }

    @Test("A lowered limit is stored and starts nothing", arguments: Server.allCases)
    func aLowerLimitOnlyStoresTheNumber(_ server: Server) async throws {
        try await Self.withWorld("lowered", server) { world in
            try await Storage.withLimit(nil) {
                let before = try world.row()
                let choice = await world.choose(limitMB: Self.lowLimitMB)
                #expect(choice.applied)
                #expect(!choice.workerStarted, "\(server): a lower limit started a download")
                #expect(StorageEstimator.budgetMB == Self.lowLimitMB)
                let after = try world.row()
                #expect(after.backfillComplete, "\(server): a lower limit opened the folder again")
                #expect(after.backfillVersion == before.backfillVersion, "\(server): a lower limit wrote the folder")
            }
        }
    }

    @Test("When the folders cannot be reset, the old limit stays, so the user can choose again")
    func aFailedResetKeepsTheOldLimit() async throws {
        try await Self.withWorld("failed", .imap) { world in
            try await world.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuseWalkReset BEFORE UPDATE OF backfillComplete ON folder
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            try await Storage.withLimit(Self.lowLimitMB) {
                let refused = await world.choose(limitMB: Int.max)
                #expect(!refused.applied)
                #expect(refused.workerStarted, "the workers the reset stopped were not started again")
                #expect(StorageEstimator.budgetMB == Self.lowLimitMB, "a limit was stored whose mail does not come back")
                #expect(try world.row().backfillComplete)

                try await world.pool.write { db in try db.execute(sql: "DROP TRIGGER refuseWalkReset") }
                let again = await world.choose(limitMB: Int.max)
                #expect(again.applied)
                await world.walk()
                #expect(try world.held() == Set(world.onServer), "the second choice did not bring the mail back")
            }
        }
    }

    // MARK: - While something else is running

    /// A sync lands while the folders are being reset and starts a worker, which can
    /// still read the old limit. The write is held by another one until it has.
    @Test("A worker started while the folders are being reset is replaced once the new limit is stored")
    func aWorkerStartedDuringTheResetIsReplaced() async throws {
        try await Self.withWorld("during", .imap) { world in
            let engine = world.engine, account = world.account, id = world.account.id
            // An unfinished folder keeps the first worker from ending by itself.
            try await world.setWalk(complete: false, uidCursor: 20)
            try await Storage.withLimit(Self.lowLimitMB) {
                await engine.startBackfill(account: account)
                let generation = await engine.backfillGeneration[id] ?? 0
                let firstTask = await engine.headerBackfillTasks[id]
                let first = try #require(firstTask, "setup: no worker started")

                let pool = world.pool
                let writeHeld = Storage.Box(false)
                let release = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    try? pool.write { _ in
                        writeHeld.set(true)
                        release.wait()
                    }
                }
                let givesUp = F.deadline()
                while !writeHeld.current, Date() < givesUp { try? await Task.sleep(for: Self.pollInterval) }

                let change = Task { await engine.changeStorageLimit(toMB: Int.max, accounts: [account]) }
                while await engine.backfillGeneration[id] == generation, Date() < givesUp {
                    try? await Task.sleep(for: Self.pollInterval)
                }
                await engine.startBackfill(account: account)
                let duringTask = await engine.headerBackfillTasks[id]
                let limitDuring = StorageEstimator.budgetMB
                release.signal()
                let applied = await change.value
                let afterTask = await engine.headerBackfillTasks[id]

                let during = try #require(duringTask, "setup: no worker started during the reset")
                try #require(during != first, "setup: the reset had not begun")
                #expect(applied)
                #expect(limitDuring == Self.lowLimitMB, "the new limit was stored before the folders were reset")
                #expect(during.isCancelled, "the worker started under the old limit runs on")
                #expect(afterTask != nil && afterTask != during, "no fresh worker runs under the new limit")
                await engine.stopBackfillWorkerForTesting(accountId: id)
                await during.value
                await first.value
            }
        }
    }

    /// The overnight job's walk is not the engine's own worker, so the change does
    /// not cancel it. It is held while it loads older mail under the old limit; the
    /// prune has removed newer mail that it had already passed.
    @Test("A walk that runs under the old limit does not finish the folder without the removed mail", arguments: Server.allCases)
    func aRunningWalkDoesNotFinishTheFolder(_ server: Server) async throws {
        try await Self.withWorld("running", server) { world in
            // Something the walk loaded, and passed, and the prune then removed.
            let passed = [world.onServer[1]]
            let choice = Storage.Box<Bool?>(nil)
            try await Storage.withLimit(Self.lowLimitMB) {
                switch server {
                case .imap:
                    try await world.setWalk(complete: false, uidCursor: 29)
                    F.atCheckpoint(1, .beforeInsertingFetchedChunk(folderId: world.folderId)) {
                        try? await world.remove(passed)
                        choice.set(await world.choose(limitMB: Int.max).applied)
                    }
                    await world.walk()
                case .gmail:
                    let gmail = try #require(world.gmail)
                    // The walk's own first page, then a stop at the target, leaves the
                    // folder at its second page.
                    try await world.remove(world.kept)
                    try await world.setWalk(complete: false)
                    let pool = world.pool
                    let target = Int64(Self.lowLimitMB) * 1024 * 1024
                    let fullAfterOnePage = StorageEstimator.SpaceSource(
                        reportedBytes: { 0 }, databaseFileBytes: { 0 },
                        pageTotals: {
                            let held = (try? await pool.read { db in try MessageHeader.fetchCount(db) }) ?? 0
                            return StorageEstimator.PageTotals(allBytes: held >= F.pageSize ? target : 0, emptyBytes: 0)
                        })
                    _ = await world.engine.runBackfillWalk(
                        account: world.account, deadline: F.deadline(), space: fullAfterOnePage)
                    #expect(try world.held() == Set(world.kept), "setup: the walk did not stop after its first page")
                    try #require(try world.row().backfillPageToken != nil, "setup: no second page is saved")

                    let hold = gmail.holdNextWalkList()
                    let walk = Task { await world.walk() }
                    let reached = await Task.detached { hold.waitUntilReached(seconds: F.safetySeconds) }.value
                    try? await world.remove(passed)
                    choice.set(await world.choose(limitMB: Int.max).applied)
                    hold.release.signal()
                    await walk.value
                    try #require(reached, "setup: the walk never asked for its second page")
                }
                #expect(choice.current == true, "setup: the limit was not changed while the walk ran")
                let row = try world.row(), held = try world.held()
                #expect(!row.backfillComplete || held == Set(world.onServer),
                        "\(server): the folder is complete without \(Set(world.onServer).subtracting(held).sorted())")

                await world.walk()
                #expect(try world.held() == Set(world.onServer), "\(server): the next walk did not bring everything back")
                #expect(try world.row().backfillComplete)
            }
        }
    }

    /// A storage prune reads the limit once, at its start. One still running after the
    /// limit is raised would delete mail behind the new walk, and on Gmail nothing
    /// lists a complete folder again. The engine's own maintenance is held between two
    /// of the prune's batches while the user chooses and the new walk runs.
    @Test("A prune running when the limit is raised deletes nothing behind the new walk")
    func aRunningPruneDeletesNothingBehindTheNewWalk() async throws {
        // Enough for two batches of headers beyond the floor every folder keeps.
        let count = StorageEstimator.floorPerFolder + 2 * SyncConfig.pruneChunkSize
        try await Self.withWorld("prune", .gmail, gmailMessages: count, gmailHeld: count,
                                 gmailPageSize: SyncConfig.pruneChunkSize) { world in
            let isHeld = Storage.Box(false), goOn = Storage.Box(false)
            let accountId = world.account.id, givesUp = F.deadline()
            try await Storage.withLimit(Self.lowLimitMB) {
                await world.engine.startMaintenanceForTesting {
                    await SyncEngine.runPruneIfOverBudget(
                        dbPool: AppDatabase.backgroundPool, pruneOrder: [accountId: .date], gate: .foreground,
                        space: .constant(Int64.max),
                        afterEachBatch: {
                            // The texts go first; it is held once the first emails are gone.
                            guard let left = try? world.held().count, left < count else { return }
                            isHeld.set(true)
                            // A task of its own: a cancelled one does not sleep.
                            await Task.detached {
                                while !goOn.current, Date() < givesUp { try? await Task.sleep(for: Self.pollInterval) }
                            }.value
                        })
                }
                let maintenance = await world.engine.maintenanceTask
                let prune = try #require(maintenance)
                while !isHeld.current, Date() < givesUp { try? await Task.sleep(for: Self.pollInterval) }
                let left = try world.held().count
                try #require(left == count - SyncConfig.pruneChunkSize, "setup: \(left) of \(count) left after the first batch of emails")

                let choice = await world.choose(limitMB: Int.max)
                #expect(choice.applied)
                await world.walk()
                #expect(try world.row().backfillComplete, "setup: the new walk did not finish the folder")
                goOn.set(true)
                await prune.value

                let missing = try Set(world.onServer).subtracting(world.held())
                #expect(missing.isEmpty, "the folder is complete without \(missing.count) emails the old limit's prune deleted")
            }
        }
    }

    // MARK: - The picker in Settings

    @Test("The picker applies a choice through the engine, goes back when that fails, and takes no other choice meanwhile")
    func thePickerAppliesTheChoice() throws {
        let path = "TabMail/Views/Settings/SettingsView.swift"
        let file = try #require(try DiagnosticPrintGateTests.appTargetSources().first { $0.relativePath == path })
        let code = file.source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(code.contains("""
            isChangingStorageLimit = true Task { \
            if await !manager.syncEngine.changeStorageLimit( toMB: newValue, accounts: navigationStore.accounts) \
            { storageBudgetMB = StorageEstimator.budgetMB } isChangingStorageLimit = false }
            """))
        #expect(code.contains(".disabled(isChangingStorageLimit) .onChange(of: storageBudgetMB)"))
        #expect(!code.contains("StorageEstimator.budgetMB = "), "Settings stores the number itself")
    }
}

extension SyncEngine {
    /// Runs `work` as the engine's maintenance task, as the foreground poll does with its own.
    fileprivate func startMaintenanceForTesting(_ work: @escaping @Sendable () async -> Void) {
        maintenanceTask = Task.detached(priority: .utility) { await work() }
    }
}
