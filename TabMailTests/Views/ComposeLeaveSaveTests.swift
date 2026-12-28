/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// What leaving the app writes for an unfinished email, and what Discard gives back (#2290), over a real
/// database and real attachment files. Discard returns a draft that is on the mail server to what it was, files
/// included, touches no other draft, and keeps the saved words when it cannot; a draft that never reached the
/// server is deleted by Discard, as before (ADR-IOS-096).
@Suite("Leaving the app saves the unfinished email, and Discard takes it back", .serialized, .processGlobalState)
@MainActor
struct ComposeLeaveSaveTests {
    nonisolated private static let accountId = "leave-save"
    nonisolated private static let otherAccountId = "leave-save-other"
    nonisolated private static let otherDraftId = "leave-save-another-draft"
    nonisolated private static let generation = "generation"
    nonisolated private static let earlierWords = "Last saved text"
    nonisolated private static let typedWords = "Last saved text, and more"
    nonisolated private static let uidValidity = 77

    private static let earlierFile = DraftAttachment(filename: "earlier.txt", mimeType: "text/plain", data: Data([1, 2, 3]))
    private static let addedFile = DraftAttachment(filename: "added.txt", mimeType: "text/plain", data: Data([4, 5]))

    /// One open compose: its saver, its generation, and the database under it.
    private struct Open {
        let pool: DatabasePool
        let draftId: String
        let cursor: ComposeGenerationCursor
        let saver = ComposeLeaveSave()

        init(pool: DatabasePool, draftId: String, hasRow: Bool) {
            self.pool = pool
            self.draftId = draftId
            cursor = ComposeGenerationCursor(
                newEpoch: ComposeLeaveSaveTests.generation,
                initialExpectedPredecessor: hasRow ? ComposeLeaveSaveTests.generation : nil)
        }

        func row(_ id: String? = nil) async throws -> Draft? {
            let id = id ?? draftId
            return try await pool.read { try Draft.fetchOne($0, key: id) }
        }

        func files(_ id: String? = nil) async throws -> [DraftAttachment] {
            guard let dir = try await row(id)?.attachmentsDirName else { return [] }
            return try DraftAttachmentStorage.loadAttachments(dirName: dir)
        }
    }

    /// A value a test changes while a task reads it.
    @MainActor
    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private enum Earlier { case none, local, onServer }

    private static func saved(_ id: String, onServer: Bool) throws -> Draft {
        let dir = DraftAttachmentStorage.newStagingDirName()
        try DraftAttachmentStorage.saveAttachments([earlierFile], dirName: dir)
        let time = Date().addingTimeInterval(-600).timeIntervalSince1970
        var draft = Draft(
            id: id, accountId: accountId, toJSON: Draft.encodeStringArray(["kim@example.com"]),
            ccJSON: Draft.encodeStringArray(["lee@example.com"]), bccJSON: Draft.encodeStringArray([]),
            subject: "Picnic", body: earlierWords, replyToId: nil, isForward: false, editHistoryJSON: nil,
            createdAt: time, updatedAt: time, serverDraftId: onServer ? "42" : nil,
            serverPushStatus: onServer ? "pushed" : nil, rfc822MessageId: nil, attachmentsDirName: dir)
        draft.instanceEpoch = generation
        if onServer {
            draft.serverDraftFolderPath = "Drafts"
            draft.serverDraftUidValidity = uidValidity
        }
        return draft
    }

    /// An open compose over `earlier`, with another draft of the same account beside it.
    private func withOpen(_ earlier: Earlier, _ body: @MainActor (Open) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        for id in [Self.accountId, Self.otherAccountId] {
            _ = try FolderEpochTestFixture.makeAccount(id: id, provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(
                accountId: id, path: "Drafts", role: .drafts, pool: pool, lastKnownUidValidity: Self.uidValidity)
        }
        let draftId = "leave-save-\(UUID().uuidString)"
        let other = try Self.saved(Self.otherDraftId, onServer: true)
        try await pool.write { try other.insert($0) }
        if earlier != .none {
            let draft = try Self.saved(draftId, onServer: earlier == .onServer)
            try await pool.write { try draft.insert($0) }
        }
        DraftSessionRegistry.shared.register(draftId)
        let result: Result<Void, any Error>
        do { result = .success(try await body(Open(pool: pool, draftId: draftId, hasRow: earlier != .none))) } catch { result = .failure(error) }
        DraftSessionRegistry.shared.releaseUpload(draftId)
        DraftSessionRegistry.shared.unregister(draftId)
        let dirs = (try? await pool.read { try Draft.fetchAll($0).compactMap(\.attachmentsDirName) }) ?? []
        for dir in dirs { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        try result.get()
    }

    private func email(
        _ open: Open, body: String = Self.typedWords, files: [DraftAttachment] = [], accountId: String = Self.accountId,
        takenAt: Double = Date().timeIntervalSince1970
    ) -> ComposeLeaveSave.Wish {
        .keep(.init(
            draftId: open.draftId, cursor: open.cursor, accountId: accountId,
            content: .init(
                subject: "Picnic", body: body, to: ["kim@example.com"], cc: [], bcc: [],
                attachmentsFingerprint: files.map { "\($0.filename)|\($0.data.count)" }),
            attachments: files, replyTo: nil, isForward: false, isReplyAll: false, takenAt: takenAt))
    }

    private func leave(_ open: Open, _ wish: ComposeLeaveSave.Wish) async {
        await open.saver.leave(files: ComposeAttachmentCarryGate()) { wish }
    }

    /// The Discard of Close's question.
    private func discard(_ open: Open) async -> ComposeDraftDiscard.Outcome {
        await ComposeDraftDiscard.run(
            .unsavedEdits, draftId: open.draftId, epoch: Self.generation, readState: .loaded,
            isSavingDraft: false, isSending: false, agentSendFence: ComposeAgentSendFence(), putBack: open.saver.takeBack)
    }

    private static func folderExists(_ dir: String?) -> Bool {
        dir.map { FileManager.default.fileExists(atPath: DraftAttachmentStorage.dirURL(for: $0).path) } ?? false
    }

    /// Every write of `body` to a draft fails.
    private static func refuseWrites(of body: String, _ pool: DatabasePool) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_words BEFORE UPDATE ON draft WHEN NEW.body = '\(body)'
                BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                """)
            try db.execute(sql: """
                CREATE TRIGGER refuse_new_words BEFORE INSERT ON draft WHEN NEW.body = '\(body)'
                BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                """)
        }
    }

    // MARK: - Discard gives the earlier draft back

    @Test("Discard brings back the words, people and files of a draft on the server, whether files were added or removed",
          arguments: [true, false])
    func discardBringsBackAServerDraft(filesAdded: Bool) async throws {
        try await withOpen(.onServer) { open in
            let id = open.draftId
            try await open.pool.write { db in
                try db.execute(
                    sql: "UPDATE draft SET subject = 'Lunch', toJSON = ?, bccJSON = ? WHERE id = ?",
                    arguments: [Draft.encodeStringArray(["ann@example.com"]), Draft.encodeStringArray(["bo@example.com"]), id])
            }
            let otherBefore = try #require(try await open.row(Self.otherDraftId))
            let files = filesAdded ? [Self.earlierFile, Self.addedFile] : []
            await leave(open, email(open, body: "first", files: files))
            await leave(open, email(open, files: files))
            let left = try #require(try await open.row())
            #expect(left.body == Self.typedWords && left.serverDraftId == "42", "control: leaving saved it")
            #expect(left.subject == "Picnic" && left.toArray == ["kim@example.com"] && left.ccArray.isEmpty && left.bccArray.isEmpty)
            #expect(try await open.files().map(\.filename) == files.map(\.filename))

            #expect(await discard(open) == .dismiss)
            let back = try #require(try await open.row())
            #expect(back.body == Self.earlierWords && back.subject == "Lunch")
            #expect(back.toArray == ["ann@example.com"] && back.ccArray == ["lee@example.com"] && back.bccArray == ["bo@example.com"])
            #expect(back.serverDraftId == "42")
            let backFiles = try await open.files()
            #expect(backFiles.map(\.filename) == ["earlier.txt"] && backFiles.map(\.data) == [Self.earlierFile.data])
            #expect(!Self.folderExists(left.attachmentsDirName), "the files leaving saved are gone")

            let otherAfter = try #require(try await open.row(Self.otherDraftId))
            #expect(otherAfter.isSameVersion(as: otherBefore) && otherAfter.body == otherBefore.body)
            #expect(try await open.files(Self.otherDraftId).map(\.data) == [Self.earlierFile.data])
        }
    }

    @Test("The Drafts list shows the words that were left, and the earlier ones after Discard or once changed back",
          arguments: [true, false])
    func draftsListFollows(changedBack: Bool) async throws {
        try await withOpen(.onServer) { open in
            let id = open.draftId
            try await open.pool.write { try $0.execute(sql: "UPDATE draft SET subject = 'Lunch' WHERE id = ?", arguments: [id]) }
            @MainActor func listed() async throws -> [String] {
                try await open.pool.read { db in
                    let entries = try MessageHeader.filter(Column("folderPath") == "Drafts").fetchAll(db)
                    return try entries.flatMap { entry in
                        [entry.subject, entry.snippet, try MessageBody.fetchOne(db, key: entry.id)?.htmlContent ?? ""]
                    }
                }
            }
            await leave(open, email(open))
            let left = try await listed()
            try #require(left.count == 3, "one entry")
            #expect(left[0] == "Picnic" && left[1] == Self.typedWords && left[2].contains(Self.typedWords))
            if changedBack { await leave(open, .takeBack) } else { #expect(await discard(open) == .dismiss) }
            let back = try await listed()
            try #require(back.count == 3, "one entry")
            #expect(back[0] == "Lunch" && back[1] == Self.earlierWords)
            #expect(back[2].contains(Self.earlierWords) && !back[2].contains(Self.typedWords))
        }
    }

    @Test("When the earlier draft cannot be put back, Discard says so and the saved words and files stay")
    func failedRestoreKeepsTheWords() async throws {
        try await withOpen(.onServer) { open in
            await leave(open, email(open, files: [Self.addedFile]))
            try await Self.refuseWrites(of: Self.earlierWords, open.pool)
            guard case .refused = await discard(open) else {
                Issue.record("Discard went on although the draft was not put back")
                return
            }
            #expect(try await open.row()?.body == Self.typedWords)
            #expect(try await open.files().map(\.data) == [Self.addedFile.data])

            try await open.pool.write { try $0.execute(sql: "DROP TRIGGER refuse_words") }
            #expect(await discard(open) == .dismiss, "the next Discard works")
            #expect(try await open.row()?.body == Self.earlierWords)
        }
    }

    @Test("Discard of a draft that never reached the server deletes it with its files, also one saved before",
          arguments: [true, false])
    func discardDeletesALocalDraft(savedBefore: Bool) async throws {
        try await withOpen(savedBefore ? .local : .none) { open in
            await leave(open, email(open, files: [Self.addedFile]))
            let left = try #require(try await open.row())
            #expect(left.body == Self.typedWords, "control: leaving saved it")
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row() == nil)
            #expect(!Self.folderExists(left.attachmentsDirName))
            #expect(try await open.row(Self.otherDraftId) != nil)
        }
    }

    @Test("Discard keeps an AI edit saved after leaving: only the words typed since go")
    func laterAIEditStays() async throws {
        try await withOpen(.onServer) { open in
            await leave(open, email(open))
            var edited = try #require(try await open.row())
            edited.body = "The AI's version"
            edited.updatedAt = Date().addingTimeInterval(1).timeIntervalSince1970
            let toSave = edited
            try await open.cursor.admit { epoch, predecessor in
                try await DraftStore.shared.saveAsync(toSave, epoch: epoch, expectedPredecessor: predecessor)
            }
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == "The AI's version")
        }
    }

    /// An AI edit saved over the open draft, as the agent saves it.
    private func aiEdit(_ open: Open, _ words: String) async throws {
        var edited = try #require(try await open.row())
        edited.body = words
        edited.updatedAt = Date().addingTimeInterval(0.05).timeIntervalSince1970
        let toSave = edited
        try await open.cursor.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(toSave, epoch: epoch, expectedPredecessor: predecessor)
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test("Discard goes back to the AI's version when the email was left after it", arguments: [true, false])
    func leftAfterAnAIEdit(leftBeforeToo: Bool) async throws {
        try await withOpen(.onServer) { open in
            if leftBeforeToo { await leave(open, email(open, body: "typed first")) }
            try await aiEdit(open, "The AI's version")
            await leave(open, email(open, body: "typed after the AI"))
            #expect(try await open.row()?.body == "typed after the AI", "control: leaving saved it")
            #expect(await discard(open) == .dismiss)
            let back = try #require(try await open.row())
            #expect(back.body == "The AI's version" && back.serverPushStatus == "dirty", "and it still goes to the server")
        }
    }

    /// Leaving is held between its read of the row and its save, at the read of the row's files.
    @Test("An AI edit saved while leaving is still reading the draft stays, and Discard goes back to it")
    func aiEditDuringTheSave() async throws {
        try await withOpen(.onServer) { open in
            var edited = try #require(try await open.row())
            let dir = try #require(edited.attachmentsDirName)
            let held = HeldDraftFileRead(dirName: dir)
            defer { held.finish() }
            let onScreen = Box(Self.typedWords)
            let leaving = Task {
                await open.saver.leave(files: ComposeAttachmentCarryGate()) { email(open, body: onScreen.value) }
            }
            let deadline = Date().addingTimeInterval(10)
            while !held.hasBegun, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(held.hasBegun, "control: leaving has read the draft")
            onScreen.value = "The AI's version"
            edited.body = onScreen.value
            edited.updatedAt = Date().timeIntervalSince1970
            let toSave = edited
            try await open.cursor.admit { epoch, predecessor in
                try await DraftStore.shared.saveAsync(toSave, epoch: epoch, expectedPredecessor: predecessor)
            }
            #expect(try await open.row()?.body == "The AI's version", "control: the AI edit is saved, and leaving has saved nothing yet")
            held.release()
            await leaving.value
            #expect(try await open.row()?.body == "The AI's version")
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == "The AI's version", "a saved AI edit is not taken back")
        }
    }

    @Test("After a Send that could not be queued, Discard goes back past Send's save, but not past an AI edit before it",
          arguments: [true, false])
    func discardAfterAFailedSend(aiEditedBefore: Bool) async throws {
        try await withOpen(.onServer) { open in
            await leave(open, email(open))
            if aiEditedBefore { try await aiEdit(open, "The AI's version") }
            let beforeSend = try await open.row()
            // Send saves the draft the same way.
            try await aiEdit(open, "What Send saved")
            let sent = try #require(try await open.row())
            open.saver.savedInVain(over: beforeSend, savedAt: sent.updatedAt)
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == (aiEditedBefore ? "What Send saved" : Self.earlierWords))
        }
    }

    @Test("Words typed after leaving, sent in vain and changed back to what was left are saved by the next leave")
    func leftAgainAfterAFailedSend() async throws {
        try await withOpen(.onServer) { open in
            await leave(open, email(open))
            let left = try await open.row()
            try await aiEdit(open, "What Send saved")
            let sent = try #require(try await open.row())
            open.saver.savedInVain(over: left, savedAt: sent.updatedAt)
            await leave(open, email(open))
            #expect(try await open.row()?.body == Self.typedWords)
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == Self.earlierWords)
        }
    }

    @Test("The draft put back is a reply to all as it was")
    func replyToAllStays() async throws {
        try await withOpen(.onServer) { open in
            try await open.pool.write { try $0.execute(sql: "UPDATE draft SET isReplyAll = 1") }
            await leave(open, email(open))
            #expect(await discard(open) == .dismiss)
            let back = try #require(try await open.row())
            #expect(back.body == Self.earlierWords && back.isReplyAll)
        }
    }

    @Test("A draft that cannot be read, or not be deleted, is not discarded: the words and files stay", arguments: ["read", "delete"])
    func refusedTakeBack(step: String) async throws {
        try await withOpen(.none) { open in
            await leave(open, email(open, files: [Self.addedFile]))
            let (refuse, allow) = step == "read"
                ? ("ALTER TABLE draft RENAME TO draftAway", "ALTER TABLE draftAway RENAME TO draft")
                : ("CREATE TRIGGER keep_draft BEFORE DELETE ON draft BEGIN SELECT RAISE(ABORT, 'kept'); END", "DROP TRIGGER keep_draft")
            try await open.pool.write { try $0.execute(sql: refuse) }
            let refusal = await open.saver.takeBack()
            try await open.pool.write { try $0.execute(sql: allow) }
            #expect(refusal != nil)
            #expect(try await open.row()?.body == Self.typedWords)
            #expect(try await open.files().map(\.data) == [Self.addedFile.data])
            #expect(await discard(open) == .dismiss, "the next Discard works")
            #expect(try await open.row() == nil)
        }
    }

    // MARK: - Changed back

    @Test("Changed back to how it was opened: a new draft goes, an earlier one is as before, and the next change is saved",
          arguments: [true, false])
    func changedBack(earlier: Bool) async throws {
        try await withOpen(earlier ? .local : .none) { open in
            await leave(open, email(open, files: [Self.addedFile]))
            let dir = try #require(try await open.row()).attachmentsDirName
            await leave(open, .takeBack)
            #expect(try await open.row()?.body == (earlier ? Self.earlierWords : nil))
            #expect(try await open.files().map(\.data) == (earlier ? [Self.earlierFile.data] : []))
            #expect(!Self.folderExists(dir))

            await leave(open, email(open, body: "typed again"))
            #expect(try await open.row()?.body == "typed again", "the same compose saves again")
        }
    }

    @Test("Nothing to take back leaves the draft as it is")
    func nothingToTakeBack() async throws {
        try await withOpen(.local) { open in
            let before = try #require(try await open.row())
            await leave(open, .takeBack)
            await leave(open, .nothing)
            let after = try #require(try await open.row())
            #expect(after.isSameVersion(as: before) && after.updatedAt == before.updatedAt)
        }
    }

    // MARK: - What leaving saves

    @Test("Left again unchanged, nothing is written; the draft keeps its account when another From is picked")
    func secondLeave() async throws {
        try await withOpen(.onServer) { open in
            await leave(open, email(open, accountId: Self.otherAccountId))
            let first = try #require(try await open.row())
            #expect(first.accountId == Self.accountId && first.serverDraftId == "42")
            await leave(open, email(open, accountId: Self.otherAccountId))
            #expect(try await open.row()?.updatedAt == first.updatedAt)
            let deletes = try await open.pool.read { db in
                try PendingOperation.fetchAll(db).filter { $0.type == .deleteDraft }.count
            }
            #expect(deletes == 0, "the server copy is not removed")
        }
    }

    @Test("Two leaves right after each other keep the newer words, also when the clock shows the same time for both")
    func twoLeavesAtOneTime() async throws {
        try await withOpen(.onServer) { open in
            let time = Date().timeIntervalSince1970
            await leave(open, email(open, body: "first", takenAt: time))
            #expect(try await open.row()?.body == "first", "control: the first leave saved")
            await leave(open, email(open, takenAt: time))
            let row = try #require(try await open.row())
            #expect(row.body == Self.typedWords && row.updatedAt == time)
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == Self.earlierWords)
        }
    }

    /// Holds the database's one writer once it is this one's turn, until the semaphore is signalled.
    private static func holdWriter(_ pool: DatabasePool, holding: OneShotGate) -> (Task<Void, any Error>, DispatchSemaphore) {
        let release = DispatchSemaphore(value: 0)
        let writer = Task.detached {
            try pool.write { _ in
                holding.open()
                _ = release.wait(timeout: .now() + 20)
            }
        }
        return (writer, release)
    }

    private static func waitUntilSaving(_ open: Open) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !DraftSessionRegistry.shared.isUploadHeld(open.draftId), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(DraftSessionRegistry.shared.isUploadHeld(open.draftId), "control: the save has begun")
    }

    @Test("A file that arrives while the words are still being saved is in the draft too")
    func fileDuringTheFirstSave() async throws {
        try await withOpen(.none) { open in
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let files = Box([DraftAttachment]())
            let holding = OneShotGate()
            let (writer, release) = Self.holdWriter(open.pool, holding: holding)
            await holding.wait()
            let leaving = Task { await open.saver.leave(files: gate) { email(open, files: files.value) } }
            try await Self.waitUntilSaving(open)
            files.value = [Self.addedFile]
            gate.complete(loading[0], succeeded: true)
            #expect(try await open.row() == nil, "control: the words are not saved yet")
            release.signal()
            await leaving.value
            try await writer.value
            #expect(try await open.row()?.body == Self.typedWords)
            #expect(try await open.files().map(\.data) == [Self.addedFile.data])
        }
    }

    /// The first save has written the row but not returned yet, so the row on disk is already leaving's own.
    @Test("Left again while the first save is still running, Discard still brings back the words from before both")
    func leftAgainDuringTheSave() async throws {
        try await withOpen(.onServer) { open in
            let holding = OneShotGate()
            let (writer, release) = Self.holdWriter(open.pool, holding: holding)
            await holding.wait()
            let first = Task { await leave(open, email(open, body: "first")) }
            try await Self.waitUntilSaving(open)
            try await Task.sleep(for: .milliseconds(300))
            // Behind the first save's own write, and before it is queued.
            let holdingAgain = OneShotGate()
            let (writerAgain, releaseAgain) = Self.holdWriter(open.pool, holding: holdingAgain)
            try await Task.sleep(for: .milliseconds(100))
            release.signal()
            await holdingAgain.wait()
            #expect(try await open.row()?.body == "first", "control: the first save is written, and still running")
            let second = Task { await leave(open, email(open)) }
            try await Task.sleep(for: .milliseconds(300))
            releaseAgain.signal()
            await first.value
            await second.value
            try await writer.value
            try await writerAgain.value
            #expect(try await open.row()?.body == Self.typedWords, "control: the second leave saved too")
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == Self.earlierWords)
        }
    }

    @Test("Save, Send, Close and Discard wait until a save made by leaving has ended")
    func actionsWait() async throws {
        try await withOpen(.none) { open in
            let blocked = OneShotGate()
            let isBlocking = OneShotGate()
            // Holds the database's one writer, so the save cannot end before the test lets it.
            let writer = Task.detached {
                try open.pool.write { _ in
                    let release = DispatchSemaphore(value: 0)
                    Task { isBlocking.open(); await blocked.wait(); release.signal() }
                    release.wait()
                }
            }
            await isBlocking.wait()
            let leaving = Task { await leave(open, email(open)) }
            let deadline = Date().addingTimeInterval(10)
            while !DraftSessionRegistry.shared.isUploadHeld(open.draftId), Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(DraftSessionRegistry.shared.isUploadHeld(open.draftId), "control: the save has begun")
            let ended = Box(false)
            let action = Task { await open.saver.settled(); ended.value = true }
            try await Task.sleep(for: .milliseconds(300))
            #expect(!ended.value, "the action waits for the save")
            blocked.open()
            await action.value
            #expect(try await open.row()?.body == Self.typedWords, "and finds it done")
            await leaving.value
            try await writer.value
        }
    }

    /// What Discard puts back carries its earlier time, so a save that committed after it would win.
    @Test("A save made by leaving that is still running when Discard is tapped ends first, and the earlier words stay")
    func discardDuringTheSave() async throws {
        try await withOpen(.onServer) { open in
            let before = try #require(try await open.row())
            let release = DispatchSemaphore(value: 0)
            let isBlocking = OneShotGate()
            let writer = Task.detached {
                try open.pool.write { _ in
                    isBlocking.open()
                    _ = release.wait(timeout: .now() + 20)
                }
            }
            await isBlocking.wait()
            let leaving = Task { await leave(open, email(open)) }
            let deadline = Date().addingTimeInterval(10)
            while !DraftSessionRegistry.shared.isUploadHeld(open.draftId), Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            // As compose's Discard: it waits, then takes the save back.
            let discarding = Task {
                await open.saver.settled()
                open.saver.isDecided = true
                return await discard(open)
            }
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await open.row()?.body == Self.earlierWords, "control: the save has not committed")
            release.signal()
            #expect(await discarding.value == .dismiss)
            await leaving.value
            try await writer.value
            let back = try #require(try await open.row())
            #expect(back.body == Self.earlierWords && back.updatedAt == before.updatedAt)
            #expect(back.pushAttemptVersion == before.pushAttemptVersion + 2, "control: both saves were written")
        }
    }

    @Test("Compose waits for that save before Close decides, Discard runs, or Save and Send write the draft", arguments: [
        ("closeCompose() async {", "guard !isSavingDraft else { return }"),
        ("discardDraftAndDismiss(_ scope: ComposeDraftGuards.DiscardScope) async {", "ComposeDraftDiscard.run("),
        ("saveDraftAndDismiss() async {", "ComposeDraftSave.run("),
        ("send(chatViewActive: Bool) async {", ".queueSend("),
    ])
    func composeWaits(function: String, before step: String) throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("TabMail/Views/Compose/ComposeView.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private func \(function)"))
        let rest = source[start.upperBound...]
        let end = try #require(rest.range(of: "\n    }\n"))
        let body = rest[..<end.lowerBound]
        let wait = try #require(body.range(of: "await leaveSave.settled()"))
        let next = try #require(body.range(of: step))
        #expect(wait.lowerBound < next.lowerBound)
    }

    /// What is on screen then is only part of the email, or not the email yet, and would replace the saved draft.
    @Test("Leaving saves nothing while the draft or its files are still being read")
    func nothingWhileReading() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("TabMail/Views/Compose/ComposeView.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private var leaveWish: ComposeLeaveSave.Wish {"))
        let rest = source[start.upperBound...]
        let end = try #require(rest.range(of: "let current = currentBaseline()"))
        let guards = rest[..<end.lowerBound]
        #expect(guards.contains("!isLoadingSavedDraft") && guards.contains("!isHydratingPreparedDraft"))
    }

    @Test("Words are saved at once and a file once it has arrived; after Discard a late file saves nothing",
          arguments: [true, false])
    func lateFile(discarded: Bool) async throws {
        try await withOpen(.none) { open in
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let files = Box([DraftAttachment]())
            let leaving = Task { await open.saver.leave(files: gate) { email(open, files: files.value) } }
            let deadline = Date().addingTimeInterval(10)
            while try await open.row() == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(try await open.row()?.body == Self.typedWords, "the words don't wait for the file")
            #expect(try await open.files().isEmpty)

            if discarded {
                #expect(await discard(open) == .dismiss)
                open.saver.isDecided = true
            }
            files.value = [Self.addedFile]
            gate.complete(loading[0], succeeded: true)
            await leaving.value
            if discarded {
                #expect(try await open.row() == nil)
            } else {
                #expect(try await open.files().map(\.data) == [Self.addedFile.data])
            }
        }
    }

    @Test("Taken away while a file loads: the words are saved and the draft released at once, the file joins them later, and never a newer save",
          arguments: [true, false])
    func takenAwayWithALateFile(savedAgainMeanwhile: Bool) async throws {
        try await withOpen(.none) { open in
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let files = Box([DraftAttachment]())
            let released = Box(false)
            open.saver.close(open.draftId, cursor: open.cursor, files: gate, wish: { email(open, files: files.value) }, saved: { released.value = true })
            await ComposeLeaveSave.closed(open.draftId)
            #expect(released.value && gate.outstanding == 1, "the file holds up nothing")
            #expect(try await open.row()?.body == Self.typedWords)
            #expect(try await open.files().isEmpty)

            if savedAgainMeanwhile {
                try await saveNewerWords(open)
            } else {
                // The user answers the email the notification opened.
                DraftSessionRegistry.shared.register("another-email")
                DraftSessionRegistry.shared.unregister("another-email")
            }
            files.value = [Self.addedFile]
            gate.complete(loading[0], succeeded: true)
            try await Task.sleep(for: .milliseconds(1000))
            #expect(try await open.row()?.body == (savedAgainMeanwhile ? "Newer words" : Self.typedWords))
            #expect(try await open.files().map(\.data) == (savedAgainMeanwhile ? [] : [Self.addedFile.data]))
        }
    }

    @Test("Changed back to how it was and taken away while a file loads: the file still joins the draft",
          arguments: [true, false])
    func changedBackWithALateFile(onServer: Bool) async throws {
        try await withOpen(onServer ? .onServer : .local) { open in
            await leave(open, email(open))
            #expect(try await open.row()?.body == Self.typedWords, "control: leaving saved the words")
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let files = Box([DraftAttachment]())
            open.saver.close(
                open.draftId, cursor: open.cursor, files: gate,
                wish: {
                    files.value.isEmpty ? .takeBack : email(open, body: Self.earlierWords, files: [Self.earlierFile] + files.value)
                }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == Self.earlierWords, "control: the draft is as it was")
            files.value = [Self.addedFile]
            gate.complete(loading[0], succeeded: true)
            let deadline = Date().addingTimeInterval(10)
            while try await open.files().count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(try await open.files().map(\.data) == [Self.earlierFile.data, Self.addedFile.data])
        }
    }

    /// The email answered again: a compose of its own, which goes on in the generation of the draft it found, saves.
    private func saveNewerWords(_ open: Open) async throws {
        DraftSessionRegistry.shared.register(open.draftId)
        defer { DraftSessionRegistry.shared.unregister(open.draftId) }
        let later = ComposeGenerationCursor(newEpoch: Self.generation, initialExpectedPredecessor: Self.generation)
        var draft = try #require(try await open.row())
        draft.body = "Newer words"
        draft.updatedAt = Date().timeIntervalSince1970
        let newer = draft
        let result = try await later.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(newer, epoch: epoch, expectedPredecessor: predecessor)
        }
        #expect(result == .applied, "control: the newer words are saved")
    }

    @Test("Saved, changed back and taken away while a file loads: the file makes a draft, unless the email was opened again",
          arguments: [true, false])
    func newDraftChangedBackWithALateFile(openedAgain: Bool) async throws {
        try await withOpen(.none) { open in
            await leave(open, email(open))
            #expect(try await open.row()?.body == Self.typedWords, "control: leaving saved the words")
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let files = Box([DraftAttachment]())
            open.saver.close(
                open.draftId, cursor: open.cursor, files: gate,
                wish: { files.value.isEmpty ? .takeBack : email(open, files: files.value) }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == nil, "control: that draft is gone again")
            if openedAgain { DraftSessionRegistry.shared.register(open.draftId) }
            defer { if openedAgain { DraftSessionRegistry.shared.unregister(open.draftId) } }
            files.value = [Self.addedFile]
            gate.complete(loading[0], succeeded: true)
            let deadline = Date().addingTimeInterval(openedAgain ? 1 : 10)
            while try await open.files().isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let expected = openedAgain ? [] : [Self.addedFile.data]
            #expect(try await open.files().map(\.data) == expected)
            if openedAgain { try await saveAnew(open) }
        }
    }

    /// The email answered again where no draft was: a compose with a generation of its own saves.
    private func saveAnew(_ open: Open) async throws {
        let later = ComposeGenerationCursor(newEpoch: "opened-again", initialExpectedPredecessor: nil)
        let now = Date().timeIntervalSince1970
        let draft = Draft(
            id: open.draftId, accountId: Self.accountId, toJSON: Draft.encodeStringArray(["kim@example.com"]),
            ccJSON: Draft.encodeStringArray([]), bccJSON: Draft.encodeStringArray([]), subject: "Picnic",
            body: "Newer words", replyToId: nil, isForward: false, editHistoryJSON: nil, createdAt: now, updatedAt: now)
        let result = try await later.admit { epoch, predecessor in
            try await DraftStore.shared.saveAsync(draft, epoch: epoch, expectedPredecessor: predecessor)
        }
        #expect(result == .applied)
        #expect(try await open.row()?.body == "Newer words")
    }

    /// The chat of the compose that `open` stands for, collapsed.
    private func chat(_ open: Open) -> DynamicIslandChat {
        let context = ComposeEditContext(
            recipients: ["kim@example.com"], toRecipients: ["kim@example.com"], ccRecipients: [], bccRecipients: [],
            toDisplayNames: [:], ccDisplayNames: [:], bccDisplayNames: [:],
            senderName: "Me", senderEmail: "\(Self.accountId)@example.com", mode: "edit_new",
            compositionPrompt: "", kbText: "", relatedDate: "", relatedSubject: "",
            relatedFrom: "", relatedTo: "", relatedCc: "", bodyText: "")
        return DynamicIslandChat(
            composeContext: context, draftId: open.draftId, composeGenerationCursor: open.cursor,
            composeRecipients: { (["kim@example.com"], [], []) },
            composeMutationAllowed: true, isExpanded: .constant(false))
    }

    @Test("Taken away with nothing saved while an AI edit runs, and opened again: the edit is left out, silently, and the new words are saved",
          arguments: [true, false])
    func lateEditAfterNothingWasSaved(savedMeanwhile: Bool) async throws {
        try await withOpen(.none) { open in
            open.saver.close(
                open.draftId, cursor: open.cursor, files: ComposeAttachmentCarryGate(), wish: { .takeBack }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == nil, "control: nothing was saved")
            DraftSessionRegistry.shared.register(open.draftId)
            defer { DraftSessionRegistry.shared.unregister(open.draftId) }
            if savedMeanwhile { try await saveAnew(open) }

            let exit = await chat(open).autoSaveDraft(draftKey: open.draftId, subject: "Picnic", body: "Edited words")
            #expect(exit == (savedMeanwhile ? .updateLostGeneration : .firstSaveLostGeneration))
            #expect(ComposeDraftGuards.composeEditGlobalSignal(autoSaveAttempted: true, autoSaveExit: exit)
                == ComposeDraftGuards.ComposeEditSignal.none, "nothing is wrong with the draft, so nothing is said")
            if !savedMeanwhile { try await saveAnew(open) }
            #expect(try await open.row()?.body == "Newer words")
        }
    }

    @Test("Taken away while a Save or Send runs that then fails: its words are saved, but never over those of the email opened again",
          arguments: [true, false])
    func takenAwayWithASaveInVain(savedAgainMeanwhile: Bool) async throws {
        try await withOpen(.local) { open in
            let files = ComposeAttachmentCarryGate()
            // Compose saves nothing itself while its Save or Send runs, and is asked again once that has failed.
            open.saver.close(open.draftId, cursor: open.cursor, files: files, wish: { .nothing }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == Self.earlierWords, "control: nothing is saved yet")
            if savedAgainMeanwhile { try await saveNewerWords(open) }

            open.saver.close(open.draftId, cursor: open.cursor, files: files, wish: { email(open) }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await open.row()?.body == (savedAgainMeanwhile ? "Newer words" : Self.typedWords))
        }
    }

    @Test("Taken away with its words saved, then a late change that would take them back: they stay in the draft")
    func lateTakeBackLeavesTheWords() async throws {
        try await withOpen(.local) { open in
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let isTakenBack = Box(false)
            open.saver.close(
                open.draftId, cursor: open.cursor, files: gate,
                wish: { isTakenBack.value ? .takeBack : email(open) }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == Self.typedWords, "control: the words are saved")
            isTakenBack.value = true
            gate.complete(loading[0], succeeded: false)
            try await Task.sleep(for: .milliseconds(1000))
            #expect(try await open.row()?.body == Self.typedWords)
        }
    }

    @Test("Taken away while an AI edit runs, and the draft deleted meanwhile: the edit brings nothing back, and nothing is said")
    func lateEditAfterTheDraftIsGone() async throws {
        try await withOpen(.none) { open in
            open.saver.close(
                open.draftId, cursor: open.cursor, files: ComposeAttachmentCarryGate(), wish: { email(open) }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == Self.typedWords, "control: the words are saved")
            let deleted = try await DraftStore.shared.deleteAsync(id: open.draftId, expectedInstanceEpoch: Self.generation)
            #expect(deleted, "control: the draft is gone")

            let exit = await chat(open).autoSaveDraft(draftKey: open.draftId, subject: "Picnic", body: "Edited words")
            #expect(exit == .firstSaveLostGeneration)
            #expect(try await open.row()?.body == nil)
        }
    }

    @Test("Taken away with nothing saved while an AI edit runs: the edit makes the draft")
    func lateEditMakesTheDraft() async throws {
        try await withOpen(.none) { open in
            open.saver.close(
                open.draftId, cursor: open.cursor, files: ComposeAttachmentCarryGate(), wish: { .takeBack }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            let exit = await chat(open).autoSaveDraft(draftKey: open.draftId, subject: "Picnic", body: "Edited words")
            #expect(exit == nil)
            let row = try await open.row()
            #expect(row?.body == "Edited words")
        }
    }

    @Test("An AI edit that ends after its compose was taken away joins the draft, and never a newer save",
          arguments: [true, false])
    func takenAwayWithALateEdit(savedAgainMeanwhile: Bool) async throws {
        try await withOpen(.none) { open in
            open.saver.close(
                open.draftId, cursor: open.cursor, files: ComposeAttachmentCarryGate(), wish: { email(open) }, saved: {})
            await ComposeLeaveSave.closed(open.draftId)
            #expect(try await open.row()?.body == Self.typedWords, "control: the words are saved")
            if savedAgainMeanwhile { try await saveNewerWords(open) }

            let refused = await chat(open).autoSaveDraft(draftKey: open.draftId, subject: "Picnic", body: "Edited words")
            #expect((refused == nil) == !savedAgainMeanwhile)
            #expect(ComposeDraftGuards.composeEditGlobalSignal(autoSaveAttempted: true, autoSaveExit: refused)
                == (savedAgainMeanwhile ? ComposeDraftGuards.ComposeEditSignal.none : .durableDraftAvailable), "\"Draft updated\" only when the edit is in the draft")
            #expect(try await open.row()?.body == (savedAgainMeanwhile ? "Newer words" : "Edited words"))
        }
    }

    @Test("After Discard put a server draft back, a late file does not save the discarded words over it")
    func lateFileAfterAServerDraftWasPutBack() async throws {
        try await withOpen(.onServer) { open in
            let gate = ComposeAttachmentCarryGate()
            let loading = gate.begin(1)
            let files = Box([DraftAttachment]())
            let leaving = Task { await open.saver.leave(files: gate) { email(open, files: files.value) } }
            let deadline = Date().addingTimeInterval(10)
            while try await open.row()?.body != Self.typedWords, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(try await open.row()?.body == Self.typedWords, "control: leaving saved the words")

            // As compose does: nothing is saved from the moment Discard starts.
            open.saver.isDecided = true
            #expect(await discard(open) == .dismiss)
            #expect(try await open.row()?.body == Self.earlierWords, "control: Discard put the draft back")
            files.value = [Self.addedFile]
            gate.complete(loading[0], succeeded: true)
            await leaving.value
            #expect(try await open.row()?.body == Self.earlierWords)
            #expect(try await open.files().map(\.data) == [Self.earlierFile.data])
        }
    }

    @Test("A draft whose files cannot be read is not overwritten")
    func unreadableFiles() async throws {
        try await withOpen(.onServer) { open in
            let dir = try #require(try await open.row()?.attachmentsDirName)
            DraftAttachmentStorage.deleteAttachments(dirName: dir)
            await leave(open, email(open))
            #expect(try await open.row()?.body == Self.earlierWords)
        }
    }

    @Test("A save that fails leaves the draft as it was, and the next leave saves")
    func failedSave() async throws {
        try await withOpen(.onServer) { open in
            try await Self.refuseWrites(of: Self.typedWords, open.pool)
            await leave(open, email(open, files: [Self.addedFile]))
            #expect(try await open.row()?.body == Self.earlierWords)
            #expect(try await open.files().map(\.data) == [Self.earlierFile.data])
            try await open.pool.write { try $0.execute(sql: "DROP TRIGGER refuse_words") }
            await leave(open, email(open, files: [Self.addedFile]))
            #expect(try await open.row()?.body == Self.typedWords)
        }
    }

    /// The account's Drafts on a server that already holds the draft `withOpen(.onServer)` opens.
    private func withServer(_ body: @MainActor (FakeIMAPServer) async throws -> Void) async throws {
        let server = FakeIMAPServer(mailboxes: ["Drafts": [FakeIMAPServer.makeMessage(uid: 42, rfc822Text: """
            From: Me <me@example.com>\r
            To: Kim <kim@example.com>\r
            Subject: Picnic\r
            Message-ID: <kept@example.com>\r
            Content-Type: text/plain\r
            \r
            Last saved text\r

            """)]])
        server.setUidValidity(Self.uidValidity, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        try await TestProviderRegistry.withRegisteredProvider(accountId: Self.accountId, provider: provider) {
            try await body(server)
        }
        try? await provider.disconnect()
    }

    private func settle() async {
        for _ in 0..<200 {
            await AccountManager.shared.drainPendingQueue()
            try? await Task.sleep(for: .milliseconds(10))
            if await AccountManager.shared.pendingQueueIsQuiescentForTesting() { return }
        }
        Issue.record("the queue never came to rest")
    }

    private func appends(_ server: FakeIMAPServer) -> Int {
        server.recordedCommands().filter { $0.uppercased().contains("APPEND") }.count
    }

    @Test("The server keeps its copy while the email is open, after leaving and after Discard")
    func serverCopyStays() async throws {
        try await withOpen(.onServer) { open in
            try await withServer { server in
                await leave(open, email(open))
                await settle()
                #expect(DraftSessionRegistry.shared.isUploadHeld(open.draftId))
                #expect(server.messageIDs(in: "Drafts") == ["<kept@example.com>"])
                #expect(await discard(open) == .dismiss)
                await settle()
                #expect(server.messageIDs(in: "Drafts") == ["<kept@example.com>"] && appends(server) == 0)
            }
        }
    }

    /// The words that went back are the server's own, or older than the server's when the draft was written on
    /// another device meanwhile, so nothing may go up.
    @Test("After Discard, or once changed back, a draft on the server is as the last upload left it, and nothing is uploaded",
          arguments: [true, false], [true, false])
    func takenBackIsNotUploaded(changedBack: Bool, writtenElsewhere: Bool) async throws {
        try await withOpen(.onServer) { open in
            try await withServer { server in
                let before = try #require(try await open.row())
                await leave(open, email(open))
                #expect(try await open.row()?.body == Self.typedWords, "control: leaving saved it")
                if writtenElsewhere {
                    server.setMessages([FakeIMAPServer.makeMessage(uid: 43, rfc822Text: """
                        From: Me <me@example.com>\r
                        To: Kim <kim@example.com>\r
                        Subject: Picnic\r
                        Message-ID: <newer@example.com>\r
                        Content-Type: text/plain\r
                        \r
                        Written on the laptop\r

                        """)], in: "Drafts")
                }
                if changedBack { await leave(open, .takeBack) } else { #expect(await discard(open) == .dismiss) }
                DraftSessionRegistry.shared.releaseUpload(open.draftId)
                await settle()
                #expect(appends(server) == 0, "nothing goes up")
                #expect(server.messageIDs(in: "Drafts") == [writtenElsewhere ? "<newer@example.com>" : "<kept@example.com>"])
                let after = try #require(try await open.row())
                #expect(after.body == Self.earlierWords && after.updatedAt == before.updatedAt)
                #expect(after.serverPushStatus == "pushed" && after.serverDraftId == before.serverDraftId)
            }
        }
    }

    /// Its words are on the server, which named no address for them, so one more upload would be a second copy.
    @Test("A draft whose upload was given no address is not uploaded again once changed back")
    func draftWithoutAnAddressIsNotUploadedAgain() async throws {
        try await withOpen(.onServer) { open in
            try await withServer { server in
                let id = open.draftId
                try await open.pool.write { db in
                    try db.execute(sql: """
                        UPDATE draft SET serverPushStatus = 'unconfirmed', serverDraftId = NULL, serverDraftFolderPath = NULL,
                        serverDraftUidValidity = NULL WHERE id = ?
                        """, arguments: [id])
                }
                let before = try #require(try await open.row())
                await leave(open, email(open))
                #expect(try await open.row()?.serverPushStatus == "dirty", "control: leaving saved it")
                await leave(open, .takeBack)
                DraftSessionRegistry.shared.releaseUpload(id)
                await settle()
                #expect(appends(server) == 0 && server.messageIDs(in: "Drafts") == ["<kept@example.com>"])
                let after = try #require(try await open.row())
                #expect(after.body == Self.earlierWords && after.updatedAt == before.updatedAt)
                #expect(after.serverPushStatus == "unconfirmed")
            }
        }
    }

    @Test("Words that still had to go up before, or a server copy that changed meanwhile: the earlier words are uploaded after Discard",
          arguments: ["never uploaded since the last save", "another server copy", "another upload since"])
    func earlierWordsStillGoUp(why: String) async throws {
        try await withOpen(.onServer) { open in
            if why == "never uploaded since the last save" {
                try await open.pool.write { try $0.execute(sql: "UPDATE draft SET serverPushStatus = 'dirty'") }
            }
            await leave(open, email(open))
            let column = why == "another server copy" ? "serverDraftId" : "rfc822MessageId"
            if why != "never uploaded since the last save" {
                let id = open.draftId
                try await open.pool.write { try $0.execute(sql: "UPDATE draft SET \(column) = '43' WHERE id = ?", arguments: [id]) }
            }
            #expect(await discard(open) == .dismiss)
            let back = try #require(try await open.row())
            #expect(back.body == Self.earlierWords && back.serverPushStatus == "dirty")
        }
    }

    /// The upload of the words from before is on its way while the user types, leaves and takes the change back.
    @Test("An upload already running when the email is left or discarded ends in one copy with the earlier words", arguments: [true, false])
    func uploadAlreadyRunning(endsBeforeDiscard: Bool) async throws {
        try await withOpen(.onServer) { open in
            try await withServer { server in
                let id = open.draftId
                try await open.pool.write { try $0.execute(sql: "UPDATE draft SET serverPushStatus = 'dirty' WHERE id = ?", arguments: [id]) }
                server.holdNextCommand(containing: "APPEND")
                let upload = Task {
                    await AccountManager.shared.queueDraftSave(draftId: id, accountId: Self.accountId)
                    await AccountManager.shared.drainPendingQueue()
                }
                let deadline = Date().addingTimeInterval(10)
                while !server.isHoldingCommand(containing: "APPEND"), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
                #expect(server.isHoldingCommand(containing: "APPEND"), "control: the upload is running")

                await leave(open, email(open))
                #expect(try await open.row()?.body == Self.typedWords, "control: leaving saved it")
                if endsBeforeDiscard {
                    server.releaseHeldCommand(containing: "APPEND")
                    await upload.value
                }
                #expect(await discard(open) == .dismiss)
                if !endsBeforeDiscard {
                    server.releaseHeldCommand(containing: "APPEND")
                    await upload.value
                }
                DraftSessionRegistry.shared.releaseUpload(id)
                await settle()
                #expect(try await open.row()?.body == Self.earlierWords)
                let copies = server.messages(in: "Drafts").map { String(decoding: $0.raw, as: UTF8.self) }
                #expect(copies.count == 1 && copies.allSatisfy { $0.contains(Self.earlierWords) && !$0.contains(Self.typedWords) })
            }
        }
    }

    @Test("A save whose upload could not be queued is queued by the next leave, though nothing changed")
    func refusedQueueing() async throws {
        try await withOpen(.none) { open in
            try await open.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_queue BEFORE INSERT ON pendingOperation
                    BEGIN SELECT RAISE(ABORT, 'refused by the test'); END
                    """)
            }
            @MainActor func listedAndQueued() async throws -> [Int] {
                try await open.pool.read { db in
                    [try MessageHeader.filter(Column("folderPath") == "Drafts").fetchCount(db),
                     try PendingOperation.fetchCount(db)]
                }
            }
            await leave(open, email(open))
            #expect(try await open.row()?.body == Self.typedWords, "control: the words are saved")
            #expect(try await listedAndQueued() == [0, 0], "control: no list shows them")
            try await open.pool.write { try $0.execute(sql: "DROP TRIGGER refuse_queue") }
            await leave(open, email(open))
            #expect(try await listedAndQueued() == [1, 1], "the draft is in the Drafts list, and its upload is queued")
        }
    }

    @Test("Once compose has closed, a new email saved by leaving is uploaded once, and a discarded one never",
          arguments: [true, false])
    func uploadAfterTheClose(discarded: Bool) async throws {
        try await withOpen(.none) { open in
            try await withServer { server in
                await leave(open, email(open, body: "first"))
                await leave(open, email(open))
                await settle()
                #expect(appends(server) == 0, "nothing goes out while the email is open")
                if discarded { #expect(await discard(open) == .dismiss) }
                DraftSessionRegistry.shared.releaseUpload(open.draftId)
                await settle()
                #expect(appends(server) == (discarded ? 0 : 1))
                let left = try await open.pool.read { try PendingOperation.fetchCount($0) }
                #expect(left == 0, "no operation waits for good")
            }
        }
    }

    // MARK: - The decision

    @Test("Leaving decides as Close does: a forward's loaded file is a change, an emptied or unread draft is left alone")
    func decision() {
        let empty = ComposeDraftGuards.Baseline.empty
        var typed = empty
        typed.body = "words"
        var forward = empty
        forward.attachmentsFingerprint = ["plan.pdf|3"]
        func decide(
            _ now: ComposeDraftGuards.Baseline, from loaded: ComposeDraftGuards.Baseline, unsaved: Bool = false,
            _ state: ComposeDraftGuards.ReadState = .loaded
        ) -> ComposeDraftGuards.CloseAction {
            ComposeLeaveSave.decision(now, loaded: loaded, loadedIsUnsaved: unsaved, readState: state)
        }
        #expect(decide(typed, from: empty) == .promptSave)
        #expect(decide(forward, from: empty) == .promptSave)
        #expect(decide(typed, from: typed) == .dismiss)
        #expect(decide(typed, from: typed, unsaved: true) == .promptSave)
        #expect(decide(empty, from: typed) == .promptDelete)
        #expect(decide(typed, from: empty, .error) == .promptDiscardEdits)
    }
}
