/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Testing
@testable import TabMail

/// #1203: a draft's and a send's files lie in a folder as "0_name", "1_name", ..., and each reader
/// sorted those names as text, where "10_" comes before "1_". With eleven files or more, the
/// recipient, the reopened draft and the chat got them in another order.
@Suite("Attachments keep the order they were added in", .serialized, .processGlobalState)
struct AttachmentOrderTests {
    /// "Page 12.txt" down to "Page 1.txt": more than ten, so the stored numbers have one and two digits,
    /// and added in another order than the names have.
    private static let names = (1...12).reversed().map { "Page \($0).txt" }

    /// Twelve files on the disk, read as the Files picker's are.
    private static func importedFiles() throws -> [DraftAttachment] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("attachment-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = names.map { folder.appendingPathComponent($0) }
        for url in urls { try Data("Text of \(url.lastPathComponent)".utf8).write(to: url) }
        let imported = DraftAttachmentImport.importFiles(urls, read: { try Data(contentsOf: $0) })
        #expect(imported.failures.isEmpty)
        return imported.attachments
    }

    /// The files' names in the order the message names them.
    private static func fileNames(inMessage lines: [String]) -> [String] {
        lines.joined(separator: "\n")
            .matches(of: /Content-Disposition:\s*attachment;\s*filename="([^"]+)"/)
            .map { String($0.output.1) }
    }

    @Test("Twelve files arrive at the mail server, come back in the reopened draft and show in the chat in the order they were added")
    func twelveFilesKeepTheirOrder() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let account = try FolderEpochTestFixture.makeAccount(
            id: "order-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        let added = try Self.importedFiles()
        #expect(added.map(\.filename) == Self.names, "control: the import keeps the order")

        // The draft, saved and opened again.
        let folder = DraftAttachmentStorage.newStagingDirName()
        try DraftAttachmentStorage.saveAttachments(added, dirName: folder)
        defer { DraftAttachmentStorage.deleteAttachments(dirName: folder) }
        var saved = Draft(
            id: "order-draft", accountId: account.id, toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
            subject: "Pages", body: "All pages.", replyToId: nil, isForward: false,
            editHistoryJSON: nil, createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970)
        saved.instanceEpoch = "E1"
        saved.attachmentsDirName = folder
        let draft = saved
        try await pool.write { db in try draft.insert(db) }
        let reopened = try await DraftAttachmentStorage.attachments(of: draft).get()
        #expect(reopened.map(\.filename) == Self.names, "the reopened draft")

        // The send, as the Send button queues it, from the files as they were added.
        let queued = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Pages", body: "All pages.", attachments: added),
            accountId: account.id, replyToHeaderId: nil, isForward: false, serverDraftId: nil,
            draftId: draft.id, instanceEpoch: "E1", holdsForUndo: false)
        let row = try #require(try await pool.read { try OutboxMessage.fetchOne($0, key: queued.outboxId) })
        defer { row.deleteAttachments() }
        let bubble = try await pool.read { try ChatNewEmailSend.fetch(ChatNewEmailSend.Key(draftId: draft.id), db: $0) }
        #expect(bubble.reply?.attachmentChips?.chips?.map(\.filename)
            == Array(Self.names.prefix(ChatViewLayout.attachmentChipCount)), "the chat's bubble")

        // The Outbox sends it over the network to a mail server; only the encryption is left out.
        let server = FakeSMTPServer()
        try server.start()
        defer { server.stop() }
        let port = server.port
        let provider = IMAPProvider(
            host: "127.0.0.1", port: 1, username: account.emailAddress, password: "synthetic-password",
            senderEmail: account.emailAddress, smtpHost: "127.0.0.1", smtpPort: port)
        provider.setSMTPSessionFactoryForTesting {
            SMTPServer(host: "127.0.0.1", port: port, transportSecurity: .plainText)
        }
        try await TestProviderRegistry.withRegisteredProvider(accountId: account.id, provider: provider) {
            try #require(await OutboxDrainLatch.waitForClear(), "an earlier drain still owns the outbox")
            await AccountManager.shared.drainOutbox()
        }
        try #require(await OutboxDrainLatch.waitForClear(), "the drain never let the outbox go")
        #expect(Self.fileNames(inMessage: server.receivedLines()) == Self.names, "the email the server received")
    }

    @Test("A name that begins with a combining mark keeps its place too")
    func markAtTheStartOfTheName() throws {
        // The mark joins the "_" of the stored "2_name" into one character.
        var names = Self.names
        names[2] = "\u{0301}" + names[2]
        let folder = DraftAttachmentStorage.newStagingDirName()
        try DraftAttachmentStorage.saveAttachments(
            names.map { DraftAttachment(filename: $0, mimeType: "text/plain", data: Data($0.utf8)) }, dirName: folder)
        defer { DraftAttachmentStorage.deleteAttachments(dirName: folder) }
        let loaded = try DraftAttachmentStorage.loadAttachments(dirName: folder)
        #expect(loaded.map(\.filename) == names)
    }
}
