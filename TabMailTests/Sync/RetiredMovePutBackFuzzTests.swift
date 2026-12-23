/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Seeded fuzzer for moves that retire without a provider result (Testing Rule 11),
/// against the real `IMAPProvider`, `AccountManager` and `SyncEngine` on
/// `FakeIMAPServer` with seeded per-command latency. Each step is one of: a single
/// or batch move, Undo, a move back, a sync pass, an IDLE push (a new message
/// plus the inbox-only trigger), the background catch-up, injected move failures
/// (up to the retry limit), another client moving a message away (the move
/// then finds nothing), or a release boundary (an app update, sometimes with
/// a move cut off mid-flight, which the server sometimes completed). Most steps
/// run while the queue drains and syncs run, so they interleave at their awaits.
///
/// Invariants:
/// - I1, after every step: every row of a move still pending sits where the move
///   put it (no row is put back or replaced while its move is pending);
/// - I2, after every step: no action reached a message other than its target
///   (the wire oracle);
/// - I3, after every step: an IDLE trigger that found the account busy left the
///   follow-up flag set (the new-mail signal is never dropped);
/// - I4, at the end of each iteration, after the queue drains and two listings of
///   each folder: every message the server holds is held once locally, in that
///   folder, under that UID, and nothing else is held (convergence; no arrival
///   lost, no stale row left).
///
/// Knobs (`TEST_RUNNER_` prefix on the CLI): `PUTBACK_FUZZ_ITERATIONS` and
/// `PUTBACK_FUZZ_SEED` (`0x…` or decimal). A failure names its seed, iteration and
/// step; replay with that seed and `ITERATIONS` set to the iteration plus one, and
/// `PUTBACK_FUZZ_FROM` set to the iteration to skip the ones before it.
/// `PUTBACK_FUZZ_TRACE=1` prints each step and turns the app's debug logs on.
@Suite("Retired-move put-back fuzzer", .serialized, .processGlobalState)
struct RetiredMovePutBackFuzzTests {
    typealias W = IMAPMoveIntoTrackedFolderTests

    enum FuzzConfig {
        static let defaultIterations = 12
        static let defaultSeed: UInt64 = 0x1931_C0DE_0000_0001
        static var iterations: Int {
            if let raw = ProcessInfo.processInfo.environment["PUTBACK_FUZZ_ITERATIONS"], let v = Int(raw), v > 0 { return v }
            return defaultIterations
        }
        static var seed: UInt64 {
            guard let raw = ProcessInfo.processInfo.environment["PUTBACK_FUZZ_SEED"] else { return defaultSeed }
            if raw.hasPrefix("0x") || raw.hasPrefix("0X") { return UInt64(raw.dropFirst(2), radix: 16) ?? defaultSeed }
            return UInt64(raw) ?? defaultSeed
        }
        static var from: Int {
            Int(ProcessInfo.processInfo.environment["PUTBACK_FUZZ_FROM"] ?? "") ?? 0
        }
        static var trace: Bool { ProcessInfo.processInfo.environment["PUTBACK_FUZZ_TRACE"] == "1" }
        static let steps = 16
        static let latencyMaxMilliseconds = 4
        static let folders = ["INBOX", "Archive"]
    }

    /// What the fuzzer last did that a later step can answer (Undo, move back).
    struct LastMove {
        let members: [MessageHeader]
        let from: String
        let to: String
    }

    /// Every message id the fuzzer ever gestured, plus every arrival: the oracle
    /// flags a mutation of anything else (the filler and decoy messages).
    struct Counts {
        var moves = 0, undos = 0, moveBacks = 0, syncs = 0, idlePushes = 0, busyPushes = 0
        var catchUps = 0, faults = 0, notFounds = 0, boundaries = 0, cutOffMoves = 0, serverCompleted = 0
    }

    @Test("Seeded fuzz: moves, Undo, move back, syncs, IDLE pushes, the catch-up, retries, not-found and release boundaries; no put-back while a move is pending, no wrong message, no dropped arrival, every email ends where the server holds it")
    @MainActor
    func fuzz() async throws {
        let base = FuzzConfig.seed
        var total = Counts()
        if FuzzConfig.trace { DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true } }
        defer { if FuzzConfig.trace { DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil } } }
        for iteration in FuzzConfig.from..<FuzzConfig.iterations {
            var rng = SplitMix64(seed: base &+ UInt64(iteration))
            let tracked: Set<String> = rng.next() % 2 == 0 ? [] : Set(FuzzConfig.folders)
            var caps = FakeIMAPServer.defaultCapabilities + W.qresync
            if rng.next() % 3 == 0 { caps.removeAll { $0 == "MOVE" } }
            let seedLabel = "seed=0x\(String(base, radix: 16)) iteration=\(iteration)"
            try await W.withWorld("putback-fuzz-\(iteration)", capabilities: caps,
                                  archive: [50, 51], local: [:], tracked: tracked, inbox: [1, 2, 3, 4, 5]) { _ in } _: { w in
                w.server.enforceUidNonReuse()
                w.server.setSeededLatencyInjection(seed: base &+ UInt64(iteration) &* 31,
                                                   maxMilliseconds: FuzzConfig.latencyMaxMilliseconds)
                // The fixture stores each tracked folder's bookmark from the
                // server's state while holding none of its fillers, a state no
                // real read leaves (a bookmark is stored only after the read that
                // loaded the folder). Drop it, so the first listing loads every
                // folder and tracking restarts from a real read; otherwise a
                // filler never moved stays unloaded on some interleavings.
                let accountId = w.accountId
                try await w.pool.write { db in
                    for path in FuzzConfig.folders {
                        try SyncEngine.dropChangeBookmark(folderId: "\(accountId):\(path)", db: db)
                    }
                }
                try await Self.listAll(w)
                var counts = Counts()
                var last: LastMove?
                for step in 0..<FuzzConfig.steps {
                    let label = "\(seedLabel) step=\(step)"
                    try await Self.runStep(w, rng: &rng, last: &last, counts: &counts, label: label)
                    try Self.expectPendingMovesStayPut(w, label)
                    #expect(w.server.wrongMessageViolations().isEmpty, "\(label): an action reached the wrong message: \(w.server.wrongMessageViolations())")
                }
                try await Self.converge(w)
                try Self.expectMirrorsServer(w, "\(seedLabel) end")
                #expect(w.server.wrongMessageViolations().isEmpty, "\(seedLabel) end: \(w.server.wrongMessageViolations())")
                total.moves += counts.moves; total.undos += counts.undos; total.moveBacks += counts.moveBacks
                total.syncs += counts.syncs; total.idlePushes += counts.idlePushes; total.busyPushes += counts.busyPushes
                total.catchUps += counts.catchUps; total.faults += counts.faults; total.notFounds += counts.notFounds
                total.boundaries += counts.boundaries; total.cutOffMoves += counts.cutOffMoves
                total.serverCompleted += counts.serverCompleted
            }
        }
        // The counts the PR records, and a floor that keeps the run meaningful:
        // every kind of step ran at least once across the iterations.
        print("[PutBackFuzz] seed=0x\(String(base, radix: 16)) iterations=\(FuzzConfig.iterations) steps=\(FuzzConfig.steps) \(total)")
        if FuzzConfig.from == 0, FuzzConfig.iterations >= FuzzConfig.defaultIterations {
            #expect(total.moves > 0 && total.undos > 0 && total.moveBacks > 0 && total.syncs > 0
                    && total.idlePushes > 0 && total.catchUps > 0 && total.faults > 0 && total.notFounds > 0
                    && total.boundaries > 0 && total.cutOffMoves > 0 && total.busyPushes > 0, "every kind of step ran: \(total)")
        }
    }

    // MARK: - Steps

    @MainActor
    static func runStep(_ w: W.World, rng: inout SplitMix64, last: inout LastMove?, counts: inout Counts, label: String) async throws {
        let kind = rng.next() % 11
        if FuzzConfig.trace { print("[PutBackFuzz] \(label) kind=\(kind) held=\(try heldRows(w).map { "\($0.folderPath)/\($0.messageId)" }) server=\(FuzzConfig.folders.map { "\($0):\(w.server.messages(in: $0).map(\.uid))" })") }
        switch kind {
        case 0, 1:
            // A single move, while a sync runs.
            let rows = try heldRows(w).filter { $0.observedUidValidity != nil }
            guard !rows.isEmpty else { return }
            let row = rows[Int(rng.next() % UInt64(rows.count))]
            let to = row.folderPath == "INBOX" ? "Archive" : "INBOX"
            w.server.expectMutation(rfc822MessageId: row.rfc822MessageId ?? "")
            async let sync: Void = syncOnce(w)
            await AccountManager.shared.move([row], to: to)
            _ = try await sync
            last = LastMove(members: [row], from: row.folderPath, to: to)
            counts.moves += 1
        case 2:
            // A batch move of up to three rows of one folder.
            let folder = FuzzConfig.folders[Int(rng.next() % 2)]
            let held = try heldRows(w).filter { $0.folderPath == folder && $0.observedUidValidity != nil }
            let rows = Array(held.prefix(Int(rng.next() % 3) + 1))
            guard !rows.isEmpty else { return }
            let to = folder == "INBOX" ? "Archive" : "INBOX"
            w.server.expectMutations(rows.compactMap(\.rfc822MessageId))
            await AccountManager.shared.move(rows, to: to)
            last = LastMove(members: rows, from: folder, to: to)
            counts.moves += 1
        case 3:
            // Undo of the last move, from the headers as they were before it.
            guard let move = last else { return }
            _ = await AccountManager.shared.undoMove(
                accountId: w.accountId, forwardDestinationPath: move.to,
                members: move.members.map { UndoMember(header: $0) })
            last = nil
            counts.undos += 1
        case 4:
            // A move back: the user moves the same rows, as they now are, back.
            guard let move = last else { return }
            let ids = move.members.map(\.id)
            let now = try await w.pool.read { db in try MessageHeader.filter(ids.contains(Column("id"))).fetchAll(db) }
                .filter { $0.folderPath == move.to }
            guard !now.isEmpty else { return }
            await AccountManager.shared.move(now, to: move.from)
            last = nil
            counts.moveBacks += 1
        case 5:
            // A sync pass while the queue drains.
            async let drain: Void = AccountManager.shared.drainPendingQueue()
            try await syncOnce(w)
            await drain
            counts.syncs += 1
        case 6:
            // An IDLE push: a new message in INBOX, then the inbox-only trigger,
            // racing a drain and, on most steps, a sync pass already running. A
            // trigger that finds the account busy must leave the follow-up flag set.
            let uid = w.server.nextUID(in: "INBOX") + Int(rng.next() % 2)
            let arrival = "fuzz-arrival-\(UUID().uuidString)@example.com"
            w.server.setMessages(w.server.messages(in: "INBOX") + [W.message(uid: uid, id: arrival)], in: "INBOX")
            async let drain: Void = AccountManager.shared.drainPendingQueue()
            let overlap = rng.next() % 4 != 0
            async let running: Void = syncOnce(w, if: overlap)
            if overlap { try await Task.sleep(for: .milliseconds(Int(rng.next() % 3) + 1)) }
            let account = try w.account()
            var busy = false
            do {
                busy = try await w.engine.backgroundDeltaSync(account: account, inboxOnly: true) == nil
            } catch {
                // A failed read is not a busy account; the converge step reads it again.
            }
            await drain
            try await running
            if busy {
                counts.busyPushes += 1
                #expect(await w.engine.followUpWanted(accountId: w.accountId), "\(label): a push that found the account busy left no follow-up")
            }
            counts.idlePushes += 1
        case 7:
            _ = await w.engine.runCatchUpRun(account: try w.account(), run: .snapshot(deadline: Date().addingTimeInterval(30)))
            counts.catchUps += 1
        case 8:
            // The server refuses the next few moves (up to the retry limit).
            let n = Int(rng.next() % UInt64(SyncConfig.pendingOperationServerRefusalRetryLimit)) + 1
            for _ in 0..<n {
                w.server.failNextCommand(containing: rng.next() % 2 == 0 ? "UID MOVE" : "UID COPY", message: "Server busy")
            }
            counts.faults += 1
        case 9:
            // Another client moves a message away: a queued move of it finds nothing.
            let inbox = w.server.messages(in: "INBOX")
            guard !inbox.isEmpty else { return }
            let moving = inbox[Int(rng.next() % UInt64(inbox.count))]
            let archive = w.server.messages(in: "Archive")
            let newUid = w.server.nextUID(in: "Archive")
            w.server.setMessages(inbox.filter { $0.uid != moving.uid }, in: "INBOX")
            w.server.setMessages(archive + [moving.replacingUID(newUid)], in: "Archive")
            counts.notFounds += 1
        default:
            try await releaseBoundary(w, rng: &rng, counts: &counts)
        }
    }

    /// An app update: nothing drains while it is crossed. Sometimes a move was
    /// cut off mid-flight, and sometimes the server had already completed it.
    @MainActor
    static func releaseBoundary(_ w: W.World, rng: inout SplitMix64, counts: inout Counts) async throws {
        await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
        for _ in 0..<300 {
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Most boundaries find a move still queued: one is admitted now, with the
        // provider away, as a gesture made just before the update would be.
        if rng.next() % 3 != 0 {
            let rows = try heldRows(w).filter { $0.observedUidValidity != nil }
            if !rows.isEmpty {
                let row = rows[Int(rng.next() % UInt64(rows.count))]
                w.server.expectMutation(rfc822MessageId: row.rfc822MessageId ?? "")
                await AccountManager.shared.move([row], to: row.folderPath == "INBOX" ? "Archive" : "INBOX")
                counts.moves += 1
            }
        }
        let accountId = w.accountId
        let moves = try await w.pool.read { db in
            try PendingOperation.filter(Column("accountId") == accountId && Column("type") == OperationType.move.rawValue
                                        && Column("status") != PendingStatus.cancelled.rawValue).fetchAll(db)
        }
        if let op = moves.first, rng.next() % 2 == 0 {
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE pendingOperation SET status = ?, everAttempted = 1 WHERE id = ?",
                               arguments: [PendingStatus.inFlight.rawValue, op.id])
            }
            counts.cutOffMoves += 1
            if rng.next() % 2 == 0, let destination = op.destinationPath {
                // The server ran it; its answer was lost with the old process.
                let source = w.server.messages(in: op.folderPath)
                let leaving = source.filter { op.messageIds.contains(String($0.uid)) }
                var target = w.server.messages(in: destination)
                var nextUid = w.server.nextUID(in: destination)
                for message in leaving {
                    target.append(message.replacingUID(nextUid))
                    nextUid += 1
                }
                w.server.setMessages(source.filter { m in !leaving.contains { $0.uid == m.uid } }, in: op.folderPath)
                w.server.setMessages(target, in: destination)
                counts.serverCompleted += 1
            }
        }
        _ = try AppDatabase.retirePreviousReleaseActionQueue(on: w.pool, currentRelease: ReleaseBoundaryRecheckTests.nextRelease())
        await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
        counts.boundaries += 1
    }

    // MARK: - Helpers

    @MainActor
    static func heldRows(_ w: W.World) throws -> [MessageHeader] {
        let accountId = w.accountId
        return try w.pool.read { db in
            try MessageHeader.filter(Column("accountId") == accountId).order(Column("id")).fetchAll(db)
        }
    }

    @MainActor
    static func syncOnce(_ w: W.World) async throws {
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        _ = try? await w.engine.sync(account: try w.account())
    }

    @MainActor
    static func syncOnce(_ w: W.World, if on: Bool) async throws {
        if on { try await syncOnce(w) }
    }

    /// One listing of every folder: the full sync made due, then a sync.
    @MainActor
    static func listAll(_ w: W.World) async throws {
        let accountId = w.accountId
        try await w.pool.write { db in
            try db.execute(sql: "UPDATE account SET lastFullSyncAt = NULL WHERE id = ?", arguments: [accountId])
        }
        try await syncOnce(w)
    }

    /// Quiet: no injected failure left, the queue drained, three listings of each
    /// folder, and the backfill walk finished.
    ///
    /// The world lists INBOX as UID 88 then the fillers 1...5, an order no server
    /// sends (sequence numbers follow UIDs), so the INBOX window listing proves
    /// nothing and only the backfill walk loads the INBOX fillers. The walk runs
    /// in its own task, so the end check waits for it; without the wait a filler
    /// the walk had not reached yet read as lost on some timings.
    @MainActor
    static func converge(_ w: W.World) async throws {
        w.server.setSeededLatencyInjection(seed: 1, maxMilliseconds: 1)
        for _ in 0..<3 {
            try await w.drain()
            try await listAll(w)
        }
        let accountId = w.accountId
        let deadline = Date().addingTimeInterval(60)
        while await w.engine.headerBackfillTasks[accountId] != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(await w.engine.headerBackfillTasks[accountId] == nil, "the backfill walk did not finish within 60 s")
        try await w.drain()
        try await listAll(w)
    }

    /// I1: a pending move's rows sit where the move put it, so nothing put one
    /// back (or replaced it) while the move was still pending.
    @MainActor
    static func expectPendingMovesStayPut(_ w: W.World, _ label: String) throws {
        let accountId = w.accountId
        let (ops, rows) = try w.pool.read { db -> ([PendingOperation], [String: MessageHeader]) in
            let ops = try PendingOperation.filter(Column("accountId") == accountId && Column("type") == OperationType.move.rawValue
                                                  && Column("status") != PendingStatus.cancelled.rawValue).fetchAll(db)
            let keys = ops.flatMap { op in op.messageIds.map { MessageIdentity.headerId(accountId: accountId, folderPath: op.folderPath, messageId: $0) } }
            let rows = try MessageHeader.filter(keys.contains(Column("id"))).fetchAll(db)
            return (ops, Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
        }
        for op in ops {
            for uid in op.messageIds {
                let key = MessageIdentity.headerId(accountId: accountId, folderPath: op.folderPath, messageId: uid)
                guard let row = rows[key] else { continue }
                #expect(row.folderPath != op.folderPath || op.destinationPath == op.folderPath,
                        "\(label): row \(key) is back in \(op.folderPath) while its move to \(op.destinationPath ?? "?") is \(op.status)")
            }
        }
    }

    /// I4: local rows mirror the server, folder by folder, UID by UID, once each.
    @MainActor
    static func expectMirrorsServer(_ w: W.World, _ label: String) throws {
        let bracket = CharacterSet(charactersIn: "<> ")
        let server = Set(FuzzConfig.folders.flatMap { path in
            w.server.messages(in: path).map { "\(path)/\($0.uid)/\($0.messageID.trimmingCharacters(in: bracket))" }
        })
        let rows = try heldRows(w)
        let local = rows.map { "\($0.folderPath)/\($0.messageId)/\(($0.rfc822MessageId ?? "").trimmingCharacters(in: bracket))" }
        #expect(local.count == Set(local).count, "\(label): a message is held twice: \(local.sorted())")
        #expect(Set(local) == server,
                "\(label): held but not on the server \(Set(local).subtracting(server).sorted()); on the server but not held \(server.subtracting(Set(local)).sorted())")
    }
}
