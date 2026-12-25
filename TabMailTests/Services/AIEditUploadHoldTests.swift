/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
@testable import TabMail

/// An AI edit of an open draft is on the phone at once, its upload queued with it, and reaches the
/// server only once the user saves or closes the draft (ADR-IOS-126). A draft being sent never
/// leaves a copy in the server's Drafts. Nothing about it is lost when the app ends in between.
///
/// Production throughout: the agent's autosave (`DynamicIslandChat.autoSaveDraft`), the queue
/// (`AccountManager.drainPendingQueue`) and a real `IMAPProvider`; what is measured is the APPENDs
/// and the Drafts folder of a `FakeIMAPServer`.
///
/// `.serialized` + `.processGlobalState`: replaces `AppDatabase.shared` and uses the shared
/// `AccountManager` and `DraftSessionRegistry`. Every draft id is new, so no hold crosses tests.
@Suite("An AI edit uploads once the draft is saved or closed", .serialized, .processGlobalState)
@MainActor
struct AIEditUploadHoldTests {
    private nonisolated static let sender = "sender@example.com"

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
        let accountId: String
        let server: FakeIMAPServer
        let provider: IMAPProvider
    }

    /// `drafts`: how many emails the server's Drafts folder already holds.
    private func makeFixture(drafts: Int = 0) async throws -> Fixture {
        let stored = (0..<drafts).map { index in
            FakeIMAPServer.makeMessage(uid: index + 1, rfc822Text: """
            From: Sender <\(Self.sender)>\r
            To: to@example.com\r
            Subject: Older draft \(index + 1)\r
            Message-ID: <older-\(index + 1)@example.com>\r
            Content-Type: text/plain\r
            \r
            Older draft\r

            """)
        }
        let server = FakeIMAPServer(mailboxes: ["INBOX": [], "Drafts": stored])
        server.setUidValidity(10, for: "INBOX")
        server.setUidValidity(10, for: "Drafts")
        try server.start()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let accountId = "ai-edit-\(UUID().uuidString)"
        try await pool.writeWithoutTransaction { db in
            var account = Account(emailAddress: Self.sender, displayName: "Sender", provider: .imap)
            account.id = accountId
            try account.insert(db)
            for (path, role) in [("INBOX", FolderRole.inbox), ("Drafts", .drafts)] {
                var folder = Folder(name: path, path: path, role: role, accountId: accountId)
                folder.lastKnownUidValidity = 10
                try folder.insert(db)
            }
        }
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let old = current
            current = appDatabase
            return old
        }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        return Fixture(
            pool: pool, directory: directory, previous: previous, accountId: accountId,
            server: server, provider: provider)
    }

    private func finish(_ f: Fixture) async {
        await AccountManager.shared.unregisterProviderForTesting(accountId: f.accountId)
        try? await f.provider.disconnect()
        f.server.stop()
        InstalledTestDatabaseLifetime.finish(previous: f.previous, pool: f.pool, directory: f.directory)
    }

    private func newDraftId() -> String { "draft-\(UUID().uuidString)" }

    /// The AI edits `draftId` in its compose: the agent's own save.
    private func aiEdit(_ draftId: String, body: String, cursor: ComposeGenerationCursor? = nil) async {
        let ctx = ComposeEditContext(
            recipients: ["to@example.com"], toRecipients: ["to@example.com"], ccRecipients: [], bccRecipients: [],
            toDisplayNames: [:], ccDisplayNames: [:], bccDisplayNames: [:],
            senderName: "Sender", senderEmail: Self.sender, mode: "edit_new",
            compositionPrompt: "", kbText: "", relatedDate: "", relatedSubject: "",
            relatedFrom: "", relatedTo: "", relatedCc: "", bodyText: "")
        let chat = DynamicIslandChat(
            composeContext: ctx, draftId: draftId,
            composeGenerationCursor: cursor ?? ComposeGenerationCursor(
                newEpoch: UUID().uuidString, initialExpectedPredecessor: nil),
            composeRecipients: { (["to@example.com"], [], []) },
            composeMutationAllowed: true, isExpanded: .constant(false))
        #expect(await chat.autoSaveDraft(draftKey: draftId, subject: "Plan", body: body) == nil)
    }

    /// Runs the queue until no run is going on or asked for, the one a save or a close started
    /// included. A queue that kept waking itself for a waiting upload would never get there.
    private func settle() async {
        for _ in 0..<200 {
            await AccountManager.shared.drainPendingQueue()
            try? await Task.sleep(for: .milliseconds(10))
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() { return }
        }
        Issue.record("the queue never came to rest")
    }

    private func uploads(_ f: Fixture) -> Int {
        f.server.recordedCommands().filter { $0.uppercased().contains("APPEND") }.count
    }

    private func queued(_ f: Fixture, _ draftId: String) async throws -> [PendingOperation] {
        try await f.pool.read { db in try PendingOperation.fetchAll(db).filter { $0.draftId == draftId } }
    }

    private func body(_ f: Fixture, _ draftId: String) async throws -> String? {
        try await f.pool.read { db in try Draft.fetchOne(db, key: draftId)?.body }
    }

    /// The edit is on the phone with its upload queued untouched, and the server has nothing.
    private func expectWaiting(_ f: Fixture, _ draftId: String, body expected: String, uploads count: Int = 0) async throws {
        #expect(try await body(f, draftId) == expected)
        let waiting = try await queued(f, draftId)
        #expect(!waiting.isEmpty, "the upload left the queue")
        #expect(waiting.allSatisfy { $0.status == PendingStatus.queued.rawValue && $0.retryCount == 0 })
        #expect(uploads(f) == count)
    }

    private func expectUploaded(_ f: Fixture, _ draftId: String, uploads count: Int = 1) async throws {
        #expect(try await queued(f, draftId).isEmpty)
        #expect(uploads(f) == count)
        #expect(f.server.messageIDs(in: "Drafts").count == count)
        let status = try await f.pool.read { db in try Draft.fetchOne(db, key: draftId)?.serverPushStatus }
        #expect(status == "pushed")
    }

    /// The entry the Drafts list shows for a draft that is not on the server yet.
    private func entry(_ f: Fixture, _ draftId: String) async throws -> String {
        let draft = try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) }
        return PendingOperation.draftPlaceholderHeaderPK(
            accountId: f.accountId, draftsFolderPath: "Drafts", draftId: draftId,
            instanceEpoch: try #require(draft?.instanceEpoch))
    }

    /// The Drafts list shows `entry` (with its stored text) and search finds it, or nothing of it is left.
    private func expectListed(_ f: Fixture, _ entry: String, _ listed: Bool = true) async throws {
        let (header, body) = try await f.pool.read { db in
            (try MessageHeader.fetchOne(db, key: entry) != nil,
             try MessageBody.fetchOne(db, key: ContentKey(rawValue: entry)) != nil)
        }
        #expect(header == listed)
        #expect(body == listed)
        // Search follows once the write is committed.
        var found = listed
        for _ in 0..<200 {
            found = try await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: entry)) != nil
            if found == listed { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(found == listed, "search and the Drafts list agree")
    }

    /// The email has gone out: the end of every send.
    private func completeSend(_ f: Fixture, _ row: OutboxMessage) async throws {
        try await f.pool.write { db in
            try db.execute(
                sql: "UPDATE outboxMessage SET status = 'sending', sentAt = ?, appendedToSent = 1 WHERE id = ?",
                arguments: [Date(), row.id])
            _ = try AccountManager.deleteCompletedSendAtomic(outboxId: row.id, db: db)
        }
    }

    // MARK: - Open, save, close

    @Test("An AI edit of an open draft uploads when the draft closes, and holds up no other draft")
    func uploadsAtClose() async throws {
        let f = try await makeFixture()
        let edited = newDraftId(), other = newDraftId()
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        DraftSessionRegistry.shared.register(edited)
        await aiEdit(edited, body: "Edited by the AI", cursor: cursor)
        await aiEdit(edited, body: "Edited by the AI again", cursor: cursor)
        await settle()
        try await expectWaiting(f, edited, body: "Edited by the AI again")

        await aiEdit(other, body: "Not open any more")
        await settle()
        try await expectUploaded(f, other)
        try await expectWaiting(f, edited, body: "Edited by the AI again", uploads: 1)

        DraftSessionRegistry.shared.unregister(edited)
        await settle()
        try await expectUploaded(f, edited, uploads: 2)
        await finish(f)
    }

    /// Without this the upload would wait for the next change or poll.
    @Test("The close itself starts the upload")
    func closeStartsTheQueue() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        await settle()
        try await expectWaiting(f, draftId, body: "Edited by the AI")
        DraftSessionRegistry.shared.unregister(draftId)
        for _ in 0..<500 where uploads(f) == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(uploads(f) == 1)
        await settle()
        await finish(f)
    }

    @Test("Save uploads at once while the draft is still open, and a later AI edit waits again")
    func uploadsAtSave() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI", cursor: cursor)
        await settle()
        // What `ComposeView.saveDraftAndDismiss` runs once its row is written (`saveReleasesFirst`).
        DraftSessionRegistry.shared.releaseUpload(draftId)
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        await settle()
        try await expectUploaded(f, draftId)

        await aiEdit(draftId, body: "Edited after the save", cursor: cursor)
        await settle()
        try await expectWaiting(f, draftId, body: "Edited after the save", uploads: 1)
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        await finish(f)
    }

    /// Compose's Save is private to a view that needs a window, so its order is read from the source.
    @Test("Compose's Save ends the wait before it queues its upload")
    func saveReleasesFirst() throws {
        let save = try Self.functionBody("private func saveDraftAndDismiss() async {", in: "TabMail/Views/Compose/ComposeView.swift")
        let release = try #require(save.range(of: "DraftSessionRegistry.shared.releaseUpload(draftId)"))
        let queue = try #require(save.range(of: "await AccountManager.shared.queueDraftSave("))
        #expect(release.upperBound < queue.lowerBound)
    }

    /// An upload already waiting sends the row as it is when it runs, so the wait starts before the
    /// edit is on the row.
    @Test("An AI edit makes the draft wait before it saves the edit")
    func editWaitsBeforeItIsSaved() throws {
        let edit = try Self.functionBody("func autoSaveDraft(", in: "TabMail/Views/Inbox/DynamicIslandChatButton.swift")
        let hold = try #require(edit.range(of: "DraftSessionRegistry.shared.holdUploadWhileOpen(draftKey)"))
        let save = try #require(edit.range(of: "DraftStore.shared."))
        #expect(hold.upperBound < save.lowerBound)
    }

    private static func functionBody(_ declaration: String, in path: String) throws -> Substring {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try #require(source.range(of: declaration))
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        return Substring(source[start.upperBound..<end.lowerBound])
    }

    @Test("A draft open twice waits for its last close; another open draft waits for its own")
    func eachWaitsForItsOwnLastClose() async throws {
        let f = try await makeFixture()
        let twice = newDraftId(), other = newDraftId()
        DraftSessionRegistry.shared.register(twice)
        DraftSessionRegistry.shared.register(twice)
        DraftSessionRegistry.shared.register(other)
        await aiEdit(twice, body: "Open twice")
        await aiEdit(other, body: "Open once")
        DraftSessionRegistry.shared.unregister(twice)
        await settle()
        try await expectWaiting(f, twice, body: "Open twice")
        try await expectWaiting(f, other, body: "Open once")

        DraftSessionRegistry.shared.unregister(twice)
        await settle()
        try await expectUploaded(f, twice)
        try await expectWaiting(f, other, body: "Open once", uploads: 1)

        DraftSessionRegistry.shared.unregister(other)
        await settle()
        try await expectUploaded(f, other, uploads: 2)
        await finish(f)
    }

    @Test("An upload already waiting when the AI edits waits too, since it would carry the edit")
    func olderUploadWaitsToo() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        let cursor = ComposeGenerationCursor(newEpoch: UUID().uuidString, initialExpectedPredecessor: nil)
        // Saved with no connection to the account, so the upload is still queued.
        await AccountManager.shared.unregisterProviderForTesting(accountId: f.accountId)
        await aiEdit(draftId, body: "Saved before", cursor: cursor)
        await settle()
        #expect(try await queued(f, draftId).count == 1)

        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI", cursor: cursor)
        await AccountManager.shared.registerProviderForTesting(accountId: f.accountId, provider: f.provider)
        await settle()
        #expect(try await queued(f, draftId).count == 2)
        try await expectWaiting(f, draftId, body: "Edited by the AI")
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        try await expectUploaded(f, draftId)
        await finish(f)
    }

    /// Only memory holds the upload: with it gone, the queue on disk uploads the edit.
    @Test("An app that ends while the draft is open uploads the edit at the next launch")
    func uploadsAfterTheAppEnds() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        await settle()
        try await expectWaiting(f, draftId, body: "Edited by the AI")
        // A new process knows of no open draft and no wait; its launch runs the queue.
        DraftSessionRegistry.shared.releaseUpload(draftId)
        await settle()
        try await expectUploaded(f, draftId)
        DraftSessionRegistry.shared.unregister(draftId)
        await finish(f)
    }

    @Test("A draft discarded after an AI edit uploads nothing")
    func discardUploadsNothing() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        await settle()
        let entry = try await entry(f, draftId)
        try await expectListed(f, entry)
        let stored = try await f.pool.read { db in try Draft.fetchOne(db, key: draftId)?.instanceEpoch }
        let epoch: String = try #require(stored)

        let refreshes = Mutex(0)
        let observer = NotificationCenter.default.addObserver(
            forName: .inboxDataDidChange, object: nil, queue: nil) { _ in refreshes.withLock { $0 += 1 } }
        let outcome = await ComposeDraftDiscard.run(
            .wholeDraft, draftId: draftId, epoch: epoch, readState: .loaded,
            isSavingDraft: false, isSending: false, agentSendFence: ComposeAgentSendFence())
        NotificationCenter.default.removeObserver(observer)
        #expect(outcome == .dismiss)
        try await expectListed(f, entry, false)
        #expect(refreshes.withLock { $0 } > 0, "the Drafts list on screen reloads")

        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        #expect(try await queued(f, draftId).isEmpty)
        #expect(uploads(f) == 0)
        await finish(f)
    }

    @Test("A draft deleted in the Drafts list before its upload uploads nothing and leaves search")
    func deleteInTheDraftsListUploadsNothing() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        await settle()
        let entry = try await entry(f, draftId)
        try await expectListed(f, entry)

        let folder = try #require(try FolderEpochTestFixture.readFolder(
            accountId: f.accountId, path: "Drafts", pool: f.pool))
        let list = InboxViewModel(folders: [folder])
        #expect(await list.delete(entry, stamp: list.displayStamp))
        #expect(try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) } == nil)
        try await expectListed(f, entry, false)

        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        #expect(try await queued(f, draftId).isEmpty)
        #expect(uploads(f) == 0)
        await finish(f)
    }

    /// The folder lost its role after the edit, as when the user picks none under Folder Roles.
    @Test("Discard works on an account with no Drafts folder")
    func discardWithoutADraftsFolder() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        let draft = try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) }
        let epoch = try #require(draft?.instanceEpoch)
        try await f.pool.write { db in
            try db.execute(
                sql: "UPDATE folder SET role = ? WHERE accountId = ? AND path = 'Drafts'",
                arguments: [FolderRole.custom.rawValue, f.accountId])
        }
        #expect(try await DraftStore.shared.deleteAsync(id: draftId, expectedInstanceEpoch: epoch))
        #expect(try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) } == nil)
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        await finish(f)
    }

    /// Once uploaded, the draft is listed under its server copy, which only the server's own delete
    /// removes.
    @Test("Deleting the phone's draft leaves the entry of an uploaded copy")
    func uploadedEntryStays() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        await aiEdit(draftId, body: "Edited by the AI")
        await settle()
        try await expectUploaded(f, draftId)
        let draft = try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) }
        let uid = try #require(draft?.serverDraftId)
        let epoch = try #require(draft?.instanceEpoch)
        let uploaded = "\(f.accountId):Drafts:\(uid)"
        try await expectListed(f, uploaded)
        try await f.pool.write { db in
            try DraftStore.applyDelete(id: draftId, expectedInstanceEpoch: epoch, db: db)
        }
        try await expectListed(f, uploaded)
        await finish(f)
    }

    // MARK: - Send

    /// The draft's email in the Outbox, as Send leaves it.
    private func send(
        _ f: Fixture, _ draftId: String, status: OutboxStatus, from accountId: String? = nil, sentAt: Date? = nil
    ) async throws -> OutboxMessage {
        let stored = try await f.pool.read { db in try Draft.fetchOne(db, key: draftId)?.instanceEpoch }
        let epoch: String = try #require(stored)
        var row = OutboxMessage(
            accountId: accountId ?? f.accountId,
            draft: DraftMessage(to: ["to@example.com"], subject: "Plan", body: "Edited by the AI"))
        row.draftId = draftId
        row.instanceEpoch = epoch
        row.status = status.rawValue
        row.sentAt = sentAt
        // Far enough ahead that no Outbox run claims the row during the test.
        row.holdUntil = Date().addingTimeInterval(3600)
        let inserted = row
        try await f.pool.write { db in try inserted.insert(db) }
        return inserted
    }

    /// Every state of the row until the send is finished off, and a draft sent from another account
    /// than the queued upload's: Send's save moved it there (ios#2134).
    enum InOutbox: String, CaseIterable, Sendable { case queued, sending, sentNotFinalized, otherFrom }

    @Test("A sent draft never reaches the server's Drafts, also when the app ended before it went out",
          arguments: InOutbox.allCases, [false, true])
    func sentDraftIsNotUploaded(_ state: InOutbox, appEnded: Bool) async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        let otherAccount = "other-from-\(UUID().uuidString)"
        _ = try FolderEpochTestFixture.makeAccount(id: otherAccount, provider: .imap, pool: f.pool)
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        await settle()
        if state == .otherFrom {
            var moved = try #require(try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) })
            let epoch = try #require(moved.instanceEpoch)
            moved.accountId = otherAccount
            moved.updatedAt += 1
            #expect(try await DraftStore.shared.saveAsync(moved, epoch: epoch, expectedPredecessor: epoch, forSend: true) == .applied)
        }
        let entry = try await entry(f, draftId)
        let row = try await send(
            f, draftId, status: state == .queued || state == .otherFrom ? .queued : .sending,
            from: state == .otherFrom ? otherAccount : nil,
            sentAt: state == .sentNotFinalized ? Date() : nil)
        // The compose closes after Send; a new process never had it open.
        if appEnded { DraftSessionRegistry.shared.releaseUpload(draftId) }
        DraftSessionRegistry.shared.unregister(draftId)
        #expect(!DraftSessionRegistry.shared.isUploadHeld(draftId))
        await settle()
        try await expectWaiting(f, draftId, body: "Edited by the AI")

        // The move took the first account's entry with it; the other account has no Drafts folder.
        try await expectListed(f, entry, state != .otherFrom)
        try await completeSend(f, row)
        try await expectListed(f, entry, false)
        await settle()
        #expect(try await queued(f, draftId).isEmpty)
        #expect(uploads(f) == 0)
        #expect(f.server.messageIDs(in: "Drafts").isEmpty)
        await finish(f)
    }

    /// A listing of the newest emails judges no entry without a UID, so no sync would remove it.
    @Test("A sent draft leaves a Drafts folder too large for one listing")
    func sentDraftLeavesALargeDraftsFolder() async throws {
        let f = try await makeFixture(drafts: SyncConfig.syncMessageLimit + 10)
        let folder = try #require(try FolderEpochTestFixture.readFolder(
            accountId: f.accountId, path: "Drafts", pool: f.pool))
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        let entry = try await entry(f, draftId)
        let row = try await send(f, draftId, status: .queued)
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        _ = try await SyncEngine().syncFolderMessages(folder: folder, provider: f.provider)
        try await expectListed(f, entry)

        try await completeSend(f, row)
        await settle()
        _ = try await SyncEngine().syncFolderMessages(folder: folder, provider: f.provider)
        try await expectListed(f, entry, false)
        let others = try await f.pool.read { db in
            try MessageHeader.filter(Column("folderId") == "\(f.accountId):Drafts").fetchCount(db)
        }
        #expect(others >= SyncConfig.syncMessageLimit)
        await finish(f)
    }

    /// The upload started before the email went out and ends after it.
    @Test("An upload running while its email goes out does not bring the phone's own entry back")
    func runningUploadLeavesNoEntry() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        f.server.holdNextCommand(containing: "APPEND")
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        let entry = try await entry(f, draftId)
        DraftSessionRegistry.shared.unregister(draftId)
        for _ in 0..<500 where !f.server.isHoldingCommand(containing: "APPEND") {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(f.server.isHoldingCommand(containing: "APPEND"))
        let row = try await send(f, draftId, status: .queued)
        try await completeSend(f, row)
        try await expectListed(f, entry, false)
        f.server.releaseHeldCommand(containing: "APPEND")
        await settle()
        #expect(try await queued(f, draftId).isEmpty)
        try await expectListed(f, entry, false)
        // The upload was under way, so the server has its copy (IOS-DRAFT-015): the list may show
        // that one, under the number the server gave it.
        #expect(f.server.messageIDs(in: "Drafts").count == 1)
        let listed = try await f.pool.read { db in
            try MessageHeader.filter(Column("folderId") == "\(f.accountId):Drafts").fetchAll(db)
        }
        #expect(listed.count <= 1)
        #expect(listed.allSatisfy { Int($0.messageId) != nil })
        await finish(f)
    }

    /// The draft was opened and saved again, under a new generation, while its first email went out.
    @Test("A send keeps the entry of a newer draft under the same id")
    func newerDraftKeepsItsEntry() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        let row = try await send(f, draftId, status: .queued)
        let newer = UUID().uuidString
        try await f.pool.write { db in
            try db.execute(sql: "UPDATE draft SET instanceEpoch = ? WHERE id = ?", arguments: [newer, draftId])
        }
        #expect(await AccountManager.shared.queueDraftSave(draftId: draftId, accountId: f.accountId) == .queued)
        let entry = try await entry(f, draftId)
        try await expectListed(f, entry)
        try await completeSend(f, row)
        try await expectListed(f, entry)
        #expect(try await f.pool.read { db in try Draft.fetchOne(db, key: draftId) } != nil)
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        await finish(f)
    }

    /// The email stays in the Outbox, where the user retries it, moves it to Drafts or discards it.
    @Test("A send that failed for good uploads the draft once it is moved to Drafts")
    func failedSendUploadsOnceMoved() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        let row = try await send(f, draftId, status: .failed)
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        try await expectWaiting(f, draftId, body: "Edited by the AI")
        try await takeBack(f, row, draftId)
        await settle()
        try await expectUploaded(f, draftId)
        await finish(f)
    }

    /// The cancellation behind Undo Send and the Outbox's move to Drafts.
    private func takeBack(_ f: Fixture, _ row: OutboxMessage, _ draftId: String) async throws {
        let result = AccountManager.shared.discardOutboxMessageReturningDraftConfirmed(
            row.id, authority: PendingSendService.RetainedDraftAuthority(
                draftId: draftId, accountId: f.accountId, instanceEpoch: try #require(row.instanceEpoch)))
        #expect(result.cancelled)
        #expect(result.returnedToDrafts)
    }

    @Test("Undo Send returns the draft to Drafts and uploads it once")
    func undoneSendUploads() async throws {
        let f = try await makeFixture()
        let draftId = newDraftId()
        DraftSessionRegistry.shared.register(draftId)
        await aiEdit(draftId, body: "Edited by the AI")
        let row = try await send(f, draftId, status: .queued)
        DraftSessionRegistry.shared.unregister(draftId)
        await settle()
        try await expectWaiting(f, draftId, body: "Edited by the AI")
        try await takeBack(f, row, draftId)
        await settle()
        try await expectUploaded(f, draftId)
        await finish(f)
    }

    // MARK: - Every account type

    @Test("The wait is the same for every account type",
          arguments: [AccountProvider.gmail, .outlook, .imap, .icloud])
    func everyAccountTypeWaits(_ type: AccountProvider) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let accountId = "ai-edit-\(type.rawValue)-\(UUID().uuidString)"
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: type, pool: pool)
        let draftId = newDraftId()
        let id = try await pool.write { db -> String in
            var op = PendingOperation.draftSave(
                draftId: draftId, accountId: accountId, folderPath: "Drafts", instanceEpoch: "E1")
            try op.insert(db)
            return op.id
        }
        let policy = AccountOperationExecutor.SchedulingPolicy(availableAccountIds: [accountId])
        func ready() async throws -> Bool {
            try await pool.read { db in
                if case .ready = try policy.eligibility(id: id, db: db) { return true }
                return false
            }
        }
        #expect(try await ready())
        DraftSessionRegistry.shared.register(draftId)
        DraftSessionRegistry.shared.holdUploadWhileOpen(draftId)
        #expect(try await !ready())
        DraftSessionRegistry.shared.unregister(draftId)
        #expect(try await ready())
    }
}
