/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The simulator proof for the body queues' read per account (#1455), through the production symbols, on a
/// database an earlier version left (its deferred indexes, `EarlierBodyQueueIndex`):
/// - each queue's refill read through the earlier indexes (one window over all accounts) against the read
///   through the new one (a window per account), on the large proof database (105,000 headers, four
///   accounts), with one account holding everything newest, and with nothing waiting;
/// - every read the index census of `BackfillProgressIndexProofTests` knows, with the earlier indexes and
///   with the new one in their place: none may change its plan or its rows;
/// - at five times that size, the whole background pass that builds the index, drops the two it replaces
///   and runs `ANALYZE`, beside the same pass with nothing to build: how long it takes, and the longest wait
///   of a user's action behind it.
/// Runs only with `TABMAIL_DB_PROOF_DIR`; writes `reads.txt` and `census.txt` under
/// `<dir>/ios-body-list-per-account` and `pass.txt` under the same name with `-x5`.
@Suite("Body queue read per account: old against new on the proof databases",
       .serialized, .enabled(if: DBProof.outputDirectory != nil))
struct BodyQueueAdmissionProofTests {

    static let unit = "ios-body-list-per-account"
    static let waiting = "headerComplete = 1 AND bodyComplete = 0 AND bodyEmptyConfirmed = 0 AND bodyMetadataOversized = 0"
    /// What the background pass does to the indexes of an earlier version's database.
    static let swap = [BodyQueueAdmission.index.sql] + BodyQueueAdmission.index.replaces.map { "DROP INDEX \($0)" }

    private struct State { let name: String; let url: URL; var empty = false }

    private static func copy(_ base: URL, named name: String, in root: URL, sql: [String]) throws -> URL {
        let url = root.appendingPathComponent("\(name).sqlite")
        try DBProof.removeDatabaseFiles(at: url)
        try FileManager.default.copyItem(at: base, to: url)
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in for statement in sql { try db.execute(sql: statement) } }
        try queue.close()
        return url
    }

    /// The database as an earlier version left it, and the same with one account's emails all waiting and
    /// newer than every other's.
    private static func states(_ shape: DBProof.Shape, _ root: URL) throws -> [State] {
        let base = root.appendingPathComponent("proof-base.sqlite")
        try DBProof.build(at: base, shape: shape, anchor: Date(), deferredIndexes: EarlierBodyQueueIndex.deferredSet)
        let stuck = DBProof.accountId(0)
        return [
            State(name: "synced", url: base),
            State(name: "one account holds the newest", url: try copy(base, named: "stuck", in: root, sql: [
                "UPDATE messageHeader SET bodyComplete = 0 WHERE headerComplete = 1",
                "UPDATE messageHeader SET date = strftime('%Y-%m-%d %H:%M:%f', date, '-4000 days') WHERE accountId <> '\(stuck)'",
            ])),
        ]
    }

    private static func write(_ lines: [String], _ name: String, _ root: URL) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private static func removeDatabases(in directory: URL) throws {
        for file in try FileManager.default.subpathsOfDirectory(atPath: directory.path) where file.contains(".sqlite") {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    @Test("The refills' reads, and every other known read with the new set of indexes")
    func reads() throws {
        guard let output = DBProof.outputDirectory else { return }
        let root = output.appendingPathComponent(Self.unit, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var states = try Self.states(.large, root)
        states.append(State(name: "settled", url: try Self.copy(
            states[0].url, named: "settled", in: root,
            sql: ["UPDATE messageHeader SET bodyComplete = 1 WHERE headerComplete = 1"]), empty: true))

        let scopes: [(name: String, read: @Sendable (Database) throws -> [String])] = [
            ("inbox", { try ActiveBodyQueue.admissionItems($0).map(\.accountId) }),
            ("other folders", { try BackfillBodyQueue.admissionItems($0).map(\.accountId) }),
        ]
        var lines: [String] = []
        for state in states {
            let swapped = try Self.copy(state.url, named: "swapped", in: root, sql: Self.swap)
            for scope in scopes {
                let accounts = try [state.url, swapped].map { url in
                    let queue = try DatabaseQueue(path: url.path)
                    defer { try? queue.close() }
                    return Set(try queue.read(scope.read)).count
                }
                lines.append("\(state.name), \(scope.name): accounts in the list, old \(accounts[0]), new \(accounts[1])")
                #expect(accounts[1] == (state.empty ? 0 : 4), "\(state.name), \(scope.name): every account has its window")
            }
            let modes = scopes.map { scope in
                DBProof.Mode(name: "\(scope.name) refill read", kind: .read,
                             old: DBProof.Variant(run: { try scope.read($0).count }),
                             new: DBProof.Variant(setupSQL: Self.swap, run: { try scope.read($0).count }),
                             emptyResult: state.empty)
            }
            for result in try DBProof.compare(unit: "\(Self.unit)/reads", modes: modes, base: state.url, in: output) {
                lines.append("\(state.name), \(result.mode.name), \(result.statistics.label): "
                    + "ms old \(String(format: "%.2f", result.old.wallMs.median)) new \(String(format: "%.2f", result.new.wallMs.median)) "
                    + "(slowest \(String(format: "%.2f", result.new.wallMs.sorted.last ?? 0))), "
                    + "pages old \(result.old.count(\.pagesRead).median) new \(result.new.count(\.pagesRead).median)")
                #expect(result.new.count(\.sorts).median == 0, "\(state.name), \(result.mode.name): the read sorts")
            }
        }
        try Self.write(lines, "reads.txt", root)
        try Self.census(states, root)
        try Self.removeDatabases(in: root)
    }

    private static func census(_ states: [State], _ root: URL) throws {
        var lines: [String] = [], checked = 0
        for state in states {
            for statistics in DBProof.Statistics.allCases {
                let oldFile = root.appendingPathComponent("census-old.sqlite"), newFile = root.appendingPathComponent("census-new.sqlite")
                try DBProof.prepareVariantFile(base: state.url, setupSQL: [], statistics: statistics, at: oldFile)
                try DBProof.prepareVariantFile(base: state.url, setupSQL: swap, statistics: statistics, at: newFile)
                func plan(_ url: URL, _ probe: BackfillProgressIndexProofTests.Probe) throws -> String {
                    let queue = try DatabaseQueue(path: url.path)
                    defer { try? queue.close() }
                    return try queue.read { db in
                        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + probe.sql, arguments: probe.arguments)
                            .compactMap { $0["detail"] as String? }.joined(separator: " | ")
                    }
                }
                let source = try DatabaseQueue(path: state.url.path)
                let probes = try source.read { try BackfillProgressIndexProofTests.probes($0) }
                    .filter { $0.sql != BodyQueueAdmission.accountWindowSQL }
                try source.close()
                for probe in probes {
                    let oldPlan = try plan(oldFile, probe), newPlan = try plan(newFile, probe)
                    let sql = probe.sql, arguments = probe.arguments
                    let read = DBProof.Variant(run: { db in try Row.fetchAll(db, sql: sql, arguments: arguments).count })
                    let old = try DBProof.measure(read, kind: .read, file: oldFile)
                    let new = try DBProof.measure(read, kind: .read, file: newFile)
                    let context = "\(state.name), \(statistics.label), \(probe.name)"
                    checked += 1
                    #expect(old.resultRows == new.resultRows, "\(context): the rows changed")
                    #expect(oldPlan == newPlan, "\(context): the plan changed")
                    if oldPlan != newPlan || old.pagesRead != new.pagesRead {
                        lines.append("\(context): pages \(old.pagesRead) -> \(new.pagesRead)\n    old: \(oldPlan)\n    new: \(newPlan)")
                    }
                }
            }
        }
        #expect(checked > 0)
        try write(["\(checked) reads checked, \(lines.count) with another plan or page count"] + lines, "census.txt", root)
    }

    // MARK: - The background pass on a mailbox five times larger

    @Test("At 525,000 headers: the whole background pass that builds the index and drops the two it replaces")
    func backgroundPass() async throws {
        guard let output = DBProof.outputDirectory else { return }
        let root = output.appendingPathComponent("\(Self.unit)-x5", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let large = DBProof.Shape.large
        let states = try Self.states(DBProof.Shape(
            accounts: large.accounts.map { DBProof.AccountShape(provider: $0.provider, headers: $0.headers * 5, inboxShare: $0.inboxShare) },
            labels: large.labels, otherFolders: large.otherFolders), root)
        var lines: [String] = []
        for state in states {
            for run in 1...3 {
                for builds in [false, true] {
                    lines.append("\(state.name), run \(run), \(builds ? "builds the index and drops the two" : "nothing to build"): "
                        + (try await Self.timePass(state.url, builds: builds, root: root)))
                }
            }
        }
        try Self.write(lines, "pass.txt", root)
        try Self.removeDatabases(in: root)
    }

    /// Runs the app's own background step on a copy of `url`, and beside it one small write after another at a
    /// user action's priority, each timed from its request to its commit.
    private static func timePass(_ url: URL, builds: Bool, root: URL) async throws -> String {
        let file = try copy(url, named: "pass-scratch", in: root, sql: [])
        let pool = try DatabasePool(path: file.path, configuration: AppDatabase.makeConfiguration())
        defer { try? pool.close() }
        let suite = "proof-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let id = try #require(try await pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM messageHeader LIMIT 1") })
        let indexes = builds ? SyncEngine.deferredIndexes : EarlierBodyQueueIndex.deferredSet
        let ended = Mutex(false)
        let clock = ContinuousClock()
        let start = clock.now
        async let pass: (SyncEngine.PlannerStatisticsRefresh, Duration) = {
            let result = await SyncEngine.runRefreshPlannerStatisticsIfStale(
                dbPool: PrioritizedDatabase(pool: pool, priority: .background), defaults: UserDefaults(suiteName: suite)!,
                markerKey: "proof", indexes: indexes)
            ended.withLock { $0 = true }
            return (result, start.duration(to: clock.now))
        }()
        var longest = Duration.zero, actions = 0
        let user = PrioritizedDatabase(pool: pool, priority: .priority)
        while !ended.withLock({ $0 }) {
            let asked = clock.now
            try await user.write { db in try db.execute(sql: "UPDATE messageHeader SET isRead = 1 - isRead WHERE id = ?", arguments: [id]) }
            longest = max(longest, asked.duration(to: clock.now))
            actions += 1
            try await Task.sleep(for: .milliseconds(5))
        }
        let (result, whole) = await pass
        #expect(result == .refreshed, "the pass did its write: \(result)")
        let names = try await pool.read { db in try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'")) }
        #expect(names.contains(BodyQueueAdmission.index.name) == builds)
        #expect(names.isDisjoint(with: BodyQueueAdmission.index.replaces) == builds, "the two old ones go in the same pass")
        return "whole pass \(Int(whole / .milliseconds(1))) ms, longest wait of an action \(Int(longest / .milliseconds(1))) ms over \(actions) actions"
    }
}
