/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Synchronization
import Testing
@testable import TabMail

/// Send, Undo, Send again at once (#1291): once the email has gone out, no copy of it is in the server's Drafts,
/// whenever the server's answer to the save that Undo started arrives. The same for a draft saved again or thrown away
/// while a save of it is on its way: the server ends with the last words only, or with nothing.
///
/// Production throughout: compose's save, Send's Outbox write, the toast's Undo, Discard, the action queue, the Outbox
/// with its real undo time, a real `IMAPProvider`. Only the mail server is a test server, and what goes to SMTP is
/// kept here.
@Suite("Sent again after Undo: no copy stays in Drafts", .serialized, .processGlobalState)
@MainActor
struct SentAgainAfterUndoTests {
    private nonisolated static let sender = "sender@example.com"
    private nonisolated static let epoch = 10
    private nonisolated static let deadline: TimeInterval = 30

    /// SMTP double that keeps how often the app submitted.
    private final class SubmittedMail: SMTPSubmissionSession {
        private let count = Mutex(0)
        private let refuses = Mutex(false)
        var submitted: Int { count.withLock { $0 } }
        func openConnection() async throws {}
        func authenticate(username: String, password: String) async throws {}
        func refuseEverything() { refuses.withLock { $0 = true } }
        func submit(_ email: Email) async throws {
            // An error after which the app doesn't try again by itself.
            if refuses.withLock(\.self) { throw SMTPError.messageTooLarge(messageSizeOctets: 2, maximumMessageSizeOctets: 1) }
            count.withLock { $0 += 1 }
        }
        func close() async throws {}
    }

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
        let server: FakeIMAPServer
        let provider: IMAPProvider
        let smtp: SubmittedMail
        var copies: Int { server.messageIDs(in: "Drafts").count }
    }

    private func makeFixture() async throws -> Fixture {
        let folders: [(String, FolderRole)] = [("INBOX", .inbox), ("Drafts", .drafts), ("Sent", .sent)]
        let server = FakeIMAPServer(mailboxes: ["INBOX": [], "Drafts": [], "Sent": []])
        for (path, _) in folders { server.setUidValidity(Self.epoch, for: path) }
        try server.start()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let accountId = "again-\(UUID().uuidString.prefix(8).lowercased())"
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        for (path, role) in folders {
            try FolderEpochTestFixture.insertFolder(
                accountId: accountId, path: path, role: role, pool: pool, lastKnownUidValidity: Self.epoch)
        }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            senderEmail: Self.sender, smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        let smtp = SubmittedMail()
        provider.setSMTPSessionFactoryForTesting { smtp }
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        return Fixture(
            pool: pool, directory: directory, previous: previous, accountId: accountId,
            server: server, provider: provider, smtp: smtp)
    }

    private func finish(_ f: Fixture) async {
        PendingSendService.shared.dismiss()
        PendingSendService.shared.dismissUndoFailure()
        #expect(await OutboxDrainLatch.waitForClear())
        await AccountManager.shared.unregisterProviderForTesting(accountId: f.accountId)
        try? await f.provider.disconnect()
        f.server.stop()
        InstalledTestDatabaseLifetime.finish(previous: f.previous, pool: f.pool, directory: f.directory)
    }

    private func eventually(
        _ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool
    ) async throws {
        let end = Date().addingTimeInterval(Self.deadline)
        var holds = try await condition()
        while !holds, Date() < end {
            try await Task.sleep(for: .milliseconds(20))
            holds = try await condition()
        }
        #expect(holds, comment, sourceLocation: sourceLocation)
    }

    private func draft(_ f: Fixture, _ id: String) async throws -> Draft? {
        try await f.pool.read { db in try Draft.fetchOne(db, key: id) }
    }

    /// Compose's save of the draft as it is reopened: at its own generation, or at a first one.
    private func save(
        _ f: Fixture, _ draftId: String, body: String, forSend: Bool = false
    ) async throws -> (before: Draft?, epoch: String) {
        let before = try await draft(f, draftId)
        let cursor = ComposeGenerationCursor(
            newEpoch: before?.instanceEpoch ?? UUID().uuidString, initialExpectedPredecessor: before?.instanceEpoch)
        let now = Date().timeIntervalSince1970
        var words = Draft(
            id: draftId, accountId: f.accountId,
            toJSON: Draft.encodeStringArray(["to@example.com"]), ccJSON: Draft.encodeStringArray([]),
            bccJSON: Draft.encodeStringArray([]), subject: "Plan", body: body, replyToId: nil, isForward: false,
            editHistoryJSON: nil, createdAt: before?.createdAt ?? now, updatedAt: now)
        words.serverDraftId = before?.serverDraftId
        words.serverPushStatus = before?.serverPushStatus
        let saved = words
        #expect(try await cursor.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(saved, epoch: epoch, expectedPredecessor: predecessor, forSend: forSend)
        } == .applied)
        return (before, cursor.newEpoch)
    }

    /// A tap on Send, in compose's order (`ComposeView.send`): read the row, save the words, queue the email, offer Undo.
    private func send(_ f: Fixture, _ draftId: String, body: String) async throws {
        let (before, epoch) = try await save(f, draftId, body: body, forSend: true)
        let replaced = ComposeDraftGuards.serverCopyReplacedBySend(before, sendingAccountId: f.accountId)
        let queued = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["to@example.com"], subject: "Plan", body: body),
            accountId: f.accountId, replyToHeaderId: nil, isForward: false,
            serverDraftId: replaced?.serverDraftId, draftUidValidity: replaced?.serverDraftUidValidity,
            draftServerFolderPath: replaced?.serverDraftFolderPath, draftId: draftId, instanceEpoch: epoch)
        PendingSendService.shared.present(
            outboxId: queued.outboxId, draftId: draftId, instanceEpoch: epoch,
            toSummary: "To: to@example.com", holdUntil: queued.holdUntil)
        await AccountManager.shared.drainOutbox()
    }

    private func queueRests(_ f: Fixture) async throws {
        try await eventually("the queue came to rest") {
            await AccountManager.shared.drainPendingQueue()
            let waiting = try await f.pool.read { db in try PendingOperation.fetchCount(db) }
            return await AccountManager.shared.pendingQueueIsQuiescentForTesting() && waiting == 0
        }
    }

    /// The server has stored the copy; its answer has arrived, or is held on its way.
    private func copyIsStored(_ f: Fixture, _ draftId: String, answered: Bool) async throws {
        try await eventually("control: the draft is saved on the server") { f.copies == 1 }
        if answered {
            try await eventually("control: the save is finished") {
                try await draft(f, draftId)?.serverPushStatus == "pushed"
            }
        } else {
            try await eventually("control: the answer is on its way") { f.server.isHoldingAnswer(containing: "APPEND") }
        }
    }

    /// When the server's answer to the save that Undo started arrives.
    enum Answer: String, CaseIterable, Sendable { case beforeSendAgain, beforeTheEmailIsOut, afterTheEmailIsOut }

    @Test("Send, Undo, Send again: the email goes out once and leaves no copy in Drafts", arguments: Answer.allCases)
    func noCopyStays(_ answer: Answer) async throws {
        let f = try await makeFixture()
        let draftId = "draft-\(UUID().uuidString)"
        try await send(f, draftId, body: "Words")
        if answer != .beforeSendAgain { f.server.holdAnswerAfterApplying(containing: "APPEND") }
        #expect(PendingSendService.shared.tapToastUndo() != nil, "control: Undo took the email back")
        try await copyIsStored(f, draftId, answered: answer == .beforeSendAgain)

        try await send(f, draftId, body: "Words again")
        if answer == .beforeTheEmailIsOut {
            f.server.releaseHeldAnswer(containing: "APPEND")
            try await eventually("the answer is taken") { try await draft(f, draftId)?.serverDraftId != nil }
            await AccountManager.shared.drainPendingQueue()
            #expect(f.smtp.submitted == 0, "control: the email has not gone out")
            let removals = try await f.pool.read { db in
                try PendingOperation.fetchAll(db).filter { $0.type == .deleteDraft }
            }
            #expect(removals.isEmpty, "nothing is removed while the email waits")
            #expect(f.copies == 1, "the copy stays while the email waits")
        }
        if answer == .afterTheEmailIsOut {
            try await eventually("control: the email went out during the save") { f.smtp.submitted == 1 }
            f.server.releaseHeldAnswer(containing: "APPEND")
        }
        try await eventually("the email went out and its draft is gone from the phone") {
            await AccountManager.shared.drainOutbox()
            let left = try await f.pool.read { db in try OutboxMessage.fetchCount(db) }
            let row = try await draft(f, draftId)
            return left == 0 && row == nil
        }
        try await queueRests(f)
        #expect(f.smtp.submitted == 1)
        #expect(f.copies == 0, "a copy of the sent email stays in Drafts")
        await finish(f)
    }

    @Test("A send that fails during a save keeps the draft's copy, and the draft knows it")
    func failedSendKeepsTheCopy() async throws {
        let f = try await makeFixture()
        let draftId = "draft-\(UUID().uuidString)"
        f.smtp.refuseEverything()
        f.server.holdAnswerAfterApplying(containing: "APPEND")
        _ = try await save(f, draftId, body: "Words")
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        try await copyIsStored(f, draftId, answered: false)
        let uploading = try #require(try await draft(f, draftId)?.rfc822MessageId)

        try await send(f, draftId, body: "Words again")
        try await eventually("control: the send failed for good") {
            await AccountManager.shared.drainOutbox()
            return try await f.pool.read { db in try OutboxMessage.fetchAll(db) }.map(\.outboxStatus) == [.failed]
        }
        #expect(try await draft(f, draftId)?.rfc822MessageId == uploading, "the draft is still the one being uploaded")
        f.server.releaseHeldAnswer(containing: "APPEND")
        try await eventually("the answer is taken") { try await draft(f, draftId)?.serverDraftId != nil }
        try await queueRests(f)
        #expect(f.copies == 1, "the copy stays, since the email is not out")
        #expect(f.smtp.submitted == 0)
        await finish(f)
    }

    @Test("A draft saved again during a save is on the server once", arguments: [true, false])
    func savedAgain(answered: Bool) async throws {
        let f = try await makeFixture()
        let draftId = "draft-\(UUID().uuidString)"
        if !answered { f.server.holdAnswerAfterApplying(containing: "APPEND") }
        _ = try await save(f, draftId, body: "Words")
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        try await copyIsStored(f, draftId, answered: answered)
        let first = f.server.messageIDs(in: "Drafts")

        _ = try await save(f, draftId, body: "Words again")
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        if !answered { f.server.releaseHeldAnswer(containing: "APPEND") }
        try await eventually("the new words are saved") { try await draft(f, draftId)?.serverPushStatus == "pushed" }
        try await queueRests(f)
        let left = f.server.messageIDs(in: "Drafts")
        #expect(left.count == 1, "one copy of the draft")
        #expect(Set(left).isDisjoint(with: first), "the copy left has the new words")
        await finish(f)
    }

    @Test("A draft thrown away during a save leaves no copy on the server", arguments: [true, false])
    func thrownAway(answered: Bool) async throws {
        let f = try await makeFixture()
        let draftId = "draft-\(UUID().uuidString)"
        if !answered { f.server.holdAnswerAfterApplying(containing: "APPEND") }
        let epoch = try await save(f, draftId, body: "Words").epoch
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        try await copyIsStored(f, draftId, answered: answered)

        #expect(await ComposeDraftDiscard.run(
            .wholeDraft, draftId: draftId, epoch: epoch, readState: .loaded, isSavingDraft: false, isSending: false,
            agentSendFence: ComposeAgentSendFence()) == .dismiss)
        #expect(try await draft(f, draftId) == nil, "control: the draft is gone from the phone")
        if !answered { f.server.releaseHeldAnswer(containing: "APPEND") }
        try await queueRests(f)
        #expect(f.copies == 0, "a copy of the draft thrown away stays in Drafts")
        await finish(f)
    }

    /// The second answer to an email is saved under the id of the first (`ComposeDraftKey`).
    @Test("A reply thrown away during a save, and the email answered again: only the new reply is on the server", arguments: [true, false])
    func thrownAwayThenAnsweredAgain(answered: Bool) async throws {
        let f = try await makeFixture()
        let draftId = "draft-\(UUID().uuidString)"
        if !answered { f.server.holdAnswerAfterApplying(containing: "APPEND") }
        let epoch = try await save(f, draftId, body: "Words").epoch
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        try await copyIsStored(f, draftId, answered: answered)
        let first = f.server.messageIDs(in: "Drafts")
        #expect(await ComposeDraftDiscard.run(
            .wholeDraft, draftId: draftId, epoch: epoch, readState: .loaded, isSavingDraft: false, isSending: false,
            agentSendFence: ComposeAgentSendFence()) == .dismiss)

        #expect(try await save(f, draftId, body: "Other words").before == nil, "control: the first reply is gone from the phone")
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        if !answered { f.server.releaseHeldAnswer(containing: "APPEND") }
        try await eventually("the new reply is saved") { try await draft(f, draftId)?.serverPushStatus == "pushed" }
        try await queueRests(f)
        let left = f.server.messageIDs(in: "Drafts")
        #expect(left.count == 1, "the reply thrown away stays in Drafts")
        #expect(Set(left).isDisjoint(with: first), "the copy left is the new reply's")
        await finish(f)
    }
}
