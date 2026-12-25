/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// #2121: under an Email Index Limit the oldest mail goes first, across every folder
/// and account, and the newest `StorageEstimator.floorPerFolder` rows of each folder
/// stay (#1112). Until #2121 the prune emptied one folder down to its floor before it
/// went on to the next, in the order it read the folders, so a folder could lose its
/// recent mail while another kept mail years older.
///
/// Every test but the first runs the production pass, `SyncEngine.runPruneIfOverBudget`.
/// The space it measures falls by one megabyte per row deleted (`Counted`), so a test
/// chooses how many batches the pass deletes. The fixture's Archive is the folder the
/// pass reads first; each test gives the older mail to another one.
///
/// `.serialized` and `.processGlobalState`: the tests set the limit in the standard
/// defaults.
@Suite("Storage prune order: the oldest mail goes first, across folders and accounts", .serialized, .processGlobalState, .timeLimit(.minutes(3)))
struct StoragePruneOrderTests {
    private typealias Paging = StoragePrunePagingTests
    private typealias Target = StoragePruneTargetTests

    static let floor = StorageEstimator.floorPerFolder
    static let chunk = SyncConfig.pruneChunkSize
    static let epoch = 7
    static let secondAccount = "prune-order-second"

    /// What the pass deletes until it reaches its target.
    enum Counted: String, CaseIterable, Sendable { case bodies, headers }

    // MARK: - Fixture

    static func day(_ daysAgo: Double, now: Date) -> Date { now.addingTimeInterval(-daysAgo * 86_400) }

    /// Rows with ascending UIDs, one per entry of `daysAgo`, written in an order that is
    /// neither the UIDs' nor the dates'.
    static func rows(_ daysAgo: [Double], now: Date) -> [(messageId: String, date: DatabaseValue)] {
        let ordered = daysAgo.enumerated().map { index, days in
            (messageId: "\(1_000 + index)", date: day(days, now: now).databaseValue)
        }
        let stride = [7_919, 7_907, 7_901].first { ordered.count % $0 != 0 } ?? 1
        return ordered.indices.map { ordered[($0 * stride) % ordered.count] }
    }

    static func addFolder(_ fixture: StoragePrunePagingTests.Fixture, accountId: String, path: String) throws {
        try fixture.pool.write { db in
            if try Account.fetchOne(db, key: accountId) == nil {
                var account = Account(emailAddress: "\(accountId)@example.com", displayName: "S", provider: .gmail)
                account.id = accountId
                try account.insert(db)
            }
            try Folder(name: path, path: path, role: .custom, accountId: accountId).insert(db)
        }
    }

    static func folderId(_ accountId: String, _ path: String) -> String {
        MessageIdentity.folderId(accountId: accountId, folderPath: path)
    }

    /// A body for every header, and the folder's epoch on every folder and row.
    static func finish(_ fixture: StoragePrunePagingTests.Fixture) throws {
        try fixture.pool.write { db in
            try db.execute(sql: """
                INSERT INTO messageBody (id, htmlContent, attachmentsJSON, fetchedAt, icsText)
                SELECT id, '<p>body</p>', NULL, ?, NULL FROM messageHeader
                """, arguments: [Date()])
            try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = ?", arguments: [Self.epoch])
            try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = ?", arguments: [Self.epoch])
        }
    }

    /// The UIDs left in a folder, with a header or with a body, ascending.
    static func left(_ fixture: StoragePrunePagingTests.Fixture, _ folderId: String, _ counted: Counted) throws -> [Int] {
        try StoragePrunePagingTests.readNow(fixture) { db in
            try Int.fetchAll(db, sql: """
                SELECT CAST(h.messageId AS INTEGER) FROM messageHeader h
                WHERE h.folderId = ? \(counted == .bodies ? "AND EXISTS (SELECT 1 FROM messageBody b WHERE b.id = h.id)" : "")
                ORDER BY 1
                """, arguments: [folderId])
        }
    }

    /// Runs the pass until it has deleted `batches` batches of what is `counted`: the
    /// space used starts at the limit and falls so that the target, 80% of it, is
    /// reached with the last of them. nil runs until no folder has a batch left.
    static func prune(
        _ fixture: StoragePrunePagingTests.Fixture, order: [String: StaleWindowMode], counted: Counted, batches: Int?
    ) async throws {
        let table = counted == .bodies ? "messageBody" : "messageHeader"
        let pool = fixture.pool
        let rowsAtStart = try StoragePrunePagingTests.readNow(fixture) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? 0
        }
        // The header pass runs after the body pass, which must not stop the run.
        if counted == .headers, batches != nil {
            try await pool.write { db in try db.execute(sql: "DELETE FROM messageBody") }
        }
        let budgetMB = 1_000
        let toFree = Double(budgetMB) * Double(100 - SyncConfig.storagePruneTargetPercent) / 100
        let megabytesPerRow = batches.map { toFree / Double($0 * chunk) } ?? 0
        let space = StorageEstimator.SpaceSource(
            reportedBytes: { Int64(budgetMB) * Target.megabyte },
            databaseFileBytes: { 0 },
            pageTotals: {
                guard let rows = try? await pool.read({ db in try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? 0 })
                else { return nil }
                let freed = (Double(rowsAtStart - rows) * megabytesPerRow * Double(Target.megabyte)).rounded(.up)
                return StorageEstimator.PageTotals(allBytes: 0, emptyBytes: Int64(freed))
            })
        await Target.withLimit(budgetMB) {
            await SyncEngine.runPruneIfOverBudget(
                dbPool: fixture.database, pruneOrder: order, gate: .foreground, space: space, afterEachBatch: {})
        }
    }

    // MARK: - The order alone

    /// Small deterministic generator, so a failing case names its seed.
    struct Steps { var state: UInt64; mutating func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    } }

    /// Batch dates in any order inside a folder (an IMAP folder goes by UID, so its next
    /// batch can be older than the one before), against a plain search of every folder's
    /// next batch before each delete.
    @Test("Each batch deleted is the oldest of every folder's next batch at that moment, and nothing is deleted once the target is reached",
          arguments: 0..<40)
    func eachBatchIsTheOldestOfTheNextOnes(seed: Int) async {
        var steps = Steps(state: UInt64(seed) &* 977 &+ 11)
        let folderCount = 1 + steps.next(6)
        var used: Set<Int> = []
        var dates: [[Int]] = []
        for _ in 0..<folderCount {
            var own: [Int] = []
            for _ in 0..<steps.next(9) {
                var value = steps.next(100_000)
                while !used.insert(value).inserted { value += 1 }
                own.append(value)
            }
            dates.append(own)
        }
        let total = dates.reduce(0) { $0 + $1.count }
        let allowed = steps.next(total + 2)

        var expected: [Int] = []
        var position = Array(repeating: 0, count: folderCount)
        while expected.count < allowed,
              let oldest = dates.indices.filter({ position[$0] < dates[$0].count })
                .min(by: { dates[$0][position[$0]] < dates[$1][position[$1]] }) {
            expected.append(dates[oldest][position[oldest]])
            position[oldest] += 1
        }

        var taken: [String: Int] = [:]
        var deleted: [Int] = []
        await SyncEngine.pruneOldestFirst(
            dates.indices.map { SyncEngine.PruneFolder(id: "\($0)", mode: .uid) },
            aboveTarget: { deleted.count < allowed },
            next: { folder -> (batch: Int, date: Date)? in
                guard let index = Int(folder.id), dates[index].indices.contains(taken[folder.id] ?? 0) else { return nil }
                let value = dates[index][taken[folder.id] ?? 0]
                return (value, Date(timeIntervalSince1970: Double(value)))
            },
            delete: { folder, batch in
                deleted.append(batch)
                taken[folder.id, default: 0] += 1
                return true
            })
        #expect(deleted == expected, "seed \(seed): \(dates), \(allowed) allowed")
    }

    // MARK: - The production pass

    struct OrderCase: Sendable, CustomTestStringConvertible {
        let mode: StaleWindowMode
        let counted: Counted
        var testDescription: String { "\(mode), \(counted.rawValue)" }
        static let all = Counted.allCases.flatMap { counted in
            [StaleWindowMode.uid, .date].map { OrderCase(mode: $0, counted: counted) }
        }
    }

    @Test("A folder with older mail loses it while the folder read first, all newer, loses nothing", arguments: OrderCase.all)
    func theOlderFolderGoesFirst(_ order: OrderCase) async throws {
        let fixture = try Paging.makeFixture()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        let now = Date(), count = 6 * Self.chunk, batches = 3
        try Paging.seedHeaders(fixture, path: "Archive", rows: Self.rows((0..<count).map { 100 - Double($0) / 10 }, now: now))
        try Paging.seedHeaders(fixture, path: "INBOX", rows: Self.rows((0..<count).map { 900 - Double($0) / 10 }, now: now))
        try Self.finish(fixture)

        try await Self.prune(fixture, order: [fixture.accountId: order.mode], counted: order.counted, batches: batches)

        let all = Array(1_000..<(1_000 + count))
        let newer = try Self.left(fixture, fixture.folderId("Archive"), order.counted)
        let older = try Self.left(fixture, fixture.folderId("INBOX"), order.counted)
        #expect(newer == all, "the folder of newer mail lost \(count - newer.count) rows")
        #expect(older == Array(all.dropFirst(batches * Self.chunk)), "the folder of older mail kept \(older.count) of \(count)")
    }

    @Test("Across two accounts, one by UID and one by date, folders whose mail covers the same days lose the same number of batches, each its own oldest, and each IMAP folder's cutoff is the highest UID it lost",
          arguments: Counted.allCases)
    func foldersOfTheSameAgeLoseTheSame(_ counted: Counted) async throws {
        let fixture = try Paging.makeFixture()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        try Self.addFolder(fixture, accountId: Self.secondAccount, path: "Work")
        let now = Date(), count = 8 * Self.chunk, each = 2
        let places = [(fixture.accountId, "Archive"), (fixture.accountId, "INBOX"), (Self.secondAccount, "Work")]
        for (offset, place) in places.enumerated() {
            // The same days, a few minutes apart, so no two batches share a date.
            try Paging.seedHeaders(
                fixture, accountId: place.0, path: place.1,
                rows: Self.rows((0..<count).map { 1_000 - Double($0) + Double(offset) / 100 }, now: now))
        }
        try Self.finish(fixture)

        try await Self.prune(
            fixture, order: [fixture.accountId: .uid, Self.secondAccount: .date],
            counted: counted, batches: each * places.count)

        let expected = Array((1_000 + each * Self.chunk)..<(1_000 + count))
        for (accountId, path) in places {
            let folderId = Self.folderId(accountId, path)
            let left = try Self.left(fixture, folderId, counted)
            #expect(left == expected, "\(path) kept \(left.count) of \(count), from \(left.first ?? -1)")
            let state = try Paging.readNow(fixture) { db in
                try String.fetchOne(db, sql: "SELECT catchUpState FROM folder WHERE id = ?", arguments: [folderId])
            }
            let cutoff = CatchUpPruneCutoff.read(state, epoch: Self.epoch)
            let recorded = counted == .headers && accountId == fixture.accountId
            #expect(cutoff == (recorded ? expected[0] - 1 : nil), "\(path): cutoff \(String(describing: cutoff))")
        }
    }

    @Test("An email dated years ahead does not keep its folder's oldest mail, and one dated decades back does not give up a newer folder's",
          arguments: Counted.allCases, [0, chunk / 2, chunk - 1])
    func oneWrongDateDoesNotDecideForItsBatch(_ counted: Counted, position: Int) async throws {
        let fixture = try Paging.makeFixture()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        let now = Date(), count = 6 * Self.chunk, batches = 3
        // By UID, so the wrong dates sit in the folders' first batches, at its first, middle
        // or last row: a batch is judged by the middle one of its dates, not by any one row.
        var older = (0..<count).map { 900 - Double($0) / 10 }
        var newer = (0..<count).map { 100 - Double($0) / 10 }
        older[position] = -3_650
        newer[position] = 14_600
        try Paging.seedHeaders(fixture, path: "Archive", rows: Self.rows(newer, now: now))
        try Paging.seedHeaders(fixture, path: "INBOX", rows: Self.rows(older, now: now))
        try Self.finish(fixture)

        try await Self.prune(fixture, order: [fixture.accountId: .uid], counted: counted, batches: batches)

        let newerLeft = try Self.left(fixture, fixture.folderId("Archive"), counted)
        let olderLeft = try Self.left(fixture, fixture.folderId("INBOX"), counted)
        #expect(newerLeft.count == count, "the folder of newer mail lost \(count - newerLeft.count) rows")
        #expect(olderLeft.count == count - batches * Self.chunk, "the folder of older mail kept \(olderLeft.count) of \(count)")
    }

    @Test("With the space above the target throughout, a folder keeps its newest rows, headers and bodies: all of them up to one short of a batch above the floor, then the floor and less than a batch more",
          arguments: [StaleWindowMode.uid, .date])
    func everyFolderKeepsItsFloor(_ mode: StaleWindowMode) async throws {
        let fixture = try Paging.makeFixture()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        let now = Date(), floor = Self.floor, chunk = Self.chunk
        let sizes = [(1, 1), (floor, floor), (floor + 1, floor + 1), (floor + chunk - 1, floor + chunk - 1),
                     (floor + chunk, floor), (floor + chunk + 20, floor + 20), (floor + 3 * chunk - 1, floor + chunk - 1)]
        for (index, size) in sizes.enumerated() {
            try Self.addFolder(fixture, accountId: fixture.accountId, path: "F\(index)")
            try Paging.seedHeaders(
                fixture, path: "F\(index)", rows: Self.rows((0..<size.0).map { 500 - Double($0) + Double(index) / 100 }, now: now))
        }
        try Self.finish(fixture)

        try await Self.prune(fixture, order: [fixture.accountId: mode], counted: .headers, batches: nil)

        for (index, size) in sizes.enumerated() {
            let expected = Array((1_000 + size.0 - size.1)..<(1_000 + size.0))
            for counted in Counted.allCases {
                let left = try Self.left(fixture, fixture.folderId("F\(index)"), counted)
                #expect(left == expected, "a folder of \(size.0) kept \(left.count) \(counted.rawValue), from \(left.first ?? -1)")
            }
        }
    }

    @Test("A folder whose header write keeps failing is left whole, and the pass goes on with the other folders")
    func aFailingFolderDoesNotStopTheOthers() async throws {
        let fixture = try Paging.makeFixture()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        let now = Date(), count = Self.floor + 2 * Self.chunk
        try Paging.seedHeaders(fixture, path: "Archive", rows: Self.rows((0..<count).map { 100 - Double($0) / 10 }, now: now))
        try Paging.seedHeaders(fixture, path: "INBOX", rows: Self.rows((0..<count).map { 900 - Double($0) / 10 }, now: now))
        try Self.finish(fixture)
        let refused = fixture.folderId("INBOX")
        try await fixture.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuseHeaderDelete BEFORE DELETE ON messageHeader WHEN OLD.folderId = '\(refused)'
                BEGIN SELECT RAISE(ABORT, 'test: header delete refused'); END
                """)
        }

        try await Self.prune(fixture, order: [fixture.accountId: .uid], counted: .headers, batches: nil)

        let kept = try Self.left(fixture, refused, .headers)
        let other = try Self.left(fixture, fixture.folderId("Archive"), .headers)
        #expect(kept.count == count, "the refused folder kept \(kept.count) of \(count)")
        #expect(other.count == Self.floor, "the other folder kept \(other.count) of \(count)")
    }
}
