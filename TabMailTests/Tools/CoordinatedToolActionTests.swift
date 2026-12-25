/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Pins `AccountManager.performCoordinatedRoleMove` (F4 — the overlay call-site audit
/// §6): the coordinated path agent tools (`EmailArchiveTool`/`EmailDeleteTool`) use in
/// place of a direct `archive(resolved)`/`delete(resolved)` call on a confirmation-time
/// header snapshot. Three properties are pinned:
/// 1. Basic archive: row moves, a `.move` PendingOperation is queued, the overlay
///    refcount/entry fully drain.
/// 2. Staleness (Trace-A regression): the write acts on FRESH row truth at execution
///    time, not a snapshot captured before an unbounded user-confirmation wait — a
///    message the user separately moved to Trash while confirmation was pending must
///    have its coordinated-archive PendingOperation record the CURRENT (Trash) source
///    path, not a stale one.
/// 3. FIFO/union: a coordinated move queued behind an in-flight gesture intent cycle
///    for the SAME id executes strictly after it (same FIFO write queue), and both
///    complete with the overlay/refcount/intent-cycle registers fully drained.
///
/// `.serialized`: tests touch `AccountManager.shared`'s process-wide optimistic
/// overlay + FIFO write queue — mirrors `InboxGestureActionTests`.
@Suite("performCoordinatedRoleMove — agent-tool overlay + fresh-resolve (F4)", .serialized, .processGlobalState)
struct CoordinatedToolActionTests {

    // MARK: - Harness (mirrors InboxGestureActionTests.swift)

    private func makeTestDB() throws -> (pool: DatabasePool, inbox: Folder, archive: Folder, trash: Folder, dir: URL, previous: AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        // Pre-existing pins in this suite predate the "Mark as Read on Archive
        // & Delete" feature and assert the pre-feature op SHAPE (`ops.count ==
        // 1`, one op per account) against default-UNREAD fixtures — force the
        // setting OFF so they keep exercising exactly that behaviour. Tests
        // covering the new feature flip it back ON via the same key after
        // calling this helper.
        UserDefaults.standard.set(false, forKey: AccountManager.markReadOnArchiveDeleteKey)
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            acc.id = "acc1"
            try acc.insert(db)
        }
        let inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        let archive = Folder(name: "Archive", path: "Archive", role: .archive, accountId: "acc1")
        let trash = Folder(name: "Trash", path: "Trash", role: .trash, accountId: "acc1")
        try pool.writeWithoutTransaction { db in
            let i = inbox; try i.insert(db)
            let a = archive; try a.insert(db)
            let t = trash; try t.insert(db)
        }
        return (pool, inbox, archive, trash, dir, previous)
    }

    /// A durable, query-visible header (`headerComplete = true`) for a folder.
    private func makeDurableHeader(
        folder: Folder,
        messageId: String,
        isRead: Bool = false,
        actionTag: ActionTag? = nil
    ) -> MessageHeader {
        var h = MessageHeader(
            messageId: messageId, subject: "Subj \(messageId)", from: "Sender", fromAddress: "s@example.com",
            to: "me@example.com", date: Date(), snippet: "snip",
            folderId: folder.id, accountId: folder.accountId, folderPath: folder.path,
            isInInbox: folder.role == .inbox
        )
        h.headerComplete = true
        h.isRead = isRead
        h.actionTag = actionTag
        if let actionTag { h.tagSortOrder = actionTag.sortOrder }
        return h
    }

    /// Teardown shared by every test. Mirrors `InboxGestureActionTests.restoreTestDB`:
    /// production paths driven here (drainPendingQueue, unread recounts) fire
    /// unstructured background Tasks the drain barrier cannot join, so they can run
    /// AFTER the defers. Restore a real predecessor when present, but retain this
    /// fixture until process exit in either case so escaped work never reaches a
    /// closed pool.
    private func restoreTestDB(pool: DatabasePool, previous: AppDatabase?, dir: URL) {
        UserDefaults.standard.removeObject(forKey: AccountManager.markReadOnArchiveDeleteKey)
        InstalledTestDatabaseLifetime.finish(
            previous: previous,
            pool: pool,
            directory: dir
        )
    }

    private func clearOverlay() {
        let snapshot = AccountManager.shared.snapshotOverlay()
        AccountManager.shared.removeOverlayEntries(ids: Array(snapshot.keys))
    }

    /// FIFO barrier — see `InboxGestureActionTests.drainWriteQueue`. `AccountManager`
    /// is an actor and this call is from a non-actor test context, so (unlike the
    /// production `awaitWriteQueueDrain()`, itself an actor method) this hops via
    /// `Task` before calling `enqueueWrite`.
    private func drainWriteQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task { await AccountManager.shared.enqueueWrite { cont.resume() } }
        }
    }

    // MARK: - (1) Basic archive

    @Test("A coordinated Archive uses the mark-as-read setting as it was when the action started, even if it changes before the queued work runs",
          arguments: [true, false])
    func markReadSettingIsTheOneAtTheStart(onAtStart: Bool) async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        UserDefaults.standard.set(onAtStart, forKey: AccountManager.markReadOnArchiveDeleteKey)
        let header = makeDurableHeader(folder: inbox, messageId: "m-setting-at-start")
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        // Hold the write queue so the action's queued work runs only after the setting changes.
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        await AccountManager.shared.enqueueWrite {
            var iterator = gateStream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let action = Task {
            await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])
        }
        // The action has started once its overlay entry shows (bounded wait).
        var started = false
        for _ in 0..<400 where !started {
            started = AccountManager.shared.snapshotOverlay()[id] != nil
            if !started { try? await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(started)
        UserDefaults.standard.set(!onAtStart, forKey: AccountManager.markReadOnArchiveDeleteKey)
        gate.finish()
        _ = await action.value
        await drainWriteQueue()

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderPath == archive.path)
        #expect(final?.isRead == onAtStart, "the read state follows the setting as it was when the action started")
    }

    @Test("performCoordinatedRoleMove archives a message: row moves to Archive, ONE .move PendingOperation is queued, and the overlay refcount/entry fully drain")
    func basicArchiveMovesRowAndDrainsOverlay() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let header = makeDurableHeader(folder: inbox, messageId: "m-basic-archive", actionTag: .reply)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderId == archive.id)
        #expect(final?.folderPath == archive.path)
        #expect(final?.isInInbox == false)
        #expect(final?.actionTag == nil, "F6: actionTag clears locally in the same write that leaves the inbox")
        #expect(final?.tagSortOrder == 99, "F6: tagSortOrder resets to the sweepStaleActionTags sentinel")

        // F6 removed the legacy `.removeTag` PendingOperation enqueue — tags
        // are local-only (ADR-IOS-036) and clear in the move's own write, so
        // only the `.move` op is queued.
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1)
        guard ops.count == 1 else { return }
        #expect(ops[0].type == .move)
        #expect(ops[0].destinationPath == archive.path)

        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded after performCoordinatedRoleMove completed")
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded after performCoordinatedRoleMove completed")
    }

    // MARK: - (1b) Mark-as-read on archive & delete — the coordinated path
    //
    // Settings → TabMail Settings → User Interface → "Mark as Read on Archive
    // & Delete" (`AccountManager.markReadOnArchiveDeleteKey`, default ON).
    // `performCoordinatedRoleMove` is the ONE choke point for all four of its
    // non-gesture callers — `EmailArchiveTool`, `EmailDeleteTool`, and both
    // `AppDelegate` notification action buttons — so these tests cover every
    // one of them. `makeTestDB` forces the setting OFF for this suite's other
    // tests (see its comment); these flip it back ON.

    @Test("mark-read-on-archive ON, coordinated path: an unread message ends READ and archived, and the read op is queued BEFORE the move op")
    func coordinatedArchiveComposesReadWhenSettingOn() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)

        let header = makeDurableHeader(folder: inbox, messageId: "m-coord-markread", isRead: false)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.isRead == true, "an archive from the coordinated path marks the message read")
        #expect(final?.folderId == archive.id)

        // ORDERING: the read op must be RECORDED first, because a move changes
        // the address the read op names (see markReadBeforeRoleMove).
        let ops = try await pool.read { db in
            try PendingOperation.order(Column("createdAt").asc).fetchAll(db)
        }
        #expect(ops.map(\.type) == [.markRead, .move], "read intent must precede the move: \(ops.map(\.type.rawValue))")

        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded")
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded")
    }

    @Test("mark-read-on-archive ON, coordinated path: an ALREADY-READ message records no read op at all — only the move")
    func coordinatedArchiveOnAlreadyReadRecordsNoReadOp() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)

        let header = makeDurableHeader(folder: inbox, messageId: "m-coord-alreadyread", isRead: true)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.isRead == true)
        #expect(final?.folderId == archive.id)

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.map(\.type) == [.move], "no redundant read intent for a message that is already read")
    }

    @Test("mark-read-on-delete ON, coordinated path: an unread message ends READ and in Trash, read op before the move op")
    func coordinatedDeleteComposesReadWhenSettingOn() async throws {
        let (pool, inbox, _, trash, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)

        let header = makeDurableHeader(folder: inbox, messageId: "m-coord-markread-del", isRead: false)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .trash, expectedIdentities: [:])

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.isRead == true, "a delete from the coordinated path marks the message read")
        #expect(final?.folderId == trash.id)

        let ops = try await pool.read { db in
            try PendingOperation.order(Column("createdAt").asc).fetchAll(db)
        }
        #expect(ops.map(\.type) == [.markRead, .move], "read intent must precede the move: \(ops.map(\.type.rawValue))")
    }

    /// C3 — the composition must name the SAME message the move acts on. An id
    /// whose row is provably a different message now is refused by BOTH content
    /// witnesses, and that refusal must extend to the read intent: an admitted
    /// read op on the impostor's address is exactly the wrong-message mutation
    /// the witness exists to prevent.
    @Test("mark-read-on-archive ON, coordinated path: an id the C3 content witness refuses gets NO read op and NO move op, and its row is untouched")
    func coordinatedArchiveRefusedByIdentityComposesNoReadIntent() async throws {
        let (pool, inbox, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)

        var header = makeDurableHeader(folder: inbox, messageId: "m-coord-impostor", isRead: false)
        header.rfc822MessageId = "actually-here@example.com"
        let seeded = header
        try await pool.writeWithoutTransaction { db in try seeded.insert(db) }
        let id = seeded.id

        // The caller captured a DIFFERENT message at this address.
        let witness = ExpectedMessageIdentity(capturedRfc822MessageId: "the-caller-captured@example.com")
        #expect(witness != nil, "the fixture must produce a usable witness or this test is vacuous")
        guard let witness else { return }
        await AccountManager.shared.performCoordinatedRoleMove(
            ids: [id], role: .archive, expectedIdentities: [id: witness])

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.isRead == false, "a refused id must not be marked read")
        #expect(final?.folderId == inbox.id, "a refused id must not move")

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "a refused id produces neither a read op nor a move op: \(ops.map(\.type.rawValue))")
    }

    // MARK: - (2) Staleness pin (Trace-A regression)

    @Test("staleness regression: a message moved to Trash AFTER the tool captured its id (during the confirmation wait) — the coordinated archive re-resolves FRESH row truth, so its PendingOperation records the CURRENT (Trash) source path, not a stale Inbox path")
    func staleSnapshotDoesNotCorruptSourcePath() async throws {
        let (pool, inbox, archive, trash, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let header = makeDurableHeader(folder: inbox, messageId: "m-stale-pin")
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        // Simulate the user's later action DURING what would have been the tool's
        // unbounded confirmation wait: move the row to Trash directly (bypassing
        // the coordinated helper — this is the "later user action" the stale
        // snapshot must not reverse). `move()` awaits its own dbPool.write, so the
        // row and its PendingOperation are durably committed before this returns —
        // optimisticMoveToFolder's updateAll only touches folderId/folderPath/
        // isInInbox, never the PK, so `id` stays valid for the lookup below.
        await AccountManager.shared.move([header], to: trash.path)

        let afterFirstMove = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(afterFirstMove?.folderId == trash.id, "setup: row must be in Trash before the coordinated archive runs")

        // The coordinated helper takes ONLY the id (never a pre-resolved header),
        // so it re-resolves fresh row truth (Trash) both for the overlay lookup
        // AND inside the queued write closure — there is no stale snapshot to
        // corrupt the resulting PendingOperation's source folderPath.
        await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        let ops = try await pool.read { db in
            try PendingOperation.order(Column("createdAt").asc).fetchAll(db)
        }
        #expect(ops.count == 2, "one PendingOperation for the Trash move, one for the coordinated archive")
        guard ops.count == 2 else { return }
        // Match by destination rather than positional index — both ops can share
        // a `createdAt` millisecond in a fast test run, so ordering ties aren't
        // load-bearing here; content is.
        guard let archiveOp = ops.first(where: { $0.destinationPath == archive.path }) else {
            Issue.record("no PendingOperation targeting Archive was queued")
            return
        }
        #expect(ops.contains { $0.destinationPath == trash.path }, "the original move-to-Trash op must still be present")
        #expect(archiveOp.type == .move)
        #expect(archiveOp.folderPath == trash.path, "source folderPath must be the CURRENT (Trash) path, not the stale pre-confirmation Inbox path")

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderId == archive.id, "final row must land in Archive (archive-from-Trash is legitimate)")

        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil)
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil)
    }

    // MARK: - (3) FIFO ordering with an in-flight gesture intent cycle

    @Test("FIFO/union: a coordinated archive queued behind an in-flight gesture intent cycle for the SAME id executes strictly after it — both complete, the row ends up read AND archived, and the overlay/refcount/intent-cycle registers all drain to empty")
    func coordinatedMoveOrdersAfterOpenIntentCycle() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let header = makeDurableHeader(folder: inbox, messageId: "m-fifo-union", isRead: false)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        // Gate the FIFO write queue BEFORE the gesture: with an empty queue the
        // intent cycle's executor can drain (and release its retain) before an
        // ungated intermediate assertion runs — the mid-state is only
        // deterministically observable while the gate blocks the drain
        // (pattern: InboxGestureActionTests).
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            var it = gateStream.makeAsyncIterator()
            _ = await it.next()
        }

        // Opens an intent cycle for id (retain #1) and enqueues ITS executor
        // closure onto the FIFO write queue (behind the gate) via an
        // unstructured Task.
        AccountManager.shared.registerGestureIntent(id: id, .isRead(target: true, baseline: false))
        // Settle: let the cycle's Task actually append its closure to the queue
        // BEFORE the coordinated call below enqueues its own — establishes
        // deterministic FIFO order (mirrors InboxGestureActionTests' 50ms settle).
        try await Task.sleep(for: .milliseconds(50))

        // Deterministic while gated: the executor cannot run, so its retain is
        // still outstanding.
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == 1, "the intent cycle holds its own retain before the coordinated call joins in")

        // Release the gate, then run the coordinated move: it takes its OWN
        // retain and enqueues its closure BEHIND the already-queued
        // intent-cycle executor; it awaits durable completion, so by the time
        // this returns, BOTH closures have run in FIFO order (strict serial
        // drain — the coordinated write executes strictly after the cycle's).
        gate.finish()
        await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        await drainWriteQueue()

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.isRead == true, "the intent cycle's markRead must have executed")
        #expect(final?.folderId == archive.id, "the coordinated archive must have executed")

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        let opTypes = Set(ops.map(\.type))
        #expect(opTypes.contains(.markRead), "the intent cycle's write must have produced a PendingOperation")
        #expect(opTypes.contains(.move), "the coordinated archive's write must have produced a PendingOperation")

        #expect(AccountManager.shared.pendingIntentCyclesForTesting()[id] == nil, "intent cycle stranded")
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded")
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded")
    }

    // MARK: - (4) Cross-account batch (audit round 6)

    @Test("cross-account archive batch: each account's message lands in ITS OWN archive folder — the destination is resolved per account, never from the batch's first member")
    func crossAccountArchiveResolvesDestinationPerAccount() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        // Second account with a DIFFERENT archive path — the pre-fix code
        // resolved the path from movable.first's account only and applied it
        // to every account in the batch, mis-filing acc2's row into a folder
        // path that doesn't exist for acc2.
        try await pool.writeWithoutTransaction { db in
            var acc2 = Account(emailAddress: "second@example.com", displayName: "Second", provider: .gmail)
            acc2.id = "acc2"
            try acc2.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc2").insert(db)
            try Folder(name: "Archived Mail", path: "Archived Mail", role: .archive, accountId: "acc2").insert(db)
        }
        let inbox2 = try await pool.read { db in
            try Folder.filter(Column("accountId") == "acc2" && Column("role") == FolderRole.inbox.rawValue).fetchOne(db)
        }
        let archive2 = try await pool.read { db in
            try Folder.filter(Column("accountId") == "acc2" && Column("role") == FolderRole.archive.rawValue).fetchOne(db)
        }
        #expect(inbox2 != nil); #expect(archive2 != nil)
        guard let inbox2, let archive2 else { return }

        let h1 = makeDurableHeader(folder: inbox, messageId: "m-xacct-1")
        let h2 = makeDurableHeader(folder: inbox2, messageId: "m-xacct-2")
        try await pool.writeWithoutTransaction { db in try h1.insert(db); try h2.insert(db) }

        await AccountManager.shared.performCoordinatedRoleMove(ids: [h1.id, h2.id], role: .archive, expectedIdentities: [:])

        let f1 = try await pool.read { db in try MessageHeader.fetchOne(db, key: h1.id) }
        let f2 = try await pool.read { db in try MessageHeader.fetchOne(db, key: h2.id) }
        #expect(f1?.folderPath == archive.path, "acc1's row must land in acc1's archive")
        #expect(f2?.folderPath == archive2.path, "acc2's row must land in acc2's OWN archive path, not acc1's")

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        let destByAccount = Dictionary(uniqueKeysWithValues: ops.map { ($0.accountId, $0.destinationPath) })
        #expect(destByAccount["acc1"] == archive.path)
        #expect(destByAccount["acc2"] == archive2.path, "acc2's op must carry acc2's destination, not acc1's")

        for id in [h1.id, h2.id] {
            #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded for \(id)")
            #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded for \(id)")
        }
    }

    // MARK: - (5) Mixed batch: one account missing its role folder entirely (round-8 note (a))

    @Test("mixed multi-account batch: acc2 has NO archive folder at all — acc1's message archives normally (ONE .move op), acc2's message is skipped entirely (zero ops, untouched), and neither the acted-on nor the skipped id strands an overlay/refcount entry")
    func mixedBatchAccountMissingRoleFolderSkipsCleanly() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        // acc2 has ONLY an inbox — no archive folder anywhere for this account.
        // performCoordinatedRoleMove's own "no role folder for account" skip
        // (mirrors archive()/delete()'s moveToRoleFolderPerAccount skip) must
        // drop h2 from `actionable` BEFORE any retainOverlayEntry call for it —
        // otherwise h2's retain would never be released (no queued closure
        // ever runs for an id filtered out before the retain loop).
        try await pool.writeWithoutTransaction { db in
            var acc2 = Account(emailAddress: "second@example.com", displayName: "Second", provider: .gmail)
            acc2.id = "acc2"
            try acc2.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc2").insert(db)
        }
        let inbox2 = try await pool.read { db in
            try Folder.filter(Column("accountId") == "acc2" && Column("role") == FolderRole.inbox.rawValue).fetchOne(db)
        }
        #expect(inbox2 != nil)
        guard let inbox2 else { return }

        let h1 = makeDurableHeader(folder: inbox, messageId: "m-missing-role-1")
        let h2 = makeDurableHeader(folder: inbox2, messageId: "m-missing-role-2")
        try await pool.writeWithoutTransaction { db in try h1.insert(db); try h2.insert(db) }

        await AccountManager.shared.performCoordinatedRoleMove(ids: [h1.id, h2.id], role: .archive, expectedIdentities: [:])

        let f1 = try await pool.read { db in try MessageHeader.fetchOne(db, key: h1.id) }
        #expect(f1?.folderId == archive.id, "acc1's row must still archive normally")
        #expect(f1?.folderPath == archive.path)

        let f2 = try await pool.read { db in try MessageHeader.fetchOne(db, key: h2.id) }
        #expect(f2?.folderId == inbox2.id, "acc2's row is untouched — still in acc2's inbox")
        #expect(f2?.folderPath == inbox2.path)

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1, "exactly one .move op — only acc1's actionable message")
        guard ops.count == 1 else { return }
        #expect(ops[0].accountId == "acc1")
        #expect(ops[0].type == .move)
        #expect(ops[0].destinationPath == archive.path)

        for id in [h1.id, h2.id] {
            #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded for \(id) — this must hold for BOTH the acted-on id (h1) and the skipped id (h2)")
            #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded for \(id)")
        }
    }

    // MARK: - (6) T4.V8 — honest `(admitted, pending, failed)` reporting
    //
    // The invariant, in both directions:
    //   * work that never reached the provider must NOT be reported as success;
    //   * work that WAS admitted and is merely pending must NOT be reported as
    //     failure (telling an agent a pending action failed invites it to retry
    //     and act twice).
    // That is why the receipt is a TRIPLE. Each test below therefore asserts all
    // THREE buckets, never just the one it is named for — a test that checked only
    // its own bucket would stay green if the other two were collapsed together.

    /// Adds a second, IMAP-backed account whose folder epochs the test controls.
    /// IMAP is the only provider family for which `admittedOrdinaryActionTargets`
    /// consults a UIDVALIDITY epoch at all.
    private func seedIMAPAccount(
        pool: DatabasePool,
        accountId: String,
        inboxEpoch: Int?
    ) throws -> (inbox: Folder, archive: Folder) {
        let inbox: Folder = {
            var f = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId)
            f.lastKnownUidValidity = inboxEpoch
            return f
        }()
        let archive: Folder = {
            var f = Folder(name: "Archive", path: "Archive", role: .archive, accountId: accountId)
            f.lastKnownUidValidity = inboxEpoch
            return f
        }()
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "imap-\(accountId)@example.com", displayName: "IMAP", provider: .imap)
            acc.id = accountId
            try acc.insert(db)
            try inbox.insert(db)
            try archive.insert(db)
        }
        return (inbox, archive)
    }

    /// An IMAP header whose provider address is a bare numeric UID (what
    /// `admittedOrdinaryActionTargets` requires) and whose observed epoch the
    /// test controls.
    private func makeIMAPHeader(folder: Folder, uid: String, observedEpoch: Int?) -> MessageHeader {
        var h = makeDurableHeader(folder: folder, messageId: uid)
        h.observedUidValidity = observedEpoch
        return h
    }

    @Test("T4.V8 three-way control: a coordinated archive that durably lands its PendingOperation reports the id as ADMITTED — and reports nothing as pending and nothing as failed")
    func admittedWorkIsReportedAdmittedAndNothingElse() async throws {
        let (pool, inbox, archive, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let header = makeDurableHeader(folder: inbox, messageId: "m-v8-admitted")
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        let admission = await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        #expect(admission.admittedIds == [id], "a landed archive must be reported as durably admitted")
        #expect(admission.pendingIds.isEmpty, "completed work must never be reported as pending")
        #expect(admission.failedIds.isEmpty, "completed work must never be reported as failed")

        // Non-vacuity: the durable successor really is there.
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1)
        guard ops.count == 1 else { return }
        #expect(ops[0].type == .move)
        #expect(ops[0].destinationPath == archive.path)
    }

    @Test("T4.V8: an IMAP message whose source folder has no known UIDVALIDITY epoch yet is reported PENDING — never admitted (zero PendingOperations were queued) and never failed (an unread epoch is an absence of evidence, not a provider verdict)")
    func unknownEpochIsPendingNeverAdmittedAndNeverFailed() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        // `lastKnownUidValidity == nil` — the T1.3 first-sync window.
        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: "acc-v8-unknown", inboxEpoch: nil)
        let header = makeIMAPHeader(folder: imapInbox, uid: "9001", observedEpoch: nil)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        let admission = await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        #expect(admission.pendingIds == [id], "an unknown folder epoch is retryable — it must land in the pending bucket")
        #expect(admission.admittedIds.isEmpty, "nothing reached the provider, so nothing may be reported as admitted")
        #expect(admission.failedIds.isEmpty, "an UNKNOWN epoch must never be reported as a terminal failure")

        // Non-vacuity in the durable direction: no op was queued and the row did
        // not move, so a caller reporting success here would be reporting a lie.
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "no PendingOperation may exist for a refused admission")
        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderPath == imapInbox.path, "the row must still be in its source folder")

        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded")
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded")
    }

    @Test("T4.V8: an IMAP message whose folder epoch PROVABLY moved is reported FAILED — a positive epoch mismatch is the one terminal exit, and it must not be softened into pending")
    func provenEpochTurnoverIsTerminalNotPending() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        // The server reported epoch 7 on its last SELECT; this row was observed
        // under epoch 5. That is a POSITIVE disagreement, not an unknown.
        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: "acc-v8-turnover", inboxEpoch: 7)
        let header = makeIMAPHeader(folder: imapInbox, uid: "9002", observedEpoch: 5)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }
        let id = header.id

        let admission = await AccountManager.shared.performCoordinatedRoleMove(ids: [id], role: .archive, expectedIdentities: [:])

        #expect(admission.failedIds == [id], "a proven epoch turnover is terminal — C3 fail-closed")
        #expect(admission.admittedIds.isEmpty, "a refused admission must never be reported as admitted")
        #expect(admission.pendingIds.isEmpty, "a PROVEN turnover is not an unknown — it must not sit in the pending bucket forever")

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "no PendingOperation may address a UID from an abandoned epoch")
    }

    @Test("T4.V8: an id with no row anywhere — durable or staged — is reported FAILED as proven absent, and never as admitted")
    func provenAbsentIdIsTerminalNeverAdmitted() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let ghostId = "acc1:INBOX:m-v8-ghost-\(UUID().uuidString)"

        let admission = await AccountManager.shared.performCoordinatedRoleMove(ids: [ghostId], role: .archive, expectedIdentities: [:])

        #expect(admission.failedIds == [ghostId], "a clean read that finds no row anywhere is proven absence")
        #expect(admission.admittedIds.isEmpty, "nothing reached the provider")
        #expect(admission.pendingIds.isEmpty)

        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty)
    }

    // MARK: - (7) T4.V8 — what the agent tools actually tell the model

    /// Auto-responding confirmation sink, so a tool's unbounded confirmation
    /// wait resolves inline. Mirrors `FSMToolDeliveryTests.MockUISink`; kept
    /// local so this suite does not depend on another suite's fixture.
    @MainActor
    private final class AutoConfirmSink: AgentUISink {
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            confirmation.onRespond(true)
        }
    }

    @Test("T4.V8: EmailArchiveTool reports success=false with archived_count 0 and a pending_ids list — and NO failed_ids — when the admission was refused by an unknown folder epoch")
    func archiveToolReportsPendingNotSuccessAndNotFailure() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: "acc-v8-tool-pending", inboxEpoch: nil)
        let header = makeIMAPHeader(folder: imapInbox, uid: "9101", observedEpoch: nil)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }

        let translator = MockChatIdTranslator()
        await translator.seed(11, realId: header.id)
        let tool = EmailArchiveTool(context: ToolContext(db: pool, translator: translator))
        let sink = AutoConfirmSink()
        let output = try await tool.execute(
            arguments: ["unique_ids": .array([.int(11)])],
            invocation: ToolInvocation(uiSink: sink, sessionKey: "t4v8-archive-pending"))

        #expect(output.contains("\"success\":false") || output.contains("\"success\": false"),
                "the tool must not claim success for work that never reached the provider — got: \(output)")
        #expect(output.contains("\"archived_count\":0") || output.contains("\"archived_count\": 0"),
                "archived_count must count DURABLY ADMITTED work only — got: \(output)")
        #expect(output.contains("pending_ids"), "a still-outstanding id must be surfaced as pending — got: \(output)")
        #expect(!output.contains("failed_ids"),
                "a pending id must NEVER be reported as failed — that is what makes an agent retry and act twice; got: \(output)")
    }

    @Test("T4.V8 three-way control: EmailArchiveTool still reports success=true with the full archived_count when every id is durably admitted")
    func archiveToolStillReportsSuccessWhenWorkCompletes() async throws {
        let (pool, inbox, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let header = makeDurableHeader(folder: inbox, messageId: "m-v8-tool-ok")
        try await pool.writeWithoutTransaction { db in try header.insert(db) }

        let translator = MockChatIdTranslator()
        await translator.seed(12, realId: header.id)
        let tool = EmailArchiveTool(context: ToolContext(db: pool, translator: translator))
        let sink = AutoConfirmSink()
        let output = try await tool.execute(
            arguments: ["unique_ids": .array([.int(12)])],
            invocation: ToolInvocation(uiSink: sink, sessionKey: "t4v8-archive-ok"))

        #expect(output.contains("\"success\":true") || output.contains("\"success\": true"),
                "genuinely completed work must still report success — got: \(output)")
        #expect(output.contains("\"archived_count\":1") || output.contains("\"archived_count\": 1"),
                "got: \(output)")
        #expect(!output.contains("pending_ids"), "got: \(output)")
        #expect(!output.contains("failed_ids"), "got: \(output)")
    }

    /// One request with emails of an ordinary account and of one whose mail service has a server for assistants.
    @Test("In a mixed request each card ends with its own words, the first before the second comes up, and both kinds are counted together",
          arguments: [AssistantMailAction.archive, .trash], [false, true])
    @MainActor
    func mixedRequestAccepted(action: AssistantMailAction, ordinaryIsGone: Bool) async throws {
        let (pool, inbox, archive, trash, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        try await pool.writeWithoutTransaction { db in
            var account = Account(emailAddress: "ann@example.com", displayName: "Ann", provider: .gmail)
            account.id = "acc-own-server"
            try account.insert(db)
        }
        let ownInbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc-own-server")
        let ordinary = makeDurableHeader(folder: inbox, messageId: "m-ordinary")
        let own = makeDurableHeader(folder: ownInbox, messageId: "m-own")
        try await pool.writeWithoutTransaction { db in
            try ownInbox.insert(db)
            try ordinary.insert(db)
            try own.insert(db)
        }
        let translator = MockChatIdTranslator()
        await translator.seed(21, realId: own.id)
        await translator.seed(22, realId: ordinary.id)
        let server = AssistantMailChangeTests.Server(), chat = AssistantMailChangeTests.Chat()
        let verb = action == .archive ? "archived" : "deleted"
        let done = "\(verb.capitalized) this email"
        let ordinaryWords = ordinaryIsGone
            ? ["Not \(verb)", "The email was not moved."] : [done, "\(verb.capitalized) 1 email."]
        func words(_ card: AgentToolRouter.ActionConfirmation) -> [String] {
            let shown = ActionConfirmationCard(confirmation: card)
            return [shown.headerText, shown.resultText]
        }
        var firstCardAtTheSecond: [String]?
        chat.onCard = { [unowned chat] card, _ in
            if card.question != nil {
                firstCardAtTheSecond = chat.cards.first.map(words)
            } else if ordinaryIsGone {
                // The email leaves while its card is up.
                _ = try? pool.write { db in try MessageHeader.deleteOne(db, key: ordinary.id) }
            }
            AssistantMailChangeTests.Chat.allow(card)
        }
        let context = ToolContext(db: pool, translator: translator, assistantMail: AssistantMailSupport(
            mail: { $0.id == "acc-own-server" ? server : nil }, askToSignIn: { _, _ in false }, isActive: { true },
            sync: { _ in }, undo: { _ in .failed }, readingPause: .zero))
        let arguments: [String: JSONValue] = ["unique_ids": .array([.int(21), .int(22)])]
        let invocation = ToolInvocation(uiSink: chat, sessionKey: "mixed-request")
        let output = action == .archive
            ? try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: invocation)
            : try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: invocation)
        await drainWriteQueue()

        #expect(chat.cards.map { $0.question != nil } == [false, true], "the ordinary emails' card comes first")
        #expect(chat.cards.map { $0.emails.map(\.numericId) } == [[22], [21]])
        #expect(firstCardAtTheSecond == ordinaryWords, "the first card's words when the second came up")
        #expect(chat.cards.first.map(words) == ordinaryWords)
        #expect(chat.cards.last.map { words($0)[0] } == done)
        #expect(server.answered == ["m-own"])
        let (rows, operations) = try await pool.read { db in
            (try MessageHeader.fetchAll(db), try PendingOperation.fetchAll(db))
        }
        let place = ordinaryIsGone ? nil : (action == .archive ? archive : trash).path
        #expect(rows.first { $0.messageId == "m-ordinary" }?.folderPath == place)
        #expect(rows.first { $0.messageId == "m-own" }?.folderPath == "INBOX", "its own sync moves it")
        #expect(operations.map(\.accountId) == (ordinaryIsGone ? [] : ["acc1"]))
        let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        #expect(result["success"] as? Bool == !ordinaryIsGone)
        #expect(result["\(verb)_count"] as? Int == (ordinaryIsGone ? 1 : 2))
        #expect(result["failed_ids"] as? [Int] == (ordinaryIsGone ? [22] : nil))
        if !ordinaryIsGone {
            #expect(result["\(verb)_subjects"] as? [String] == ["Subj m-ordinary", "Subj m-own"])
        }
    }

    @Test("T4.V8: EmailDeleteTool reports success=false with deleted_count 0 and a pending_ids list — and NO failed_ids — when the admission was refused by an unknown folder epoch")
    func deleteToolReportsPendingNotSuccessAndNotFailure() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: "acc-v8-tool-del", inboxEpoch: nil)
        // A trash-role folder must exist, so the refusal proven here is the
        // epoch one and not the "no role folder for this account" skip.
        try await pool.writeWithoutTransaction { db in
            try Folder(name: "Trash", path: "Trash", role: .trash, accountId: "acc-v8-tool-del").insert(db)
        }
        let header = makeIMAPHeader(folder: imapInbox, uid: "9102", observedEpoch: nil)
        try await pool.writeWithoutTransaction { db in try header.insert(db) }

        let translator = MockChatIdTranslator()
        await translator.seed(13, realId: header.id)
        let tool = EmailDeleteTool(context: ToolContext(db: pool, translator: translator))
        let sink = AutoConfirmSink()
        let output = try await tool.execute(
            arguments: ["unique_ids": .array([.int(13)])],
            invocation: ToolInvocation(uiSink: sink, sessionKey: "t4v8-delete-pending"))

        #expect(output.contains("\"success\":false") || output.contains("\"success\": false"),
                "the tool must not claim success for work that never reached the provider — got: \(output)")
        #expect(output.contains("\"deleted_count\":0") || output.contains("\"deleted_count\": 0"),
                "deleted_count must count DURABLY ADMITTED work only — got: \(output)")
        #expect(output.contains("pending_ids"), "got: \(output)")
        #expect(!output.contains("failed_ids"),
                "a pending id must NEVER be reported as failed; got: \(output)")
    }

    /// How the queue answers for the emails of one card, in the order of the card.
    struct CardCase: Sendable, CustomTestStringConvertible {
        /// `gone` leaves while the card is up.
        enum Email: Sendable { case moves, alreadyThere, gone, unknownEpoch }
        let emails: [Email]
        /// Without the action's own word, which stands for `%`.
        let heading: String
        let line: String
        var testDescription: String { emails.map { "\($0)" }.joined(separator: ", ") }
    }

    /// Read as the user reads it: the card's own heading and the line under it.
    @Test("The card for archiving or deleting says archived or deleted only for emails that are there now, and so does the answer to the assistant", arguments: [
        CardCase(emails: [.moves], heading: "%d this email", line: "%d 1 email."),
        CardCase(emails: [.alreadyThere], heading: "%d this email", line: "%d 1 email."),
        CardCase(emails: [.gone], heading: "Not %d", line: "The email was not moved."),
        CardCase(emails: [.unknownEpoch], heading: "% not confirmed",
                 line: "TabMail couldn't confirm that the email was moved."),
        CardCase(emails: [.moves, .alreadyThere], heading: "%d 2 emails", line: "%d 2 emails."),
        CardCase(emails: [.alreadyThere, .gone], heading: "%d 1 of 2 emails",
                 line: "1 of 2 emails was %d. 1 was not moved."),
        CardCase(emails: [.gone, .gone], heading: "Not %d", line: "The emails were not moved."),
        CardCase(emails: [.unknownEpoch, .unknownEpoch], heading: "% not confirmed",
                 line: "TabMail couldn't confirm that the emails were moved."),
        CardCase(emails: [.moves, .gone, .alreadyThere], heading: "%d 2 of 3 emails",
                 line: "2 of 3 emails were %d. 1 was not moved."),
        CardCase(emails: [.unknownEpoch, .moves, .unknownEpoch], heading: "%d 1 of 3 emails",
                 line: "1 of 3 emails was %d. 2 couldn't be confirmed."),
        CardCase(emails: [.gone, .unknownEpoch, .gone], heading: "% not confirmed",
                 line: "2 of 3 emails were not moved. 1 couldn't be confirmed."),
        CardCase(emails: [.moves, .gone, .unknownEpoch], heading: "%d 1 of 3 emails",
                 line: "1 of 3 emails was %d. 1 was not moved. 1 couldn't be confirmed."),
    ], [FolderRole.archive, .trash])
    @MainActor
    func cardSaysWhatWasMoved(_ card: CardCase, role: FolderRole) async throws {
        let (pool, inbox, archive, trash, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        let accountId = "acc-card"
        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: accountId, inboxEpoch: nil)
        try await pool.writeWithoutTransaction { db in
            try Folder(name: "Trash", path: "Trash", role: .trash, accountId: accountId).insert(db)
        }
        let translator = MockChatIdTranslator()
        var gone: [String] = []
        for (index, email) in card.emails.enumerated() {
            let header = switch email {
            case .moves, .gone: makeDurableHeader(folder: inbox, messageId: "m-card-\(index)")
            case .alreadyThere: makeDurableHeader(folder: role == .archive ? archive : trash, messageId: "m-card-\(index)")
            case .unknownEpoch: makeIMAPHeader(folder: imapInbox, uid: "\(9200 + index)", observedEpoch: nil)
            }
            try await pool.writeWithoutTransaction { db in try header.insert(db) }
            await translator.seed(index + 1, realId: header.id)
            if email == .gone { gone.append(header.id) }
        }
        let context = ToolContext(db: pool, translator: translator)
        let leaving = gone
        let sink = CardAnswerSink(accept: true) {
            _ = try? await pool.write { db in try MessageHeader.deleteAll(db, keys: leaving) }
        }
        let arguments: [String: JSONValue] = ["unique_ids": .array(card.emails.indices.map { .int($0 + 1) })]
        let output = role == .archive
            ? try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: sink.invocation)
            : try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: sink.invocation)
        await drainWriteQueue()

        #expect(sink.cards.count == 1)
        let shown = ActionConfirmationCard(confirmation: try #require(sink.cards.first))
        let verb = role == .archive ? "Archive" : "Delete"
        /// The word starts the text, or stands in it in small letters.
        func filled(_ text: String) -> String {
            let word = text.hasPrefix("%") ? verb : verb.lowercased()
            return text.replacingOccurrences(of: "%", with: word)
        }
        #expect(shown.headerText == filled(card.heading))
        #expect(shown.resultText == filled(card.line))
        let queued = try await pool.read { db in try PendingOperation.fetchAll(db).filter { $0.type == .move }.count }
        let expected = card.emails.filter { $0 == .moves }.count
        #expect(queued == expected, "the queue took exactly the emails that had to move")

        // The assistant is told the same.
        let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        func ids(_ kind: CardCase.Email) -> [Int]? {
            let found = card.emails.indices.filter { card.emails[$0] == kind }.map { $0 + 1 }
            return found.isEmpty ? nil : found
        }
        let isComplete = ids(.gone) == nil && ids(.unknownEpoch) == nil
        #expect(result["success"] as? Bool == isComplete)
        #expect(result["\(verb.lowercased())d_count"] as? Int == expected)
        #expect(result["already_there_ids"] as? [Int] == ids(.alreadyThere))
        #expect(result["failed_ids"] as? [Int] == ids(.gone))
        #expect(result["pending_ids"] as? [Int] == ids(.unknownEpoch))
        let place = role == .archive ? "archive" : "trash"
        let alreadyThere = ids(.alreadyThere).map { "\($0.count) email(s) were already in the \(place)" }
        #expect(result["already_there_message"] as? String == alreadyThere)
        let warning = ids(.gone).map { "\($0.count) email(s) could not be \(verb.lowercased())d" }
        #expect(result["warning"] as? String == warning)
    }

    /// The email's Undo waits for the first move to finish, and then takes the email back to the inbox.
    @Test("An email whose Undo still waits is not called archived or deleted, on the card or to the assistant",
          arguments: [FolderRole.archive, .trash], [false, true])
    @MainActor
    func waitingUndoIsNotAlreadyThere(role: FolderRole, newId: Bool) async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        let accountId = "acc-waiting-undo"
        let (inbox, archive) = try seedIMAPAccount(pool: pool, accountId: accountId, inboxEpoch: 41)
        let trash = Folder(name: "Trash", path: "Trash", role: .trash, accountId: accountId)
        let target = role == .archive ? archive : trash
        let original = makeIMAPHeader(folder: inbox, uid: "101", observedEpoch: 41)
        var move = PendingOperation(type: .move, messageIds: ["101"], accountId: accountId, folderPath: inbox.path,
                                    destinationPath: target.path, observedUidValidity: 41)
        move.status = PendingStatus.inFlight.rawValue
        move.everAttempted = true
        let underWay = move
        try await pool.write { db in
            try trash.insert(db)
            try original.insert(db)
            try MessageHeader.filter(Column("id") == original.id).updateAll(
                db, Column("folderId").set(to: target.id), Column("folderPath").set(to: target.path),
                Column("isInInbox").set(to: false), Column("observedUidValidity").set(to: nil as Int?))
            _ = try underWay.inserted(db)
        }
        let undone = await manager.undoMove(
            accountId: accountId, forwardDestinationPath: target.path, members: [UndoMember(header: original)])
        try #require(undone == [original.id])
        try #require(await manager.deferredMoveSuccessorCountForTesting() == 1)
        var shownId = original.id
        if newId {
            // The server's answer has given the row its new address; the Undo is still kept under the old one.
            let moved = makeIMAPHeader(folder: target, uid: "901", observedEpoch: 41)
            try await pool.write { db in
                _ = try MessageHeader.deleteOne(db, key: original.id)
                try moved.insert(db)
                MessageHeaderRekey.publishAddressHandoffsAfterCommit([HeaderRekeyRecord(
                    oldHeaderId: original.id, newHeaderId: moved.id, newProviderMessageId: "901",
                    newObservedUidValidity: 41)], in: db)
            }
            shownId = moved.id
        }

        let translator = MockChatIdTranslator()
        await translator.seed(1, realId: shownId)
        let context = ToolContext(db: pool, translator: translator)
        let sink = CardAnswerSink(accept: true)
        let arguments: [String: JSONValue] = ["unique_ids": .array([.int(1)])]
        let output = role == .archive
            ? try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: sink.invocation)
            : try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: sink.invocation)
        await drainWriteQueue()
        let stillWaits = await manager.deferredMoveSuccessorCountForTesting() == 1
        await manager.clearDeferredMoveSuccessorsForTesting()
        MessageHeaderRekey.clearAddressHandoffsForTesting()

        #expect(stillWaits, "setup: the Undo no longer waits")
        let shown = ActionConfirmationCard(confirmation: try #require(sink.cards.first))
        #expect(shown.headerText == (role == .archive ? "Not archived" : "Not deleted"))
        #expect(shown.resultText == "The email was not moved.")
        let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        #expect(result["success"] as? Bool == false)
        #expect(result["already_there_ids"] == nil)
        #expect(result["failed_ids"] as? [Int] == [1])
    }

    // MARK: - (8) C3 — the captured identity must survive the confirmation wait
    //
    // **The invariant these tests pin, as a system property:** *no archive/delete
    // ever moves a message whose identity differs from the one the user was shown
    // on the confirmation card, and the caller is told so.*
    //
    // WHY THE EXISTING FRESH RE-RESOLVE IS NOT THAT PROPERTY. Re-resolving inside
    // the queued closure answers "what is at this ADDRESS now" — and on IMAP the
    // address is a per-folder UID a UIDVALIDITY turnover reassigns. So the very
    // mechanism that fixes the Trace-A staleness bug (test 2 in this suite) hands
    // the write a DIFFERENT physical message when the folder turned over during
    // the unbounded confirmation wait, and every downstream address and epoch check
    // then correctly authenticates it — because it IS the row that was resolved.
    // The impostor's `observedUidValidity` is the FRESH epoch, so the epoch guard
    // passes too. Each fixture below sets it to the folder's live epoch precisely
    // so the archive WOULD be admitted without the content witness; a test that
    // let the impostor fail the epoch check instead would prove nothing.

    /// An IMAP header at a bare numeric UID carrying a content witness.
    private func makeWitnessedIMAPHeader(
        folder: Folder, uid: String, rfc: String?, observedEpoch: Int?
    ) -> MessageHeader {
        var h = makeIMAPHeader(folder: folder, uid: uid, observedEpoch: observedEpoch)
        h.rfc822MessageId = rfc
        return h
    }

    // MARK: - tabmail-ios #538: the address-epoch witness through the coordinator

    /// Moves the folder to `epoch` and re-seats `uid` with a different
    /// witness-less message proven under it, as the reset reaction's resync does.
    private func reseatUnderNewEpoch(
        pool: DatabasePool, folder: Folder, captured: MessageHeader, uid: String, epoch: Int
    ) async throws {
        let impostor = {
            var h = makeWitnessedIMAPHeader(folder: folder, uid: uid, rfc: nil, observedEpoch: epoch)
            h.subject = "impostor \(uid)"
            return h
        }()
        try await pool.writeWithoutTransaction { db in
            try db.execute(
                sql: "UPDATE folder SET lastKnownUidValidity = ? WHERE id = ?",
                arguments: [epoch, folder.id])
            try captured.delete(db)
            try impostor.insert(db)
        }
    }

    @Test("""
    #538 pass 1: a message with NO Message-ID re-seated under a new UIDVALIDITY while the \
    confirmation is up is identity-refused — nothing moves, nothing queues, no overlay left
    """)
    func witnessLessReseatUnderANewEpochIsRefusedAtPreResolve() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: "acc-538-prereso", inboxEpoch: 41)
        let captured = makeWitnessedIMAPHeader(folder: imapInbox, uid: "7101", rfc: nil, observedEpoch: 41)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let id = captured.id
        let expected = ExpectedMessageIdentity.map([captured])
        #expect(expected[id] != nil, "the epoch must be the witness, or the test is vacuous")

        try await reseatUnderNewEpoch(pool: pool, folder: imapInbox, captured: captured, uid: "7101", epoch: 42)

        let admission = await AccountManager.shared.performCoordinatedRoleMove(
            ids: [id], role: .archive, expectedIdentities: expected)

        #expect(admission.identityRefusedIds == [id])
        #expect(admission.failedIds == [id])
        #expect(admission.admittedIds.isEmpty)
        #expect(admission.pendingIds.isEmpty)
        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderPath == imapInbox.path, "the impostor must not be archived")
        #expect(final?.subject == "impostor 7101", "non-vacuity: the impostor is the row at that address")
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty)
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil)
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil)
    }

    @Test("""
    #538 pass 2: a message with NO Message-ID re-seated under a new UIDVALIDITY after the \
    pre-resolve and before the queued write is identity-refused at the write
    """)
    func witnessLessReseatUnderANewEpochIsRefusedInsideTheQueuedClosure() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(pool: pool, accountId: "acc-538-inflight", inboxEpoch: 43)
        let captured = makeWitnessedIMAPHeader(folder: imapInbox, uid: "7102", rfc: nil, observedEpoch: 43)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let id = captured.id
        let expected = ExpectedMessageIdentity.map([captured])

        let gate = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            for await _ in gate.stream { break }
        }
        let call = Task {
            await AccountManager.shared.performCoordinatedRoleMove(
                ids: [id], role: .archive, expectedIdentities: expected)
        }
        var admittedByPassOne = false
        for _ in 0..<400 {
            if AccountManager.shared.snapshotOverlay()[id] != nil { admittedByPassOne = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(admittedByPassOne, "pass 1 must have admitted the id, or this exercises the wrong window")

        try await reseatUnderNewEpoch(pool: pool, folder: imapInbox, captured: captured, uid: "7102", epoch: 44)

        gate.continuation.finish()
        let admission = await call.value
        await drainWriteQueue()

        #expect(admission.identityRefusedIds == [id])
        #expect(admission.admittedIds.isEmpty)
        #expect(admission.pendingIds.isEmpty)
        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderPath == imapInbox.path)
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty)
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil)
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil)
    }

    @Test("#538 non-vacuity: a message with NO Message-ID whose epoch is unchanged still archives")
    func witnessLessMessageWithItsOwnEpochStillArchives() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, imapArchive) = try seedIMAPAccount(pool: pool, accountId: "acc-538-same", inboxEpoch: 45)
        let captured = makeWitnessedIMAPHeader(folder: imapInbox, uid: "7103", rfc: nil, observedEpoch: 45)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let id = captured.id

        let admission = await AccountManager.shared.performCoordinatedRoleMove(
            ids: [id], role: .archive, expectedIdentities: ExpectedMessageIdentity.map([captured]))
        await drainWriteQueue()

        #expect(admission.admittedIds == [id])
        #expect(admission.identityRefusedIds.isEmpty)
        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderId == imapArchive.id)
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1)
    }

    @Test("""
    C3 pass 1 (pre-resolve): a UIDVALIDITY turnover re-seats the captured address onto a \
    DIFFERENT message while the confirmation card is up — the coordinated archive moves \
    nothing, queues no PendingOperation, and reports the id as FAILED and identity-refused, \
    never as admitted and never as pending
    """)
    func reseatedAddressIsRefusedAtPreResolve() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, imapArchive) = try seedIMAPAccount(
            pool: pool, accountId: "acc-c3-prereso", inboxEpoch: 31)
        let captured = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7001", rfc: "<captured@example.com>", observedEpoch: 31)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let id = captured.id

        // What the tool holds after rendering the confirmation card.
        let expected = ExpectedMessageIdentity.map([captured])
        #expect(expected[id] != nil, "fixture must actually carry a witness, or the test is vacuous")

        // The turnover: the folder is purged and resynced, and UID 7001 now belongs
        // to a different email. Same composite address, same primary key, and a
        // FRESH epoch — so every address and epoch guard downstream still passes.
        let impostor = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7001", rfc: "<impostor@example.com>", observedEpoch: 31)
        #expect(impostor.id == id, "fixture must re-seat the SAME address")
        try await pool.writeWithoutTransaction { db in
            try captured.delete(db)
            try impostor.insert(db)
        }

        let admission = await AccountManager.shared.performCoordinatedRoleMove(
            ids: [id], role: .archive, expectedIdentities: expected)

        #expect(admission.failedIds == [id], "a proven identity change is terminal — retrying the same id can never differ")
        #expect(admission.identityRefusedIds == [id], "the refusal must be distinguishable from an ordinary failure")
        #expect(admission.admittedIds.isEmpty, "nothing may be reported as admitted")
        #expect(admission.pendingIds.isEmpty, "a PROVEN identity change is not an unknown — it must not sit pending forever")

        // The system end state, which is what actually matters.
        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderPath == imapInbox.path, "the message the user never confirmed was moved out of its folder")
        #expect(final?.rfc822MessageId == "<impostor@example.com>", "non-vacuity: the impostor really is the row at that address")
        #expect(final?.folderId != imapArchive.id)
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "a refused archive must queue no durable operation at all")

        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded")
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded")
    }

    @Test("""
    C3 pass 2 (execution): the re-seat lands AFTER the pre-resolve and BEFORE the queued \
    closure's own resolve — the archive still moves nothing and still reports the id as \
    identity-refused, because the identity is re-checked at the moment of the write
    """)
    func reseatedAddressIsRefusedInsideTheQueuedClosure() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(
            pool: pool, accountId: "acc-c3-inflight", inboxEpoch: 33)
        let captured = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7002", rfc: "<captured-inflight@example.com>", observedEpoch: 33)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let id = captured.id
        let expected = ExpectedMessageIdentity.map([captured])

        // Hold the FIFO write queue so the coordinated closure cannot run until
        // this test says so — that is the window pass 2 exists for. Safe to block
        // a process-wide queue here because `.processGlobalState` excludes every
        // other suite that touches `AccountManager.shared`.
        let gate = AsyncStream<Void>.makeStream()
        await AccountManager.shared.enqueueWrite {
            for await _ in gate.stream { break }
        }

        let call = Task {
            await AccountManager.shared.performCoordinatedRoleMove(
                ids: [id], role: .archive, expectedIdentities: expected)
        }

        // Wait for the PRE-RESOLVE to have finished and passed: `registerMutation`
        // runs after it and before `enqueueWrite`, so the overlay entry appearing
        // is the observable "pass 1 admitted this id" edge.
        var admittedByPassOne = false
        for _ in 0..<400 {
            if AccountManager.shared.snapshotOverlay()[id] != nil { admittedByPassOne = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(admittedByPassOne, """
            pass 1 never admitted the id, so this test would pass for the wrong reason — \
            it must exercise the window AFTER a successful pre-resolve.
            """)

        // NOW the turnover, strictly between the two resolves.
        let impostor = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7002", rfc: "<impostor-inflight@example.com>", observedEpoch: 33)
        try await pool.writeWithoutTransaction { db in
            try captured.delete(db)
            try impostor.insert(db)
        }

        gate.continuation.finish()
        let admission = await call.value
        await drainWriteQueue()

        #expect(admission.identityRefusedIds == [id], "the execution-time re-check must refuse the impostor")
        #expect(admission.failedIds == [id], "an identity refusal is terminal")
        #expect(admission.admittedIds.isEmpty, "nothing may be reported as admitted")
        #expect(admission.pendingIds.isEmpty, """
            the id was reported as still-outstanding. `set` is monotone by rank and \
            `retainedForRetry` OUTRANKS `terminalStale`, so folding an identity refusal into \
            the generic dropped-by-fresh-resolve bucket silently promotes a proven \
            wrong-message refusal into "keep waiting".
            """)

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderPath == imapInbox.path, "the impostor was moved by an archive that never named it")
        #expect(final?.rfc822MessageId == "<impostor-inflight@example.com>")
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "a refused archive must queue no durable operation at all")

        #expect(AccountManager.shared.overlayOpRefCountForTesting()[id] == nil, "refcount stranded by the refusal path")
        #expect(AccountManager.shared.snapshotOverlay()[id] == nil, "overlay entry stranded by the refusal path")
    }

    @Test("""
    NON-VACUITY: an UNCHANGED witnessed message still archives normally through the same \
    call — one .move PendingOperation, reported ADMITTED, nothing identity-refused
    """)
    func witnessedMessageThatDidNotChangeStillArchives() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, imapArchive) = try seedIMAPAccount(
            pool: pool, accountId: "acc-c3-control", inboxEpoch: 35)
        let captured = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7003", rfc: "<unchanged@example.com>", observedEpoch: 35)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let id = captured.id

        let admission = await AccountManager.shared.performCoordinatedRoleMove(
            ids: [id], role: .archive, expectedIdentities: ExpectedMessageIdentity.map([captured]))

        #expect(admission.admittedIds == [id], "a witness that still agrees must never cost the user the action")
        #expect(admission.identityRefusedIds.isEmpty)
        #expect(admission.failedIds.isEmpty)
        #expect(admission.pendingIds.isEmpty)

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        #expect(final?.folderId == imapArchive.id, "the archive must actually land")
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1)
        guard ops.count == 1 else { return }
        #expect(ops[0].type == .move)
        #expect(ops[0].destinationPath == imapArchive.path)
    }

    /// A confirmation sink that models the real hazard: the user leaves the card on
    /// screen while the mailbox turns over underneath it. The re-seat happens
    /// strictly between the tool's own header capture and its coordinated call.
    @MainActor
    private final class ReseatingConfirmSink: AgentUISink {
        let pool: DatabasePool
        let remove: MessageHeader
        let insert: MessageHeader
        nonisolated init(pool: DatabasePool, remove: MessageHeader, insert: MessageHeader) {
            self.pool = pool
            self.remove = remove
            self.insert = insert
        }
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            try? pool.writeWithoutTransaction { db in
                try remove.delete(db)
                try insert.insert(db)
            }
            confirmation.onRespond(true)
        }
    }

    @Test("""
    C3 end to end: EmailArchiveTool whose message is re-seated DURING the confirmation wait \
    archives nothing, and tells the agent the identity changed rather than reporting a bare \
    failure it would retry under the same id
    """)
    func archiveToolRefusesAndReportsAnIdentityChange() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(
            pool: pool, accountId: "acc-c3-tool", inboxEpoch: 37)
        let captured = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7004", rfc: "<card@example.com>", observedEpoch: 37)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let impostor = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7004", rfc: "<not-the-card@example.com>", observedEpoch: 37)

        let translator = MockChatIdTranslator()
        await translator.seed(21, realId: captured.id)
        let tool = EmailArchiveTool(context: ToolContext(db: pool, translator: translator))
        let sink = ReseatingConfirmSink(pool: pool, remove: captured, insert: impostor)
        let output = try await tool.execute(
            arguments: ["unique_ids": .array([.int(21)])],
            invocation: ToolInvocation(uiSink: sink, sessionKey: "c3-archive-reseat"))

        #expect(output.contains("\"success\":false") || output.contains("\"success\": false"),
                "the tool must not claim success for an archive that never happened — got: \(output)")
        #expect(output.contains("\"archived_count\":0") || output.contains("\"archived_count\": 0"),
                "got: \(output)")
        #expect(output.contains("identity_changed_ids"), """
            the refusal was not surfaced as an identity change, so the agent will retry the \
            same unique_id — which fails identically forever. got: \(output)
            """)
        #expect(output.contains("21"), "the refused agent-facing id must be named — got: \(output)")

        // The end state is the assertion that cannot be faked by a message string.
        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: captured.id) }
        #expect(final?.folderPath == imapInbox.path, "the impostor was archived")
        #expect(final?.rfc822MessageId == "<not-the-card@example.com>", "non-vacuity: the sink really did re-seat the address")
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "no durable operation may exist for a refused archive")
    }

    @Test("""
    C3 end to end: EmailDeleteTool whose message is re-seated DURING the confirmation wait \
    moves nothing to Trash and reports the identity change — a misattributed delete is still \
    a wrong-message mutation even though TabMail's delete is only a move to Trash
    """)
    func deleteToolRefusesAndReportsAnIdentityChange() async throws {
        let (pool, _, _, _, dir, previous) = try makeTestDB()
        defer { restoreTestDB(pool: pool, previous: previous, dir: dir); clearOverlay() }
        clearOverlay()

        let (imapInbox, _) = try seedIMAPAccount(
            pool: pool, accountId: "acc-c3-tool-del", inboxEpoch: 39)
        try await pool.writeWithoutTransaction { db in
            var trash = Folder(name: "Trash", path: "Trash", role: .trash, accountId: "acc-c3-tool-del")
            trash.lastKnownUidValidity = 39
            try trash.insert(db)
        }
        let captured = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7005", rfc: "<card-del@example.com>", observedEpoch: 39)
        try await pool.writeWithoutTransaction { db in try captured.insert(db) }
        let impostor = makeWitnessedIMAPHeader(
            folder: imapInbox, uid: "7005", rfc: "<not-the-card-del@example.com>", observedEpoch: 39)

        let translator = MockChatIdTranslator()
        await translator.seed(22, realId: captured.id)
        let tool = EmailDeleteTool(context: ToolContext(db: pool, translator: translator))
        let sink = ReseatingConfirmSink(pool: pool, remove: captured, insert: impostor)
        let output = try await tool.execute(
            arguments: ["unique_ids": .array([.int(22)])],
            invocation: ToolInvocation(uiSink: sink, sessionKey: "c3-delete-reseat"))

        #expect(output.contains("\"success\":false") || output.contains("\"success\": false"), "got: \(output)")
        #expect(output.contains("\"deleted_count\":0") || output.contains("\"deleted_count\": 0"), "got: \(output)")
        #expect(output.contains("identity_changed_ids"), "got: \(output)")

        let final = try await pool.read { db in try MessageHeader.fetchOne(db, key: captured.id) }
        #expect(final?.folderPath == imapInbox.path, "the impostor was moved to Trash")
        #expect(final?.rfc822MessageId == "<not-the-card-del@example.com>")
        let ops = try await pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.isEmpty, "no durable operation may exist for a refused delete")
    }
}
