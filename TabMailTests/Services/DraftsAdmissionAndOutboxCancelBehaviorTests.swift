/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import os
import Testing
@testable import TabMail

/// What `AccountManager.queueDraftSave` and
/// `AccountManager.discardOutboxMessageConfirmed` do, pinned before their
/// database writes were split out to be shared with the confirmed Undo Send.
/// The same assertions must hold before and after that split.
///
/// `.serialized` + `.processGlobalState`: rebinds `AppDatabase.shared`.
/// example.com addresses only; every instant derives from `Date()`.
@Suite("Drafts admission and Outbox cancellation behaviour", .serialized, .processGlobalState)
struct DraftsAdmissionAndOutboxCancelBehaviorTests {
    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
    }

    private func makeFixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let accountId = "admission-\(UUID().uuidString)"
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

    private func finish(_ fixture: Fixture) {
        InstalledTestDatabaseLifetime.finish(
            previous: fixture.previous, pool: fixture.pool, directory: fixture.directory)
    }

    private func insertDraft(_ fixture: Fixture, epoch: String?) throws -> Draft {
        let now = Date().timeIntervalSince1970
        var draft = Draft(
            id: "draft-\(UUID().uuidString)", accountId: fixture.accountId,
            toJSON: Draft.encodeStringArray(["recipient@example.com"]),
            ccJSON: Draft.encodeStringArray(["copy@example.com"]), bccJSON: Draft.encodeStringArray([]),
            subject: "Status update", body: "The status for this week.",
            replyToId: nil, isForward: false, editHistoryJSON: nil,
            createdAt: now, updatedAt: now)
        draft.instanceEpoch = epoch
        let row = draft
        try fixture.pool.write { db in try row.insert(db) }
        return row
    }

    private func insertOutbox(
        _ fixture: Fixture, status: OutboxStatus = .queued, sentAt: Date? = nil
    ) throws -> OutboxMessage {
        var outbox = OutboxMessage(
            accountId: fixture.accountId,
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Held", body: "Held body"))
        outbox.status = status.rawValue
        outbox.sentAt = sentAt
        outbox.holdUntil = Date().addingTimeInterval(SyncConfig.outboxUndoHoldSeconds)
        let row = outbox
        try fixture.pool.write { db in try row.insert(db) }
        return row
    }

    @Test("queueDraftSave writes a visible Drafts header, its body and a server save at the row's generation")
    func queueDraftSaveWritesHeaderBodyAndOperation() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let epoch = UUID().uuidString
        let draft = try insertDraft(fixture, epoch: epoch)

        #expect(await AccountManager.shared.queueDraftSave(draftId: draft.id, accountId: fixture.accountId) == .queued)

        let headerId = PendingOperation.draftPlaceholderHeaderPK(
            accountId: fixture.accountId, draftsFolderPath: "Drafts", draftId: draft.id, instanceEpoch: epoch)
        let (header, body, ops) = try await fixture.pool.read { db in
            (try MessageHeader.fetchOne(db, key: headerId),
             try MessageBody.filter(Column("id") == headerId).fetchOne(db),
             try PendingOperation.fetchAll(db).filter { $0.draftId == draft.id })
        }
        let written = try #require(header)
        #expect(written.folderId == "\(fixture.accountId):Drafts")
        #expect(written.subject == "Status update")
        #expect(written.snippet.contains("The status for this week."))
        #expect(written.isRead)
        #expect(written.headerComplete)
        #expect(body?.htmlContent?.contains("The status for this week.") == true)
        #expect(ops.count == 1)
        guard ops.count == 1 else { return }
        #expect(ops[0].type == .saveDraft)
        #expect(ops[0].instanceEpoch == epoch)
        #expect(ops[0].folderPath == "Drafts")
    }

    @Test("queueDraftSave refuses a row that is absent or has no generation, writing nothing")
    func queueDraftSaveRefusesWithoutRowOrGeneration() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unstamped = try insertDraft(fixture, epoch: nil)

        #expect(await AccountManager.shared.queueDraftSave(draftId: "draft-absent", accountId: fixture.accountId) == .refused)
        #expect(await AccountManager.shared.queueDraftSave(draftId: unstamped.id, accountId: fixture.accountId) == .refused)
        let (headers, ops) = try await fixture.pool.read { db in
            (try MessageHeader.fetchCount(db), try PendingOperation.fetchCount(db))
        }
        #expect(headers == 0)
        #expect(ops == 0)
    }

    @Test("queueDraftSave refuses a row owned by another account")
    func queueDraftSaveRefusesOtherAccount() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let draft = try insertDraft(fixture, epoch: UUID().uuidString)
        #expect(await AccountManager.shared.queueDraftSave(draftId: draft.id, accountId: "other-account") == .refused)
        #expect(try await fixture.pool.read { db in try PendingOperation.fetchCount(db) } == 0)
    }

    /// #1201: the entry used to go into a folder named "Drafts" that the account does not have, so the
    /// draft was in no list and Save looked as if it had worked.
    @Test("queueDraftSave on an account with no Drafts folder says so, writes nothing and keeps the draft",
          arguments: [false, true])
    func queueDraftSaveNeedsADraftsFolder(folderWithoutRole: Bool) async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        try await fixture.pool.write { db in
            _ = try Folder.filter(Column("role") == FolderRole.drafts.rawValue).deleteAll(db)
            // Drafts set to None in Folder Roles: the folder is there, without the role.
            if folderWithoutRole { try Folder(name: "Drafts", path: "Drafts", role: .custom, accountId: fixture.accountId).insert(db) }
        }
        let draft = try insertDraft(fixture, epoch: UUID().uuidString)

        #expect(await AccountManager.shared.queueDraftSave(draftId: draft.id, accountId: fixture.accountId) == .noDraftsFolder)

        let (headers, bodies, ops, kept) = try await fixture.pool.read { db in
            (try MessageHeader.fetchCount(db), try MessageBody.fetchCount(db),
             try PendingOperation.fetchCount(db), try Draft.fetchOne(db, key: draft.id))
        }
        #expect(headers == 0 && bodies == 0 && ops == 0, "nothing is written")
        #expect(kept?.body == "The status for this week.", "the draft itself is kept")
    }

    @Test("discardOutboxMessageConfirmed deletes a held row and refuses a sending, sent or absent one")
    func discardOutboxMessageConfirmedCancelsOnlyHeldRows() throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let held = try insertOutbox(fixture)
        let sending = try insertOutbox(fixture, status: .sending)
        let sent = try insertOutbox(fixture, sentAt: Date().addingTimeInterval(-60))

        #expect(AccountManager.shared.discardOutboxMessageConfirmed(held.id))
        #expect(!AccountManager.shared.discardOutboxMessageConfirmed(sending.id))
        #expect(!AccountManager.shared.discardOutboxMessageConfirmed(sent.id))
        #expect(!AccountManager.shared.discardOutboxMessageConfirmed("outbox-absent"))
        let remaining = try fixture.pool.read { db in try OutboxMessage.fetchAll(db).map(\.id) }
        #expect(Set(remaining) == [sending.id, sent.id])
    }

    // MARK: - Delete on a chat's "Not sent" bubble

    /// A send that failed for good, with the draft it kept.
    private struct Unsent {
        let draft: Draft
        let outboxId: String
    }

    /// Where the kept draft's server copy is.
    enum Copy: CaseIterable {
        case imap, gmail, outlook

        var kind: DraftRuntimeIdentityKind {
            switch self {
            case .imap: .imap
            case .gmail: .gmail
            case .outlook: .outlook
            }
        }
        var serverId: String { self == .imap ? "7" : "server-copy" }
        /// The id its entry in the Drafts list carries: in Gmail that of the message in the draft, not the draft's own.
        var listedId: String { self == .gmail ? "message-in-the-draft" : serverId }
    }

    private func insertUnsent(
        _ fixture: Fixture, copy: Copy? = nil, status: OutboxStatus = .failed, sentAt: Date? = nil,
        attachmentsDirName: String? = nil, change: (inout Draft) -> Void = { _ in }
    ) throws -> Unsent {
        let epoch = UUID().uuidString
        var draft = try insertDraft(fixture, epoch: epoch)
        draft.attachmentsDirName = attachmentsDirName
        if let copy {
            draft.serverDraftId = copy.serverId
            if copy == .gmail { draft.serverDraftMessageId = copy.listedId }
            if copy == .imap {
                draft.serverDraftFolderPath = "Drafts"
                draft.serverDraftUidValidity = 1
            }
        }
        change(&draft)
        var outbox = try insertOutbox(fixture, status: status, sentAt: sentAt)
        outbox.draftId = draft.id
        outbox.instanceEpoch = epoch
        let (kept, row) = (draft, outbox)
        try fixture.pool.write { db in
            try kept.update(db)
            try row.update(db)
            try ChatTurn(
                id: "turn-1", timestamp: 1000, role: "user", content: "chat_converse", userMessage: "Shorter, please",
                type: "normal", chars: 15, renderedContent: nil, sessionId: "compose:\(kept.id)", remindersSnapshot: nil,
                emailContextJSON: nil, thinkingContent: nil).insert(db)
            guard let copy else { return }
            try MessageHeader(
                messageId: copy.listedId, subject: kept.subject, from: "Sender", fromAddress: "sender@example.com",
                to: "recipient@example.com", date: Date(), snippet: "", folderId: "\(fixture.accountId):Drafts",
                accountId: fixture.accountId, folderPath: "Drafts", isInInbox: false).insert(db)
        }
        return Unsent(draft: draft, outboxId: outbox.id)
    }

    private struct Left {
        let draft: Draft?
        let outbox: OutboxMessage?
        let turns: Int
        let headers: [String]
        let removals: [PendingOperation]
    }

    private func left(_ fixture: Fixture, _ unsent: Unsent) throws -> Left {
        try fixture.pool.read { db in
            Left(draft: try Draft.fetchOne(db, key: unsent.draft.id),
                 outbox: try OutboxMessage.fetchOne(db, key: unsent.outboxId),
                 turns: try ChatTurn.fetchCount(db),
                 headers: try MessageHeader.fetchAll(db).map(\.messageId),
                 removals: try PendingOperation.fetchAll(db).filter { $0.type == .deleteDraft })
        }
    }

    private func delete(_ fixture: Fixture, _ unsent: Unsent, kind: DraftRuntimeIdentityKind?) throws -> String? {
        try fixture.pool.write { db in
            try AccountManager.deleteHeldOutboxRowAndDraft(
                db: db, messageId: unsent.outboxId, draftKinds: kind.map { [fixture.accountId: $0] } ?? [:])
        }.draftDir
    }

    @Test("Delete on a failed send removes the Outbox row and its draft with its attachments, so nothing comes back in Drafts")
    func deleteRemovesTheDraftOnlyOnThePhone() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let dir = "unsent-delete-\(UUID().uuidString)"
        defer { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
        try DraftAttachmentStorage.saveAttachments(
            [DraftAttachment(filename: "plan.txt", mimeType: "text/plain", data: Data("The plan.".utf8))], dirName: dir)
        let unsent = try insertUnsent(fixture, attachmentsDirName: dir)
        // The Outbox row's own files.
        let sendFiles = OutboxMessage.attachmentsBaseDir.appendingPathComponent(dir, isDirectory: true)
        try FileManager.default.createDirectory(at: sendFiles, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sendFiles) }
        try await fixture.pool.write { db in
            _ = try OutboxMessage.filter(key: unsent.outboxId).updateAll(db, Column("attachmentsDirName").set(to: dir))
        }
        #expect(try left(fixture, unsent).draft != nil, "control")
        #expect(try !DraftAttachmentStorage.loadAttachments(dirName: dir).isEmpty, "control")
        let refreshes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .inboxDataDidChange, object: nil, queue: nil) { _ in refreshes.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        await AccountManager.shared.deleteUnsentMessage(unsent.outboxId)

        #expect(refreshes.withLock { $0 } > 0, "the Drafts list on screen reads again")
        #expect(!FileManager.default.fileExists(atPath: sendFiles.path))

        let after = try left(fixture, unsent)
        #expect(after.outbox == nil)
        #expect(after.draft == nil)
        #expect(after.turns == 0)
        #expect(after.removals.isEmpty, "no server copy, nothing to remove there")
        #expect((try? DraftAttachmentStorage.loadAttachments(dirName: dir))?.isEmpty ?? true)
    }

    @Test("Delete on a failed send whose draft is on the server queues the copy's final removal in the same write",
          arguments: Copy.allCases)
    func deleteRemovesTheServerCopy(copy: Copy) throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture, copy: copy, attachmentsDirName: "kept-files")

        #expect(try delete(fixture, unsent, kind: copy.kind) == "kept-files", "the files to remove after the write")

        let after = try left(fixture, unsent)
        #expect(after.outbox == nil && after.draft == nil && after.turns == 0)
        #expect(after.headers == (copy == .gmail ? [copy.listedId] : []),
                "its entry in the Drafts list goes too, in Gmail with the next sync")
        #expect(after.removals.map(\.messageIds) == [[copy.serverId]])
        #expect(after.removals.map(\.folderPath) == ["Drafts"])
        #expect(after.removals.map(\.draftServerUidValidity) == [copy == .imap ? 1 : nil])
    }

    /// Why a server copy's address can't be proved.
    enum Unproved: CaseIterable { case notConnected, renumbered, noDraftsFolder }

    @Test("A server copy whose address can't be proved keeps its draft: the Outbox row goes, and nothing is removed on the server",
          arguments: Unproved.allCases)
    func deleteKeepsADraftItCannotAddress(why: Unproved) throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let copy: Copy = why == .noDraftsFolder ? .gmail : .imap
        let unsent = try insertUnsent(fixture, copy: copy) { if why == .renumbered { $0.serverDraftUidValidity = 2 } }
        if why == .noDraftsFolder {
            try fixture.pool.write { db in
                _ = try Folder.filter(Column("role") == FolderRole.drafts.rawValue)
                    .updateAll(db, Column("role").set(to: FolderRole.custom.rawValue))
            }
        }

        #expect(try delete(fixture, unsent, kind: why == .notConnected ? nil : copy.kind) == nil)

        let after = try left(fixture, unsent)
        #expect(after.outbox == nil)
        #expect(after.draft?.body == unsent.draft.body)
        #expect(after.turns == 1)
        #expect(after.headers == [copy.listedId])
        #expect(after.removals.isEmpty)
    }

    @Test("A draft that changed hands since the Send stays", arguments: [nil, Copy.imap], [false, true])
    func deleteKeepsADraftOfAnotherGeneration(copy: Copy?, otherAccount: Bool) throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture, copy: copy) {
            if !otherAccount { $0.instanceEpoch = UUID().uuidString }
        }
        if otherAccount {
            try fixture.pool.write { db in
                var other = Account(emailAddress: "other@example.com", displayName: "Other", provider: .imap)
                other.id = "other-account"
                try other.insert(db)
                try Draft.filter(key: unsent.draft.id).updateAll(db, Column("accountId").set(to: other.id))
            }
        }

        #expect(try delete(fixture, unsent, kind: .imap) == nil)

        let after = try left(fixture, unsent)
        #expect(after.outbox == nil)
        #expect(after.draft != nil && after.turns == 1)
        #expect(after.removals.isEmpty)
    }

    @Test("An email that is being sent or has gone out keeps its row and its draft", arguments: [false, true])
    func deleteRefusesASendUnderWay(sent: Bool) throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(
            fixture, copy: .imap, status: sent ? .queued : .sending, sentAt: sent ? Date().addingTimeInterval(-60) : nil)

        #expect(try delete(fixture, unsent, kind: .imap) == nil)

        let after = try left(fixture, unsent)
        #expect(after.outbox != nil && after.draft != nil && after.removals.isEmpty)
    }

    @Test("A Retry before the Delete wins: the email is sent again with its draft kept")
    func retryBeforeDeleteWins() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture)
        #expect(AccountManager.shared.retryOutboxMessage(unsent.outboxId))

        await AccountManager.shared.deleteUnsentMessage(unsent.outboxId)

        let after = try left(fixture, unsent)
        #expect(after.outbox != nil && after.draft != nil && after.turns == 1)
    }

    @Test("A Retry whose answer was lost keeps the email too: it may be out already")
    func deleteKeepsASendWithoutAnswer() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture, status: .lookThenSend)

        await AccountManager.shared.deleteUnsentMessage(unsent.outboxId)

        let after = try left(fixture, unsent)
        #expect(after.outbox?.outboxStatus == .lookThenSend)
        #expect(after.draft != nil && after.turns == 1)
    }

    @Test("A second Delete does nothing, also to a new draft under the same id")
    func secondDeleteDoesNothing() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture)
        await AccountManager.shared.deleteUnsentMessage(unsent.outboxId)
        try await fixture.pool.write { db in try unsent.draft.insert(db) }

        await AccountManager.shared.deleteUnsentMessage(unsent.outboxId)

        #expect(try left(fixture, unsent).draft != nil)
    }

    @Test("The row and the draft go in one write: when the draft can't be removed, the row stays too")
    func deleteIsOneWrite() async throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture)
        try await fixture.pool.write { db in
            try db.execute(sql: "CREATE TRIGGER keepDrafts BEFORE DELETE ON draft BEGIN SELECT RAISE(ABORT, 'kept'); END")
        }

        await AccountManager.shared.deleteUnsentMessage(unsent.outboxId)

        let after = try left(fixture, unsent)
        #expect(after.outbox != nil && after.draft != nil)
    }

    /// The ways an unsent email leaves the Outbox without being thrown away.
    enum Return: CaseIterable { case undo, undoWithoutReopen, moveToDrafts }

    @Test("Undo Send and Move to Drafts keep the draft and its server copy", arguments: Return.allCases, [nil, Copy.imap])
    func otherWaysKeepTheDraft(way: Return, copy: Copy?) throws {
        let fixture = try makeFixture()
        defer { finish(fixture) }
        let unsent = try insertUnsent(fixture, copy: copy, status: .queued)
        let manager = AccountManager.shared
        switch way {
        case .undo:
            let authority = PendingSendService.RetainedDraftAuthority(
                draftId: unsent.draft.id, accountId: fixture.accountId,
                instanceEpoch: try #require(unsent.draft.instanceEpoch))
            let outcome = manager.discardOutboxMessageReturningDraftConfirmed(unsent.outboxId, authority: authority)
            #expect(outcome.cancelled && outcome.returnedToDrafts)
        case .undoWithoutReopen:
            #expect(manager.discardOutboxMessageConfirmed(unsent.outboxId))
        case .moveToDrafts:
            #expect(manager.cancelOutboxMessageReturningDraftConfirmed(unsent.outboxId) == .moved)
        }
        let after = try left(fixture, unsent)
        #expect(after.outbox == nil)
        #expect(after.draft?.body == unsent.draft.body)
        #expect(after.turns == 1)
        #expect(after.removals.isEmpty)
    }
}
