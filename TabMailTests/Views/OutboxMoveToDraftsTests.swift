/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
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
        var draftsFolderId: String { "\(accountId):Drafts" }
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
        try pool.writeWithoutTransaction { db in
            var account = Account(emailAddress: "sender@example.com", displayName: "Sender", provider: .imap)
            account.id = accountId
            try account.insert(db)
            var drafts = Folder(name: "Drafts", path: "Drafts", role: .drafts, accountId: accountId)
            drafts.lastKnownUidValidity = 1
            try drafts.insert(db)
        }
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prior = current
            current = appDatabase
            return prior
        }
        return Fixture(pool: pool, directory: directory, previous: previous, accountId: accountId)
    }

    private func finish(_ fixture: Fixture, outboxId: String?) {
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
    }

    private func draftId(_ shape: Shape, _ fixture: Fixture) -> String {
        let stableId = "stable-\(UUID().uuidString)"
        switch shape {
        case .perEmailReply:
            return "reply:\(fixture.accountId):\(stableId)"
        case .ownReplyKey:
            return "\(Draft.freshReplyPrefix)\(UUID().uuidString):\(fixture.accountId):\(stableId)"
        case .newMessage, .failedRow, .pastHoldRow:
            return "new:\(UUID().uuidString)"
        }
    }

    private func draft(_ id: String, _ fixture: Fixture, body: String) -> Draft {
        let now = Date().timeIntervalSince1970
        return Draft(
            id: id, accountId: fixture.accountId,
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
            accountId: fixture.accountId,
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
        case .newMessage, .perEmailReply, .ownReplyKey:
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

    private func draftsEntries(_ fixture: Fixture) async throws -> [MessageHeader] {
        try await fixture.pool.read { db in
            try MessageHeader.filter(Column("folderId") == fixture.draftsFolderId).fetchAll(db)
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
        let outbox = try await send(fixture, draft(id, fixture, body: words), cursor: cursor, shape: shape)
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
        let listable = try await waitForListableEntry(fixture)
        #expect(listable.count == 1, "\(shape.rawValue): expected one listable Drafts entry, got \(listable.count)")
        guard listable.count == 1 else { return }
        #expect(listable[0].snippet.contains(words))
        let saves = try await serverSaves(fixture, id)
        #expect(saves.count == 1, "\(shape.rawValue): expected one server save, got \(saves.count)")
        #expect(saves.allSatisfy { $0.instanceEpoch == cursor.newEpoch })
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
        /// The row names no draft.
        case noDraftId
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
        case .noDraftId:
            break
        }
        let stateBefore = try await rowState(fixture, outbox.id)
        let rowBefore = try #require(stateBefore)
        let draftBefore = try await keptDraft(fixture, id)
        let savesBefore = try await serverSaves(fixture, id).count

        let result = AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(outbox.id)

        let expected: AccountManager.OutboxMoveToDraftsResult =
            refusal == .sending ? .refusedNotCancellable : .refusedNotReturned
        #expect(result == expected, "\(refusal.rawValue): \(result)")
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
}
