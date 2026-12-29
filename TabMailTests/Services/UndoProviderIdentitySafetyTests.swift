/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

private actor UndoWriteGate {
    private var didEnter = false
    private var didOpen = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiter: CheckedContinuation<Void, Never>?

    func hold() async {
        didEnter = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !didOpen else { return }
        await withCheckedContinuation { continuation in
            openWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        guard !didEnter else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func open() {
        didOpen = true
        openWaiter?.resume()
        openWaiter = nil
    }
}

/// Which email an Undo names, against the email whose move waits behind an
/// in-flight opposite move at the same address. File scope: a `@Test`
/// argument list cannot name a member of the suite it is attached to.
enum DeferredUndoWitness: String, CaseIterable, Sendable {
    /// The Undo was recorded for a different email that once held this
    /// address: the waiting move is another email's newer intention.
    case otherEmail
    /// The Undo names the same email: its own waiting move is cancelled.
    case sameEmail
    /// The Undo's email has no usable Message-ID: the address check alone
    /// decides, as before.
    case noWitness
    /// The waiting email has no Message-ID while the Undo names one: nothing
    /// shows the waiting move is the Undo's email, so it is not cancelled.
    case waitingEmailHasNoId

    /// The Message-ID of the waiting email in both tests below.
    static let waitingRfc = "waiting@example.com"

    var waitingRowRfc: String? {
        self == .waitingEmailHasNoId ? nil : Self.waitingRfc
    }

    var undoRfc: String? {
        switch self {
        case .otherEmail, .waitingEmailHasNoId: return "earlier@example.com"
        case .sameEmail: return Self.waitingRfc
        case .noWitness: return nil
        }
    }

    /// Whether the Undo cancels the waiting move.
    var cancels: Bool { self == .sameEmail || self == .noWitness }
}

// A3.4: `queuedInverseDiagnosticCorrelatesWithTheInsertedRow` below redirects
// `AppLogStore.fileURLOverride` and forces
// `DebugModeManager.loggingEnabledOverrideForTesting` — process-global seams
// (mirrors `AccountManagerQueueDrainTests`/`AppLogStoreTests`) — so the suite
// now also carries `.serialized` alongside the pre-existing `.processGlobalState`.
@Suite("Undo provider identity safety", .serialized, .processGlobalState)
struct UndoProviderIdentitySafetyTests {
    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
    }

    @MainActor
    private func install(provider: AccountProvider, accountId: String = "undo-provider") throws -> Fixture {
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("undo.sqlite").path,
            configuration: configuration
        )
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let old = current
            current = appDatabase
            return old
        }
        try pool.write { db in
            var account = Account(
                emailAddress: "undo@example.com",
                displayName: "Undo",
                provider: provider
            )
            account.id = accountId
            try account.insert(db)
            var inbox = Folder(name: "Inbox", path: "INBOX", role: .inbox, accountId: accountId)
            inbox.lastKnownUidValidity = 41
            try inbox.insert(db)
            var archive = Folder(name: "Archive", path: "Archive", role: .archive, accountId: accountId)
            archive.lastKnownUidValidity = 52
            try archive.insert(db)
            var other = Folder(name: "Other", path: "Other", role: .custom, accountId: accountId)
            other.lastKnownUidValidity = 63
            try other.insert(db)
            var trash = Folder(name: "Trash", path: "Trash", role: .trash, accountId: accountId)
            trash.lastKnownUidValidity = 74
            try trash.insert(db)
        }
        return Fixture(pool: pool, directory: directory, previous: previous, accountId: accountId)
    }

    @MainActor
    private func uninstall(_ fixture: Fixture) {
        UndoService.shared.dismissUndoFailure()
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        // See `UndoDestructiveActionTests.uninstall` for the full reasoning.
        // Short version: the old comment named a real hazard (unlinking
        // SQLite/WAL under an open descriptor) and discharged it by leaking —
        // six fresh UUID directories per run of this suite, collected by
        // nothing. The registry closes before it unlinks, which is the ordering
        // the comment was reaching for.
        InstalledTestDatabaseLifetime.finish(
            previous: fixture.previous,
            pool: fixture.pool,
            directory: fixture.directory)
    }

    private func sourceHeader(
        _ fixture: Fixture,
        providerId: String,
        rfc: String? = nil,
        sourcePath: String = "INBOX",
        sourceEpoch: Int? = 41,
        actionTag: ActionTag? = .reply
    ) -> MessageHeader {
        var header = MessageHeader(
            messageId: providerId,
            subject: "Undo \(providerId)",
            from: "Sender",
            fromAddress: "sender@example.com",
            to: "undo@example.com",
            date: Date(),
            snippet: "body",
            folderId: "\(fixture.accountId):\(sourcePath)",
            accountId: fixture.accountId,
            folderPath: sourcePath,
            isInInbox: sourcePath == "INBOX"
        )
        header.rfc822MessageId = rfc
        header.observedUidValidity = sourceEpoch
        header.actionTag = actionTag
        return header
    }

    private func installOptimisticallyMoved(
        _ original: MessageHeader,
        destinationPath: String = "Archive",
        destinationEpoch: Int? = nil,
        pool: DatabasePool
    ) throws {
        try pool.write { db in
            try original.insert(db)
            try MessageHeader.filter(Column("id") == original.id).updateAll(
                db,
                Column("folderId").set(to: "\(original.accountId):\(destinationPath)"),
                Column("folderPath").set(to: destinationPath),
                Column("isInInbox").set(to: false),
                Column("observedUidValidity").set(to: destinationEpoch),
                Column("actionTag").set(to: nil as String?),
                Column("tagSortOrder").set(to: 99)
            )
        }
    }

    @MainActor
    private func insertInFlightMove(
        _ fixture: Fixture,
        messageIds: [String],
        from sourcePath: String,
        to destinationPath: String,
        epoch: Int
    ) async throws -> PendingOperation {
        var operation = PendingOperation(
            type: .move,
            messageIds: messageIds,
            accountId: fixture.accountId,
            folderPath: sourcePath,
            destinationPath: destinationPath,
            observedUidValidity: epoch)
        operation.status = PendingStatus.inFlight.rawValue
        operation.everAttempted = true
        let toInsert = operation
        // `inserted` returns the copy the write allocated a `queuePosition` for,
        // so the value handed back matches the durable row.
        return try await fixture.pool.write { db in try toInsert.inserted(db) }
    }

    @MainActor
    private func finishMove(
        _ fixture: Fixture,
        operation: PendingOperation,
        sourceId: String,
        destinationId: String,
        destinationEpoch: UInt32
    ) async throws -> MoveFinishResult {
        try await fixture.pool.write { db in
            let result = try MessageHeaderRekey.finishMove(
                operation,
                destinations: [ProvenDestinationAddress(
                    sourceProviderId: sourceId,
                    destinationProviderId: destinationId,
                    destinationUidValidity: destinationEpoch)],
                addressChangesOnMove: true,
                // Every fixture in this suite is IMAP (numeric UIDs, a positive
                // `destinationEpoch`), which is the folder-qualified address space.
                accountScopedIds: false,
                copiedNothing: false, db: db)
            _ = try PendingOperation.deleteOne(db, key: operation.id)
            MessageHeaderRekey.publishAddressHandoffsAfterCommit(
                result.applied, in: db)
            return result
        }
    }

    @Test("Undo is immediate while an IMAP move is in flight and waits only for its destination UID")
    @MainActor
    func inFlightImapUndoIsImmediateAndUidSafe() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        _ = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)

        let manager = AccountManager.shared
        manager.retainOverlayEntry(id: original.id)
        manager.registerMutation(
            id: original.id,
            mutation: .init(
                folderId: original.folderId,
                folderPath: original.folderPath,
                isInInbox: true,
                actionTag: .some(original.actionTag)))
        let restored = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        manager.releaseOverlayEntry(id: original.id)

        #expect(restored == [original.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)
        #expect(manager.snapshotOverlay()[original.id]?.folderPath == "INBOX")
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Archive", "the durable row remains eligible for the forward COPYUID re-key")
        #expect(state.0?.observedUidValidity == nil)
        #expect(state.1.count == 1)
        #expect(state.1.first?.status == PendingStatus.inFlight.rawValue)

        await manager.clearDeferredMoveSuccessorsForTesting()
    }

    @Test("COPYUID turns a deferred Undo into one ordinary inverse with the proven destination address")
    @MainActor
    func copyUidMaterializesDeferredInverse() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        let restored = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        #expect(restored == [original.id])

        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101",
            destinationId: "901", destinationEpoch: 52)
        await AccountManager.shared.materializeDeferredMoveSuccessors(
            after: forward, result: result)
        await AccountManager.shared.awaitWriteQueueDrain()

        let newHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "Archive", messageId: "901")
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: newHeaderId), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "INBOX", "Undo stays optimistic after the forward re-key")
        #expect(UndoService.shared.undoFailureMessage == nil, "the Undo took")
        #expect(state.0?.observedUidValidity == nil, "destination UID must not be paired with the INBOX epoch")
        #expect(state.1.count == 1)
        guard state.1.count == 1 else { return }
        #expect(state.1[0].messageIds == ["901"])
        #expect(state.1[0].folderPath == "Archive")
        #expect(state.1[0].destinationPath == "INBOX")
        #expect(state.1[0].observedUidValidity == 52)
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[original.id] == nil)
    }

    @Test("A deferred Undo materialized from a task carrying an older gesture's reset stamp is still queued")
    @MainActor
    func deferredInverseIgnoresAnInheritedResetStamp() async throws {
        let fixture = try install(provider: .imap, accountId: "undo-reset-stamp")
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        // The task that runs the drain was started by a gesture taken before
        // Archive's id reset; the Undo and the forward's COPYUID come after it.
        let unrelatedOldStamp = FolderResetGeneration.current()
        FolderResetGeneration.recordReset(
            folderId: MessageIdentity.folderId(accountId: fixture.accountId, folderPath: "Archive"))
        let restored = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        #expect(restored == [original.id])

        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101",
            destinationId: "901", destinationEpoch: 52)
        await FolderResetGeneration.$gestureStamp.withValue(unrelatedOldStamp) {
            await AccountManager.shared.materializeDeferredMoveSuccessors(
                after: forward, result: result)
        }
        await AccountManager.shared.awaitWriteQueueDrain()

        let ops = try await fixture.pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1, "the newer Undo was dropped under an unrelated older stamp")
        guard ops.count == 1 else { return }
        #expect(ops[0].messageIds == ["901"])
        #expect(ops[0].destinationPath == "INBOX")
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
    }

    @Test("A deferred Undo never moves a different email an id reset re-seated at the proven destination")
    @MainActor
    func deferredInverseNeverMovesAReseatedDestination() async throws {
        let fixture = try install(provider: .imap, accountId: "undo-reset-reseat")
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        let restored = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        #expect(restored == [original.id])
        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101",
            destinationId: "901", destinationEpoch: 52)

        // Before materialization, Archive's id reset completes and its resync
        // seats a different email at UID 901 under the new epoch.
        let newHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "Archive", messageId: "901")
        FolderResetGeneration.recordReset(
            folderId: MessageIdentity.folderId(accountId: fixture.accountId, folderPath: "Archive"))
        try await fixture.pool.write { db in
            _ = try MessageHeader.deleteOne(db, key: newHeaderId)
            var folder = try #require(try Folder.fetchOne(
                db, key: MessageIdentity.folderId(accountId: fixture.accountId, folderPath: "Archive")))
            folder.lastKnownUidValidity = 53
            try folder.update(db)
            var replacement = MessageHeader(
                messageId: "901", subject: "replacement", from: "Other",
                fromAddress: "other@example.com", to: "recipient@example.com",
                date: Date(), snippet: "replacement",
                folderId: folder.id, accountId: fixture.accountId, folderPath: "Archive",
                isInInbox: false)
            replacement.rfc822MessageId = "<replacement@example.com>"
            replacement.headerComplete = true
            replacement.observedUidValidity = 53
            try replacement.insert(db)
        }

        await AccountManager.shared.materializeDeferredMoveSuccessors(after: forward, result: result)
        await AccountManager.shared.awaitWriteQueueDrain()

        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: newHeaderId), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Archive", "the Undo moved the replacement re-seated at the proven destination")
        #expect(state.1.isEmpty, "an inverse was queued for the replacement: \(state.1.map(\.messageIds))")
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
    }

    /// What the user did after an archive that is still on the wire, and whether
    /// its loss is told as an Undo that did not take (#521).
    enum WaitingGesture: String, CaseIterable, Sendable {
        /// Undo, then nothing else.
        case undo
        /// Undo, then a move to Trash: the newest wish is Trash, not the Undo.
        case undoThenTrash
        /// A plain move back to the inbox: no Undo was shown as taking.
        case moveBack
    }

    @Test("An Undo that waited behind its move and then could not run is told to the user; another waiting move is not",
          arguments: WaitingGesture.allCases)
    @MainActor
    func lostWaitingUndoIsTold(_ gesture: WaitingGesture) async throws {
        let fixture = try install(provider: .imap, accountId: "undo-lost-\(gesture.rawValue)")
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()
        UndoService.shared.dismissUndoFailure()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        let stored = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: original.id) }
        let row = try #require(stored)
        if gesture == .moveBack {
            await manager.move([row], to: "INBOX")
        } else {
            _ = await manager.undoMove(
                accountId: fixture.accountId, forwardDestinationPath: "Archive",
                members: [UndoMember(header: original)])
        }
        if gesture == .undoThenTrash { await manager.move([row], to: "Trash") }
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1, "setup: one move waits behind the archive")
        #expect(UndoService.shared.undoFailureMessage == nil, "nothing is lost yet")

        // The server finished the archive but did not name the new address.
        await manager.materializeDeferredMoveSuccessors(after: forward, result: .empty)
        await manager.awaitWriteQueueDrain()

        #expect(await manager.deferredMoveSuccessorCountForTesting() == 0)
        #expect(UndoService.shared.undoFailureMessage == (gesture == .undo ? "1 email was not moved back." : nil))
    }

    @Test("Two emails whose waiting Undo could not run are both counted in the notice")
    @MainActor
    func lostWaitingUndoCountsEveryEmail() async throws {
        let fixture = try install(provider: .imap, accountId: "undo-lost-two")
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()
        UndoService.shared.dismissUndoFailure()

        let originals = ["101", "102"].map { sourceHeader(fixture, providerId: $0, rfc: "move-\($0)@example.com") }
        for original in originals { try installOptimisticallyMoved(original, pool: fixture.pool) }
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101", "102"], from: "INBOX", to: "Archive", epoch: 41)
        _ = await manager.undoMove(
            accountId: fixture.accountId, forwardDestinationPath: "Archive",
            members: originals.map { UndoMember(header: $0) })
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 2, "setup: both wait behind the archive")

        await manager.materializeDeferredMoveSuccessors(after: forward, result: .empty)
        await manager.awaitWriteQueueDrain()

        #expect(UndoService.shared.undoFailureMessage == "2 emails were not moved back.")
    }

    /// Why the move back is refused once the archive has finished.
    enum AdmissionRefusal: String, CaseIterable, Sendable {
        /// Archive was renumbered: UID 901 of the old numbering is no address any more.
        case renumbered
        /// Archive's numbering is not known yet, so no address in it is proven. The
        /// refusal reads "still outstanding", but no one retries it.
        case numberingUnknown
    }

    @Test("An Undo that waited behind its move and is then refused when it is queued is told to the user",
          arguments: AdmissionRefusal.allCases)
    @MainActor
    func waitingUndoRefusedAtAdmissionIsTold(_ refusal: AdmissionRefusal) async throws {
        let fixture = try install(provider: .imap, accountId: "undo-lost-admission-\(refusal.rawValue)")
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()
        UndoService.shared.dismissUndoFailure()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        _ = await manager.undoMove(
            accountId: fixture.accountId, forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        let archiveId = MessageIdentity.folderId(accountId: fixture.accountId, folderPath: "Archive")
        if refusal == .numberingUnknown {
            try await fixture.pool.write { db in
                _ = try Folder.filter(key: archiveId).updateAll(db, Column("lastKnownUidValidity").set(to: nil as Int?))
            }
        }
        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101", destinationId: "901", destinationEpoch: 52)
        if refusal == .renumbered {
            try await fixture.pool.write { db in
                _ = try Folder.filter(key: archiveId).updateAll(db, Column("lastKnownUidValidity").set(to: 53))
            }
        }

        await manager.materializeDeferredMoveSuccessors(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        let newHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "Archive", messageId: "901")
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: newHeaderId), try PendingOperation.fetchCount(db))
        }
        #expect(state.0?.folderPath == "Archive", "setup: the email stays where the move put it")
        #expect(state.1 == 0, "setup: the move back was refused")
        #expect(UndoService.shared.undoFailureMessage == "1 email was not moved back.")
    }

    /// **THE INVARIANT: a deferred move successor registered against a
    /// predecessor that is retired by a NARROWING pass is materialized, so the
    /// user's follow-up gesture is not stranded.**
    ///
    /// Undo behind an in-flight IMAP move is recorded as a process-local
    /// `DeferredMoveSuccessor` instead of a queued operation, because the
    /// inverse's source address does not exist until the forward's `COPYUID`
    /// names it. The only thing that ever turns that record back into a durable
    /// user intention is `materializeDeferredMoveSuccessors`, and the drain has
    /// FOUR sites that retire an operation: whole-op success, the narrowing
    /// pass, and the retained replay of each. A site that commits its retirement
    /// without materializing leaves the successor in `deferredMoveSuccessors`
    /// forever with its overlay entry still retained, and `coalesceDeferredMoves`
    /// then folds every LATER gesture on that message into a successor that will
    /// never run — the user's move silently never happens, which is the
    /// `MIS-IOS-008` / `IOS-QUEUE-008` shape and is not recoverable by a sync.
    ///
    /// This pins the NARROWING site specifically, which is the one that lost the
    /// call in `a270c312a` when the confirmed-gone header cleanup was written
    /// over it. The assertion is on the OUTCOME the user can observe — a durable
    /// inverse operation addressed by the id the wire proved — never on the call
    /// itself, so any future shape that keeps the intention alive still passes.
    ///
    /// RED PROOF (recorded 2026-09-06): with the
    /// `materializeDeferredMoveSuccessors` call removed from
    /// `retirePartiallyCompletedOp`'s success arm, this test fails — the
    /// deferred count is still 1 and the operation table holds only the narrowed
    /// forward move, so no inverse is ever queued.
    ///
    /// REACHABILITY, stated rather than implied: no production provider makes an
    /// IMAP move return a strict subset today (`IMAPProvider.move` dispositions
    /// every member at all of its return sites), and a `DeferredMoveSuccessor`
    /// is only ever registered against an IMAP predecessor — so the narrowing
    /// pass is driven directly here, the same way `QueueCoreInvariantTests`
    /// drives it and the reason `retirePartiallyCompletedOp` is `internal`.
    /// Nothing else in the scenario is a seam: two archives, one whole-command
    /// Undo, and one change of mind are all ordinary production API.
    @Test("A narrowing retirement materializes the deferred inverse its predecessor owes")
    @MainActor
    func narrowedRetirementMaterializesTheDeferredInverseItsPredecessorOwes() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let proven = sourceHeader(fixture, providerId: "101", rfc: "proven@example.com")
        let owed = sourceHeader(fixture, providerId: "202", rfc: "owed@example.com")
        try installOptimisticallyMoved(proven, pool: fixture.pool)
        try installOptimisticallyMoved(owed, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101", "202"], from: "INBOX", to: "Archive", epoch: 41)

        // The user undoes the whole two-message archive while it is still on the
        // wire. Undo is whole-command, so both members become deferred
        // successors behind the same predecessor.
        let restored = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: proven), UndoMember(header: owed)])
        #expect(Set(restored) == Set([proven.id, owed.id]))
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 2)

        // ...then changes their mind about the second message and archives it
        // again. Moving back to the predecessor's own destination cancels that
        // successor outright, which leaves exactly ONE inverse still owed — and
        // it belongs to the member the narrowing pass is about to prove, while
        // the member left queued owes nothing.
        _ = await AccountManager.shared.move([owed], to: "Archive")
        #expect(
            await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1,
            "precondition: one deferred inverse is owed, for the member the pass proves")

        // The provider proved ONE of the two members and said nothing about the
        // other, so the drain narrows the row instead of retiring it whole.
        await AccountManager.shared.retirePartiallyCompletedOp(
            forward,
            provenMembers: ["101"],
            remaining: ["202"],
            provenDestinations: [ProvenDestinationAddress(
                sourceProviderId: "101",
                destinationProviderId: "901",
                destinationUidValidity: 52)],
            addressChangesOnMove: true,
            copiedNothing: false, context: AccountOperationExecutor.DrainContext())
        await AccountManager.shared.awaitWriteQueueDrain()

        let ops = try await fixture.pool.read { db in
            try PendingOperation.order(Column("createdAt").asc).fetchAll(db)
        }

        // The unproven member is never dropped — same row, narrowed.
        let narrowed = ops.first { $0.id == forward.id }
        #expect(narrowed?.messageIds == ["202"])
        #expect(narrowed?.status == PendingStatus.queued.rawValue)

        // 🚨 THE PROPERTY. The user's Undo is a durable operation again,
        // addressed by the destination UID the forward's COPYUID proved —
        // not a process-local record waiting on a predecessor that is gone.
        let deferredAfter = await AccountManager.shared.deferredMoveSuccessorCountForTesting()
        let inverse = ops.filter { $0.id != forward.id }
        let opSummary = ops.map { "\($0.type.rawValue)\($0.messageIds)" }.joined(separator: ",")
        #expect(inverse.count == 1, """
            the deferred inverse was stranded by the narrowing retirement: \
            deferredStillWaiting=\(deferredAfter) ops=[\(opSummary)]
            """)
        guard inverse.count == 1 else { return }
        #expect(inverse[0].type == .move)
        #expect(inverse[0].messageIds == ["901"])
        #expect(inverse[0].folderPath == "Archive")
        #expect(inverse[0].destinationPath == "INBOX")
        #expect(inverse[0].observedUidValidity == 52)
        #expect(deferredAfter == 0, "the successor must be settled, not left waiting forever")
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[proven.id] == nil)
    }

    @Test("Delete after an in-flight Delete Undo cancels the deferred move back")
    @MainActor
    func deleteUndoDeleteCancelsDeferredMoveBack() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, destinationPath: "Trash", pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Trash", epoch: 41)
        _ = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Trash",
            members: [UndoMember(header: original)])

        let outcome = await AccountManager.shared.move([original], to: "Trash")

        #expect(outcome.admittedIds == [original.id])
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Trash")
        #expect(state.1.count == 1)
        guard state.1.count == 1 else { return }
        #expect(state.1[0].id == forward.id)
        #expect(state.1[0].status == PendingStatus.inFlight.rawValue)
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[original.id] == nil)
    }

    @Test("Delete still cancels an in-flight Undo after COPYUID rekeys first")
    @MainActor
    func deleteUndoDeleteCancelsDeferredMoveBackAfterRekey() async throws {
        let fixture = try install(provider: .imap)
        defer {
            UndoService.shared.dismissAll()
            uninstall(fixture)
        }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()
        UndoService.shared.dismissAll()

        let original = sourceHeader(
            fixture, providerId: "111", rfc: "move-after-rekey@example.com")
        try installOptimisticallyMoved(
            original, destinationPath: "Trash", pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["111"], from: "INBOX", to: "Trash", epoch: 41)
        // UndoService publishes the visible source location before asking the
        // manager to cancel/defer provider work. Reproduce that same UI order;
        // the deferred successor takes its own retain below.
        manager.retainOverlayEntry(id: original.id)
        manager.registerMutation(
            id: original.id,
            mutation: .init(
                folderId: original.folderId,
                folderPath: original.folderPath,
                isInInbox: original.isInInbox,
                actionTag: .some(original.actionTag)))
        _ = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Trash",
            members: [UndoMember(header: original)])
        manager.releaseOverlayEntry(id: original.id)
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        let result = try await finishMove(
            fixture, operation: forward, sourceId: "111",
            destinationId: "911", destinationEpoch: 74)
        let folders = try await fixture.pool.read { db in try Folder.fetchAll(db) }
        let viewModel = InboxViewModel(folders: folders)

        #expect(!viewModel.deleteIsNoOp(original.id),
                "the still-visible Undo overlay must win over the newly re-keyed Trash row")
        #expect(await viewModel.delete(original.id, stamp: viewModel.displayStamp),
                "the second Delete must be recorded rather than ignored")
        await manager.awaitWriteQueueDrain()

        #expect(await manager.deferredMoveSuccessorCountForTesting() == 0,
                "the second Delete must cancel the deferred move-back under its old key")
        await manager.materializeDeferredMoveSuccessors(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        let trashHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "Trash", messageId: "911")
        let settled = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: trashHeaderId),
             try PendingOperation.fetchAll(db))
        }
        #expect(settled.0?.folderPath == "Trash")
        #expect(settled.1.filter { $0.type == .move }.isEmpty,
                "the obsolete move-back must never be materialized after the second Delete")
    }

    @Test("Delete retargets an in-flight Undo and skips the obsolete move back")
    @MainActor
    func deleteRetargetsDeferredUndoBeforeCopyUid() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        _ = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])

        let delete = await AccountManager.shared.move([original], to: "Trash")
        #expect(delete.pendingIds == [original.id])
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1)

        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101",
            destinationId: "901", destinationEpoch: 52)
        await AccountManager.shared.materializeDeferredMoveSuccessors(
            after: forward, result: result)
        await AccountManager.shared.awaitWriteQueueDrain()

        let archiveHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "Archive", messageId: "901")
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: archiveHeaderId), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Trash")
        #expect(state.1.count == 1)
        guard state.1.count == 1 else { return }
        #expect(state.1[0].messageIds == ["901"])
        #expect(state.1[0].folderPath == "Archive")
        #expect(state.1[0].destinationPath == "Trash")
        #expect(state.1[0].observedUidValidity == 52)
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
    }

    @Test("A terminal predecessor drops its deferred Undo overlay and leaves reconciliation to sync")
    @MainActor
    func terminalPredecessorDropsDeferredSuccessor() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        _ = await AccountManager.shared.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])

        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1)
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[original.id] == 1)

        await AccountManager.shared.dropDeferredMoveSuccessors(for: forward.id)

        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
        #expect(AccountManager.shared.overlayOpRefCountForTesting()[original.id] == nil)
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Archive")
        #expect(state.1.first?.id == forward.id)
    }

    @Test("A queued inverse and an immediate opposite gesture annihilate to the provider address")
    @MainActor
    func queuedInverseAndOppositeGestureAnnihilate() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        var row = sourceHeader(
            fixture, providerId: "901", rfc: "move@example.com",
            sourcePath: "Trash", sourceEpoch: nil)
        row.folderId = MessageIdentity.folderId(accountId: fixture.accountId, folderPath: "INBOX")
        row.folderPath = "INBOX"
        row.isInInbox = true
        let insertedRow = row
        try await fixture.pool.write { db in
            try insertedRow.insert(db)
            var moveOp = PendingOperation(
                type: .move,
                messageIds: ["901"],
                accountId: fixture.accountId,
                folderPath: "Trash",
                destinationPath: "INBOX",
                observedUidValidity: 74)
            try moveOp.insert(db)
        }

        let outcome = await AccountManager.shared.move([insertedRow], to: "Trash")

        #expect(outcome.admittedIds == [insertedRow.id])
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: insertedRow.id), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Trash")
        #expect(state.0?.observedUidValidity == 74)
        #expect(state.1.isEmpty, "the two opposite never-sent moves reduce to no provider work")
    }

    @Test("Delete after a completed Delete Undo waits for the in-flight move-back UID")
    @MainActor
    func deleteAfterCompletedDeleteUndoChainsSafely() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()

        var row = sourceHeader(
            fixture, providerId: "901", rfc: "move@example.com",
            sourcePath: "Trash", sourceEpoch: nil)
        row.folderId = MessageIdentity.folderId(accountId: fixture.accountId, folderPath: "INBOX")
        row.folderPath = "INBOX"
        row.isInInbox = true
        let insertedRow = row
        try await fixture.pool.write { db in try insertedRow.insert(db) }
        let inverse = try await insertInFlightMove(
            fixture, messageIds: ["901"], from: "Trash", to: "INBOX", epoch: 74)

        let admission = await AccountManager.shared.move([insertedRow], to: "Trash")
        #expect(admission.pendingIds == [insertedRow.id])
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1)

        let result = try await finishMove(
            fixture, operation: inverse, sourceId: "901",
            destinationId: "102", destinationEpoch: 41)
        await AccountManager.shared.materializeDeferredMoveSuccessors(
            after: inverse, result: result)
        await AccountManager.shared.awaitWriteQueueDrain()

        let inboxHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "INBOX", messageId: "102")
        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: inboxHeaderId), try PendingOperation.fetchAll(db))
        }
        #expect(state.0?.folderPath == "Trash")
        #expect(state.0?.observedUidValidity == nil)
        #expect(state.1.count == 1)
        guard state.1.count == 1 else { return }
        #expect(state.1[0].messageIds == ["102"])
        #expect(state.1[0].folderPath == "INBOX")
        #expect(state.1[0].destinationPath == "Trash")
        #expect(state.1[0].observedUidValidity == 41)
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)
    }

    @Test("Undo of a Delete waiting behind move-back cancels that deferred Delete")
    @MainActor
    func undoCancelsDeleteDeferredBehindMoveBack() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()

        // Exact slow-iCloud shape from logmain.log: the first Undo has already
        // restored the row optimistically to Inbox, while its Trash → Inbox
        // provider move is still in flight and the row still carries Trash's
        // UID/address. A new Delete therefore becomes a deferred successor.
        var row = sourceHeader(
            fixture, providerId: "901", rfc: "move@example.com",
            sourcePath: "Trash", sourceEpoch: nil)
        row.folderId = MessageIdentity.folderId(
            accountId: fixture.accountId, folderPath: "INBOX")
        row.folderPath = "INBOX"
        row.isInInbox = true
        let insertedRow = row
        try await fixture.pool.write { db in try insertedRow.insert(db) }
        let moveBack = try await insertInFlightMove(
            fixture, messageIds: ["901"], from: "Trash", to: "INBOX", epoch: 74)

        let deletion = await manager.move([insertedRow], to: "Trash")
        #expect(deletion.pendingIds == [insertedRow.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        let restored = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Trash",
            members: [UndoMember(header: insertedRow)])

        #expect(restored == [insertedRow.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 0)
        let beforeProviderFinishes = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: insertedRow.id),
             try PendingOperation.fetchAll(db))
        }
        #expect(beforeProviderFinishes.0?.folderPath == "INBOX")
        #expect(beforeProviderFinishes.1.map(\.id) == [moveBack.id],
                "Undo cancels the waiting Delete; it must not queue a third move")

        // When the already-sent move-back later completes, there is no deferred
        // Delete left to materialize, so the restored message stays restored.
        let result = try await finishMove(
            fixture, operation: moveBack, sourceId: "901",
            destinationId: "102", destinationEpoch: 41)
        await manager.materializeDeferredMoveSuccessors(
            after: moveBack, result: result)
        await manager.awaitWriteQueueDrain()

        let inboxHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "INBOX", messageId: "102")
        let settled = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: inboxHeaderId),
             try PendingOperation.fetchAll(db))
        }
        #expect(settled.0?.folderPath == "INBOX")
        #expect(settled.1.isEmpty)
    }

    /// An Undo cancels a waiting move only for the email it names. An Undo
    /// recorded for one email must not drop the waiting Delete of a different
    /// email that now sits at the same address; that Delete still reaches the
    /// server once the move ahead of it lands.
    @Test("Undo cancels a waiting Delete only for the email it names",
          arguments: DeferredUndoWitness.allCases)
    @MainActor
    func undoCancelsOnlyTheSameEmailsWaitingDelete(witness: DeferredUndoWitness) async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()

        // The waiting email: back in Inbox optimistically while its Trash ->
        // Inbox move is in flight, so its Delete waits behind that move (the
        // shape of the test above).
        var row = sourceHeader(
            fixture, providerId: "901", rfc: witness.waitingRowRfc,
            sourcePath: "Trash", sourceEpoch: nil)
        row.folderId = MessageIdentity.folderId(
            accountId: fixture.accountId, folderPath: "INBOX")
        row.folderPath = "INBOX"
        row.isInInbox = true
        let insertedRow = row
        try await fixture.pool.write { db in try insertedRow.insert(db) }
        let moveBack = try await insertInFlightMove(
            fixture, messageIds: ["901"], from: "Trash", to: "INBOX", epoch: 74)
        let deletion = await manager.move([insertedRow], to: "Trash")
        #expect(deletion.pendingIds == [insertedRow.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        // The Undo names the same address and folders; only the email it was
        // recorded for differs between the cases.
        var undoneRow = insertedRow
        undoneRow.rfc822MessageId = witness.undoRfc
        let restored = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Trash",
            members: [UndoMember(header: undoneRow)])

        let pending = try await fixture.pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(pending.map(\.id) == [moveBack.id], "the Undo queued a move of its own")
        let remaining = await manager.deferredMoveSuccessorCountForTesting()
        if witness.cancels {
            #expect(restored == [insertedRow.id])
            #expect(remaining == 0)
        } else {
            #expect(restored.isEmpty, "an Undo for another email restored \(restored)")
            #expect(remaining == 1, "an Undo for another email cancelled the waiting email's Delete")
        }

        // Once the move ahead lands, the waiting email's Delete is queued
        // exactly when it was not cancelled.
        let result = try await finishMove(
            fixture, operation: moveBack, sourceId: "901",
            destinationId: "102", destinationEpoch: 41)
        await manager.materializeDeferredMoveSuccessors(after: moveBack, result: result)
        await manager.awaitWriteQueueDrain()
        let settled = try await fixture.pool.read { db in try PendingOperation.fetchAll(db) }
        if witness.cancels {
            #expect(settled.isEmpty, "a cancelled Delete was queued")
        } else {
            #expect(settled.count == 1, "the waiting email's Delete was not queued: \(settled.count) ops")
            guard settled.count == 1 else { return }
            #expect(settled[0].messageIds == ["102"])
            #expect(settled[0].folderPath == "INBOX")
            #expect(settled[0].destinationPath == "Trash")
        }
        await manager.clearDeferredMoveSuccessorsForTesting()
    }

    /// The same rule for a waiting move an Undo itself recorded (an Undo
    /// behind its in-flight forward move): a later Undo of that Undo cancels
    /// it only for the email it names.
    @Test("Undo cancels an Undo's waiting move only for the email it names",
          arguments: DeferredUndoWitness.allCases)
    @MainActor
    func undoCancelsAnUndosWaitingMoveOnlyForItsEmail(witness: DeferredUndoWitness) async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(
            fixture, providerId: "101", rfc: witness.waitingRowRfc)
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        let firstUndo = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        #expect(firstUndo == [original.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        // Undo the Undo: the same address, from Archive back to Inbox; only
        // the email the second Undo was recorded for differs.
        var undone = original
        undone.folderId = MessageIdentity.folderId(
            accountId: fixture.accountId, folderPath: "Archive")
        undone.folderPath = "Archive"
        undone.isInInbox = false
        undone.rfc822MessageId = witness.undoRfc
        let secondUndo = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "INBOX",
            members: [UndoMember(header: undone)])

        let remaining = await manager.deferredMoveSuccessorCountForTesting()
        if witness.cancels {
            #expect(secondUndo == [original.id])
            #expect(remaining == 0)
        } else {
            #expect(secondUndo.isEmpty, "an Undo for another email restored \(secondUndo)")
            #expect(remaining == 1, "an Undo for another email cancelled this email's waiting move")
        }
        let pending = try await fixture.pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(pending.map(\.id) == [forward.id], "the second Undo queued a move of its own")

        // Once the forward move lands, the waiting move back to Inbox is
        // queued exactly when it was not cancelled (the shape of
        // `copyUidMaterializesDeferredInverse`).
        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101",
            destinationId: "901", destinationEpoch: 52)
        await manager.materializeDeferredMoveSuccessors(after: forward, result: result)
        await manager.awaitWriteQueueDrain()
        let settled = try await fixture.pool.read { db in try PendingOperation.fetchAll(db) }
        if witness.cancels {
            #expect(settled.isEmpty, "a cancelled move back was queued")
        } else {
            #expect(settled.count == 1, "the waiting move back was not queued: \(settled.count) ops")
            guard settled.count == 1 else { return }
            #expect(settled[0].messageIds == ["901"])
            #expect(settled[0].folderPath == "Archive")
            #expect(settled[0].destinationPath == "INBOX")
        }
        await manager.clearDeferredMoveSuccessorsForTesting()
    }

    @Test("Undo after Delete cancels then reinstates an in-flight move-back")
    @MainActor
    func undoAfterDeleteCancelsThenReinstatesMoveBack() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()

        let original = sourceHeader(
            fixture, providerId: "101", rfc: "move@example.com")
        try installOptimisticallyMoved(
            original, destinationPath: "Trash", pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Trash", epoch: 41)

        let firstUndo = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Trash",
            members: [UndoMember(header: original)])
        #expect(firstUndo == [original.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        // Exact slow-iCloud shape: the durable optimistic row is already in
        // Trash and therefore has no Inbox UIDVALIDITY, while the still-live
        // Undo overlay makes the next gesture look like Inbox -> Trash.
        var secondDeleteSnapshot = try #require(await fixture.pool.read { db in
            try MessageHeader.fetchOne(db, key: original.id)
        })
        secondDeleteSnapshot.folderId = original.folderId
        secondDeleteSnapshot.folderPath = original.folderPath
        secondDeleteSnapshot.isInInbox = original.isInInbox
        secondDeleteSnapshot.actionTag = original.actionTag
        secondDeleteSnapshot.tagSortOrder = original.tagSortOrder
        #expect(secondDeleteSnapshot.observedUidValidity == nil)

        let secondDelete = await manager.move([secondDeleteSnapshot], to: "Trash")
        #expect(secondDelete.admittedIds == [original.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 0)

        let secondUndo = await manager.undoMove(
            accountId: fixture.accountId,
            forwardDestinationPath: "Trash",
            members: [UndoMember(header: secondDeleteSnapshot)])

        #expect(secondUndo == [original.id],
                "Undoing the coalesced Delete must reinstate the deferred move-back")
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101",
            destinationId: "901", destinationEpoch: 74)
        await manager.materializeDeferredMoveSuccessors(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        let trashHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "Trash", messageId: "901")
        let settled = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: trashHeaderId),
             try PendingOperation.fetchAll(db))
        }
        #expect(settled.0?.folderPath == "INBOX")
        #expect(settled.1.count == 1)
        #expect(settled.1.first?.folderPath == "Trash")
        #expect(settled.1.first?.destinationPath == "INBOX")
    }

    @Test("Queued Undo cancels its deferred Delete even when COPYUID rekeys first")
    @MainActor
    func queuedUndoCancellationSurvivesPredecessorRekey() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let manager = AccountManager.shared
        await manager.clearDeferredMoveSuccessorsForTesting()
        UndoService.shared.dismissAll()
        defer { UndoService.shared.dismissAll() }

        var row = sourceHeader(
            fixture, providerId: "901", rfc: "move@example.com",
            sourcePath: "Trash", sourceEpoch: nil)
        row.folderId = MessageIdentity.folderId(
            accountId: fixture.accountId, folderPath: "INBOX")
        row.folderPath = "INBOX"
        row.isInInbox = true
        let insertedRow = row
        try await fixture.pool.write { db in try insertedRow.insert(db) }
        let moveBack = try await insertInFlightMove(
            fixture, messageIds: ["901"], from: "Trash", to: "INBOX", epoch: 74)

        let action = UndoableAction(
            type: .move(fromPath: "INBOX", toPath: "Trash"),
            messages: [insertedRow],
            originalFolderId: insertedRow.folderId,
            originalFolderPath: insertedRow.folderPath,
            accountId: fixture.accountId,
            timestamp: Date())
        UndoService.shared.push(action)
        let deletion = await manager.move([insertedRow], to: "Trash")
        #expect(deletion.pendingIds == [insertedRow.id])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        // Hold the local FIFO after Undo has popped the action but before its
        // cancellation closure runs. The provider then finishes and rekeys the
        // row, reproducing the ordering captured in logmain.log.
        let gate = UndoWriteGate()
        await manager.enqueueWriteAfterPriorAdmissions { await gate.hold() }
        await gate.waitUntilEntered()
        await UndoService.shared.undo(
            expectedActionID: action.id, source: .programmatic)

        let result = try await finishMove(
            fixture, operation: moveBack, sourceId: "901",
            destinationId: "102", destinationEpoch: 41)
        await manager.publishMoveFinish(result)
        await manager.materializeDeferredMoveSuccessors(
            after: moveBack, result: result)
        await gate.open()
        await manager.awaitWriteQueueDrain()

        let inboxHeaderId = MessageIdentity.headerId(
            accountId: fixture.accountId, folderPath: "INBOX", messageId: "102")
        let settled = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: inboxHeaderId),
             try PendingOperation.fetchAll(db))
        }
        #expect(settled.0?.folderPath == "INBOX")
        #expect(settled.1.isEmpty,
                "the undone deferred Delete must not materialize after the rekey")
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 0)
    }

    @Test("Undo annihilates only an exact never-attempted provider-ID move and restores the exact local member")
    @MainActor
    func exactNeverAttemptedAnnihilation() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let original = sourceHeader(fixture, providerId: "101", rfc: "same@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        try await fixture.pool.write { db in
            var moveOp2 = PendingOperation(
                type: .move,
                messageIds: ["101"],
                accountId: fixture.accountId,
                folderPath: "INBOX",
                destinationPath: "Archive",
                observedUidValidity: 41
            )
            try moveOp2.insert(db)
        }

        await AccountManager.shared.undoDestructiveAction(
            [original], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        let result = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(result.0?.folderPath == "INBOX")
        #expect(result.0?.observedUidValidity == 41)
        #expect(result.0?.actionTag == .reply)
        #expect(result.1.isEmpty, "an exact unattempted move is physically annihilated")
    }

    @Test("Undo never annihilates an attempted move whose provider outcome may be unknown")
    @MainActor
    func attemptedMoveIsNeverAnnihilated() async throws {
        let fixture = try install(provider: .gmail)
        defer { uninstall(fixture) }
        let original = sourceHeader(fixture, providerId: "gmail-201", sourceEpoch: nil)
        try installOptimisticallyMoved(original, pool: fixture.pool)
        try await fixture.pool.write { db in
            var attempted = PendingOperation(
                type: .move, messageIds: [original.messageId], accountId: fixture.accountId,
                folderPath: "INBOX", destinationPath: "Archive"
            )
            attempted.status = PendingStatus.inFlight.rawValue
            try attempted.insert(db)
        }

        await AccountManager.shared.undoDestructiveAction(
            [original], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        let ops = try await fixture.pool.read { try PendingOperation.fetchAll($0) }
        #expect(ops.contains { $0.status == PendingStatus.inFlight.rawValue })
        #expect(ops.contains { $0.status == PendingStatus.queued.rawValue && $0.folderPath == "Archive" })
    }

    @Test("Undo refuses partial-batch, cross-mailbox, and cross-epoch cancellation")
    @MainActor
    func cancellationMustMatchWholeBundle() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let partial = sourceHeader(fixture, providerId: "301", rfc: "partial@example.com")
        let mailbox = sourceHeader(fixture, providerId: "401", rfc: "mailbox@example.com")
        let epoch = sourceHeader(fixture, providerId: "501", rfc: "epoch@example.com", sourceEpoch: 41)
        try installOptimisticallyMoved(partial, pool: fixture.pool)
        try installOptimisticallyMoved(mailbox, pool: fixture.pool)
        try installOptimisticallyMoved(epoch, pool: fixture.pool)
        try await fixture.pool.write { db in
            var moveOp3 = PendingOperation(type: .move, messageIds: ["301", "302"], accountId: fixture.accountId,
                                 folderPath: "INBOX", destinationPath: "Archive", observedUidValidity: 41)
            try moveOp3.insert(db)
            var moveOp4 = PendingOperation(type: .move, messageIds: ["401"], accountId: fixture.accountId,
                                 folderPath: "Other", destinationPath: "Archive", observedUidValidity: 63)
            try moveOp4.insert(db)
            var moveOp5 = PendingOperation(type: .move, messageIds: ["501"], accountId: fixture.accountId,
                                 folderPath: "INBOX", destinationPath: "Archive", observedUidValidity: 40)
            try moveOp5.insert(db)
        }

        for original in [partial, mailbox, epoch] {
            await AccountManager.shared.undoDestructiveAction(
                [original], accountId: fixture.accountId, originalOpType: .move,
                fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
            )
        }

        let result = try await fixture.pool.read { db -> ([PendingOperation], [MessageHeader]) in
            let headers = try [partial.id, mailbox.id, epoch.id].compactMap { id in
                try MessageHeader.fetchOne(db, key: id)
            }
            return (try PendingOperation.fetchAll(db), headers)
        }
        #expect(result.0.count == 3)
        #expect(result.0.allSatisfy { $0.status == PendingStatus.queued.rawValue })
        #expect(result.1.allSatisfy { $0.folderPath == "Archive" }, "a refused cancellation performs no local restore")
    }

    @Test("Undo takes back its own waiting move while another folder's email with the same number waits too",
          arguments: ["INBOX", "Other"])
    @MainActor
    func anotherFoldersSameNumberIsNotRelated(undone: String) async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let epochs = ["INBOX": 41, "Other": 63]
        let emails = epochs.map { path, epoch in
            sourceHeader(fixture, providerId: "50", rfc: "\(path)@example.com", sourcePath: path, sourceEpoch: epoch)
        }
        for email in emails {
            try installOptimisticallyMoved(email, pool: fixture.pool)
            try await fixture.pool.write { db in
                var move = PendingOperation(
                    type: .move, messageIds: ["50"], accountId: fixture.accountId, folderPath: email.folderPath,
                    destinationPath: "Archive", observedUidValidity: email.observedUidValidity)
                try move.insert(db)
            }
        }
        // The one under test first, then the other: neither Undo is in the other's way.
        for path in [undone, undone == "INBOX" ? "Other" : "INBOX"] {
            let email = try #require(emails.first { $0.folderPath == path })
            let restored = await AccountManager.shared.undoDestructiveAction(
                [email], accountId: fixture.accountId, originalOpType: .move,
                fromFolderPath: "Archive", toFolderPath: path, toFolderId: "\(fixture.accountId):\(path)")
            #expect(restored == [email.id], "the Undo was refused")
            let (row, waiting) = try await fixture.pool.read { db in
                (try MessageHeader.fetchOne(db, key: email.id), try PendingOperation.fetchAll(db))
            }
            #expect(row?.folderPath == path)
            #expect(row?.observedUidValidity == epochs[path])
            #expect(!waiting.contains { $0.folderPath == path }, "its own move still waits")
            #expect(waiting.count == (path == undone ? 1 : 0), "the other email's move is left alone")
        }
    }

    @Test("An email moved back by hand cancels its own waiting move while another folder's email with the same number waits too")
    @MainActor
    func movedBackByHand() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let email = sourceHeader(fixture, providerId: "50", rfc: "mine@example.com")
        let other = sourceHeader(fixture, providerId: "50", rfc: "other@example.com", sourcePath: "Other", sourceEpoch: 63)
        for moved in [email, other] {
            try installOptimisticallyMoved(moved, pool: fixture.pool)
            try await fixture.pool.write { db in
                var move = PendingOperation(
                    type: .move, messageIds: ["50"], accountId: fixture.accountId, folderPath: moved.folderPath,
                    destinationPath: "Archive", observedUidValidity: moved.observedUidValidity)
                try move.insert(db)
            }
        }
        let shown = try #require(try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: email.id) })

        let admission = await AccountManager.shared.move([shown], to: "INBOX")

        #expect(admission.failedIds.isEmpty, "the move back was refused")
        let (row, waiting) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: email.id), try PendingOperation.fetchAll(db))
        }
        #expect(row?.folderPath == "INBOX")
        #expect(row?.observedUidValidity == 41, "the email has its own address again")
        #expect(waiting.map(\.folderPath) == ["Other"], "only the other email's move still waits")
    }

    /// Archived, then moved on to a label, all while offline: each Undo takes back its own move.
    @Test("On Gmail and Outlook, two waiting moves of one email are undone one after the other",
          arguments: [AccountProvider.gmail, .outlook])
    @MainActor
    func twoWaitingMovesOfOneEmail(provider: AccountProvider) async throws {
        let fixture = try install(provider: provider)
        defer { uninstall(fixture) }
        let inInbox = sourceHeader(fixture, providerId: "stable-1", rfc: "twice@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(inInbox, destinationPath: "Other", pool: fixture.pool)
        var inArchive = sourceHeader(
            fixture, providerId: "stable-1", rfc: "twice@example.com", sourcePath: "Archive", sourceEpoch: nil)
        inArchive.id = inInbox.id
        try await fixture.pool.write { db in
            for (from, to) in [("INBOX", "Archive"), ("Archive", "Other")] {
                var move = PendingOperation(
                    type: .move, messageIds: ["stable-1"], accountId: fixture.accountId, folderPath: from, destinationPath: to)
                try move.insert(db)
            }
        }
        for (email, from, to, left) in [(inArchive, "Other", "Archive", ["INBOX"]), (inInbox, "Archive", "INBOX", [])] {
            let restored = await AccountManager.shared.undoDestructiveAction(
                [email], accountId: fixture.accountId, originalOpType: .move,
                fromFolderPath: from, toFolderPath: to, toFolderId: "\(fixture.accountId):\(to)")
            #expect(restored == [inInbox.id], "the Undo was refused")
            let (row, waiting) = try await fixture.pool.read { db in
                (try MessageHeader.fetchOne(db, key: inInbox.id), try PendingOperation.fetchAll(db))
            }
            #expect(row?.folderPath == to)
            #expect(waiting.map(\.folderPath) == left)
        }
    }

    /// Archived, then moved on to a label, and both moves went through: the second Undo is pressed while the first one's way back waits.
    @Test("On Gmail and Outlook, two finished moves of one email are undone one after the other",
          arguments: [AccountProvider.gmail, .outlook])
    @MainActor
    func twoFinishedMovesOfOneEmail(provider: AccountProvider) async throws {
        let fixture = try install(provider: provider)
        defer { uninstall(fixture) }
        let inInbox = sourceHeader(fixture, providerId: "stable-1", rfc: "twice@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(inInbox, destinationPath: "Other", pool: fixture.pool)
        var inArchive = sourceHeader(
            fixture, providerId: "stable-1", rfc: "twice@example.com", sourcePath: "Archive", sourceEpoch: nil)
        inArchive.id = inInbox.id
        for (email, from, to) in [(inArchive, "Other", "Archive"), (inInbox, "Archive", "INBOX")] {
            let restored = await AccountManager.shared.undoDestructiveAction(
                [email], accountId: fixture.accountId, originalOpType: .move,
                fromFolderPath: from, toFolderPath: to, toFolderId: "\(fixture.accountId):\(to)")
            #expect(restored == [inInbox.id], "the Undo to \(to) was refused")
        }
        let (row, waiting) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: inInbox.id),
             try PendingOperation.order(Column("queuePosition")).fetchAll(db))
        }
        #expect(row?.folderPath == "INBOX")
        #expect(waiting.map { [$0.folderPath, $0.destinationPath ?? ""] } == [["Other", "Archive"], ["Archive", "INBOX"]])
        #expect(waiting.allSatisfy { $0.messageIds == ["stable-1"] })
    }

    /// Archived, then moved on to Other; both moves went through. Each Undo entry names the email by its number in Other.
    @Test("While a finished move's Undo waits, the next Undo leaves the move of the source folder's email with that number alone")
    @MainActor
    func thirdFoldersNumberIsNotTheSourceFoldersNumber() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let email = sourceHeader(fixture, providerId: "900", rfc: "mine@example.com", sourcePath: "Other", sourceEpoch: 63)
        var inArchive = sourceHeader(
            fixture, providerId: "900", rfc: "mine@example.com", sourcePath: "Archive", sourceEpoch: 52)
        inArchive.id = email.id
        var inInbox = sourceHeader(fixture, providerId: "900", rfc: "mine@example.com")
        inInbox.id = email.id
        let other = sourceHeader(fixture, providerId: "900", rfc: "other@example.com")
        try installOptimisticallyMoved(other, pool: fixture.pool)
        let otherMove = try await fixture.pool.write { db in
            try email.insert(db)
            var move = PendingOperation(
                type: .move, messageIds: ["900"], accountId: fixture.accountId, folderPath: "INBOX",
                destinationPath: "Archive", observedUidValidity: 41)
            try move.insert(db)
            return move.id
        }

        let first = await AccountManager.shared.undoDestructiveAction(
            [inArchive], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Other", toFolderPath: "Archive", toFolderId: "\(fixture.accountId):Archive")
        #expect(first == [email.id], "the first Undo queues the way back")
        let second = await AccountManager.shared.undoDestructiveAction(
            [inInbox], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX")
        #expect(second.isEmpty, "the email has no number in Archive yet")

        let (row, waiting) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: email.id), try PendingOperation.fetchAll(db))
        }
        #expect(waiting.contains { $0.id == otherMove }, "the other email's move was taken back")
        #expect(waiting.count == 2, "the other email's move and the way back from Other")
        #expect(row?.folderPath == "Archive")
        #expect(row?.observedUidValidity == nil, "the email took the other one's address")
    }

    /// Archived, moved to a label, back to the Archive, then to the Inbox by hand, all while offline.
    @Test("On Gmail and Outlook, a move back by hand cancels nothing while a later move out of the current folder waits too",
          arguments: [AccountProvider.gmail, .outlook])
    @MainActor
    func movedBackByHandAfterARoundTrip(provider: AccountProvider) async throws {
        let fixture = try install(provider: provider)
        defer { uninstall(fixture) }
        let email = sourceHeader(fixture, providerId: "stable-1", rfc: "round@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(email, pool: fixture.pool)
        try await fixture.pool.write { db in
            for (from, to) in [("INBOX", "Archive"), ("Archive", "Other"), ("Other", "Archive")] {
                var move = PendingOperation(
                    type: .move, messageIds: ["stable-1"], accountId: fixture.accountId, folderPath: from, destinationPath: to)
                try move.insert(db)
            }
        }
        let shown = try #require(try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: email.id) })

        let admission = await AccountManager.shared.move([shown], to: "INBOX")

        #expect(admission.failedIds.isEmpty, "the move back was refused")
        let (row, waiting) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: email.id),
             try PendingOperation.order(Column("queuePosition")).fetchAll(db))
        }
        #expect(row?.folderPath == "INBOX")
        #expect(waiting.map(\.folderPath) == ["INBOX", "Archive", "Other", "Archive"])
        #expect(waiting.last?.destinationPath == "INBOX", "the server ends where the iPhone shows the email")
    }

    @Test("Undo is refused while a move with the same number waits out of the folder the email went to")
    @MainActor
    func moveOutOfTheDestinationRefusesUndo() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let email = sourceHeader(fixture, providerId: "50", rfc: "later@example.com")
        try installOptimisticallyMoved(email, pool: fixture.pool)
        try await fixture.pool.write { db in
            for (from, to, epoch) in [("INBOX", "Archive", 41), ("Archive", "Trash", 52)] {
                var move = PendingOperation(
                    type: .move, messageIds: ["50"], accountId: fixture.accountId, folderPath: from,
                    destinationPath: to, observedUidValidity: epoch)
                try move.insert(db)
            }
        }
        let restored = await AccountManager.shared.undoDestructiveAction(
            [email], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX")
        #expect(restored.isEmpty)
        let (row, waiting) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: email.id), try PendingOperation.fetchCount(db))
        }
        #expect(row?.folderPath == "Archive")
        #expect(waiting == 2, "both moves still wait")
    }

    @Test("Completed stable-provider Undo queues one native-ID inverse without RFC authority")
    @MainActor
    func completedStableProviderUndo() async throws {
        let fixture = try install(provider: .gmail)
        defer { uninstall(fixture) }
        let original = sourceHeader(fixture, providerId: "gmail-601", rfc: "shared@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(original, pool: fixture.pool)

        await AccountManager.shared.undoDestructiveAction(
            [original], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        let result = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(result.0?.folderPath == "INBOX")
        #expect(result.1.count == 1)
        #expect(result.1.first?.messageIds == ["gmail-601"])
        #expect(result.1.first?.messageIds.contains("shared@example.com") == false)
    }

    /// Undo's tag: the one the row had, else what the AI cache learned since the move (a
    /// notification's answer that came while the email was in Archive).
    @Test("Undo brings back the row's own tag, and fills one that was empty at the move from the AI cache",
          arguments: [nil, ActionTag.archive, ActionTag.none], ["INBOX", "Archive"])
    @MainActor
    func undoFillsOnlyAnEmptyTagFromTheCache(recorded: ActionTag?, cachedUnder: String) async throws {
        let fixture = try install(provider: .gmail)
        defer { uninstall(fixture) }
        let original = sourceHeader(
            fixture, providerId: "gmail-tag", rfc: "tag@example.com", sourceEpoch: nil, actionTag: recorded)
        try installOptimisticallyMoved(original, pool: fixture.pool)
        try await fixture.pool.write { db in
            try MessageAICache.writeThrough(
                accountId: fixture.accountId, folderPath: cachedUnder, rfc822MessageId: "tag@example.com",
                actionTag: .reply, db: db)
        }

        await AccountManager.shared.undoDestructiveAction(
            [original], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX")

        let row = try await fixture.pool.read { try MessageHeader.fetchOne($0, key: original.id) }
        #expect(row?.folderPath == "INBOX", "control: the Undo restored the email")
        #expect(row?.actionTag == (recorded ?? .reply))
    }

    @Test("An Undo that waits for the move's new address still brings back the user's tag")
    @MainActor
    func deferredUndoBringsBackTheUsersTag() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()
        let restoreAI = AITestSetting.save()
        defer { restoreAI() }
        AITestSetting.set(aiOff: true)

        let untagged = sourceHeader(fixture, providerId: "101", rfc: "move@example.com", actionTag: nil)
        try await fixture.pool.write { try untagged.insert($0) }
        await AccountManager.shared.applyManualTag(untagged, tag: .archive)
        let tagged = try #require(try await fixture.pool.read { try MessageHeader.fetchOne($0, key: untagged.id) })
        #expect(tagged.actionTag == .archive, "control: the user's tag is on the row")
        _ = try await fixture.pool.write { try MessageHeader.deleteOne($0, key: untagged.id) }
        try installOptimisticallyMoved(tagged, pool: fixture.pool)
        let forward = try await insertInFlightMove(
            fixture, messageIds: ["101"], from: "INBOX", to: "Archive", epoch: 41)
        _ = await AccountManager.shared.undoMove(
            accountId: fixture.accountId, forwardDestinationPath: "Archive",
            members: [UndoMember(header: tagged)])
        #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1, "control: the Undo waits")
        let result = try await finishMove(
            fixture, operation: forward, sourceId: "101", destinationId: "901", destinationEpoch: 52)
        await AccountManager.shared.materializeDeferredMoveSuccessors(after: forward, result: result)
        await AccountManager.shared.awaitWriteQueueDrain()

        let newId = MessageIdentity.headerId(accountId: fixture.accountId, folderPath: "Archive", messageId: "901")
        let row = try await fixture.pool.read { try MessageHeader.fetchOne($0, key: newId) }
        #expect(row?.folderPath == "INBOX", "control: the waiting Undo ran")
        #expect(row?.actionTag == .archive)
    }

    /// Pushes a move of `original` from INBOX to Archive and undoes it through
    /// `source`, returning the row after every queued write settled.
    @MainActor
    private func undoThroughTheControl(
        _ original: MessageHeader, fixture: Fixture, source: UndoInvocationSource = .compactToast
    ) async throws -> MessageHeader? {
        let action = UndoableAction(
            type: .move(fromPath: "INBOX", toPath: "Archive"),
            messages: [original],
            originalFolderId: original.folderId,
            originalFolderPath: original.folderPath,
            accountId: fixture.accountId,
            timestamp: Date())
        UndoService.shared.push(action)
        await UndoService.shared.undo(expectedActionID: action.id, source: source)
        await AccountManager.shared.awaitWriteQueueDrain()
        return try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: original.id) }
    }

    @Test("A refused move Undo raises the Couldn't undo notice and moves nothing back, whatever source asks",
          arguments: [UndoInvocationSource.compactToast, .shakeAlert, .programmatic])
    @MainActor
    func refusedMoveUndoRaisesTheNotice(source: UndoInvocationSource) async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }
        let fixture = try install(provider: .imap)
        UndoService.shared.dismissUndoFailure()
        defer {
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            uninstall(fixture)
        }
        // A completed IMAP move with no proven destination UID: the Undo is refused.
        let original = sourceHeader(fixture, providerId: "711", rfc: "refused@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)

        let row = try await undoThroughTheControl(original, fixture: fixture, source: source)

        #expect(row?.folderPath == "Archive", "the refused Undo moves nothing back")
        #expect(UndoService.shared.undoFailureMessage == UndoService.moveUndoRefusedMessage,
                "a refused move Undo must tell the user it did not take")
        // The notice was set and is cleared within moments: its alert, if it
        // started to show, must still leave the window.
        await clearNoticesAndSettle(in: window, after: "a refused move Undo whose notice was cleared at once")
    }

    /// Why `undoMove` refuses, for `refusedMoveUndoRaisesTheNoticeForEveryReason`.
    enum MoveUndoRefusal: String, CaseIterable, Sendable {
        /// The forward move was refused, so the row never left its source folder.
        case forwardMoveNeverHappened
        /// The row is gone by the time the Undo runs.
        case rowGone
        /// The account was removed before the Undo ran.
        case accountGone
    }

    @Test("A refused move Undo raises the same notice whatever the refusal reason, on any provider",
          arguments: MoveUndoRefusal.allCases)
    @MainActor
    func refusedMoveUndoRaisesTheNoticeForEveryReason(reason: MoveUndoRefusal) async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }
        let fixture = try install(provider: .gmail, accountId: "undo-refusal-\(reason.rawValue)")
        UndoService.shared.dismissUndoFailure()
        defer {
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            uninstall(fixture)
        }
        let original = sourceHeader(
            fixture, providerId: "gmail-\(reason.rawValue)", rfc: "\(reason.rawValue)@example.com",
            sourceEpoch: nil)
        switch reason {
        case .forwardMoveNeverHappened:
            try await fixture.pool.write { db in try original.insert(db) }
        case .rowGone:
            break
        case .accountGone:
            try installOptimisticallyMoved(original, pool: fixture.pool)
            try await fixture.pool.write { db in _ = try Account.deleteOne(db, key: fixture.accountId) }
        }

        let row = try await undoThroughTheControl(original, fixture: fixture)

        if reason == .forwardMoveNeverHappened {
            #expect(row?.folderPath == "INBOX", "the refused Undo moves nothing")
        }
        #expect(UndoService.shared.undoFailureMessage == UndoService.moveUndoRefusedMessage,
                "every refused move Undo must tell the user it did not take")
        // The notice was set and is cleared within moments: its alert, if it
        // started to show, must still leave the window.
        await clearNoticesAndSettle(in: window, after: "a refused move Undo whose notice was cleared at once")
    }

    @Test("A move Undo that restores raises no notice")
    @MainActor
    func restoringMoveUndoRaisesNoNotice() async throws {
        let fixture = try install(provider: .gmail)
        UndoService.shared.dismissUndoFailure()
        defer {
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            uninstall(fixture)
        }
        let original = sourceHeader(fixture, providerId: "gmail-711", rfc: "restored@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(original, pool: fixture.pool)

        let row = try await undoThroughTheControl(original, fixture: fixture)

        #expect(row?.folderPath == "INBOX", "precondition: this Undo restores the message")
        #expect(UndoService.shared.undoFailureMessage == nil, "a restoring Undo shows no failure notice")
    }

    /// The "Couldn't undo" alert presented in `window`, if any.
    @MainActor
    private func presentedUndoFailureAlert(in window: UIWindow) -> UIAlertController? {
        var controller = window.rootViewController?.presentedViewController
        while let current = controller {
            if let alert = current as? UIAlertController, alert.title == "Couldn't undo" { return alert }
            controller = current.presentedViewController
        }
        return nil
    }

    @MainActor
    private func eventually(within seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() >= end { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    /// The app's start screen, which shows the notices, in a window of the test's own, with no notice up. The test
    /// takes it down again with `close`: the unit tests' app itself shows an empty screen.
    @MainActor
    private func startScreen() async throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let sceneActive = await eventually { scene.activationState == .foregroundActive }
        try #require(sceneActive, "precondition: the scene is active")
        UndoService.shared.dismissUndoFailure()
        PendingSendService.shared.dismiss()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RootView().environment(NavigationStore()).environment(StoreKitManager()))
        window.makeKeyAndVisible()
        do { try await clearPresentations(on: window) } catch { close(window); throw error }
        return window
    }

    @MainActor
    private func close(_ window: UIWindow) {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Dismisses what is up over the start screen, which can open a notice of its own (the database one).
    /// Closing one can bring up another: an alert asked for while a cover is up waits for the cover to
    /// close, and then shows although its notice was cleared in the meantime. So this dismisses until the
    /// window stays clear. What was up is printed to name it.
    @MainActor
    private func clearPresentations(on window: UIWindow) async throws {
        var lastSeen: ContinuousClock.Instant?
        var printed: UIViewController?
        let clear = await eventually(within: 10) {
            guard let leftover = window.rootViewController?.presentedViewController else {
                return lastSeen.map { ContinuousClock.now - $0 > .seconds(1) } ?? true
            }
            if printed !== leftover {
                printed = leftover
                print("[UndoNoticeTest] presentation up before a hosted case: "
                    + Self.presentationChain(from: leftover))
            }
            lastSeen = .now
            if !leftover.isBeingDismissed, !leftover.isBeingPresented {
                window.rootViewController?.dismiss(animated: false)
            }
            return false
        }
        try #require(clear, "precondition: nothing is presented on the window before a hosted case")
    }

    /// Each controller in a presentation chain, with an alert's title, for the leftover diagnostic.
    @MainActor
    private static func presentationChain(from first: UIViewController) -> String {
        var parts: [String] = []
        var controller: UIViewController? = first
        while let current = controller {
            let title = (current as? UIAlertController)?.title.map { " \"\($0)\"" } ?? ""
            parts.append("\(type(of: current))\(title)")
            controller = current.presentedViewController
        }
        return parts.joined(separator: " > ")
    }

    /// One line describing an alert left up, for matching against UIKit's
    /// `[Presentation]` lines and the app's `[UndoNotice]` lines.
    @MainActor
    private func noticeAlertDiagnostic(_ alert: UIAlertController, _ context: String) -> String {
        "[UndoNoticeTest] alert left up after \(context): "
            + "alert=\(Unmanaged.passUnretained(alert).toOpaque()) "
            + "message=\(alert.message ?? "nil") "
            + "isBeingPresented=\(alert.isBeingPresented) isBeingDismissed=\(alert.isBeingDismissed) "
            + "currentIsNil=\(UndoFailureNotice.current == nil)"
    }

    /// Clears both notices and waits for the "Couldn't undo" alert to leave the
    /// window. An alert that stays up is a failure of the test that calls this,
    /// recorded with a diagnostic line; it is then dismissed, so one leftover
    /// fails one test and the next test starts clean.
    @MainActor
    private func clearNoticesAndSettle(in window: UIWindow, after context: String) async {
        UndoService.shared.dismissUndoFailure()
        PendingSendService.shared.dismiss()
        let settled = await eventually { presentedUndoFailureAlert(in: window) == nil }
        if !settled, let leftover = presentedUndoFailureAlert(in: window) {
            print(noticeAlertDiagnostic(leftover, context))
            leftover.dismiss(animated: false)
            _ = await eventually { presentedUndoFailureAlert(in: window) == nil }
        }
        #expect(settled, "no Couldn't undo alert may stay up once its notice is cleared (\(context))")
    }

    /// Turns debug logging on, into a temporary log, so the app's `[UndoNotice]`
    /// diagnostics print while a notice test runs. Returns the restore, which
    /// the caller runs in `defer` (the same process-global seams as
    /// `queuedInverseDiagnosticCorrelatesWithTheInsertedRow`).
    private func enableNoticeDiagnostics() throws -> () -> Void {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("undonoticelog_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        AppLogStore.fileURLOverride.withLock { $0 = logDir.appendingPathComponent("tabmail.log") }
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        return {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: logDir)
        }
    }

    /// Taps the alert's OK as the user does: UIKit dismisses the alert, then
    /// runs the button's own handler.
    @MainActor
    private func tapOK(on alert: UIAlertController) throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let ok = try #require(alert.actions.first { $0.title == "OK" }, "the alert has an OK button")
        try #require(ok.responds(to: NSSelectorFromString("handler")), "UIAlertAction exposes its handler")
        let block = try #require(ok.value(forKey: "handler") as AnyObject?, "the OK button has a handler")
        let handler = unsafeBitCast(block, to: Handler.self)
        alert.dismiss(animated: false) { handler(ok) }
    }

    /// Refuses the commit that would delete an Outbox row, so the Send's Undo
    /// cannot confirm its cancellation.
    final class OutboxDeleteCommitRefuser: TransactionObserver, Sendable {
        struct Refused: Error {}
        private let deleting = Mutex(false)
        let refusals = Mutex(0)
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            if case .delete(let table) = eventKind { return table == OutboxMessage.databaseTableName }
            return false
        }
        func databaseDidChange(with event: DatabaseEvent) { deleting.withLock { $0 = true } }
        func databaseWillCommit() throws {
            if deleting.withLock({ $0 }) {
                refusals.withLock { $0 += 1 }
                throw Refused()
            }
        }
        func databaseDidCommit(_ db: Database) { deleting.withLock { $0 = false } }
        func databaseDidRollback(_ db: Database) { deleting.withLock { $0 = false } }
    }

    /// Queues a Send, shows its Undo toast, and taps Undo while its cancellation
    /// cannot commit: the Send keeps its durable row and raises its own
    /// "Couldn't undo" notice, which is returned. Returns the Outbox row's id too.
    @MainActor
    private func raiseSendUndoFailure(_ fixture: Fixture) throws -> (text: String, outboxId: String) {
        let now = Date().timeIntervalSince1970
        var draft = Draft(
            id: UUID().uuidString, accountId: fixture.accountId,
            toJSON: "[\"recipient@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: "Notice", body: "Body", replyToId: nil, isForward: false,
            editHistoryJSON: nil, createdAt: now, updatedAt: now)
        draft.instanceEpoch = UUID().uuidString
        var outbox = OutboxMessage(
            accountId: fixture.accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Notice", body: "Body"))
        outbox.draftId = draft.id
        outbox.instanceEpoch = draft.instanceEpoch
        outbox.holdUntil = Date().addingTimeInterval(
            SyncConfig.outboxUndoHoldSeconds + SyncConfig.outboxClaimBufferSeconds)
        try fixture.pool.write { db in
            try draft.insert(db)
            try outbox.insert(db)
        }
        PendingSendService.shared.present(
            outboxId: outbox.id, draftId: draft.id,
            instanceEpoch: try #require(draft.instanceEpoch),
            toSummary: "To: recipient@example.com", holdUntil: outbox.holdUntil)
        let refuser = OutboxDeleteCommitRefuser()
        fixture.pool.add(transactionObserver: refuser, extent: .databaseLifetime)
        let snapshot = PendingSendService.shared.tapToastUndo()
        fixture.pool.remove(transactionObserver: refuser)
        try #require(snapshot == nil, "precondition: the Send's Undo is refused")
        try #require(refuser.refusals.withLock { $0 } == 1, "precondition: the cancellation commit was refused")
        try #require(PendingSendService.shared.current?.id == outbox.id, "precondition: the Send's toast stays up")
        return (try #require(PendingSendService.shared.undoFailureMessage), outbox.id)
    }

    @Test("A presentation left on the window does not keep the Couldn't undo alert from showing")
    @MainActor
    func leftoverPresentationDoesNotBlockTheNotice() async throws {
        let window = try await startScreen()
        defer { close(window) }
        let root = try #require(window.rootViewController)
        // What can be up: an alert that is not a "Couldn't undo" one.
        let other = UIAlertController(title: "Another alert", message: nil, preferredStyle: .alert)
        root.present(other, animated: false)
        try #require(await eventually { root.presentedViewController === other }, "control: the leftover is up")

        try await clearPresentations(on: window)
        let fixture = try install(provider: .imap)
        defer {
            presentedUndoFailureAlert(in: window)?.dismiss(animated: false)
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            PendingSendService.shared.dismiss()
            uninstall(fixture)
        }
        let send = try raiseSendUndoFailure(fixture)
        let shown = await eventually { presentedUndoFailureAlert(in: window) != nil }
        #expect(shown, "the leftover must not keep the user from seeing the Couldn't undo alert")
        #expect(presentedUndoFailureAlert(in: window)?.message == send.text)
    }

    @Test("An alert that waited behind a closing cover, with no notice behind it, does not stay on the window")
    @MainActor
    func alertQueuedBehindACoverIsCleared() async throws {
        let window = try await startScreen()
        defer { close(window) }
        let root = try #require(window.rootViewController)
        // What can be up (#1587): the database notice was up when a refused move
        // Undo's notice was set and cleared. SwiftUI closes the cover for the alert, and the alert
        // shows once the cover is gone, with no notice left to take it down.
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        root.present(cover, animated: false)
        try #require(await eventually { root.presentedViewController === cover && !cover.isBeingPresented },
                     "control: the cover is up")
        let alert = UIAlertController(
            title: "Couldn't undo", message: UndoService.moveUndoRefusedMessage, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        var alertShown = false
        root.dismiss(animated: true) {
            root.present(alert, animated: false)
            alertShown = true
        }
        #expect(UndoFailureNotice.current == nil, "control: no notice is behind the alert")

        try await clearPresentations(on: window)

        #expect(alertShown, "control: the alert showed once the cover was gone")
        #expect(window.rootViewController?.presentedViewController == nil, "nothing is left on the window")
    }

    @Test("A refused Send Undo shows the Couldn't undo alert, and OK ends that notice and keeps the Send")
    @MainActor
    func refusedSendUndoAlertIsShownAndDismissed() async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }
        let fixture = try install(provider: .imap)
        defer {
            presentedUndoFailureAlert(in: window)?.dismiss(animated: false)
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            PendingSendService.shared.dismiss()
            uninstall(fixture)
        }
        let send = try raiseSendUndoFailure(fixture)

        let shown = await eventually { presentedUndoFailureAlert(in: window) != nil }
        #expect(shown, "a refused Send Undo must show the user the Couldn't undo alert")
        guard let alert = presentedUndoFailureAlert(in: window) else { return }
        #expect(alert.message == send.text)

        try tapOK(on: alert)
        let cleared = await eventually { PendingSendService.shared.undoFailureMessage == nil }
        #expect(cleared, "OK must end the Send notice")
        #expect(PendingSendService.shared.current?.id == send.outboxId,
                "OK ends only the notice; the Send's toast stays up")
        try? await Task.sleep(for: .milliseconds(1_500))
        #expect(presentedUndoFailureAlert(in: window) == nil, "a dismissed notice must not come back")
        let queued = try await fixture.pool.read { try OutboxMessage.fetchOne($0, key: send.outboxId) }
        #expect(queued != nil, "the refused Undo leaves the Send queued")
    }

    @Test("A move Undo refused while the Send notice is up is shown once that notice is dismissed")
    @MainActor
    func moveRefusalDuringTheSendNoticeIsShownNext() async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }
        let fixture = try install(provider: .imap)
        defer {
            presentedUndoFailureAlert(in: window)?.dismiss(animated: false)
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            PendingSendService.shared.dismiss()
            uninstall(fixture)
        }
        // A completed IMAP move with no proven destination UID: its Undo is refused.
        let original = sourceHeader(fixture, providerId: "713", rfc: "overlap@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)
        let action = UndoableAction(
            type: .move(fromPath: "INBOX", toPath: "Archive"), messages: [original],
            originalFolderId: original.folderId, originalFolderPath: original.folderPath,
            accountId: fixture.accountId, timestamp: Date())
        UndoService.shared.push(action)
        // An earlier queued write holds the move Undo, so it answers only after
        // the Send's notice is up.
        let gate = UndoWriteGate()
        await AccountManager.shared.enqueueWriteAfterPriorAdmissions { await gate.hold() }
        await gate.waitUntilEntered()
        await UndoService.shared.undo(expectedActionID: action.id, source: .shakeAlert)
        let send: (text: String, outboxId: String)
        do { send = try raiseSendUndoFailure(fixture) } catch {
            await gate.open()
            await AccountManager.shared.awaitWriteQueueDrain()
            throw error
        }
        let sendShown = await eventually { presentedUndoFailureAlert(in: window)?.message == send.text }
        await gate.open()
        await AccountManager.shared.awaitWriteQueueDrain()
        try #require(sendShown, "precondition: the Send notice is up")
        try #require(UndoService.shared.undoFailureMessage == UndoService.moveUndoRefusedMessage,
                     "precondition: the move Undo was refused while the Send notice was up")
        let sendAlert = try #require(presentedUndoFailureAlert(in: window))
        // Both notices are set now; the alert must still name the one OK dismisses.
        try? await Task.sleep(for: .milliseconds(500))
        #expect(sendAlert.message == send.text, "the alert names the Send notice, the one OK ends first")
        let sendNotice = try #require(UndoFailureNotice.current, "precondition: a notice is presented")
        #expect(sendNotice.message == send.text, "the presented notice is the Send one")

        try tapOK(on: sendAlert)
        let sendCleared = await eventually { PendingSendService.shared.undoFailureMessage == nil }
        #expect(sendCleared, "OK ends the Send notice")
        #expect(UndoService.shared.undoFailureMessage == UndoService.moveUndoRefusedMessage,
                "dismissing the Send notice must not end the move notice the user has not seen")
        // The move notice must be a NEW notice, not the Send one carried over:
        // an alert that stays "shown" across the handover is never presented
        // again, so the user would never see it.
        let moveNotice = try #require(UndoFailureNotice.current, "the move notice is presented next")
        #expect(moveNotice.message == UndoService.moveUndoRefusedMessage)
        #expect(moveNotice.id != sendNotice.id,
                "the move notice has its own identity, so the alert is presented again for it")
        let moveShown = await eventually {
            presentedUndoFailureAlert(in: window)?.message == UndoService.moveUndoRefusedMessage
        }
        #expect(moveShown, "the move notice is shown once the Send notice is dismissed")
        let moveAlert = try #require(presentedUndoFailureAlert(in: window))
        #expect(moveAlert !== sendAlert, "the Send notice and the move notice never share one alert")
        #expect(moveAlert.message == UndoService.moveUndoRefusedMessage, "the new alert shows the move notice's text")
        #expect(UndoService.shared.undoFailureMessage == UndoService.moveUndoRefusedMessage,
                "precondition: the move notice is still set when its alert is up")

        try tapOK(on: moveAlert)
        let moveCleared = await eventually { UndoService.shared.undoFailureMessage == nil }
        #expect(moveCleared, "OK ends the move notice")
        try? await Task.sleep(for: .milliseconds(1_500))
        #expect(presentedUndoFailureAlert(in: window) == nil, "no notice comes back once both are dismissed")
        let row = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: original.id) }
        #expect(row?.folderPath == "Archive", "the refused move Undo moves nothing back")
        let queued = try await fixture.pool.read { try OutboxMessage.fetchOne($0, key: send.outboxId) }
        #expect(queued != nil, "the refused Send Undo leaves the Send queued")
    }

    @Test("A refused move Undo shows the Couldn't undo alert, and dismissing the alert ends the notice")
    @MainActor
    func refusedMoveUndoAlertIsShownAndDismissed() async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }

        let fixture = try install(provider: .imap)
        defer {
            presentedUndoFailureAlert(in: window)?.dismiss(animated: false)
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            uninstall(fixture)
        }
        // A completed IMAP move with no proven destination UID: the Undo is refused.
        let original = sourceHeader(fixture, providerId: "712", rfc: "refused-alert@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)

        _ = try await undoThroughTheControl(original, fixture: fixture)

        let shown = await eventually { presentedUndoFailureAlert(in: window) != nil }
        #expect(shown, "a refused move Undo must show the user the Couldn't undo alert")
        guard let alert = presentedUndoFailureAlert(in: window) else { return }
        #expect(alert.message == UndoService.moveUndoRefusedMessage)

        // The alert goes away through UIKit, as it does when the user taps OK,
        // so what clears the notice is the alert's own dismissal.
        alert.dismiss(animated: false)
        let cleared = await eventually { UndoService.shared.undoFailureMessage == nil }
        #expect(cleared, "dismissing the alert must end the notice")
        try? await Task.sleep(for: .milliseconds(1_500))
        #expect(presentedUndoFailureAlert(in: window) == nil, "a dismissed notice must not come back")
    }

    /// Which service's notice a hosted case raises and clears in code.
    enum NoticeKind: String, CaseIterable, Sendable {
        case send
        case move
    }

    /// Raises a notice of `kind` through its real producer: a refused Send Undo,
    /// or a refused move Undo (a completed IMAP move with no proven destination).
    @MainActor
    private func raiseNotice(_ kind: NoticeKind, _ fixture: Fixture, providerId: String) async throws {
        switch kind {
        case .send:
            _ = try raiseSendUndoFailure(fixture)
        case .move:
            let original = sourceHeader(fixture, providerId: providerId, rfc: "\(providerId)@example.com")
            try installOptimisticallyMoved(original, pool: fixture.pool)
            _ = try await undoThroughTheControl(original, fixture: fixture)
        }
    }

    @MainActor
    private func clearNotice(_ kind: NoticeKind) {
        switch kind {
        case .send: PendingSendService.shared.dismissUndoFailure()
        case .move: UndoService.shared.dismissUndoFailure()
        }
    }

    @Test("A notice set and cleared back to back leaves no Couldn't undo alert up once things settle",
          arguments: NoticeKind.allCases)
    @MainActor
    func noticeSetAndClearedBackToBackLeavesNoAlert(kind: NoticeKind) async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }
        let fixture = try install(provider: .imap)
        defer {
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            PendingSendService.shared.dismiss()
            uninstall(fixture)
        }
        try await raiseNotice(kind, fixture, providerId: "715")
        clearNotice(kind)

        try? await Task.sleep(for: .milliseconds(1_500))
        let leftover = presentedUndoFailureAlert(in: window)
        if let leftover { print(noticeAlertDiagnostic(leftover, "a \(kind.rawValue) notice set and cleared back to back")) }
        #expect(leftover == nil, "a notice cleared at once must not leave its alert up")
        await clearNoticesAndSettle(in: window, after: "the back-to-back case's own cleanup")
    }

    @Test("A notice cleared in code takes its Couldn't undo alert down at once",
          arguments: NoticeKind.allCases, [false, true])
    @MainActor
    func noticeClearedInCodeTakesItsAlertDown(source: NoticeKind, onceFullyUp: Bool) async throws {
        let restoreLogging = try enableNoticeDiagnostics()
        defer { restoreLogging() }
        let window = try await startScreen()
        defer { close(window) }
        let fixture = try install(provider: .imap)
        defer {
            presentedUndoFailureAlert(in: window)?.dismiss(animated: false)
            UndoService.shared.dismissAll()
            UndoService.shared.dismissUndoFailure()
            PendingSendService.shared.dismiss()
            uninstall(fixture)
        }
        try await raiseNotice(source, fixture, providerId: "714")
        // Cleared as soon as the alert is in the window (possibly mid-animation),
        // or only once it is fully up.
        let shown = await eventually {
            guard let alert = presentedUndoFailureAlert(in: window) else { return false }
            return !onceFullyUp || !alert.isBeingPresented
        }
        try #require(shown, "precondition: the notice's alert is up")

        clearNotice(source)

        let gone = await eventually(within: 2) { presentedUndoFailureAlert(in: window) == nil }
        if !gone, let leftover = presentedUndoFailureAlert(in: window) {
            print(noticeAlertDiagnostic(leftover, "a \(source.rawValue) notice cleared in code"))
        }
        #expect(gone, "an alert whose notice was cleared in code must not stay up")
    }

    @Test("Completed IMAP Undo without a proven destination UID and epoch fails closed with zero local or provider mutation")
    @MainActor
    func completedImapWithoutDestinationProofFailsClosed() async throws {
        let fixture = try install(provider: .imap)
        defer { uninstall(fixture) }
        let original = sourceHeader(fixture, providerId: "701", rfc: "imap@example.com")
        try installOptimisticallyMoved(original, pool: fixture.pool)

        await AccountManager.shared.undoDestructiveAction(
            [original], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        let result = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(result.0?.folderPath == "Archive")
        #expect(result.0?.observedUidValidity == nil)
        #expect(result.1.isEmpty)
    }

    @Test("Undo after a completed move mutates exactly the moved provider address or nothing")
    @MainActor
    func completedUndoExactAddressOrNothing() async throws {
        let fixture = try install(provider: .outlook)
        defer { uninstall(fixture) }
        let intended = sourceHeader(fixture, providerId: "graph-801", rfc: "duplicate@example.com", sourceEpoch: nil)
        let decoy = sourceHeader(fixture, providerId: "graph-802", rfc: "duplicate@example.com", sourceEpoch: nil, actionTag: .archive)
        try installOptimisticallyMoved(intended, pool: fixture.pool)
        try installOptimisticallyMoved(decoy, pool: fixture.pool)

        await AccountManager.shared.undoDestructiveAction(
            [intended], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        let result = try await fixture.pool.read { db in
            (
                try MessageHeader.fetchOne(db, key: intended.id),
                try MessageHeader.fetchOne(db, key: decoy.id),
                try PendingOperation.fetchAll(db)
            )
        }
        #expect(result.0?.folderPath == "INBOX")
        #expect(result.1?.folderPath == "Archive")
        #expect(result.1?.actionTag == nil, "the unrelated destination row stays byte-for-byte locally moved")
        #expect(result.2.count == 1)
        #expect(result.2.first?.messageIds == ["graph-801"])
    }

    // MARK: - A3.4: the `phase=queuedInverse` diagnostic correlates with the durable row

    /// The `.inbox`-channel entry MESSAGES — the `] [INBOX] ` head stripped —
    /// the same shape `AccountManagerQueueDrainTests.queueEntryMessages` uses
    /// for `.queue`. A physical line with no entry head is dropped: nothing
    /// this scenario writes emits a continuation line, and treating one as an
    /// entry would make a field-split depend on text that is not one.
    private static func inboxEntryMessages(in log: String) -> [String] {
        let head = "] [\(AppLogChannel.inbox.tag)] "
        return log.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard line.hasPrefix("["), let range = line.range(of: head) else { return nil }
            return String(line[range.upperBound...])
        }
    }

    /// Every `phase=queuedInverse` line's fields, split on spaces and keyed by
    /// the text before each token's `=` — never string-containment on the
    /// whole rendered sentence, so a wrong `from`/`to`, a mismatched `opId`,
    /// or a re-stamped `createdAt` cannot hide behind a `contains` that a
    /// wrong render would still satisfy.
    private static func queuedInverseFieldSets(in log: String) -> [[String: String]] {
        inboxEntryMessages(in: log).compactMap { line -> [String: String]? in
            let tokens = line.split(separator: " ")
            guard tokens.count > 2,
                  tokens[0] == "[RoleActionTrace]",
                  tokens[1] == "manager.undoMove",
                  tokens[2] == "phase=queuedInverse"
            else { return nil }
            var fields: [String: String] = [:]
            for token in tokens[3...] {
                guard let eq = token.firstIndex(of: "=") else { continue }
                fields[String(token[token.startIndex..<eq])] = String(token[token.index(after: eq)...])
            }
            return fields
        }
    }

    /// GRDB's `.datetime` column stores `Date` as TEXT
    /// `"yyyy-MM-dd HH:mm:ss.SSS"` — millisecond precision
    /// (`GRDB/Core/Support/Foundation/Date.swift`) — so a `PendingOperation`
    /// row fetched AFTER its insert commits has necessarily dropped whatever
    /// sub-millisecond digits `Date()` produced when `inverseOp` was
    /// constructed. Comparing at millisecond granularity is EXACT at the
    /// precision the row can actually persist; a bit-for-bit `Double`
    /// comparison against the pre-round-trip value would fail on entirely
    /// correct code every time "now" does not land on an exact millisecond
    /// boundary — which is effectively always.
    private static let createdAtMillisecondTolerance = 0.001

    @Test("Undo of a completed stable-provider move logs phase=queuedInverse with opId/createdAt correlated to the inserted row, and stays silent when debug logging is locked")
    @MainActor
    func queuedInverseDiagnosticCorrelatesWithTheInsertedRow() async throws {
        let fixture = try install(provider: .gmail)
        defer { uninstall(fixture) }

        // Redirect the shared app log to a private temp file for the duration
        // of this test — a process-global seam (mirrors
        // `AccountManagerQueueDrainTests.drainLaneInstrumentationIsReadableFromTheExportedLog`
        // and `AppLogStoreTests.withTempLog`/`withDebugLogging`). Both
        // overrides are restored unconditionally.
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("undoqueuedinverselog_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        AppLogStore.fileURLOverride.withLock { $0 = logDir.appendingPathComponent("tabmail.log") }
        defer {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: logDir)
        }

        // ---- Gate OPEN ----------------------------------------------------
        // Same shape as `completedStableProviderUndo`: a Gmail (stable-id,
        // non-IMAP) account with no active queued/in-flight move for this
        // message, so `undoMove` takes the "completed forward, ordinary
        // inverse" branch and reaches `phase=queuedInverse` — never the
        // `annihilate`/`deferBehindInFlight` branches, which log a different
        // phase and insert no row.
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        let unlockedProviderId = "gmail-queuedinverse-unlocked"
        let unlockedOriginal = sourceHeader(
            fixture, providerId: unlockedProviderId,
            rfc: "queuedinverse-unlocked@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(unlockedOriginal, pool: fixture.pool)

        await AccountManager.shared.undoDestructiveAction(
            [unlockedOriginal], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        // Non-vacuity: the fixture really produced a durable inverse row and
        // the optimistic local restoration, so the log assertions below
        // describe a scenario that actually queued something rather than a
        // silently-refused undo.
        let unlockedState = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: unlockedOriginal.id), try PendingOperation.fetchAll(db))
        }
        #expect(unlockedState.0?.folderPath == "INBOX",
                "the optimistic local restoration must be durable, or the log line describes nothing real")
        let unlockedOps = unlockedState.1.filter { $0.messageIds == [unlockedProviderId] }
        #expect(unlockedOps.count == 1,
                "exactly one inverse PendingOperation must have been queued for this scenario")
        guard unlockedOps.count == 1, let inverseRow = unlockedOps.first else { return }
        #expect(inverseRow.folderPath == "Archive")
        #expect(inverseRow.destinationPath == "INBOX")

        let unlockedLog = AppLogStore.read(channel: .inbox)
        let matches = Self.queuedInverseFieldSets(in: unlockedLog).filter {
            $0["providerIds"] == "[\(unlockedProviderId)]"
        }
        #expect(matches.count == 1,
                "exactly one phase=queuedInverse line for this scenario, got \(matches.count):\n\(unlockedLog)")
        guard matches.count == 1, let fields = matches.first else { return }
        #expect(fields["from"] == "Archive")
        #expect(fields["to"] == "INBOX")
        #expect(fields["opId"] == inverseRow.id,
                "opId= must equal the inserted row's id exactly")
        let loggedCreatedAt: Double? = fields["createdAt"].flatMap { Double($0) }
        #expect(loggedCreatedAt != nil,
                "createdAt= did not parse as a Double: \(fields["createdAt"] ?? "<missing>")")
        if let loggedCreatedAt {
            #expect(abs(loggedCreatedAt - inverseRow.createdAt.timeIntervalSince1970) < Self.createdAtMillisecondTolerance,
                    "createdAt=\(loggedCreatedAt) does not correlate with the inserted row's createdAt=\(inverseRow.createdAt.timeIntervalSince1970)")
        }

        // ---- Gate CLOSED (two-sided non-vacuity) ---------------------------
        AppLogStore.clear()
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = false }
        let lockedProviderId = "gmail-queuedinverse-locked"
        let lockedOriginal = sourceHeader(
            fixture, providerId: lockedProviderId,
            rfc: "queuedinverse-locked@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(lockedOriginal, pool: fixture.pool)

        await AccountManager.shared.undoDestructiveAction(
            [lockedOriginal], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )

        // Non-vacuity for THIS half: the locked-gate scenario also really
        // queued its own inverse row and restored the header, so the silence
        // below is the gate rather than an undo that never ran.
        let lockedState = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: lockedOriginal.id), try PendingOperation.fetchAll(db))
        }
        #expect(lockedState.0?.folderPath == "INBOX",
                "the locked-gate undo never restored the row — its silence proves nothing")
        let lockedOps = lockedState.1.filter { $0.messageIds == [lockedProviderId] }
        #expect(lockedOps.count == 1,
                "the locked-gate undo never queued its inverse — its silence proves nothing")

        let lockedLog = AppLogStore.read(channel: .inbox)
        #expect(!lockedLog.contains(lockedProviderId),
                "the .inbox channel persisted content for the locked-gate undo: \(lockedLog)")
        #expect(Self.queuedInverseFieldSets(in: lockedLog).isEmpty,
                "a phase=queuedInverse line survived the closed debug gate: \(lockedLog)")
    }

    /// A GRDB `TransactionObserver` that REFUSES the commit of any transaction
    /// which INSERTED a `pendingOperation` row — the standard GRDB way to force
    /// a commit failure: `databaseWillCommit()` throws → SQLite's commit hook
    /// aborts the COMMIT → GRDB rolls the transaction back and rethrows this
    /// very error to `dbPool.write`'s caller. A real production possibility (an
    /// I/O error or a full disk at COMMIT), not a manufactured writer. Keyed on
    /// the inverse's own insert and counting its refusals, so a test can prove
    /// the refusal landed on the undo's write rather than somewhere else
    /// (`MIS-027`: red for the right reason). Modelled on
    /// `SyncEngineFullSyncUpsertDiagnosticTests.HeaderCommitRefuser`.
    private final class InverseCommitRefuser: TransactionObserver, Sendable {
        struct CommitRefused: Error {}
        private let sawInverseInsert = Mutex(false)
        let refusals = Mutex(0)

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            guard case .insert(let tableName) = eventKind else { return false }
            return tableName == PendingOperation.databaseTableName
        }
        func databaseDidChange(with event: DatabaseEvent) {
            sawInverseInsert.withLock { $0 = true }
        }
        func databaseWillCommit() throws {
            guard sawInverseInsert.withLock({ $0 }) else { return }
            refusals.withLock { $0 += 1 }
            throw CommitRefused()
        }
        func databaseDidCommit(_ db: Database) {
            sawInverseInsert.withLock { $0 = false }
        }
        func databaseDidRollback(_ db: Database) {
            sawInverseInsert.withLock { $0 = false }
        }
    }

    @Test("Undo whose write is refused at COMMIT queues no inverse, restores nothing, and persists NO phase=queuedInverse line")
    @MainActor
    func queuedInverseDiagnosticIsAbsentWhenTheUndoWriteRollsBack() async throws {
        let fixture = try install(provider: .gmail)
        defer { uninstall(fixture) }

        // Same isolated-log seam as the sibling above: the shared app log is
        // redirected at a private temp file and both process-global overrides
        // are restored unconditionally.
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("undoqueuedinverserollbacklog_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        AppLogStore.fileURLOverride.withLock { $0 = logDir.appendingPathComponent("tabmail.log") }
        defer {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: logDir)
        }

        // Gate UNLOCKED — the same fixture the sibling uses for its positive
        // case, so the ONLY difference between the two is whether the write
        // committed. With the gate closed this test could not tell a rolled-back
        // emission from a gated one.
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        let providerId = "gmail-queuedinverse-rollback"
        let original = sourceHeader(
            fixture, providerId: providerId,
            rfc: "queuedinverse-rollback@example.com", sourceEpoch: nil)
        try installOptimisticallyMoved(original, pool: fixture.pool)

        // Installed AFTER the fixture seeding, so the only
        // `pendingOperation`-inserting transaction it can refuse is the undo's
        // own write, and removed immediately after so the assertions below read
        // an unobstructed database.
        let refuser = InverseCommitRefuser()
        fixture.pool.add(transactionObserver: refuser, extent: .databaseLifetime)
        let restored = await AccountManager.shared.undoDestructiveAction(
            [original], accountId: fixture.accountId, originalOpType: .move,
            fromFolderPath: "Archive", toFolderPath: "INBOX", toFolderId: "\(fixture.accountId):INBOX"
        )
        fixture.pool.remove(transactionObserver: refuser)

        // Non-vacuity: the undo really reached its inverse insert and the COMMIT
        // of that very transaction was refused, exactly once. Without this the
        // silence below could be an undo that was refused before it ever wrote.
        #expect(refuser.refusals.withLock { $0 } == 1,
                "the refusal must land on the undo's own write, exactly once")

        // THE PROPERTY, on the results the API actually exposes. `undoMove` does
        // not throw: it catches the write failure and reports it by restoring
        // nothing, so an empty return IS the surfaced failure.
        #expect(restored.isEmpty,
                "a refused undo write must restore nothing, got \(restored)")

        let state = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: original.id), try PendingOperation.fetchAll(db))
        }
        #expect(state.1.isEmpty,
                "a refused commit must leave no durable inverse operation, got \(state.1.map(\.id))")
        // The header still sits at its pre-undo address — the rollback took the
        // optimistic restoration with it.
        #expect(state.0?.folderPath == "Archive")
        #expect(state.0?.folderId == "\(fixture.accountId):Archive")
        #expect(state.0?.isInInbox == false)

        // … and the diagnostic named none of it. `AppLogStore.append` enqueues
        // file I/O on an independent queue that no SQLite ROLLBACK retracts, so
        // a line emitted from inside the write would still be here — naming an
        // operation that never became durable.
        let log = AppLogStore.read(channel: .inbox)
        #expect(Self.queuedInverseFieldSets(in: log).isEmpty,
                "a phase=queuedInverse line survived a rolled-back undo write: \(log)")
    }
}
