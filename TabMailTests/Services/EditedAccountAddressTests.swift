/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Synchronization
import Testing
@testable import TabMail

/// The address of an account on a mail server can be edited in Settings while the account is connected (#2281).
///
/// THE SYSTEM PROPERTY: what the app sends or stores after the edit names the new address as its sender, an
/// email that waited in the Outbox included, and work that already started keeps the address it started with.
///
/// Real: the store of the edited field, the account's live connection, the Outbox, the building of each email,
/// and the IMAP commands. Stand-ins: the mail server, and the sending session, which keeps the email it is given.
@Suite("An edited account address is the sender of everything that starts after the edit", .serialized, .processGlobalState)
struct EditedAccountAddressTests {
    /// Keeps each email it is asked to submit, and holds the connection while `held` is true.
    private final class Session: SMTPSubmissionSession {
        let senders = Mutex<[String]>([])
        let connecting = Mutex(false)
        let held = Mutex(false)
        func openConnection() async throws {
            connecting.withLock { $0 = true }
            while held.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        }
        func authenticate(username: String, password: String) async throws {}
        func submit(_ email: Email) async throws { senders.withLock { $0.append(email.sender.address) } }
        func close() async throws {}
    }

    private struct Fixture {
        let pool: DatabasePool
        let account: Account
        let server: FakeIMAPServer
        let provider: IMAPProvider
        let session: Session
        let edited = "edited-\(UUID().uuidString.prefix(8).lowercased())@example.com"

        /// The store Settings uses.
        func edit() async throws {
            try await AccountFieldPersistenceStore.persist(
                accountId: account.id, field: .emailAddress, value: .text(edited), database: AppDatabase.dbPool)
        }

        /// The From field of every message the server holds in `mailbox`.
        func senders(in mailbox: String) -> [String] {
            server.snapshotMessagesWithFlags(in: mailbox).map { stored in
                String(decoding: stored.message.raw, as: UTF8.self).components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("from:") } ?? "none"
            }
        }
    }

    private static func draft() -> DraftMessage {
        var draft = DraftMessage(to: ["recipient@example.com"], subject: "Hello", body: "Hello.")
        draft.messageId = "edited-\(UUID().uuidString.lowercased())@example.com"
        return draft
    }

    private static func eventually(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    private static func withAccount(_ body: (Fixture) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let account = try FolderEpochTestFixture.makeAccount(
            id: "edited-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        try await pool.write { db in
            try Folder(name: "Sent", path: "Sent", role: .sent, accountId: account.id).insert(db)
        }
        let server = FakeIMAPServer(mailboxes: ["INBOX": [], "Sent": [], "Drafts": []])
        server.setUidValidity(81_001, for: "Drafts")
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            senderEmail: account.emailAddress, smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
        let session = Session()
        provider.setSMTPSessionFactoryForTesting { session }
        try await provider.connect()
        let fixture = Fixture(pool: pool, account: account, server: server, provider: provider, session: session)
        try await TestProviderRegistry.withRegisteredProvider(accountId: account.id, provider: provider) {
            try await body(fixture)
        }
        try? await provider.disconnect()
    }

    @Test("An email waiting in the Outbox, its copy in Sent and a saved draft name the account's address, the edited one after an edit",
          arguments: [false, true])
    func senderFollowsTheEdit(edits: Bool) async throws {
        try await Self.withAccount { f in
            var message = OutboxMessage(accountId: f.account.id, draft: Self.draft())
            message.holdUntil = Date().addingTimeInterval(-60)
            let waiting = message
            try await f.pool.write { db in try waiting.insert(db) }
            if edits { try await f.edit() }
            let expected = edits ? f.edited : f.account.emailAddress
            let stored = try await f.pool.read { db in try Account.fetchOne(db, key: f.account.id)?.emailAddress }
            #expect(stored == expected, "control: the account's address")

            try #require(await OutboxDrainLatch.waitForClear(), "an earlier drain still owns the outbox")
            await AccountManager.shared.drainOutbox()
            #expect(f.session.senders.withLock { $0 } == [expected], "the email sent")
            let filed = await Self.eventually { f.senders(in: "Sent").count == 1 }
            #expect(filed, "control: the copy is in Sent")
            #expect(f.senders(in: "Sent").allSatisfy { $0.contains(expected) }, "its copy in Sent")
            try #require(await OutboxDrainLatch.waitForClear(), "the drain never let the outbox go")

            _ = try await f.provider.saveDraft(Self.draft(), existingIdentity: nil, draftsFolderPath: "Drafts")
            #expect(f.senders(in: "Drafts").count == 1, "control: the draft is on the server")
            #expect(f.senders(in: "Drafts").allSatisfy { $0.contains(expected) }, "the draft saved on the server")
        }
    }

    @Test("A send that is running during the edit goes out with the address it started with, and the next one with the new address")
    func runningSendKeepsItsAddress() async throws {
        try await Self.withAccount { f in
            f.session.held.withLock { $0 = true }
            let running = Task { try await f.provider.send(draft: Self.draft()) }
            let started = await Self.eventually { f.session.connecting.withLock { $0 } }
            #expect(started, "control: the send is on its way")
            try await f.edit()
            f.session.held.withLock { $0 = false }
            _ = try await running.value
            _ = try await f.provider.send(draft: Self.draft())
            #expect(f.session.senders.withLock { $0 } == [f.account.emailAddress, f.edited])
        }
    }

    enum Upload: String, CaseIterable, Sendable {
        case draft = "Drafts", sentCopy = "Sent"
    }

    @Test("A draft or a Sent copy that is being stored during the edit keeps the address it started with", arguments: Upload.allCases)
    func runningUploadKeepsItsAddress(_ upload: Upload) async throws {
        try await Self.withAccount { f in
            let folder = upload.rawValue
            f.server.holdNextCommand(containing: folder)
            let running = Task {
                let draft = Self.draft()
                switch upload {
                case .draft:
                    _ = try await f.provider.saveDraft(draft, existingIdentity: nil, draftsFolderPath: folder)
                case .sentCopy:
                    _ = try await f.provider.appendToSentFolder(
                        draft: draft, sentFolderPath: folder, messageId: draft.messageId ?? "")
                }
            }
            let held = await Self.eventually { f.server.isHoldingCommand(containing: folder) }
            #expect(held, "control: the server holds its first command")
            #expect(f.senders(in: folder).isEmpty, "control: nothing is stored yet")
            try await f.edit()
            f.server.releaseHeldCommand(containing: folder)
            try await running.value
            let stored = f.senders(in: folder)
            #expect(stored.count == 1)
            #expect(stored.allSatisfy { $0.contains(f.account.emailAddress) }, "\(stored)")
        }
    }
}
