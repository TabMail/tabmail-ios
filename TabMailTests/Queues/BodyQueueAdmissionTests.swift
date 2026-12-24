/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The two indexes the body queues' refills read before `BodyQueueAdmission.index` (#1455), for tests that
/// start from a database an earlier version left.
enum EarlierBodyQueueIndex {
    /// Built by migration v40.
    static let v40 = "messageHeader_bodyRepopulate"
    /// Built by the background pass of the versions before #1455: the DDL they shipped.
    static let deferred = SyncEngine.DeferredIndex(
        name: "messageHeader_bodyRepopulateV2",
        sql: """
            CREATE INDEX IF NOT EXISTS messageHeader_bodyRepopulateV2
            ON messageHeader(isInInbox, headerComplete, bodyComplete,
                             bodyEmptyConfirmed, bodyMetadataOversized, date)
            """)
    /// The deferred set of those versions.
    static let deferredSet = SyncEngine.deferredIndexes.map { $0.name == BodyQueueAdmission.index.name ? deferred : $0 }
}

/// The refills' read of the emails that wait for a body (`BodyQueueAdmission`, #1455): a window for each
/// account through one index, and the earlier window over all accounts until the background pass has built it.
@Suite("Each account has its own window of emails that wait for a body")
struct BodyQueueAdmissionTests {

    private static let window = SyncConfig.bodyFetchRepopulateLimit

    /// What a database holds when a refill reads it.
    enum Indexes: String, CaseIterable, Sendable {
        /// A fresh install before its first background pass.
        case migrationsOnly
        /// An updated device before its next background pass.
        case earlierVersion
        /// After the background pass.
        case built
    }

    enum Scope: String, CaseIterable, Sendable {
        case inbox, otherFolders
        var folder: (path: String, role: FolderRole) { self == .inbox ? ("INBOX", .inbox) : ("Archive", .archive) }
        var isInInbox: Bool { self == .inbox }

        func read(_ db: Database) throws -> [String] {
            self == .inbox ? try ActiveBodyQueue.admissionItems(db).map(\.headerId)
                : try BackfillBodyQueue.admissionItems(db).map(\.headerId)
        }
    }

    private static func makeDatabase(_ indexes: Indexes, accounts: [String]) throws -> DatabaseQueue {
        let queue = try TestDatabase.make()
        switch indexes {
        case .migrationsOnly: break
        case .earlierVersion: try queue.write { try SyncEngine.createDeferredIndexes($0, EarlierBodyQueueIndex.deferredSet) }
        case .built: try queue.write { try SyncEngine.createDeferredIndexes($0) }
        }
        for (offset, id) in accounts.enumerated() { try insertAccount(queue, id: id, email: "user\(offset)@example.com") }
        return queue
    }

    private static func insertAccount(_ database: any DatabaseWriter, id: String, email: String) throws {
        try TestDatabase.insertAccount(database, id: id, email: email)
        for scope in Scope.allCases {
            try TestDatabase.insertFolder(database, name: scope.folder.path, path: scope.folder.path, role: scope.folder.role, accountId: id)
        }
    }

    /// Writes `count` headers that wait for a body, one minute apart, the newest `newestAgeMinutes` ago.
    /// Returns their ids newest first.
    private static func insertWaiting(
        _ queue: any DatabaseWriter, account: String, scope: Scope, count: Int, newestAgeMinutes: Int, now: Date
    ) throws -> [String] {
        try queue.write { db in
            try (0..<count).map { n in
                var header = MessageHeader(
                    messageId: "\(newestAgeMinutes + n)", subject: "Message", from: "sender@example.com",
                    fromAddress: "sender@example.com", to: "recipient@example.com",
                    date: now.addingTimeInterval(-60 * Double(newestAgeMinutes + n)), snippet: "",
                    folderId: MessageIdentity.folderId(accountId: account, folderPath: scope.folder.path),
                    accountId: account, folderPath: scope.folder.path, isInInbox: scope.isInInbox)
                header.headerComplete = true
                try header.insert(db)
                return header.id
            }
        }
    }

    private static func indexNames(_ db: Database) throws -> Set<String> {
        try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'messageHeader'"))
    }

    /// #1455: one account's emails cannot be downloaded and are the newest, more than a window of them.
    /// The other accounts' older emails are still in the read, all of it newest first.
    @Test("An account with more than a window of newer waiting emails does not keep the others out", arguments: Scope.allCases)
    func everyAccountHasItsOwnWindow(scope: Scope) throws {
        let queue = try Self.makeDatabase(.built, accounts: ["acc-a", "acc-b", "acc-c"])
        let now = Date()
        let stuck = try Self.insertWaiting(queue, account: "acc-a", scope: scope, count: Self.window + 3, newestAgeMinutes: 10, now: now)
        // One email newer than the stuck account's, the others older.
        let newest = try Self.insertWaiting(queue, account: "acc-b", scope: scope, count: 1, newestAgeMinutes: 1, now: now)
        let older = try Self.insertWaiting(queue, account: "acc-c", scope: scope, count: 4, newestAgeMinutes: 5_000, now: now)
        // The other scope's waiting emails belong to the other queue.
        let other: Scope = scope == .inbox ? .otherFolders : .inbox
        _ = try Self.insertWaiting(queue, account: "acc-c", scope: other, count: 2, newestAgeMinutes: 1, now: now)

        let read = try queue.read { try scope.read($0) }
        let expected = newest + stuck.prefix(Self.window) + older
        let same = read == expected
        #expect(same, "\(read.count) rows, expected \(expected.count): a window of the stuck account and every other account's emails, newest first")
    }

    /// The read before the index is built and the one after it find the same rows in the same order while no
    /// account has more than a window: exactly the rows with a header, no body, and neither body flag.
    @Test("The read finds the same emails before and after the index is built", arguments: Scope.allCases)
    func sameRowsBeforeAndAfterTheIndex(scope: Scope) throws {
        let now = Date()
        var reads: [Indexes: [String]] = [:]
        for indexes in Indexes.allCases {
            let queue = try Self.makeDatabase(indexes, accounts: ["acc-a", "acc-b"])
            var ids: [String] = []
            for (offset, account) in ["acc-a", "acc-b"].enumerated() {
                // Every combination of the four flags, the two accounts' dates interleaved.
                for flags in 0..<16 {
                    ids += try Self.insertWaiting(queue, account: account, scope: scope, count: 1,
                                                  newestAgeMinutes: 2 * flags + offset, now: now)
                }
            }
            let waiting = try queue.write { db -> [String] in
                for (n, id) in ids.enumerated() {
                    try db.execute(sql: """
                        UPDATE messageHeader SET headerComplete = ?, bodyComplete = ?, bodyEmptyConfirmed = ?,
                            bodyMetadataOversized = ? WHERE id = ?
                        """, arguments: [n & 1 != 0, n & 2 != 0, n & 4 != 0, n & 8 != 0, id])
                }
                return [ids[1], ids[17]]
            }
            let read = try queue.read { try scope.read($0) }
            #expect(read == waiting, "\(indexes): only the row with a header, no body and no flag, of each account")
            reads[indexes] = read
        }
        #expect(reads.count == Indexes.allCases.count)
    }

    /// Before the pass a refill must read: the named index is missing, which SQLite answers with an error,
    /// so the read keeps the one window over all accounts, and that one still seeks an index in date order.
    @Test("Until the index is built, the read is the one window over all accounts, through an earlier index",
          arguments: [Indexes.migrationsOnly, .earlierVersion], Scope.allCases)
    func beforeTheIndexTheEarlierReadRuns(indexes: Indexes, scope: Scope) throws {
        let queue = try Self.makeDatabase(indexes, accounts: ["acc-a", "acc-b"])
        let now = Date()
        let newer = try Self.insertWaiting(queue, account: "acc-a", scope: scope, count: Self.window, newestAgeMinutes: 1, now: now)
        _ = try Self.insertWaiting(queue, account: "acc-b", scope: scope, count: 1, newestAgeMinutes: 5_000, now: now)
        let read = try queue.read { try scope.read($0) }
        let same = read == newer
        #expect(same, "the newest window over all accounts: \(read.count) rows")

        let sql = scope == .inbox ? ActiveBodyQueue.admissionSQL : BackfillBodyQueue.admissionSQL
        let plan = try queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql).compactMap { $0["detail"] as String? }.joined(separator: " | ")
        }
        let index = indexes == .migrationsOnly ? EarlierBodyQueueIndex.v40 : EarlierBodyQueueIndex.deferred.name
        #expect(plan.hasPrefix("SEARCH messageHeader USING INDEX \(index) (isInInbox=? AND headerComplete=?") && !plan.contains("TEMP B-TREE"),
                "a seek in date order, no sort: \(plan)")
    }

    // MARK: - The background pass

    /// With one account, and one email of it that waits for a body in each scope: `waiting`, what the reads must find.
    private static func makePool(_ indexes: Indexes) throws -> (pool: DatabasePool, directory: URL, waiting: [Scope: [String]]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path, configuration: AppDatabase.makeConfiguration())
        try AppDatabase.runMigrations(on: pool)
        if indexes == .earlierVersion {
            try pool.write { try SyncEngine.createDeferredIndexes($0, EarlierBodyQueueIndex.deferredSet) }
        }
        try insertAccount(pool, id: "acc-a", email: "user@example.com")
        var waiting: [Scope: [String]] = [:]
        for scope in Scope.allCases {
            waiting[scope] = try insertWaiting(pool, account: "acc-a", scope: scope, count: 1, newestAgeMinutes: 1, now: Date())
        }
        return (pool, directory, waiting)
    }

    @Test("The background pass builds the index and drops the two it replaces, and the next pass has nothing to do",
          arguments: [Indexes.migrationsOnly, .earlierVersion])
    func thePassSwapsTheIndexes(indexes: Indexes) async throws {
        let fixture = try Self.makePool(indexes)
        defer { TestDatabaseTeardown.closeThenUnlinkNow(pool: fixture.pool, directory: fixture.directory) }
        let dbPool = PrioritizedDatabase(pool: fixture.pool, priority: .background)
        let key = "analyzeMarker-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        let before = try await fixture.pool.read { try Self.indexNames($0) }
        #expect(before.contains(EarlierBodyQueueIndex.v40) && !before.contains(BodyQueueAdmission.index.name), "setup: \(before.sorted())")
        #expect(before.contains(EarlierBodyQueueIndex.deferred.name) == (indexes == .earlierVersion), "setup: \(before.sorted())")

        // The pool's readers have read with the earlier schema when the pass changes it.
        for scope in Scope.allCases { #expect(try await fixture.pool.read { try scope.read($0) } == fixture.waiting[scope]) }
        #expect(await SyncEngine.runRefreshPlannerStatisticsIfStale(dbPool: dbPool, markerKey: key) == .refreshed)
        for scope in Scope.allCases { #expect(try await fixture.pool.read { try scope.read($0) } == fixture.waiting[scope]) }
        let after = try await fixture.pool.read { try Self.indexNames($0) }
        #expect(after.contains(BodyQueueAdmission.index.name), "the new index is there: \(after.sorted())")
        #expect(after.isDisjoint(with: BodyQueueAdmission.index.replaces), "both earlier ones are gone: \(after.sorted())")
        #expect(Set(BodyQueueAdmission.index.replaces) == [EarlierBodyQueueIndex.v40, EarlierBodyQueueIndex.deferred.name])

        #expect(await SyncEngine.runRefreshPlannerStatisticsIfStale(dbPool: dbPool, markerKey: key) == .alreadyFresh)
    }

    /// The build, the two drops and the statistics are one write. When it fails after the build, the earlier
    /// indexes are still there and the new one is not, so the refills keep the read those serve.
    @Test("A pass that fails after the build leaves the earlier indexes, and the refills go on")
    func aFailedPassLeavesTheEarlierIndexes() async throws {
        let fixture = try Self.makePool(.earlierVersion)
        defer { TestDatabaseTeardown.closeThenUnlinkNow(pool: fixture.pool, directory: fixture.directory) }
        let dbPool = PrioritizedDatabase(pool: fixture.pool, priority: .background)
        let key = "analyzeMarker-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let broken = SyncEngine.DeferredIndex(
            name: "messageHeader_testBroken", sql: "CREATE INDEX messageHeader_testBroken ON messageHeader(noSuchColumn)")

        let before = try await fixture.pool.read { try Self.indexNames($0) }
        #expect(await SyncEngine.runRefreshPlannerStatisticsIfStale(
            dbPool: dbPool, markerKey: key, indexes: [BodyQueueAdmission.index, broken]) == .abandoned)
        let after = try await fixture.pool.read { try Self.indexNames($0) }
        #expect(after == before, "nothing of the write is left: \(after.symmetricDifference(before).sorted())")
        #expect(after.isSuperset(of: BodyQueueAdmission.index.replaces))
        for scope in Scope.allCases {
            let read = try await fixture.pool.read { try scope.read($0) }
            #expect(read == fixture.waiting[scope], "the refill's read still finds the waiting email")
        }
    }
}
