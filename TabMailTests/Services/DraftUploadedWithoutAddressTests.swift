/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #889: a mail server without UIDPLUS stores an uploaded draft and names no address for it.
/// THE INVARIANT: the app uploads a draft again only when it holds words the server does not have,
/// so an app update alone never adds a copy on the server.
@Suite("A draft uploaded to a mail server that names no address", .serialized, .processGlobalState)
@MainActor
struct DraftUploadedWithoutAddressTests {
    enum Server: String, CaseIterable, Sendable {
        /// The control: APPENDUID names the copy.
        case withUIDPLUS
        case withoutUIDPLUS

        var capabilities: [String] {
            self == .withUIDPLUS ? FakeIMAPServer.defaultCapabilities
                : FakeIMAPServer.defaultCapabilities.filter { $0 != "UIDPLUS" }
        }
        /// The copies after an edit: with an address the new copy replaces the old one.
        var copiesAfterAnEdit: Int { self == .withUIDPLUS ? 1 : 2 }
    }

    private struct World {
        let server: FakeIMAPServer
        let pool: DatabasePool
        let accountId: String

        var copies: Int { server.messageIDs(in: "Drafts").count }

        func appends() -> Int {
            server.recordedCommands().filter { $0.uppercased().contains("APPEND") }.count
        }

        func save(_ draft: Draft) async throws {
            let stored = try await pool.write { db in try DraftStore.applySave(draft, db: db) }
            #expect(stored == .applied)
            let queued = await AccountManager.shared.queueDraftSave(draftId: draft.id, accountId: accountId)
            #expect(queued == .queued)
            await AccountManager.shared.drainPendingQueue()
        }

        /// The app opens as a newer release than the one that last opened this database.
        func updateTheApp() async throws {
            try await pool.write { db in
                try db.execute(sql: """
                    INSERT INTO appReleaseStamp (id, release) VALUES (1, '0.0.1 (1)')
                    ON CONFLICT(id) DO UPDATE SET release = excluded.release
                    """)
            }
            let crossed = try AppDatabase.retirePreviousReleaseActionQueue(
                on: pool, currentRelease: AppDatabase.currentAppRelease)
            #expect(crossed)
            await AccountManager.shared.drainPendingQueue()
        }

        func waitForQueue() async throws {
            for _ in 0..<500 {
                let left = try await pool.read { db in try PendingOperation.fetchCount(db) }
                let quiet = await AccountManager.shared.pendingQueueIsQuiescentForTesting()
                if left == 0 && quiet { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("the upload never left the queue")
        }

        /// The server refused an upload and the queue has stopped, its save still in it.
        func waitForRefusedUpload() async throws {
            for _ in 0..<500 {
                let quiet = await AccountManager.shared.pendingQueueIsQuiescentForTesting()
                if server.consumedInjectedFailureCount() > 0 && quiet { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("no upload was refused")
        }

        func draft(_ id: String) async throws -> Draft? {
            try await pool.read { db in try Draft.fetchOne(db, key: id) }
        }
    }

    private func withWorld(_ kind: Server, _ body: @MainActor (World) async throws -> Void) async throws {
        let accountId = "no-address-\(kind.rawValue)"
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        for (path, role) in [("INBOX", FolderRole.inbox), ("Drafts", .drafts)] {
            try FolderEpochTestFixture.insertFolder(
                accountId: accountId, path: path, role: role, pool: pool, lastKnownUidValidity: 10)
        }
        let server = FakeIMAPServer(capabilities: kind.capabilities, mailboxes: ["INBOX": [], "Drafts": []])
        server.setUidValidity(10, for: "INBOX")
        server.setUidValidity(10, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
        try await provider.connect()
        try await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: provider) {
            try await body(World(server: server, pool: pool, accountId: accountId))
        }
        try? await provider.disconnect()
    }

    private func makeDraft(_ accountId: String, status: String? = nil) -> Draft {
        let now = Date().timeIntervalSince1970
        var draft = Draft(
            id: "new:\(accountId)", accountId: accountId, toJSON: "[\"recipient@example.com\"]",
            ccJSON: "[]", bccJSON: "[]", subject: "Lunch on Friday", body: "First words",
            replyToId: nil, isForward: false, editHistoryJSON: nil, createdAt: now, updatedAt: now,
            serverDraftId: nil, serverPushStatus: status, rfc822MessageId: nil, attachmentsDirName: nil)
        draft.instanceEpoch = "E1"
        return draft
    }

    @Test("App updates never upload it again; the next edit goes up once", arguments: Server.allCases)
    func onlyAnEditUploadsAgain(kind: Server) async throws {
        try await withWorld(kind) { world in
            var draft = makeDraft(world.accountId)
            try await world.save(draft)
            try await world.waitForQueue()
            #expect(world.copies == 1)
            let uploaded = try #require(try await world.draft(draft.id))
            #expect((uploaded.serverDraftId == nil) == (kind == .withoutUIDPLUS), "control: whether the server named the copy")

            for update in 1...2 {
                try await world.updateTheApp()
                try await world.waitForQueue()
                #expect(world.appends() == 1, "app update \(update) uploaded a draft nobody changed")
                #expect(world.copies == 1)
            }
            let kept = try #require(try await world.draft(draft.id))
            #expect(kept.body == "First words")

            draft.body = "First words, and more"
            draft.updatedAt += 5
            try await world.save(draft)
            try await world.waitForQueue()
            #expect(world.appends() == 2, "the edit goes up, once")
            #expect(world.copies == kind.copiesAfterAnEdit)

            try await world.updateTheApp()
            try await world.waitForQueue()
            #expect(world.appends() == 2)
            #expect(world.copies == kind.copiesAfterAnEdit)
        }
    }

    @Test("Words whose upload failed still go up at an app update", arguments: Server.allCases)
    func aFailedUploadGoesUpAtAnAppUpdate(kind: Server) async throws {
        try await withWorld(kind) { world in
            var draft = makeDraft(world.accountId)
            try await world.save(draft)
            try await world.waitForQueue()
            #expect(world.copies == 1)

            world.server.failEveryCommand(containing: "APPEND", message: "Injected APPEND failure")
            draft.body = "First words, and more"
            draft.updatedAt += 5
            try await world.save(draft)
            try await world.waitForRefusedUpload()
            let waiting = try await world.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(waiting == 1, "control: the refused save is still queued")
            // With an address the old copy goes before the new one is sent.
            #expect(world.copies == (kind == .withUIDPLUS ? 0 : 1), "control: the edit is not on the server")
            world.server.stopFailingCommands(containing: "APPEND")

            try await world.updateTheApp()
            try await world.waitForQueue()
            #expect(world.copies == kind.copiesAfterAnEdit, "the edit is on the server after the update")
        }
    }

    @Test("Written back after its row was deleted, it counts as unsent words and goes up")
    func writtenBackItGoesUp() async throws {
        try await withWorld(.withoutUIDPLUS) { world in
            try await world.save(makeDraft(world.accountId))
            try await world.waitForQueue()
            // An open compose holds the row as it stands after the upload.
            var held = try #require(try await world.draft("new:\(world.accountId)"))
            try await world.pool.write { db in _ = try Draft.deleteAll(db) }

            held.body = "First words, and more"
            held.updatedAt += 5
            try await world.save(held)
            try await world.waitForQueue()
            #expect(world.appends() == 2)
            #expect(world.copies == 2)
        }
    }
}
