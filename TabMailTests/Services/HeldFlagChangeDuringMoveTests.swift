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
        let held = await manager.heldFlagChangesForTesting()[moved.id]
        #expect(held?.read == true)
        #expect(held?.flagged == nil)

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
        // The move left the queue with no result, and its row is still where the move put it.
        await manager.releaseMoveFollowers(of: forward)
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
        await manager.publishMoveFollowers(after: forward, result: result)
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

    /// Puts the row at `id` back in INBOX under its INBOX address (a move that left the queue
    /// with no result), optionally as a different email.
    private func putBackInInbox(_ fixture: Fixture, id: String, rfc822: String? = nil) async throws {
        try await fixture.pool.write { db in
            try MessageHeader.filter(Column("id") == id).updateAll(
                db,
                Column("folderId").set(to: "\(fixture.accountId):INBOX"),
                Column("folderPath").set(to: "INBOX"),
                Column("isInInbox").set(to: true),
                Column("observedUidValidity").set(to: 41))
            if let rfc822 {
                try MessageHeader.filter(Column("id") == id).updateAll(db, Column("rfc822MessageId").set(to: rfc822))
            }
        }
    }

    @Test("a move that left the queue with no result sends the held read where the email is now")
    @MainActor
    func noResultSendsTheReadWhereTheEmailIsNow() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)

        await manager.markRead([moved])
        try await fixture.pool.write { db in _ = try PendingOperation.deleteOne(db, key: forward.id) }
        try await putBackInInbox(fixture, id: moved.id)
        await manager.releaseMoveFollowers(of: forward)
        await manager.awaitWriteQueueDrain()

        let ops = try await flagOperations(fixture)
        #expect(ops.count == 1, "the held read was lost")
        guard ops.count == 1 else { await uninstall(fixture); return }
        #expect(ops[0].type == .markRead)
        #expect(ops[0].messageIds == ["101"])
        #expect(ops[0].folderPath == "INBOX")
        #expect(ops[0].observedUidValidity == 41)
        await uninstall(fixture)
    }

    @Test("a different email now at the held id never receives the held change, whichever way it is sent")
    @MainActor
    func aDifferentEmailAtTheIdNeverReceivesIt() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared

        // Sent where the email is now: the row there is another email.
        var moved = try await movedToArchive(fixture)
        let firstForward = try await moveOperation(fixture, inFlight: true)
        await manager.markRead([moved])
        try await fixture.pool.write { db in _ = try PendingOperation.deleteOne(db, key: firstForward.id) }
        try await putBackInInbox(fixture, id: moved.id, rfc822: "other@example.com")
        await manager.releaseMoveFollowers(of: firstForward)
        await manager.awaitWriteQueueDrain()
        #expect(try await flagOperations(fixture).isEmpty, "a held read reached another email after a no-result move")
        await uninstall(fixture)

        // Sent at the proven address: the re-keyed row is another email.
        let second = try await install()
        moved = try await movedToArchive(second)
        let forward = try await moveOperation(second, inFlight: true)
        await manager.markRead([moved])
        let result = try await finishMove(second, forward)
        try await second.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET rfc822MessageId = 'other@example.com' WHERE id = ?",
                           arguments: [self.newHeaderId])
        }
        await manager.publishMoveFollowers(after: forward, result: result)
        await manager.awaitWriteQueueDrain()
        #expect(try await flagOperations(second).isEmpty, "a held read reached another email at the proven address")
        await uninstall(second)

        // Sent after a move back: the row put back is another email.
        let third = try await install()
        moved = try await movedToArchive(third)
        _ = try await moveOperation(third, inFlight: false)
        await manager.markRead([moved])
        try await putBackInInbox(third, id: moved.id, rfc822: "other@example.com")
        await manager.resendHeldFlagChanges(ofHeaderIds: [moved.id])
        await manager.awaitWriteQueueDrain()
        #expect(try await flagOperations(third).isEmpty, "a held read reached another email after a move back")
        await uninstall(third)
    }

    @Test("an ordinary read or flag queued later on the same email replaces the held one")
    @MainActor
    func aLaterQueuedGestureReplacesTheHeldOne() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)

        await manager.markRead([moved])
        await manager.markFlagged([moved], flagged: true)
        try await fixture.pool.write { db in _ = try PendingOperation.deleteOne(db, key: forward.id) }
        try await putBackInInbox(fixture, id: moved.id)
        let back = try await fixture.pool.read { db in try #require(try MessageHeader.fetchOne(db, key: moved.id)) }
        await manager.markUnread([back])
        await manager.markFlagged([back], flagged: false)
        #expect(await manager.heldFlagChangesForTesting()[moved.id] == nil, "an older held change outlived a newer gesture")

        await manager.releaseMoveFollowers(of: forward)
        await manager.awaitWriteQueueDrain()
        let ops = try await flagOperations(fixture)
        #expect(ops.map(\.type) == [.markUnread, .markUnflagged], "the older held read or flag was sent after the newer gesture")
        await uninstall(fixture)
    }

    @Test("an ordinary read queued later on the same email replaces a held unread")
    @MainActor
    func aLaterQueuedReadReplacesAHeldUnread() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        let forward = try await moveOperation(fixture, inFlight: true)

        await manager.markRead([moved])
        await manager.markUnread([moved])
        try await fixture.pool.write { db in _ = try PendingOperation.deleteOne(db, key: forward.id) }
        try await putBackInInbox(fixture, id: moved.id)
        let back = try await fixture.pool.read { db in try #require(try MessageHeader.fetchOne(db, key: moved.id)) }
        await manager.markRead([back])
        #expect(await manager.heldFlagChangesForTesting()[moved.id] == nil, "an older held unread outlived a newer read")

        await manager.releaseMoveFollowers(of: forward)
        await manager.awaitWriteQueueDrain()
        let ops = try await flagOperations(fixture)
        #expect(ops.map(\.type) == [.markRead], "the older held unread was sent after the newer read")
        await uninstall(fixture)
    }

    @Test("an Undo that cancels a queued move sends the held read at the source")
    @MainActor
    func undoOfAQueuedMoveSendsTheReadAtTheSource() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        _ = try await moveOperation(fixture, inFlight: false)
        var original = moved
        original.folderId = "\(fixture.accountId):INBOX"
        original.folderPath = "INBOX"
        original.isInInbox = true
        original.observedUidValidity = 41

        await manager.markRead([moved])
        let restored = await manager.undoMove(
            accountId: fixture.accountId, forwardDestinationPath: "Archive",
            members: [UndoMember(header: original)])
        #expect(restored == [moved.id])
        await manager.awaitWriteQueueDrain()

        let ops = try await fixture.pool.read { db in try PendingOperation.fetchAll(db) }
        #expect(ops.count == 1, "the queued move was not cancelled, or the read not sent")
        guard ops.count == 1 else { await uninstall(fixture); return }
        #expect(ops[0].type == .markRead)
        #expect(ops[0].messageIds == ["101"])
        #expect(ops[0].folderPath == "INBOX")
        #expect(ops[0].observedUidValidity == 41)
        await uninstall(fixture)
    }

    @Test("an email with no Message-ID is not held: the read is refused, as before")
    @MainActor
    func noMessageIdIsNotHeld() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let moved = try await movedToArchive(fixture)
        _ = try await moveOperation(fixture, inFlight: true)
        _ = try await fixture.pool.write { db in
            try MessageHeader.filter(Column("id") == moved.id).updateAll(db, Column("rfc822MessageId").set(to: nil as String?))
        }
        let bare = try await fixture.pool.read { db in try #require(try MessageHeader.fetchOne(db, key: moved.id)) }

        await manager.markRead([bare])
        #expect(await manager.heldFlagChangesForTesting().isEmpty)
        #expect(try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: moved.id)?.isRead } == false)
        await uninstall(fixture)
    }

    // MARK: - Undo of an archive that marked the email read (#2079)

    /// An unread INBOX email (UID 101) archived through the list's swipe, or through Settings'
    /// "Archive old messages", with the read queued ahead of the move. Returns the archived row.
    @MainActor
    private func archiveUnread(
        _ fixture: Fixture, fromSettings: Bool = false, rfc822MessageId: String? = "undone@example.com"
    ) async throws -> MessageHeader {
        UndoService.shared.dismissAll()
        UserDefaults.standard.set(true, forKey: AccountManager.markReadOnArchiveDeleteKey)
        defer { UserDefaults.standard.removeObject(forKey: AccountManager.markReadOnArchiveDeleteKey) }
        var header = MessageHeader(
            messageId: "101", subject: "Undone", from: "Sender", fromAddress: "sender@example.com",
            to: "held@example.com", date: Date(), snippet: "body",
            folderId: "\(fixture.accountId):INBOX", accountId: fixture.accountId,
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = rfc822MessageId
        header.observedUidValidity = 41
        let unread = header
        let inbox = try await fixture.pool.write { db in
            try unread.insert(db)
            return try #require(try Folder.fetchOne(db, key: unread.folderId))
        }
        if fromSettings {
            let swept = await SettingsView.archiveOldMessagesAction(
                folders: [inbox], archiveCutoff: Date().addingTimeInterval(3600))
            #expect(swept == 1)
        } else {
            let list = InboxViewModel(folders: [inbox])
            #expect(list.archive(unread.id, stamp: list.displayStamp))
        }
        await AccountManager.shared.awaitWriteQueueDrain()
        let archived = try await row(fixture, unread.id)
        #expect(archived.folderPath == "Archive" && archived.isRead, "setup: archived and marked read")
        return archived
    }

    private func row(_ fixture: Fixture, _ id: String) async throws -> MessageHeader {
        try await fixture.pool.read { db in try #require(try MessageHeader.fetchOne(db, key: id)) }
    }

    private func operations(_ fixture: Fixture) async throws -> [PendingOperation] {
        try await fixture.pool.read { db in try PendingOperation.order(Column("queuePosition")).fetchAll(db) }
    }

    @MainActor
    private func undoAndSettle() async {
        await UndoService.shared.undo()
        await AccountManager.shared.awaitWriteQueueDrain()
    }

    @Test("Undo before the archive was sent brings the email back unread and sends the unread to the inbox address", arguments: [false, true])
    @MainActor
    func undoOfAQueuedArchiveIsUnread(fromSettings: Bool) async throws {
        let fixture = try await install()
        let archived = try await archiveUnread(fixture, fromSettings: fromSettings)
        await undoAndSettle()

        let back = try await row(fixture, archived.id)
        #expect(back.folderPath == "INBOX")
        #expect(!back.isRead, "the email came back read")
        let ops = try await operations(fixture)
        #expect(ops.map(\.type) == [.markRead, .markUnread])
        #expect(ops.allSatisfy { $0.messageIds == ["101"] && $0.folderPath == "INBOX" && $0.observedUidValidity == 41 })
        await uninstall(fixture)
    }

    @Test("Undo while the archive is being sent shows the email unread at once and sends the unread to its proven address, before the move back")
    @MainActor
    func undoOfAnInFlightArchiveIsUnread() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        let archived = try await archiveUnread(fixture)
        let forward = try await fixture.pool.write { db -> PendingOperation in
            var move = try #require(try PendingOperation.fetchAll(db).first { $0.type == .move })
            move.status = PendingStatus.inFlight.rawValue
            move.everAttempted = true
            try move.update(db)
            return move
        }
        await undoAndSettle()
        #expect(await manager.deferredMoveSuccessorCountForTesting() == 1, "setup: the move back waits for the archive")
        #expect(try await !row(fixture, archived.id).isRead)

        let result = try await finishMove(fixture, forward)
        await manager.publishMoveFollowers(after: forward, result: result)
        await manager.awaitWriteQueueDrain()

        #expect(try await !row(fixture, newHeaderId).isRead, "the email came back read")
        let ops = try await operations(fixture)
        #expect(ops.map(\.type) == [.markRead, .markUnread, .move])
        guard ops.count == 3 else { await uninstall(fixture); return }
        #expect(ops[1].messageIds == ["901"] && ops[1].folderPath == "Archive" && ops[1].observedUidValidity == 52)
        #expect(ops[2].messageIds == ["901"] && ops[2].destinationPath == "INBOX")
        await uninstall(fixture)
    }

    /// Nothing holds a change for an email with no Message-ID, so its unread has to go while the archive's
    /// address still names it: after the move back is queued, the row has no proven address until that move ends.
    @Test("Undo after the archive was sent brings an email with no Message-ID back unread, the unread queued before the move back")
    @MainActor
    func undoOfASentArchiveIsUnreadWithNoMessageID() async throws {
        let fixture = try await install()
        let manager = AccountManager.shared
        _ = try await archiveUnread(fixture, rfc822MessageId: nil)
        let forward = try await fixture.pool.read { db in
            try #require(try PendingOperation.fetchAll(db).first { $0.type == .move })
        }
        // As the drain does: the undo entry follows the email to its new address first.
        let result = try await finishMove(fixture, forward)
        UndoService.shared.applyRekeys(MailPointerMoves(result.applied.map(MailPointerMove.row)))
        await manager.publishMoveFollowers(after: forward, result: result)
        await manager.awaitWriteQueueDrain()
        #expect(try await row(fixture, newHeaderId).isRead, "setup: the archive ended with the email read")

        await undoAndSettle()

        let back = try await row(fixture, newHeaderId)
        #expect(back.folderPath == "INBOX", "the email is not back")
        #expect(!back.isRead, "the email came back read")
        let ops = try await operations(fixture)
        #expect(ops.map(\.type) == [.markRead, .markUnread, .move])
        guard ops.count == 3 else { await uninstall(fixture); return }
        #expect(ops[1].messageIds == ["901"] && ops[1].folderPath == "Archive" && ops[1].observedUidValidity == 52)
        #expect(ops[2].messageIds == ["901"] && ops[2].destinationPath == "INBOX")
        await uninstall(fixture)
    }

    @Test("a refused Undo leaves the archived email read, and never touches a different email at its address", arguments: [false, true])
    @MainActor
    func refusedUndoChangesNoReadState(replaced: Bool) async throws {
        let fixture = try await install()
        let archived = try await archiveUnread(fixture)
        // The archive ended with no new address named, so Undo cannot name the email; or a
        // different email has taken the row's address since.
        try await fixture.pool.write { db in
            if replaced {
                try MessageHeader.filter(Column("id") == archived.id).updateAll(
                    db, Column("rfc822MessageId").set(to: "other@example.com"))
            } else {
                _ = try PendingOperation.filter(Column("type") == OperationType.move.rawValue).deleteAll(db)
            }
        }
        await undoAndSettle()
        #expect(UndoService.shared.undoFailureMessage != nil, "setup: the Undo is refused")
        UndoService.shared.dismissUndoFailure()

        let after = try await row(fixture, archived.id)
        #expect(after.folderPath == "Archive")
        #expect(after.isRead, "a refused Undo left the email unread")
        #expect(try await operations(fixture).allSatisfy { $0.type != .markUnread })
        if replaced {
            #expect(await AccountManager.shared.heldFlagChangesForTesting().isEmpty, "a change is held for a different email")
        }
        await uninstall(fixture)
    }
}
