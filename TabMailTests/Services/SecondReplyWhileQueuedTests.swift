/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Which compose follows the first send.
enum SecondComposeKind: String, CaseIterable, Sendable {
    case reply, replyAll, forward
    var isForward: Bool { self == .forward }
    var isReplyAll: Bool { self == .replyAll }
}

/// Every kind, with the first sent from the email's own account and from another.
private let secondWhileQueuedCases: [(SecondComposeKind, Bool)] =
    SecondComposeKind.allCases.flatMap { kind in [(kind, false), (kind, true)] }

/// Every kind again, each with the first sent from either account.
private let secondAfterFailureCases: [(SecondComposeKind, Bool)] =
    SecondComposeKind.allCases.flatMap { kind in [(kind, false), (kind, true)] }

/// Every state an Outbox row can be in while it still holds its draft.
enum HeldOutboxState: String, CaseIterable, Sendable {
    /// Waiting: the undo hold or an offline queue.
    case queued
    /// Claimed by the drain.
    case sending
    /// Failed, kept for Retry and Discard.
    case failed
    /// Sent, with its Sent copy and cleanup still to finish.
    case sentUnfinalized
}

/// A second reply or forward of an email, made while the first is still in the
/// Outbox, is sent with its own words, and the first is unchanged (#1684, #1226).
///
/// The per-email draft key (`reply:{accountId}:{stableId}` / `forward:…`) names one
/// row per email and kind, and an Outbox row keeps that row until its send and Sent
/// copy finish, or until Cancel Send or Discard. A second compose that bound the
/// same row showed the first message's words; its Send was taken as a repeat of the
/// first (a queued first row), or overwrote the draft a failed first send keeps,
/// which the second's completion then deleted.
///
/// Each second compose here runs the production steps: the key from
/// `ComposeDraftKey.resolve`, a read of any row at that key with the load path's
/// generation adoption (a found row's generation becomes the compose's own), the
/// save-before-send through `DraftStore.admitSave`, then
/// `AccountManager.persistQueuedSend`.
///
/// `.serialized, .processGlobalState`: the tests replace `AppDatabase.shared`.

@Suite("A second reply or forward while the first is in the Outbox keeps both messages", .serialized, .processGlobalState)
@MainActor
struct SecondReplyWhileQueuedTests {

    nonisolated static let parentAccount = "acc1"
    nonisolated static let otherAccount = "acc2"
    nonisolated static let parentKey = "acc1:<parent-1@example.com>"
    /// The emails replied to; the first one's `ComposeDraftKey.parentKey` is `parentKey`.
    nonisolated static let parent = parentHeader(uid: "101", rfc: "<parent-1@example.com>")
    nonisolated static let otherParent = parentHeader(uid: "102", rfc: "<parent-2@example.com>")

    nonisolated static func parentHeader(uid: String, rfc: String) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Parent", from: "sender@example.com", fromAddress: "sender@example.com",
            to: "user@example.com", date: Date(), snippet: "", folderId: "\(parentAccount):INBOX",
            accountId: parentAccount, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = rfc
        return header
    }

    struct Sent {
        let draftId: String
        let epoch: String
        let account: String
        let outboxId: String
        let deduped: Bool
    }

    // MARK: - Fixture

    static func makeDatabase() throws -> (dir: URL, pool: DatabasePool, previous: AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.journalMode = .wal
        config.busyMode = .timeout(5)
        config.foreignKeysEnabled = true
        config.maximumReaderCount = 64
        let pool = try DatabasePool(path: dir.appendingPathComponent("tabmail.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current
            current = appDb
            return prev
        }
        try pool.writeWithoutTransaction { db in
            for (id, address) in [(parentAccount, "user@example.com"), (otherAccount, "other@example.com")] {
                var account = Account(emailAddress: address, displayName: "Test", provider: .gmail)
                account.id = id
                try account.insert(db)
                try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: id).insert(db)
                try Folder(name: "Drafts", path: "Drafts", role: .drafts, accountId: id).insert(db)
            }
        }
        return (dir, pool, previous)
    }

    static func retire(_ fixture: (dir: URL, pool: DatabasePool, previous: AppDatabase?)) {
        AppDatabase.shared.withLock { $0 = fixture.previous }
        TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.dir)
    }

    /// One reply or forward compose opened from the email, as `ComposeView` runs it,
    /// sent from `from` (nil: the account a bound row carries, else the parent's).
    static func composeAndSend(
        _ pool: DatabasePool, kind: SecondComposeKind, from: String?, subject: String, body: String,
        parent: MessageHeader = SecondReplyWhileQueuedTests.parent
    ) async throws -> Sent {
        let key = try await pool.read { db in
            try ComposeDraftKey.resolve(reply: parent, isForward: kind.isForward, db: db)
        }
        let observed = try await pool.read { db in try Draft.fetchOne(db, key: key) }
        // The load path adopts a found row's generation; a compose with no row mints one.
        let epoch = observed?.instanceEpoch ?? UUID().uuidString
        let account = from ?? observed?.accountId ?? parentAccount
        let now = Date().timeIntervalSince1970
        let draft = Draft(
            id: key, accountId: account,
            toJSON: "[\"someone@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: subject, body: body, replyToId: nil,
            isForward: kind.isForward, editHistoryJSON: nil,
            createdAt: now, updatedAt: now)
        let saved = try await pool.write { db in
            try DraftStore.admitSave(draft, newEpoch: epoch, expectedPredecessor: observed?.instanceEpoch, db: db)
        }
        #expect(saved == .applied)
        let result = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["someone@example.com"], subject: subject, body: body),
            accountId: account, replyToHeaderId: nil,
            isForward: kind.isForward, isReplyAll: kind.isReplyAll,
            serverDraftId: nil, draftId: key, instanceEpoch: epoch)
        return Sent(draftId: key, epoch: epoch, account: account,
                    outboxId: result.outboxId, deduped: result.deduped)
    }

    static func markFailed(_ pool: DatabasePool, outboxId: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE outboxMessage SET status = 'failed' WHERE id = ?", arguments: [outboxId])
        }
    }

    /// Put an Outbox row in one of the states that still hold its draft.
    static func mark(_ pool: DatabasePool, outboxId: String, _ state: HeldOutboxState) async throws {
        try await pool.write { db in
            guard var row = try OutboxMessage.fetchOne(db, key: outboxId) else {
                Issue.record("no Outbox row \(outboxId)")
                return
            }
            switch state {
            case .queued:
                row.status = OutboxStatus.queued.rawValue
            case .sending:
                row.status = OutboxStatus.sending.rawValue
            case .failed:
                row.status = OutboxStatus.failed.rawValue
            case .sentUnfinalized:
                row.status = OutboxStatus.sending.rawValue
                row.sentAt = Date()
            }
            try row.update(db)
        }
    }

    /// The row a send that went out and was copied to Sent leaves for its completion.
    static func markSentAndCopied(_ pool: DatabasePool, outboxId: String) async throws {
        try await pool.write { db in
            guard var row = try OutboxMessage.fetchOne(db, key: outboxId) else {
                Issue.record("no Outbox row \(outboxId)")
                return
            }
            row.status = OutboxStatus.sending.rawValue
            row.sentAt = Date()
            row.appendedToSent = true
            try row.update(db)
        }
    }

    static func resolve(_ pool: DatabasePool, parent: MessageHeader = SecondReplyWhileQueuedTests.parent, isForward: Bool) async throws -> String {
        try await pool.read { db in
            try ComposeDraftKey.resolve(reply: parent, isForward: isForward, db: db)
        }
    }

    static func outboxRow(_ pool: DatabasePool, _ id: String) throws -> OutboxMessage? {
        try pool.read { db in try OutboxMessage.fetchOne(db, key: id) }
    }

    static func draftRow(_ pool: DatabasePool, _ id: String) throws -> Draft? {
        try pool.read { db in try Draft.fetchOne(db, key: id) }
    }

    // MARK: - Queued first send

    @Test("A second compose while the first is queued is sent with its own words", arguments: secondWhileQueuedCases)
    func secondWhileQueued(kind: SecondComposeKind, fromChanged: Bool) async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: kind, from: fromChanged ? Self.otherAccount : nil,
            subject: "First words", body: "first body")
        let second = try await Self.composeAndSend(
            pool, kind: kind, from: nil, subject: "Second words", body: "second body")

        #expect(!second.deduped)
        #expect(second.outboxId != first.outboxId)
        #expect(second.draftId != first.draftId)
        let rows = try await pool.read { db in try OutboxMessage.fetchAll(db) }
        #expect(rows.count == 2)
        let firstRow = try Self.outboxRow(pool, first.outboxId)
        let secondRow = try Self.outboxRow(pool, second.outboxId)
        #expect(firstRow?.subject == "First words")
        #expect(firstRow?.body == "first body")
        #expect(secondRow?.subject == "Second words")
        #expect(secondRow?.body == "second body")
        let firstDraft = try Self.draftRow(pool, first.draftId)
        #expect(firstDraft?.body == "first body")
        #expect(firstDraft?.instanceEpoch == first.epoch)
        #expect(firstDraft?.accountId == first.account)
    }

    // MARK: - Failed first send

    @Test("A second compose after the first failed leaves the draft the failed send keeps", arguments: secondAfterFailureCases)
    func secondAfterFailure(kind: SecondComposeKind, fromChanged: Bool) async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: kind, from: fromChanged ? Self.otherAccount : nil,
            subject: "First words", body: "first body")
        try await Self.markFailed(pool, outboxId: first.outboxId)
        let second = try await Self.composeAndSend(
            pool, kind: kind, from: nil, subject: "Second words", body: "second body")

        #expect(second.draftId != first.draftId)
        let afterSave = try Self.draftRow(pool, first.draftId)
        #expect(afterSave?.body == "first body")
        #expect(afterSave?.instanceEpoch == first.epoch)

        // The second send goes out and is copied to Sent; its completion removes
        // its own draft and row, and the failed send's stay.
        try await Self.markSentAndCopied(pool, outboxId: second.outboxId)
        _ = try await pool.write { db in
            try AccountManager.deleteCompletedSendAtomic(outboxId: second.outboxId, db: db)
        }
        let secondDraftAfter = try Self.draftRow(pool, second.draftId)
        let secondRowAfter = try Self.outboxRow(pool, second.outboxId)
        #expect(secondDraftAfter == nil)
        #expect(secondRowAfter == nil)
        let afterCompletion = try Self.draftRow(pool, first.draftId)
        #expect(afterCompletion?.body == "first body")
        #expect(afterCompletion?.instanceEpoch == first.epoch)
        let firstRow = try Self.outboxRow(pool, first.outboxId)
        #expect(firstRow?.subject == "First words")
        #expect(firstRow?.outboxStatus == .failed)
    }

    // MARK: - Every held state, and a third compose

    @Test("A draft is held in every Outbox state that keeps it: a new compose takes a key of its own and Drafts refuses it",
          arguments: HeldOutboxState.allCases)
    func heldInEveryState(state: HeldOutboxState) async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        try await Self.mark(pool, outboxId: first.outboxId, state)

        let key = try await Self.resolve(pool, isForward: false)
        #expect(key != first.draftId)
        #expect(key.hasPrefix(Draft.freshReplyPrefix))
        let opened = await DraftOpenPreparation.prepare(.draftId(first.draftId))
        guard case .unavailable(.inOutbox) = opened else {
            Issue.record("a draft held by a \(state) row must not open from Drafts, got \(opened)")
            return
        }
    }

    @Test("A second compose's own key is held while its send waits, so Drafts refuses it until it is cancelled")
    func freshKeyIsHeldWhileItsSendWaits() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        _ = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        let second = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "Second words", body: "second body")
        #expect(second.draftId.hasPrefix(Draft.freshReplyPrefix))
        let whileHeld = await DraftOpenPreparation.prepare(.draftId(second.draftId))
        guard case .unavailable(.inOutbox) = whileHeld else {
            Issue.record("a held key of its own must not open from Drafts, got \(whileHeld)")
            return
        }
        let cancelled = try await pool.write { db in
            try AccountManager.cancelHeldOutboxRow(db: db, messageId: second.outboxId).deleted
        }
        #expect(cancelled)
        let afterCancel = await DraftOpenPreparation.prepare(.draftId(second.draftId))
        guard case .ready(let prepared) = afterCancel else {
            Issue.record("after the cancel the second's draft must open, got \(afterCancel)")
            return
        }
        #expect(prepared.draft.body == "second body")
    }

    @Test("A third compose while two are queued gets a key of its own again, and all three are sent")
    func thirdWhileTwoQueued() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        var sent: [Sent] = []
        for words in ["one", "two", "three"] {
            sent.append(try await Self.composeAndSend(
                pool, kind: .reply, from: nil, subject: "Words \(words)", body: "body \(words)"))
        }
        #expect(sent.count == 3)
        guard sent.count == 3 else { return }
        let draftIds = Set(sent.map(\.draftId))
        let outboxIds = Set(sent.map(\.outboxId))
        let dedupedCount = sent.filter(\.deduped).count
        #expect(draftIds.count == 3)
        #expect(outboxIds.count == 3)
        #expect(dedupedCount == 0)
        for (index, words) in ["one", "two", "three"].enumerated() {
            let row = try Self.outboxRow(pool, sent[index].outboxId)
            #expect(row?.body == "body \(words)")
        }
    }

    @Test("Another email's queued reply leaves this email's saved draft to reopen under the per-email key")
    func unrelatedHoldLeavesSavedDraftReopenable() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        // A reply to another email waits in the Outbox.
        let other = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "Other words", body: "other body",
            parent: Self.otherParent)
        let otherRow = try Self.outboxRow(pool, other.outboxId)
        #expect(otherRow != nil)

        // This email has a saved, unsent reply draft.
        let perEmail = Draft.draftKey(replyTo: Self.parentKey, isForward: false, newId: nil)
        let savedEpoch = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let saved = Draft(
            id: perEmail, accountId: Self.parentAccount,
            toJSON: "[\"someone@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: "Saved words", body: "saved body", replyToId: nil,
            isForward: false, editHistoryJSON: nil, createdAt: now, updatedAt: now)
        let admitted = try await pool.write { db in
            try DraftStore.admitSave(saved, newEpoch: savedEpoch, expectedPredecessor: nil, db: db)
        }
        #expect(admitted == .applied)

        let key = try await Self.resolve(pool, isForward: false)
        #expect(key == perEmail)
        let opened = await DraftOpenPreparation.prepare(.draftId(perEmail))
        guard case .ready(let prepared) = opened else {
            Issue.record("an unheld saved draft must open from Drafts, got \(opened)")
            return
        }
        #expect(prepared.draft.body == "saved body")
        // Reply reopens it: the compose adopts the saved row's generation.
        let reply = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "Saved words", body: "saved body, finished")
        #expect(reply.draftId == perEmail)
        #expect(reply.epoch == savedEpoch)
    }

    // MARK: - Discard in the second compose (#1226)

    @Test("Discard in a second compose leaves the queued first's draft, so Undo gives its words back")
    func discardInSecondKeepsFirst() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        // Never pushed to the server: no serverDraftId, so Discard deletes the local row.
        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        let key = try await Self.resolve(pool, isForward: false)
        #expect(key != first.draftId)
        let observed = try await pool.read { db in try Draft.fetchOne(db, key: key) }
        #expect(observed == nil, "a key of its own starts with no row")
        // The second compose saves its own words (an autosave), then the person discards.
        // It adopts the generation of any row its key found, as the load path does.
        let secondEpoch = observed?.instanceEpoch ?? UUID().uuidString
        let now = Date().timeIntervalSince1970
        let secondDraft = Draft(
            id: key, accountId: Self.parentAccount,
            toJSON: "[\"someone@example.com\"]", ccJSON: "[]", bccJSON: "[]",
            subject: "Second words", body: "second body", replyToId: nil,
            isForward: false, editHistoryJSON: nil, createdAt: now, updatedAt: now)
        let saved = try await pool.write { db in
            try DraftStore.admitSave(secondDraft, newEpoch: secondEpoch, expectedPredecessor: observed?.instanceEpoch, db: db)
        }
        #expect(saved == .applied)
        let outcome = await ComposeDraftDiscard.run(
            .unsavedEdits, draftId: key, epoch: secondEpoch, readState: .loaded,
            isSavingDraft: false, isSending: false, agentSendFence: ComposeAgentSendFence())
        #expect(outcome == .dismiss)

        let secondAfterDiscard = try Self.draftRow(pool, key)
        #expect(secondAfterDiscard == nil, "Discard removes the second compose's own row")
        let kept = try Self.draftRow(pool, first.draftId)
        #expect(kept?.body == "first body")
        // Undo of the first: the cancellation returns the kept draft to Drafts.
        let authority = PendingSendService.RetainedDraftAuthority(
            draftId: first.draftId, accountId: first.account, instanceEpoch: first.epoch)
        let returned = try await pool.write { db -> Bool in
            let cancel = try AccountManager.cancelHeldOutboxRow(db: db, messageId: first.outboxId)
            guard cancel.deleted else { return false }
            return try AccountManager.returnKeptDraftToDrafts(db: db, authority: authority) != nil
        }
        #expect(returned)
        let afterUndo = try Self.draftRow(pool, first.draftId)
        #expect(afterUndo?.body == "first body")
    }

    @Test("Undo of the second send gives back the second's own words and leaves the first queued")
    func undoOfSecondReturnsItsOwnWords() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        let second = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "Second words", body: "second body")
        #expect(second.draftId != first.draftId)

        let authority = PendingSendService.RetainedDraftAuthority(
            draftId: second.draftId, accountId: second.account, instanceEpoch: second.epoch)
        let returned = try await pool.write { db -> Bool in
            let cancel = try AccountManager.cancelHeldOutboxRow(db: db, messageId: second.outboxId)
            guard cancel.deleted else { return false }
            return try AccountManager.returnKeptDraftToDrafts(db: db, authority: authority) != nil
        }
        #expect(returned)
        let reopened = await DraftOpenPreparation.prepare(.draftId(second.draftId))
        guard case .ready(let prepared) = reopened else {
            Issue.record("the second's returned draft must open, got \(reopened)")
            return
        }
        #expect(prepared.draft.body == "second body")
        let firstRow = try Self.outboxRow(pool, first.outboxId)
        let firstDraft = try Self.draftRow(pool, first.draftId)
        #expect(firstRow?.body == "first body")
        #expect(firstDraft?.body == "first body")
    }

    // MARK: - Opening a held draft from Drafts

    @Test("A draft the Outbox holds does not open from Drafts until it is discarded there")
    func draftsFolderOpenRefusesHeldDraft() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")

        let whileHeld = await DraftOpenPreparation.prepare(.draftId(first.draftId))
        guard case .unavailable(.inOutbox) = whileHeld else {
            Issue.record("a held draft must not open from Drafts, got \(whileHeld)")
            return
        }

        let cancelled = try await pool.write { db in
            try AccountManager.cancelHeldOutboxRow(db: db, messageId: first.outboxId).deleted
        }
        #expect(cancelled)
        let afterDiscard = await DraftOpenPreparation.prepare(.draftId(first.draftId))
        guard case .ready(let prepared) = afterDiscard else {
            Issue.record("after an Outbox discard the draft must open, got \(afterDiscard)")
            return
        }
        #expect(prepared.draft.body == "first body")
    }

    @Test("A held draft tapped in the Drafts folder list is refused the same way")
    func draftsFolderRowRefusesHeldDraft() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        let savedRow = try Self.draftRow(pool, first.draftId)
        let draftRow = try #require(savedRow)
        let folders = try await pool.read { db in try Folder.fetchAll(db) }
        let folder = try #require(folders.first { $0.accountId == Self.parentAccount && $0.role == .drafts })
        let header = MessageHeader(
            messageId: "d1", subject: "First words", from: "user@example.com", fromAddress: "user@example.com",
            to: "someone@example.com", date: Date(), snippet: "", folderId: folder.id,
            accountId: Self.parentAccount, folderPath: folder.path, isInInbox: false)
        let authority = LocallyAuthoredDraftOpenAuthority(
            draftId: draftRow.id, accountId: draftRow.accountId, instanceEpoch: draftRow.instanceEpoch ?? "",
            serverPushStatus: draftRow.serverPushStatus, runtimeKind: .gmail,
            address: .placeholder(messageId: PendingOperation.draftPlaceholderMessageId(
                draftId: draftRow.id, instanceEpoch: draftRow.instanceEpoch)))

        let opened = await DraftOpenPreparation.prepare(.header(header), resolver: { authority })
        guard case .unavailable(.inOutbox) = opened else {
            Issue.record("a held draft must not open from its Drafts row, got \(opened)")
            return
        }
    }

    @Test("When the Outbox cannot be read, a Drafts open offers Try Again and binds nothing")
    func draftsFolderOpenFailsClosedOnReadError() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        // The Outbox read throws: its table is out of reach.
        try await pool.writeWithoutTransaction { db in
            try db.execute(sql: "ALTER TABLE outboxMessage RENAME TO outboxMessageAway")
        }
        let opened = await DraftOpenPreparation.prepare(.draftId(first.draftId))
        guard case .unavailable(.loadFailed) = opened else {
            Issue.record("a failed Outbox read must fail closed with Try Again, got \(opened)")
            return
        }
        let keyRead = try await pool.read { db -> Bool in
            do {
                _ = try ComposeDraftKey.resolve(reply: Self.parent, isForward: false, db: db)
                return true
            } catch {
                return false
            }
        }
        #expect(!keyRead, "a compose cannot pick a key without the Outbox read")
    }

    // MARK: - The key

    @Test("Nothing holds the per-email row: Reply reopens the saved draft under it")
    func unheldKeyIsThePerEmailKey() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool
        let perEmail = Draft.draftKey(replyTo: Self.parentKey, isForward: false, newId: nil)

        let empty = try await pool.read { db in
            try ComposeDraftKey.resolve(reply: Self.parent, isForward: false, db: db)
        }
        #expect(empty == perEmail)

        // A queued send, then its completion: the per-email key is free again.
        let first = try await Self.composeAndSend(
            pool, kind: .reply, from: nil, subject: "First words", body: "first body")
        #expect(first.draftId == perEmail)
        let whileHeld = try await pool.read { db in
            try ComposeDraftKey.resolve(reply: Self.parent, isForward: false, db: db)
        }
        #expect(whileHeld != perEmail)
        #expect(whileHeld.hasPrefix(Draft.freshReplyPrefix))
        _ = try await pool.write { db in
            try AccountManager.deleteCompletedSendAtomic(outboxId: first.outboxId, db: db)
        }
        let afterCompletion = try await pool.read { db in
            try ComposeDraftKey.resolve(reply: Self.parent, isForward: false, db: db)
        }
        #expect(afterCompletion == perEmail)
    }

    @Test("A held forward key moves to a forward key of its own")
    func heldForwardKeyIsAForwardKeyOfItsOwn() async throws {
        let fixture = try Self.makeDatabase()
        defer { Self.retire(fixture) }
        let pool = fixture.pool

        let first = try await Self.composeAndSend(
            pool, kind: .forward, from: nil, subject: "First words", body: "first body")
        try await Self.markFailed(pool, outboxId: first.outboxId)
        let key = try await pool.read { db in
            try ComposeDraftKey.resolve(reply: Self.parent, isForward: true, db: db)
        }
        #expect(key.hasPrefix(Draft.freshForwardPrefix))
        let parent = Draft.replyKeyParent(draftKey: key, isForward: true)
        #expect(parent?.accountId == Self.parentAccount)
        #expect(parent?.stableId == "<parent-1@example.com>")
    }
}

/// A reply or forward key of its own (`Draft.draftKey(fresh: true)`) names the same
/// parent as the per-email key, through the one parse (`Draft.replyKeyTail`).
@Suite("A reply or forward key of its own names its parent like the per-email key")
struct FreshDraftKeyParseTests {

    @Test("reply+ and forward+ keys parse to the parent's account and identity", arguments: [false, true])
    func freshKeyParsesLikeThePerEmailKey(isForward: Bool) {
        let tail = "acc1:local:part@example.com"
        let perEmail = Draft.draftKey(replyTo: tail, isForward: isForward, newId: nil)
        let fresh = Draft.draftKey(replyTo: tail, isForward: isForward, newId: nil, fresh: true)
        #expect(fresh != perEmail)
        let freshParent = Draft.replyKeyParent(draftKey: fresh, isForward: isForward)
        let perEmailParent = Draft.replyKeyParent(draftKey: perEmail, isForward: isForward)
        #expect(freshParent?.accountId == "acc1")
        #expect(freshParent?.stableId == "local:part@example.com")
        #expect(freshParent?.accountId == perEmailParent?.accountId)
        #expect(freshParent?.stableId == perEmailParent?.stableId)
        #expect(!ExternalDraftAdoption.isAdoptedKey(fresh))
    }

    @Test("An identity that starts with a combining mark still parses from a fresh key")
    func combiningMarkIdentity() {
        let fresh = Draft.draftKey(replyTo: "acc1:\u{0301}id@example.com", isForward: false, newId: nil, fresh: true)
        let parent = Draft.replyKeyParent(draftKey: fresh, isForward: false)
        #expect(parent?.accountId == "acc1")
        #expect(parent?.stableId == "\u{0301}id@example.com")
    }

    @Test("A fresh key of one kind is no key of the other kind")
    func crossKindIsRefused() {
        let freshForward = Draft.draftKey(replyTo: "acc1:id@example.com", isForward: true, newId: nil, fresh: true)
        let freshReply = Draft.draftKey(replyTo: "acc1:id@example.com", isForward: false, newId: nil, fresh: true)
        #expect(Draft.replyKeyTail(draftKey: freshForward, isForward: false) == nil)
        #expect(Draft.replyKeyTail(draftKey: freshReply, isForward: true) == nil)
    }

    @Test("A reply with a key of its own still finds a parent that moved, by its identity")
    func strategyTwoFindsMovedParent() throws {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let identity = EmailFilter.normalizeMessageId("<moved-parent@example.com>")
        let parent = try TestDatabase.insertMessageHeader(db, messageId: "7", rfc822MessageId: identity)
        let fresh = Draft.draftKey(replyTo: "acc1:\(identity)", isForward: false, newId: nil, fresh: true)
        // The stored parent id is stale (a move re-keyed the header), so only the key finds it.
        let found = try db.read { conn in
            try Draft.resolveReplyToHeader(
                draftKey: fresh, replyToId: "stale-header-id", isForward: false,
                expectedProviderMessageId: nil, expectedUidValidity: nil, db: conn)
        }
        #expect(found?.id == parent.id)
    }
}
