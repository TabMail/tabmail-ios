/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #1685: background maintenance (`SyncEngine.runEvictChatSessions`) deletes no draft, whatever their
/// number, their age or their upload. A draft goes when it is sent or discarded.
///
/// `.processGlobalState`: the clean-up of chat turns asks the app's registry of open emails.
@Suite("Maintenance keeps every draft", .serialized, .processGlobalState)
struct MaintenanceKeepsDraftsTests {
    /// More than the ten the clean-up by number used to keep.
    private static let count = 13

    private func makePool() throws -> (pool: DatabasePool, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("maintenance-drafts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        try AppDatabase.runMigrations(on: pool)
        try pool.write { db in
            var account = Account(emailAddress: "acc1@example.com", displayName: "Test", provider: .outlook)
            account.id = "acc1"
            try account.insert(db)
        }
        return (pool, directory)
    }

    private func turn(_ id: String, session: String) -> ChatTurn {
        ChatTurn(
            id: id, timestamp: Date().timeIntervalSince1970 * 1000, role: "user", content: "compose_edit",
            userMessage: "shorter", type: "normal", chars: 7, renderedContent: nil, sessionId: session,
            remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil)
    }

    @Test("No draft is deleted, however many there are", arguments: [nil, "dirty", "pushing", "pushed"] as [String?])
    func everyDraftIsKept(status: String?) throws {
        let fixture = try makePool()
        defer { TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory) }
        let folder = "maintenance-drafts-\(UUID().uuidString)"
        try DraftAttachmentStorage.saveAttachments(
            [DraftAttachment(filename: "photo.jpg", mimeType: "image/jpeg", data: Data([1, 2, 3]))], dirName: folder)
        defer { DraftAttachmentStorage.deleteAttachments(dirName: folder) }
        // The oldest is a reply whose original is no longer in the Inbox.
        let ids = ["reply:acc1:original@example.com"] + (1..<Self.count).map { "new:\($0)" }
        try fixture.pool.write { db in
            for (index, id) in ids.enumerated() {
                let saved = Date().timeIntervalSince1970 - Double((Self.count - index) * 86_400 * 60)
                var draft = Draft(
                    id: id, accountId: "acc1", toJSON: "[]", ccJSON: "[]", bccJSON: "[]", subject: "subject",
                    body: "words of \(id)", replyToId: index == 0 ? "acc1:Archive:original" : nil, isForward: false,
                    editHistoryJSON: nil, createdAt: saved, updatedAt: saved, serverDraftId: nil, serverPushStatus: nil,
                    rfc822MessageId: nil, attachmentsDirName: index == 0 ? folder : nil)
                draft.instanceEpoch = "E-\(id)"
                _ = try DraftStore.applySave(draft, db: db)
                try db.execute(
                    sql: "UPDATE draft SET serverPushStatus = ?, serverDraftId = ? WHERE id = ?",
                    arguments: [status, status == "pushed" ? "server-\(id)" : nil, id])
                try turn("turn-\(id)", session: "compose:\(id)").insert(db)
            }
            try turn("turn-without-a-draft", session: "compose:new:discarded").insert(db)
        }

        SyncEngine.runEvictChatSessions(dbPool: PrioritizedDatabase(pool: fixture.pool))

        let (words, turns) = try fixture.pool.read { db in
            (try Row.fetchAll(db, sql: "SELECT id, body FROM draft").reduce(into: [String: String]()) { $0[$1["id"]] = $1["body"] },
             try Set(String.fetchAll(db, sql: "SELECT id FROM chatTurn")))
        }
        #expect(words == Dictionary(uniqueKeysWithValues: ids.map { ($0, "words of \($0)") }),
                "deleted for good: \(Set(ids).subtracting(words.keys).sorted())")
        #expect(turns == Set(ids.map { "turn-\($0)" }), "their AI edits stay; control: turns without a draft go")
        let files = try DraftAttachmentStorage.loadAttachments(dirName: folder)
        #expect(files.count == 1, "the oldest draft's photo stays")
    }
}
