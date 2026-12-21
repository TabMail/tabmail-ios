/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Observation
import Synchronization
import Testing
@testable import TabMail

/// ios#1817: the email screen and its thread cards read no database while they draw.
///
/// THE SYSTEM PROPERTY pinned here: what the email screen's body asks of its view model on every
/// evaluation (the Archive and Move controls' `folderMoveIsForbidden`, a thread card's body) runs no
/// statement: a synchronous read there waits on the main thread for a free reader. The answers stay
/// what the stored rows say: a Drafts row's controls are inert, other rows' are not, a folder with
/// no Folder row has no role (so it is not a draft), and a row whose folder has not been read yet
/// stays inert until it is. A thread card shows the body its expansion loaded.
///
/// `.serialized, .processGlobalState`: the fixture swaps `AppDatabase.shared`.
@Suite("ios#1817: the email screen reads no database while it draws", .serialized, .processGlobalState)
@MainActor
struct MessageDetailViewModelBodyReadTests {
    private static let account = "acc-body-read"

    /// The statements run on the main thread while recording.
    final class Tape: Sendable {
        let statements = Mutex<[String]>([])
        let recording = Mutex(false)
        func record(_ sql: String) {
            guard Thread.isMainThread, recording.withLock({ $0 }) else { return }
            statements.withLock { $0.append(sql) }
        }
        func during(_ work: () -> Void) -> [String] {
            statements.withLock { $0 = [] }
            recording.withLock { $0 = true }
            work()
            recording.withLock { $0 = false }
            return statements.withLock { $0 }
        }
    }

    private struct Env {
        let pool: DatabasePool
        let dir: URL
        let previous: AppDatabase?
        let tape: Tape
        func finish() { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
    }

    private func makeEnv() throws -> Env {
        let tape = Tape()
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB { tape.record($0) }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .imap, pool: pool)
        for (path, role) in [("INBOX", FolderRole.inbox), ("Drafts", .drafts), ("Archive", .archive)] {
            try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: path, role: role, pool: pool)
        }
        return Env(pool: pool, dir: dir, previous: previous, tape: tape)
    }

    /// A stored row in `folderPath` (a folder that may have no Folder row), with a body when
    /// `body` is given. Marked as cached unless `cached` is false, so expanding its card reads the
    /// store and fetches nothing.
    private func insertRow(_ env: Env, id: String, folderPath: String, body: String? = nil, cached: Bool = true) throws -> MessageHeader {
        var h = MessageHeader(
            messageId: id, subject: "Garden", from: "Ann", fromAddress: "ann@example.com",
            to: "me@example.com", date: Date().addingTimeInterval(-600), snippet: "Plans",
            folderId: MessageIdentity.folderId(accountId: Self.account, folderPath: folderPath),
            accountId: Self.account, folderPath: folderPath, isInInbox: folderPath == "INBOX")
        h.headerComplete = true
        let row = h
        try env.pool.write { db in
            try row.insert(db)
            if cached {
                try db.execute(sql: "UPDATE messageHeader SET htmlCachedAt = ? WHERE id = ?", arguments: [Date(), row.id])
            }
            if let body { try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: body).insert(db) }
        }
        return row
    }

    @Test("The Archive and Move controls run no statement, and follow the shown rows' folders")
    func controlsReadNoDatabase() async throws {
        let env = try makeEnv()
        defer { env.finish() }
        let draft = try insertRow(env, id: "1", folderPath: "Drafts")
        let inbox = try insertRow(env, id: "2", folderPath: "INBOX")
        let archived = try insertRow(env, id: "3", folderPath: "Archive")
        let vm = MessageDetailViewModel(messageId: inbox.id, dbPool: env.pool, fetchBodyOverride: { _ in })
        vm._testSeedMessage(inbox)
        vm.threadMessages = [draft, inbox, archived]
        await vm.folderRolesRead?.value

        let control = env.tape.during { _ = try? env.pool.read { db in try Folder.fetchCount(db) } }
        #expect(!control.isEmpty, "control: the tape records a read made on the main thread")
        var verdicts: [String: Bool] = [:]
        let statements = env.tape.during {
            for _ in 0..<20 {
                for row in [draft, inbox, archived] { verdicts[row.id] = vm.folderMoveIsForbidden(row) }
            }
        }
        #expect(statements.isEmpty, "the controls ran statements on the main thread: \(statements.prefix(4))")
        #expect(verdicts == [draft.id: true, inbox.id: false, archived.id: false])
    }

    @Test("A row whose folder has not been read is inert until it is; a folder with no Folder row is not a draft")
    func unreadFolderStaysInert() async throws {
        let env = try makeEnv()
        defer { env.finish() }
        let inbox = try insertRow(env, id: "1", folderPath: "INBOX")
        let unlisted = try insertRow(env, id: "2", folderPath: "Projects")   // no Folder row
        let vm = MessageDetailViewModel(messageId: inbox.id, dbPool: env.pool, fetchBodyOverride: { _ in })
        #expect(vm.folderMoveIsForbidden(inbox), "control: nothing read yet, so inert")
        vm._testSeedMessage(inbox)
        await vm.folderRolesRead?.value
        #expect(!vm.folderMoveIsForbidden(inbox))
        #expect(vm.folderMoveIsForbidden(unlisted), "a folder the read did not cover stays inert")

        // The row joins the shown rows (a thread load, or a move into that folder): its folder is read.
        vm.threadMessages = [unlisted]
        await vm.folderRolesRead?.value
        #expect(!vm.folderMoveIsForbidden(unlisted), "a folder with no Folder row has no role, so it is not a draft")
        #expect(!vm.folderMoveIsForbidden(inbox))
    }

    @Test("A thread card shows the body its expansion loaded; none when the store has none")
    func expandedCardKeepsItsBody() async throws {
        let env = try makeEnv()
        defer { env.finish() }
        let stored = try insertRow(env, id: "1", folderPath: "INBOX", body: "<p>Stored plans</p>")
        let missing = try insertRow(env, id: "2", folderPath: "INBOX")
        let fetched = Mutex<[String]>([])
        let vm = MessageDetailViewModel(messageId: stored.id, dbPool: env.pool, fetchBodyOverride: { row in
            fetched.withLock { $0.append(row.id) }
        })
        #expect(vm.threadBodies.isEmpty, "control: no card expanded yet")
        for row in [stored, missing] { await vm.loadThreadMessageBody(row) }
        #expect(fetched.withLock { $0 }.isEmpty, "a card whose body is cached fetches nothing")
        #expect(vm.threadBodies[stored.id]?.htmlContent == "<p>Stored plans</p>")
        #expect(vm.threadBodies[missing.id] == nil)
        // What the card reads on every body evaluation runs no statement.
        let statements = env.tape.during { for _ in 0..<20 { _ = vm.threadBodies[stored.id] } }
        #expect(statements.isEmpty)
    }

    @Test("A card whose body is not stored shows the body its fetch stored, and none when the fetch stored nothing")
    func expandedCardShowsFetchedBody() async throws {
        let env = try makeEnv()
        defer { env.finish() }
        let evicted = try insertRow(env, id: "1", folderPath: "INBOX", cached: false)
        let unfetchable = try insertRow(env, id: "2", folderPath: "INBOX", cached: false)
        let pool = env.pool
        let fetched = Mutex<[String]>([])
        let vm = MessageDetailViewModel(messageId: evicted.id, dbPool: pool, fetchBodyOverride: { row in
            fetched.withLock { $0.append(row.id) }
            // The provider's fetch stores the body; for the second row it finds none.
            guard row.id == evicted.id else { return }
            try await pool.write { db in
                try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Fetched plans</p>").insert(db)
                try db.execute(sql: "UPDATE messageHeader SET htmlCachedAt = ? WHERE id = ?", arguments: [Date(), row.id])
            }
        })
        for row in [evicted, unfetchable] { await vm.loadThreadMessageBody(row) }
        #expect(fetched.withLock { $0 } == [evicted.id, unfetchable.id], "control: both cards fetched, as neither body was stored")
        #expect(vm.threadBodies[evicted.id]?.htmlContent == "<p>Fetched plans</p>", "the card shows the body its fetch stored")
        #expect(vm.threadBodies[unfetchable.id] == nil, "a fetch that stored nothing leaves the card with no body")
    }

    @Test("The screen redraws when the roles read lands, and not before")
    func rolesReadRedraws() async throws {
        let env = try makeEnv()
        defer { env.finish() }
        let inbox = try insertRow(env, id: "1", folderPath: "INBOX")
        let vm = MessageDetailViewModel(messageId: inbox.id, dbPool: env.pool, fetchBodyOverride: { _ in })
        let changed = Mutex(false)
        // The controls alone: the chat's own answer is observed apart (`chatRedrawsOnlyWhenItsAnswerChanges`).
        withObservationTracking { _ = vm.folderMoveIsForbidden(inbox) } onChange: { changed.withLock { $0 = true } }
        #expect(!changed.withLock { $0 }, "control: nothing changed before the rows are shown")
        vm._testSeedMessage(inbox)
        await vm.folderRolesRead?.value
        #expect(changed.withLock { $0 }, "a body that asked before the read is drawn again when it lands")
        #expect(!vm.folderMoveIsForbidden(inbox) && vm.chatHasInboxCopy)
    }

    @Test("The chat redraws when its Archive answer changes, not on every roles read")
    func chatRedrawsOnlyWhenItsAnswerChanges() async throws {
        let env = try makeEnv()
        defer { env.finish() }
        let inbox = try insertRow(env, id: "1", folderPath: "INBOX")
        let archived = try insertRow(env, id: "2", folderPath: "Archive")
        let drafted = try insertRow(env, id: "3", folderPath: "Drafts")
        let vm = MessageDetailViewModel(messageId: inbox.id, dbPool: env.pool, fetchBodyOverride: { _ in })
        vm._testSeedMessage(inbox)
        await vm.folderRolesRead?.value
        #expect(vm.chatHasInboxCopy, "control: the opened Inbox email offers Archive")

        let redrawn = Mutex(false)
        withObservationTracking { _ = vm.chatHasInboxCopy } onChange: { redrawn.withLock { $0 = true } }
        let controlsRedrawn = Mutex(false)
        withObservationTracking { _ = vm.folderMoveIsForbidden(archived) } onChange: { controlsRedrawn.withLock { $0 = true } }
        vm.threadMessages = [archived]
        await vm.folderRolesRead?.value
        #expect(vm.folderRoles?.folderIds.contains(archived.folderId) == true, "control: a new roles read landed")
        #expect(controlsRedrawn.withLock { $0 }, "the email screen's controls are drawn again when the read lands")
        #expect(!redrawn.withLock { $0 }, "a roles read that leaves the answer as it was does not redraw the chat")

        vm.threadMessages = [archived, drafted]
        await vm.folderRolesRead?.value
        #expect(vm.folderRoles?.folderIds.contains(drafted.folderId) == true, "control: a second roles read landed")
        #expect(!redrawn.withLock { $0 }, "nor does the next one")

        vm._testSeedMessage(archived)
        vm.threadMessages = []
        await vm.folderRolesRead?.value
        #expect(!vm.chatHasInboxCopy, "control: no Inbox email is left")
        #expect(redrawn.withLock { $0 }, "a read that changes the answer redraws the chat")
    }

    private static func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("project.yml").path) {
            let parent = root.deletingLastPathComponent()
            guard parent != root else { throw CocoaError(.fileNoSuchFile) }
            root = parent
        }
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("A thread card shows, lists the attachments of and loads the body its expansion stored; the roles are read without waiting for a staging merge")
    func wiring() throws {
        let card = try Self.source("TabMail/Views/Message/MessageCardView.swift")
        #expect(card.contains("if let body = viewModel.threadBodies[message.id] {"), "the card shows the kept body")
        #expect(card.contains("if let body = viewModel.threadBodies[message.id], !body.attachments.isEmpty {"),
                "the card lists the kept body's attachments")
        #expect(card.contains("if !isFocused && viewModel.threadBodies[message.id] == nil && !loadingBody {"),
                "expanding a card with no kept body loads it")
        #expect(!card.contains("bodyFor("), "no card reads the store while it draws")
        let model = try Self.source("TabMail/ViewModels/MessageDetailViewModel.swift")
        guard let start = model.range(of: "private func lookupFolderRoles("),
              let end = model.range(of: "\n    }\n", range: start.upperBound..<model.endIndex) else {
            Issue.record("control: lookupFolderRoles is found")
            return
        }
        let reader = String(model[start.lowerBound..<end.upperBound])
        #expect(reader.contains("try? await dbPool.pool.read { db in"),
                "GRDB's own read: never the prioritized read that waits for a pending staging merge")
        guard let cardStart = model.range(of: "func loadThreadMessageBody("),
              let cardEnd = model.range(of: "\n    }\n", range: cardStart.upperBound..<model.endIndex) else {
            Issue.record("control: loadThreadMessageBody is found")
            return
        }
        let cardLoad = String(model[cardStart.lowerBound..<cardEnd.upperBound])
        #expect(cardLoad.components(separatedBy: "await dbPool.pool.read").count == 3,
                "the card's stored body is read without waiting for a staging merge, both reads")
        #expect(!cardLoad.contains("await dbPool.read"), "no prioritized read in the card's load")
    }
}
