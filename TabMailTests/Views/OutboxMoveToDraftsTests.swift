/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The Outbox row's swipe (Cancel Send, or Move to Drafts once the hold has
/// passed or the send failed) returns the message to Drafts in the same write
/// as the cancellation, ALL OR NOTHING: either the row is gone and the message
/// is a listable Drafts entry with a server save queued, or nothing changed and
/// the row, its attachments and the kept draft are as they were.
///
/// Production throughout: the row write Send makes (`DraftStore.saveAsync`
/// through a `ComposeGenerationCursor`), a real held Outbox row, and
/// `AccountManager.cancelOutboxMessageReturningDraftConfirmed`, which the swipe
/// calls synchronously.
///
/// `.serialized` + `.processGlobalState`: rebinds `AppDatabase.shared`.
/// example.com addresses only; every instant derives from `Date()`.
@Suite("The Outbox swipe moves the message to Drafts", .serialized, .processGlobalState)
@MainActor
struct OutboxMoveToDraftsTests {
    /// How long the post-commit admission may take to make the entry listable.
    private static let listableWaitSeconds: TimeInterval = 10
    private static let listablePollMilliseconds = 20

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
        /// A second account, the From account a reply was changed to in compose.
        let otherAccountId: String
        var draftsFolderId: String { "\(accountId):Drafts" }
        var otherDraftsFolderId: String { "\(otherAccountId):Drafts" }
    }

    private func makeFixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let accountId = "outbox-move-\(UUID().uuidString)"
        let otherAccountId = "outbox-move-other-\(UUID().uuidString)"
        try pool.writeWithoutTransaction { db in
            for (id, address) in [(accountId, "sender@example.com"), (otherAccountId, "other@example.com")] {
                var account = Account(emailAddress: address, displayName: "Sender", provider: .imap)
                account.id = id
                try account.insert(db)
                var drafts = Folder(name: "Drafts", path: "Drafts", role: .drafts, accountId: id)
                drafts.lastKnownUidValidity = 1
                try drafts.insert(db)
            }
        }
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prior = current
            current = appDatabase
            return prior
        }
        return Fixture(
            pool: pool, directory: directory, previous: previous,
            accountId: accountId, otherAccountId: otherAccountId)
    }

    private func finish(_ fixture: Fixture, outboxId: String?) {
        PendingSendService.shared.dismiss()
        PendingSendService.shared.dismissUndoFailure()
        PendingSendService.shared.resetUndoOwnersForTesting()
        if let outboxId {
            try? FileManager.default.removeItem(
                at: OutboxMessage.attachmentsBaseDir.appendingPathComponent(outboxId, isDirectory: true))
        }
        InstalledTestDatabaseLifetime.finish(
            previous: fixture.previous, pool: fixture.pool, directory: fixture.directory)
    }

    /// The draft keys and row states the swipe meets.
    enum Shape: String, CaseIterable, Sendable {
        /// A new message (`new:{uuid}`), still inside its hold.
        case newMessage
        /// A reply on the per-email key (`reply:{accountId}:{stableId}`).
        case perEmailReply
        /// A reply on a key of its own (`reply+{uuid}:{accountId}:{stableId}`).
        case ownReplyKey
        /// A send that failed.
        case failedRow
        /// A queued send past its hold (offline or stuck).
        case pastHoldRow
        /// A reply on the per-email key of one account whose From account was
        /// changed in compose: the draft and the Outbox row carry the other account.
        case replyFromOtherAccount
    }

    /// The account the draft and the Outbox row belong to.
    private func sendingAccount(_ shape: Shape, _ fixture: Fixture) -> String {
        shape == .replyFromOtherAccount ? fixture.otherAccountId : fixture.accountId
    }

    private func draftId(_ shape: Shape, _ fixture: Fixture) -> String {
        let stableId = "stable-\(UUID().uuidString)"
        switch shape {
        case .perEmailReply, .replyFromOtherAccount:
            return "reply:\(fixture.accountId):\(stableId)"
        case .ownReplyKey:
            return "\(Draft.freshReplyPrefix)\(UUID().uuidString):\(fixture.accountId):\(stableId)"
        case .newMessage, .failedRow, .pastHoldRow:
            return "new:\(UUID().uuidString)"
        }
    }

    private func draft(_ id: String, _ fixture: Fixture, body: String, accountId: String? = nil) -> Draft {
        let now = Date().timeIntervalSince1970
        return Draft(
            id: id, accountId: accountId ?? fixture.accountId,
            toJSON: Draft.encodeStringArray(["recipient@example.com"]),
            ccJSON: Draft.encodeStringArray([]), bccJSON: Draft.encodeStringArray([]),
            subject: "Quarterly plan", body: body,
            replyToId: nil, isForward: false, editHistoryJSON: nil,
            createdAt: now, updatedAt: now)
    }

    /// Send: the row written through the compose's cursor, then the held Outbox
    /// row with an attachment directory on disk. `draftId` nil leaves the row
    /// naming no draft.
    private func send(
        _ fixture: Fixture, _ sent: Draft, cursor: ComposeGenerationCursor,
        shape: Shape = .newMessage, rowNamesDraft: Bool = true
    ) async throws -> OutboxMessage {
        _ = try await cursor.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(sent, epoch: epoch, expectedPredecessor: predecessor)
        }
        var outbox = OutboxMessage(
            accountId: sent.accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: sent.subject, body: sent.body))
        if rowNamesDraft {
            outbox.draftId = sent.id
            outbox.instanceEpoch = cursor.newEpoch
        }
        outbox.attachmentsDirName = outbox.id
        switch shape {
        case .pastHoldRow:
            outbox.holdUntil = Date().addingTimeInterval(-SyncConfig.outboxUndoHoldSeconds)
        case .failedRow:
            outbox.status = OutboxStatus.failed.rawValue
            outbox.errorMessage = "Server unavailable"
        case .newMessage, .perEmailReply, .ownReplyKey, .replyFromOtherAccount:
            outbox.holdUntil = Date().addingTimeInterval(
                SyncConfig.outboxUndoHoldSeconds + SyncConfig.outboxClaimBufferSeconds)
        }
        let dir = try #require(outbox.attachmentsDir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("attachment".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        let held = outbox
        try await fixture.pool.write { db in try held.insert(db) }
        return held
    }

    private func outboxRow(_ fixture: Fixture, _ id: String) async throws -> OutboxMessage? {
        try await fixture.pool.read { db in try OutboxMessage.fetchOne(db, key: id) }
    }

    private struct MissingKeptDraft: Error {}

    /// The Outbox row fields a refused swipe must leave as they were.
    private struct RowState: Equatable {
        let status: String
        let draftId: String?
        let instanceEpoch: String?
        let holdUntil: Date?
        let sentAt: Date?
        let attachmentsDirName: String?
    }

    private func rowState(_ fixture: Fixture, _ id: String) async throws -> RowState? {
        try await outboxRow(fixture, id).map {
            RowState(status: $0.status, draftId: $0.draftId, instanceEpoch: $0.instanceEpoch,
                     holdUntil: $0.holdUntil, sentAt: $0.sentAt, attachmentsDirName: $0.attachmentsDirName)
        }
    }

    private func keptDraft(_ fixture: Fixture, _ id: String) async throws -> Draft? {
        try await fixture.pool.read { db in try Draft.fetchOne(db, key: id) }
    }

    /// Every header in either account's Drafts folder.
    private func draftsEntries(_ fixture: Fixture) async throws -> [MessageHeader] {
        try await fixture.pool.read { db in
            try MessageHeader
                .filter([fixture.draftsFolderId, fixture.otherDraftsFolderId].contains(Column("folderId")))
                .fetchAll(db)
        }
    }

    private func serverSaves(_ fixture: Fixture, _ draftId: String) async throws -> [PendingOperation] {
        try await fixture.pool.read { db in
            try PendingOperation.fetchAll(db).filter { $0.draftId == draftId && $0.type == .saveDraft }
        }
    }

    /// Waits, bounded, for the Drafts entry to become listable: the Drafts list
    /// reads only entries the post-commit admission marked complete.
    private func waitForListableEntry(_ fixture: Fixture) async throws -> [MessageHeader] {
        let deadline = Date().addingTimeInterval(Self.listableWaitSeconds)
        while true {
            let listable = try await draftsEntries(fixture).filter { $0.headerComplete }
            if !listable.isEmpty || Date() >= deadline { return listable }
            try await Task.sleep(for: .milliseconds(Self.listablePollMilliseconds))
        }
    }

    private func attachmentDirExists(_ outbox: OutboxMessage) -> Bool {
        guard let dir = outbox.attachmentsDir else { return false }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.txt").path)
    }

    // MARK: - Moved

    @Test("The swipe removes the row and the message becomes a listable Drafts entry with a server save at its generation",
          arguments: Shape.allCases)
    func swipeMovesTheMessageToDrafts(_ shape: Shape) async throws {
        let fixture = try makeFixture()
        var outboxId: String?
        defer { finish(fixture, outboxId: outboxId) }
        let id = draftId(shape, fixture)
        let words = "Here are the numbers for next quarter."
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let sendingId = sendingAccount(shape, fixture)
        // Send keeps two attachment copies: the draft's, which the message keeps
        // in Drafts, and the Outbox row's, which the move removes.
        let draftDir = "outbox-move-draft-\(UUID().uuidString)"
        defer { DraftAttachmentStorage.deleteAttachments(dirName: draftDir) }
        let attachmentBytes = Data("Figures for the plan.".utf8)
        try DraftAttachmentStorage.saveAttachments(
            [DraftAttachment(filename: "figures.txt", mimeType: "text/plain", data: attachmentBytes)],
            dirName: draftDir)
        var sent = draft(id, fixture, body: words, accountId: sendingId)
        sent.attachmentsDirName = draftDir
        let outbox = try await send(fixture, sent, cursor: cursor, shape: shape)
        outboxId = outbox.id

        let result = AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(outbox.id)

        #expect(result == .moved, "\(shape.rawValue): \(result)")
        let rowAfter = try await outboxRow(fixture, outbox.id)
        #expect(rowAfter == nil)
        #expect(!attachmentDirExists(outbox), "the cancelled row's attachments must be removed")
        let keptAfter = try await keptDraft(fixture, id)
        let kept = try #require(keptAfter)
        #expect(kept.body == words)
        #expect(kept.instanceEpoch == cursor.newEpoch, "the move must keep the row's generation")
        #expect(kept.attachmentsDirName == draftDir, "the message must keep its attachments in Drafts")
        let reopened = try DraftAttachmentStorage.loadAttachments(dirName: kept.attachmentsDirName)
        let reopenedBytes = reopened.map(\.data)
        #expect(reopenedBytes == [attachmentBytes], "\(shape.rawValue): the draft's attachment must reopen")
        let listable = try await waitForListableEntry(fixture)
        #expect(listable.count == 1, "\(shape.rawValue): expected one listable Drafts entry, got \(listable.count)")
        guard listable.count == 1 else { return }
        #expect(listable[0].snippet.contains(words))
        #expect(listable[0].folderId == "\(sendingId):Drafts",
                "\(shape.rawValue): the entry belongs in the sending account's Drafts")
        let saves = try await serverSaves(fixture, id)
        #expect(saves.count == 1, "\(shape.rawValue): expected one server save, got \(saves.count)")
        #expect(saves.allSatisfy { $0.instanceEpoch == cursor.newEpoch && $0.accountId == sendingId })
    }

    // MARK: - Refused: nothing changes

    /// Why the move cannot be confirmed.
    enum Refusal: String, CaseIterable, Sendable {
        /// The send is on the wire.
        case sending
        /// The kept draft row was evicted.
        case keptDraftEvicted
        /// The kept draft row was deleted through its uploaded copy's Drafts entry.
        case keptDraftDeletedThroughUploadedCopy
        /// The return's server save cannot be written.
        case serverSaveRefused
        /// The kept row's own save through the draft store cannot be written
        /// (the Drafts admission alone may not stand in for it).
        case keptDraftSaveRefused
        /// The account has no folder with the Drafts role (#1201).
        case noDraftsFolder
        /// The row names no draft.
        case noDraftId
        /// The row names its draft but no generation.
        case noEpoch
        /// The kept draft is present but of another generation.
        case keptDraftOtherGeneration
        /// The row is already gone.
        case absent
        /// The provider already accepted the send.
        case sent
        /// The write fails at its commit.
        case commitRefused
    }

    @Test("A swipe that cannot return the message to Drafts changes nothing: the row, its attachments and the kept draft stay",
          arguments: Refusal.allCases)
    func refusedSwipeChangesNothing(_ refusal: Refusal) async throws {
        let fixture = try makeFixture()
        var outboxId: String?
        defer { finish(fixture, outboxId: outboxId) }
        let id = draftId(.newMessage, fixture)
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let outbox = try await send(
            fixture, draft(id, fixture, body: "Words that must not be lost."), cursor: cursor,
            rowNamesDraft: refusal != .noDraftId)
        outboxId = outbox.id

        switch refusal {
        case .sending:
            try await fixture.pool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ? WHERE id = ?",
                    arguments: [OutboxStatus.sending.rawValue, outbox.id])
            }
        case .keptDraftEvicted:
            _ = try await fixture.pool.write { db in try Draft.deleteOne(db, key: id) }
        case .keptDraftDeletedThroughUploadedCopy:
            // The kept row was uploaded as UID uploadedUid in Drafts; the user
            // deletes that Drafts entry (InboxViewModel.deleteDraftMessage).
            let uploadedUid = 42
            try await fixture.pool.write { db in
                guard var uploaded = try Draft.fetchOne(db, key: id) else { throw MissingKeptDraft() }
                uploaded.serverDraftId = String(uploadedUid)
                uploaded.serverDraftFolderPath = "Drafts"
                uploaded.serverDraftUidValidity = 1
                try uploaded.update(db)
            }
            let deleted = await AccountManager.shared.queueDraftDelete(
                identity: .imap(folder: "Drafts", uidValidity: 1, uid: uploadedUid),
                accountId: fixture.accountId, folderPath: "Drafts",
                draftId: id, instanceEpoch: cursor.newEpoch, deleteOwnedLocalDraft: true)
            let remainingKept = try await keptDraft(fixture, id)
            try #require(deleted && remainingKept == nil,
                         "precondition: the delete removed the held kept row")
        case .serverSaveRefused:
            try await fixture.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_draft_save BEFORE INSERT ON pendingOperation
                    BEGIN SELECT RAISE(ABORT, 'refused for the test'); END
                    """)
            }
        case .keptDraftSaveRefused:
            try await fixture.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_kept_draft_save BEFORE UPDATE ON draft
                    BEGIN SELECT RAISE(ABORT, 'refused for the test'); END
                    """)
            }
        case .noDraftsFolder:
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE folder SET role = ? WHERE role = ?",
                               arguments: [FolderRole.custom.rawValue, FolderRole.drafts.rawValue])
            }
        case .noDraftId:
            break
        case .noEpoch:
            try await fixture.pool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET instanceEpoch = NULL WHERE id = ?", arguments: [outbox.id])
            }
        case .keptDraftOtherGeneration:
            try await fixture.pool.write { db in
                try db.execute(
                    sql: "UPDATE draft SET instanceEpoch = ? WHERE id = ?", arguments: [UUID().uuidString, id])
            }
        case .absent:
            _ = try await fixture.pool.write { db in try OutboxMessage.deleteOne(db, key: outbox.id) }
        case .sent:
            try await fixture.pool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET sentAt = ? WHERE id = ?",
                    arguments: [Date(), outbox.id])
            }
        case .commitRefused:
            fixture.pool.add(transactionObserver: CommitRefuser(), extent: .databaseLifetime)
        }
        let rowBefore = try await rowState(fixture, outbox.id)
        try #require((rowBefore == nil) == (refusal == .absent), "precondition: the row is present unless absent")
        let draftBefore = try await keptDraft(fixture, id)
        let savesBefore = try await serverSaves(fixture, id).count

        let (result, posted) = countingChangePosts {
            AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(outbox.id)
        }

        // Not cancellable, or the write's outcome is not confirmed: the general
        // refusal. Otherwise the row was read as queued, so it may still be sent.
        let notCancellable: Set<Refusal> = [.sending, .absent, .sent, .commitRefused]
        let expected: AccountManager.OutboxMoveToDraftsResult =
            notCancellable.contains(refusal) ? .refusedNotCancellable : .refusedNotReturned(willSend: true)
        #expect(result == expected, "\(refusal.rawValue): \(result)")
        #expect(posted == 0, "\(refusal.rawValue): a refusal changed nothing, so it must announce no change")
        let stateAfter = try await rowState(fixture, outbox.id)
        #expect(stateAfter == rowBefore,
                "\(refusal.rawValue): the row must stay as it was")
        #expect(attachmentDirExists(outbox), "\(refusal.rawValue): the attachments must stay")
        let draftAfter = try await keptDraft(fixture, id)
        #expect(draftAfter?.updatedAt == draftBefore?.updatedAt
                    && draftAfter?.instanceEpoch == draftBefore?.instanceEpoch,
                "\(refusal.rawValue): the kept draft must be untouched")
        let entriesAfter = try await draftsEntries(fixture)
        #expect(entriesAfter.isEmpty, "\(refusal.rawValue): a Drafts entry was written")
        let savesAfter = try await serverSaves(fixture, id).count
        #expect(savesAfter == savesBefore)
    }

    /// Refuses the commit of any write that deletes an Outbox row.
    private final class CommitRefuser: TransactionObserver, Sendable {
        struct Refused: Error {}
        private let deletingOutbox = Mutex(false)
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            if case .delete(let table) = eventKind { return table == OutboxMessage.databaseTableName }
            return false
        }
        func databaseDidChange(with event: DatabaseEvent) { deletingOutbox.withLock { $0 = true } }
        func databaseWillCommit() throws {
            if deletingOutbox.withLock({ $0 }) { throw Refused() }
        }
        func databaseDidCommit(_ db: Database) { deletingOutbox.withLock { $0 = false } }
        func databaseDidRollback(_ db: Database) { deletingOutbox.withLock { $0 = false } }
    }

    /// Runs `body` and counts the change notices posted while it runs: the ones a
    /// committed cancellation posts for the Outbox, the Inbox and the original.
    private func countingChangePosts<T>(_ body: () -> T) -> (T, Int) {
        let posts = Mutex(0)
        let names: [Notification.Name] = [.backgroundDataDidChange, .inboxDataDidChange, .messageDataDidChange]
        let tokens = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                posts.withLock { $0 += 1 }
            }
        }
        defer { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
        let value = body()
        return (value, posts.withLock { $0 })
    }

    // MARK: - The refusal's text follows the row as the write read it

    /// The row on screen lags the database until the list refreshes.
    enum StatusLag: String, CaseIterable, Sendable {
        /// Shown failed; the user's Retry already queued it again.
        case retriedAfterRender
        /// Shown queued; a send failure already parked it as failed.
        case failedAfterRender
    }

    @Test("A refused move says the message may still be sent exactly when the write read it as queued",
          arguments: StatusLag.allCases)
    func refusalTextFollowsTheStatusTheWriteRead(_ lag: StatusLag) async throws {
        let fixture = try makeFixture()
        var outboxId: String?
        defer { finish(fixture, outboxId: outboxId) }
        let id = draftId(.newMessage, fixture)
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let shown: Shape = lag == .retriedAfterRender ? .failedRow : .newMessage
        let outbox = try await send(
            fixture, draft(id, fixture, body: "Words that must not be lost."), cursor: cursor, shape: shown)
        outboxId = outbox.id
        // A future hold keeps the drain from claiming the row while the test runs.
        let hold = Date().addingTimeInterval(SyncConfig.outboxUndoHoldSeconds + SyncConfig.outboxClaimBufferSeconds)
        try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE outboxMessage SET holdUntil = ? WHERE id = ?", arguments: [hold, outbox.id])
        }
        // The kept draft is gone, so the move is refused.
        _ = try await fixture.pool.write { db in try Draft.deleteOne(db, key: id) }
        switch lag {
        case .retriedAfterRender:
            let retried = AccountManager.shared.retryOutboxMessage(outbox.id)
            try #require(retried, "precondition: Retry queued the row again")
        case .failedAfterRender:
            try await fixture.pool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ? WHERE id = ?",
                    arguments: [OutboxStatus.failed.rawValue, outbox.id])
            }
        }
        let durableBefore = try await rowState(fixture, outbox.id)
        let controller = OutboxActionController()

        controller.attemptDestructive(
            messageId: outbox.id,
            presentedAction: .moveToDrafts,
            status: outbox.outboxStatus,
            sentAt: nil,
            holdUntil: hold,
            at: hold.addingTimeInterval(1),
            cancelConfirmed: {
                AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(outbox.id)
            })

        let expectedWillSend = lag == .retriedAfterRender
        #expect(controller.failure == .moveToDraftsNotConfirmed(willSend: expectedWillSend), "\(lag.rawValue)")
        let durableAfter = try await rowState(fixture, outbox.id)
        #expect(durableAfter == durableBefore, "\(lag.rawValue): the row must stay as it was")
        let expectedStatus = expectedWillSend ? OutboxStatus.queued.rawValue : OutboxStatus.failed.rawValue
        #expect(durableAfter?.status == expectedStatus)
    }

    // MARK: - The same send's Undo toast

    /// Where the swipe's toast check is pointed.
    enum ToastCase: String, CaseIterable, Sendable {
        /// The moved row's own toast: taken down.
        case sameRowMoved
        /// The swipe was refused because the draft could not be returned: the toast stays.
        case sameRowRefused
        /// The swipe was refused because the send is under way: the toast stays.
        case sameRowNotCancellable
        /// Another send's toast: it stays.
        case otherRowMoved
    }

    /// After a confirmed swipe of a row, that row's Undo toast is gone, so a
    /// later Undo tap cannot report "may already be sending" for a message now
    /// in Drafts; a refused swipe, or a swipe of another row, leaves the toast.
    @Test("A confirmed move takes down that send's Undo toast; a refusal or another send's toast is left",
          arguments: ToastCase.allCases)
    func moveTakesDownOnlyItsOwnToast(_ toastCase: ToastCase) async throws {
        let fixture = try makeFixture()
        var outboxId: String?
        var otherOutboxId: String?
        defer {
            finish(fixture, outboxId: outboxId)
            if let otherOutboxId {
                try? FileManager.default.removeItem(
                    at: OutboxMessage.attachmentsBaseDir.appendingPathComponent(otherOutboxId, isDirectory: true))
            }
        }
        let id = draftId(.newMessage, fixture)
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        let outbox = try await send(fixture, draft(id, fixture, body: "Swiped message."), cursor: cursor)
        outboxId = outbox.id
        var toastRow = outbox
        var toastDraftId = id
        var toastEpoch = cursor.newEpoch
        switch toastCase {
        case .sameRowMoved:
            break
        case .sameRowRefused:
            _ = try await fixture.pool.write { db in try Draft.deleteOne(db, key: id) }
        case .sameRowNotCancellable:
            break
        case .otherRowMoved:
            let otherId = draftId(.newMessage, fixture)
            let otherCursor = ComposeGenerationCursor(
                newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
            let other = try await send(
                fixture, draft(otherId, fixture, body: "Another message."), cursor: otherCursor)
            otherOutboxId = other.id
            toastRow = other
            toastDraftId = otherId
            toastEpoch = otherCursor.newEpoch
        }
        PendingSendService.shared.present(
            outboxId: toastRow.id, draftId: toastDraftId, instanceEpoch: toastEpoch,
            toSummary: "To: recipient@example.com", holdUntil: toastRow.holdUntil)
        if toastCase == .sameRowNotCancellable {
            // A drain claimed the row after the swipe was offered.
            try await fixture.pool.write { db in
                try db.execute(
                    sql: "UPDATE outboxMessage SET status = ? WHERE id = ?",
                    arguments: [OutboxStatus.sending.rawValue, outbox.id])
            }
        }
        let controller = OutboxActionController()

        controller.attemptDestructive(
            messageId: outbox.id,
            presentedAction: .cancelSend,
            status: outbox.outboxStatus,
            sentAt: nil,
            holdUntil: outbox.holdUntil,
            at: Date(),
            cancelConfirmed: {
                AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(outbox.id)
            })

        let shownId = PendingSendService.shared.current?.id
        switch toastCase {
        case .sameRowMoved:
            #expect(controller.failure == nil, "precondition: the move was confirmed")
            #expect(shownId == nil, "the moved send's toast must be taken down")
            let undone = PendingSendService.shared.tapToastUndo()
            #expect(undone == nil)
            #expect(PendingSendService.shared.undoFailureMessage == nil,
                    "a later Undo tap must not report a failure for a message now in Drafts")
        case .sameRowRefused:
            #expect(controller.failure == .moveToDraftsNotConfirmed(willSend: true))
            #expect(shownId == outbox.id, "a refused move must leave the toast")
        case .sameRowNotCancellable:
            #expect(controller.failure == .destructiveNotConfirmed)
            #expect(shownId == outbox.id, "a refused cancellation must leave the toast")
        case .otherRowMoved:
            #expect(controller.failure == nil, "precondition: the move was confirmed")
            #expect(shownId == toastRow.id, "another send's toast must be left")
        }
    }
}
