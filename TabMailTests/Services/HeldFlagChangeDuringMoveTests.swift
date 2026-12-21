/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// INVARIANT (#939): a read or flag the user makes on an email an IMAP move has put in its new
/// folder, before the server proved its address there, is never lost while the move is answered
/// with a new address, and never reaches any address but the one the provider proved. The row is
/// shown as the user set it; the change is sent once the move's COPYUID proves the new address,
/// ahead of any move held behind the same move.
@Suite("Read or flag during a pending IMAP move", .serialized, .processGlobalState)
struct HeldFlagChangeDuringMoveTests {
    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
    }

    @MainActor
    private func install(accountId: String = "held-flag") async throws -> Fixture {
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()
        await AccountManager.shared.clearHeldFlagChangesForTesting()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(path: directory.appendingPathComponent("held.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let old = current
            current = appDatabase
            return old
        }
        try await pool.write { db in
            var account = Account(emailAddress: "held@example.com", displayName: "Held", provider: .imap)
            account.id = accountId
            try account.insert(db)
            var inbox = Folder(name: "Inbox", path: "INBOX", role: .inbox, accountId: accountId)
            inbox.lastKnownUidValidity = 41
            try inbox.insert(db)
            var archive = Folder(name: "Archive", path: "Archive", role: .archive, accountId: accountId)
            archive.lastKnownUidValidity = 52
            try archive.insert(db)
        }
        return Fixture(pool: pool, directory: directory, previous: previous, accountId: accountId)
    }

    @MainActor
    private func uninstall(_ fixture: Fixture) async {
        await AccountManager.shared.awaitWriteQueueDrain()
        await AccountManager.shared.clearDeferredMoveSuccessorsForTesting()
        await AccountManager.shared.clearHeldFlagChangesForTesting()
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        InstalledTestDatabaseLifetime.finish(previous: fixture.previous, pool: fixture.pool, directory: fixture.directory)
    }

    /// An unread INBOX email with UID 101 that a move to Archive has optimistically put there: the
    /// row keeps its INBOX id and has no epoch until the move is answered.
    private func movedToArchive(_ fixture: Fixture) async throws -> MessageHeader {
        var header = MessageHeader(
            messageId: "101", subject: "Held", from: "Sender", fromAddress: "sender@example.com",
            to: "held@example.com", date: Date(), snippet: "body",
            folderId: "\(fixture.accountId):INBOX", accountId: fixture.accountId,
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "held@example.com"
        header.observedUidValidity = 41
        header.isRead = false
        let original = header
        try await fixture.pool.write { db in
            try original.insert(db)
            try MessageHeader.filter(Column("id") == original.id).updateAll(
                db,
                Column("folderId").set(to: "\(original.accountId):Archive"),
                Column("folderPath").set(to: "Archive"),
                Column("isInInbox").set(to: false),
                Column("observedUidValidity").set(to: nil as Int?))
        }
        return try await fixture.pool.read { db in try #require(try MessageHeader.fetchOne(db, key: original.id)) }
    }

    private func moveOperation(_ fixture: Fixture, inFlight: Bool) async throws -> PendingOperation {
        var operation = PendingOperation(
            type: .move, messageIds: ["101"], accountId: fixture.accountId,
            folderPath: "INBOX", destinationPath: "Archive", observedUidValidity: 41)
        if inFlight {
            operation.status = PendingStatus.inFlight.rawValue
            operation.everAttempted = true
        }
        let toInsert = operation
        return try await fixture.pool.write { db in try toInsert.inserted(db) }
    }

    /// The move answered with COPYUID 101 -> 901 in Archive (epoch 52), as the drain retires it.
    private func finishMove(_ fixture: Fixture, _ operation: PendingOperation) async throws -> MoveFinishResult {
        try await fixture.pool.write { db in
            let result = try MessageHeaderRekey.finishMove(
                operation,
                destinations: [ProvenDestinationAddress(
                    sourceProviderId: "101", destinationProviderId: "901", destinationUidValidity: 52)],
                addressChangesOnMove: true, accountScopedIds: false, copiedNothing: false, db: db)
            _ = try PendingOperation.deleteOne(db, key: operation.id)
            MessageHeaderRekey.publishAddressHandoffsAfterCommit(result.applied, in: db)
            return result
        }
    }

    private func flagOperations(_ fixture: Fixture) async throws -> [PendingOperation] {
        try await fixture.pool.read { db in
            try PendingOperation.order(Column("queuePosition")).fetchAll(db).filter { $0.type != .move }
        }
    }

    private var newHeaderId: String { MessageIdentity.headerId(accountId: "held-flag", folderPath: "Archive", messageId: "901") }

    @Test("a read made while the move is in flight is shown, held, and sent to the address COPYUID proves")
    @MainActor
    func readIsHeldThenSentToTheProvenAddress() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)

        await manager.markRead([moved])

        let shown = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: moved.id) }
        #expect(shown?.isRead == true, "the read was undone on screen")
        #expect(try await flagOperations(fixture).isEmpty, "a change went to the unproven address")
        #expect(await manager.heldFlagChangesForTesting()[moved.id] == AccountManager.HeldFlagChange(read: true, flagged: nil))

        let result = try await finishMove(fixture, forward)
        await manager.sendHeldFlagChanges(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        let ops = try await flagOperations(fixture)
        #expect(ops.count == 1)
        guard ops.count == 1 else { await uninstall(fixture); return }
        #expect(ops[0].type == .markRead)
        #expect(ops[0].messageIds == ["901"])
        #expect(ops[0].folderPath == "Archive")
        #expect(ops[0].observedUidValidity == 52)
        #expect(try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: self.newHeaderId)?.isRead } == true)
        #expect(await manager.heldFlagChangesForTesting().isEmpty)
        await uninstall(fixture)
    }

    @Test("the latest read and the flag are both kept and sent after a queued move is answered")
    @MainActor
    func latestReadAndFlagAreSent() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: false)

        await manager.markRead([moved])
        await manager.markFlagged([moved], flagged: true)
        await manager.markUnread([moved])
        let shown = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: moved.id) }
        #expect(shown?.isRead == false)
        #expect(shown?.isFlagged == true)
        #expect(try await flagOperations(fixture).isEmpty)

        let result = try await finishMove(fixture, forward)
        await manager.sendHeldFlagChanges(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        let ops = try await flagOperations(fixture)
        #expect(Set(ops.map(\.type)) == [.markUnread, .markFlagged])
        #expect(ops.count == 2)
        #expect(ops.allSatisfy { $0.messageIds == ["901"] && $0.folderPath == "Archive" && $0.observedUidValidity == 52 })
        await uninstall(fixture)
    }

    @Test("a move answered with no new address sends nothing and drops the held change")
    @MainActor
    func noProvenAddressSendsNothing() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)

        await manager.markFlagged([moved], flagged: true)
        try await fixture.pool.write { db in _ = try PendingOperation.deleteOne(db, key: forward.id) }
        await manager.sendHeldFlagChanges(after: forward, result: .empty)
        await manager.awaitWriteQueueDrain()

        #expect(try await flagOperations(fixture).isEmpty, "a change went to an unproven address")
        #expect(await manager.heldFlagChangesForTesting().isEmpty, "the dropped change is still held")
        await uninstall(fixture)
    }

    @Test("a different email re-seated at the proven address is never changed")
    @MainActor
    func reseatedEmailIsNotChanged() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)

        await manager.markRead([moved])
        let result = try await finishMove(fixture, forward)
        // An id reset re-seated another email at that id, under a new epoch, before the send.
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 77 WHERE path = 'Archive'")
            try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = 77 WHERE id = ?", arguments: [self.newHeaderId])
        }
        await manager.sendHeldFlagChanges(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        #expect(try await flagOperations(fixture).isEmpty, "the held read reached a re-seated email")
        await uninstall(fixture)
    }

    @Test("a move cancelled before it was sent puts the email back and sends the held read to its source")
    @MainActor
    func cancelledMoveSendsTheReadAtTheSource() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        _ = try await moveOperation(fixture, inFlight: false)

        await manager.markRead([moved])
        #expect(try await flagOperations(fixture).isEmpty)
        // Moved back before the move was sent: the queued move is cancelled and the email is back in INBOX.
        _ = await manager.move([moved], to: "INBOX")
        await manager.awaitWriteQueueDrain()

        let state = try await fixture.pool.read { db in (try MessageHeader.fetchOne(db, key: moved.id), try PendingOperation.fetchAll(db)) }
        #expect(state.0?.folderPath == "INBOX")
        #expect(state.1.count == 1, "the move was not cancelled, or the read not sent")
        guard state.1.count == 1 else { await uninstall(fixture); return }
        #expect(state.1[0].type == .markRead)
        #expect(state.1[0].messageIds == ["101"])
        #expect(state.1[0].folderPath == "INBOX")
        #expect(state.1[0].observedUidValidity == 41)
        #expect(await manager.heldFlagChangesForTesting().isEmpty)
        await uninstall(fixture)
    }

    @Test("a held read reaches the email before an Undo held behind the same move moves it back")
    @MainActor
    func heldReadIsQueuedBeforeTheHeldUndo() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)
        var original = moved
        original.folderId = "\(fixture.accountId):INBOX"
        original.folderPath = "INBOX"
        original.isInInbox = true
        original.observedUidValidity = 41

        await manager.markRead([moved])
        _ = await manager.undoMove(
            accountId: fixture.accountId, forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1)

        let result = try await finishMove(fixture, forward)
        // As the drain's publish step runs them.
        await manager.sendHeldFlagChanges(after: forward, result: result)
        await manager.materializeDeferredMoveSuccessors(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        let ops = try await fixture.pool.read { db in try PendingOperation.order(Column("queuePosition")).fetchAll(db) }
        #expect(ops.map(\.type) == [.markRead, .move], "the read is not ahead of the move back")
        guard ops.count == 2 else { await uninstall(fixture); return }
        #expect(ops[0].messageIds == ["901"])
        #expect(ops[0].folderPath == "Archive")
        #expect(ops[1].messageIds == ["901"])
        #expect(ops[1].destinationPath == "INBOX")
        await uninstall(fixture)
    }
}
