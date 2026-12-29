/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// How often an opened email asks for its text when it isn't stored: three times while its account can't be reached,
/// once when the account answered without it.
///
/// `.serialized, .processGlobalState`: the fixture swaps `AppDatabase.shared` and the account's provider.
@Suite("An opened email's text is asked for again while its account can't be reached", .serialized, .processGlobalState)
@MainActor
struct OpenedEmailRetryTests {
    private static let account = "acc-opened-retry"

    /// What was read: whether the email's text is stored (once per try, and once by the screen before the first), and
    /// the account's row (each try's last read when the account isn't there).
    private final class Reads: Sendable {
        let text = Mutex(0), account = Mutex(0)
        var ofText: Int { text.withLock { $0 } }
        var ofAccount: Int { account.withLock { $0 } }
    }

    private func environment(_ reads: Reads) throws -> (pool: DatabasePool, finish: () -> Void) {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB { sql in
            if sql.contains("htmlCachedAt IS NOT NULL FROM messageHeader") { reads.text.withLock { $0 += 1 } }
            if sql.contains("FROM \"account\"") { reads.account.withLock { $0 += 1 } }
        }
        return (pool, { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) })
    }

    private static func email() -> MessageHeader {
        MessageHeader(
            messageId: "m1", subject: "Garden", from: "Ann", fromAddress: "ann@example.com", to: "me@example.com",
            date: Date().addingTimeInterval(-600), snippet: "Plans",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
    }

    /// The screen's own way to the shared `AccountManager`, with no override in between.
    private func screen(_ email: MessageHeader, _ pool: DatabasePool) -> MessageDetailViewModel {
        let vm = MessageDetailViewModel(messageId: email.id, dbPool: pool, fetchBodyOverride: { _ in })
        vm._fetchBodyOverride = nil
        return vm
    }

    @Test("An account that can't be reached is tried three times")
    func unreachableAccount() async throws {
        let reads = Reads()
        let (pool, finish) = try environment(reads)
        defer { finish() }
        let email = Self.email()   // its account has no row, so there is nothing to connect
        await #expect(throws: ProviderError.self) { try await AccountManager.shared.fetchBody(for: email) }
        #expect(reads.ofText == 1, "control: one try looks for the stored text once")
        await screen(email, pool).loadThreadMessageBody(email)
        #expect(reads.ofText - 1 == 1 + 3)
    }

    @Test("An account that can be reached again in between gives the text, and is asked once")
    func reachableAgain() async throws {
        let reads = Reads()
        let (pool, finish) = try environment(reads)
        defer { finish() }
        let email = Self.email()
        await #expect(throws: ProviderError.self) { try await AccountManager.shared.fetchBody(for: email) }
        let perTry = reads.ofAccount, textBefore = reads.ofText
        try #require(perTry > 0, "control: a try reads the account")
        let provider = MockEmailProvider()
        let vm = screen(email, pool)
        let loading = Task { await vm.loadThreadMessageBody(email) }
        for _ in 0..<400 where reads.ofAccount < 2 * perTry { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))   // the first try has its answer; the next one is still to come
        await AccountManager.shared.registerProviderForTesting(accountId: Self.account, provider: provider)
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        try await pool.write { db in try email.insert(db) }
        await loading.value
        await AccountManager.shared.unregisterProviderForTesting(accountId: Self.account)
        let asked = await provider.callLog.filter { $0.hasPrefix("fetchMessage(id:m1") }
        #expect(asked.count == 1, "\(asked)")
        #expect(reads.ofText - textBefore >= 1 + 2, "the first try failed")
    }

    @Test("An account that answers without the text is asked once", arguments: ["not found", "connection lost", "refused"])
    func answeredWithoutTheText(why: String) async throws {
        let reads = Reads()
        let (pool, finish) = try environment(reads)
        defer { finish() }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        let email = Self.email()
        try await pool.write { db in try email.insert(db) }
        let provider = MockEmailProvider()
        let errors: [String: any Error] = [
            "not found": ProviderError.messageNotFound, "connection lost": URLError(.networkConnectionLost),
            "refused": ProviderError.networkError(underlying: NSError(domain: "test", code: 1))]
        await provider.setFetchMessageThrows(errors[why])
        await TestProviderRegistry.withRegisteredProvider(accountId: Self.account, provider: provider) {
            await screen(email, pool).loadThreadMessageBody(email)
        }
        let asked = await provider.callLog.filter { $0.hasPrefix("fetchMessage(id:m1") }
        #expect(asked.count == 1, "\(why): \(asked)")
    }

    /// The three ways an opened email asks for its text.
    enum Way: String, CaseIterable, Sendable { case opened, pulledDown, threadCard }

    private static func ask(_ vm: MessageDetailViewModel, _ way: Way, _ email: MessageHeader) async {
        switch way {
        case .opened: await vm.loadBody()
        case .pulledDown: await vm.refetchBody()
        case .threadCard: await vm.loadThreadMessageBody(email)
        }
        vm.cancelBodyPollForTesting()
    }

    @Test("However the email asks, an account that can't be reached is tried three times", arguments: Way.allCases)
    func everyWay(_ way: Way) async throws {
        let reads = Reads()
        let (pool, finish) = try environment(reads)
        defer { finish() }
        // An id of its own: an account that was removed stays so while the app runs.
        let id = "acc-opened-retry-removed"
        let account = try FolderEpochTestFixture.makeAccount(id: id, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: id, path: "INBOX", role: .inbox, pool: pool)
        await AccountManager.shared.disconnectAccount(account, deletingCredentials: [])
        let email = MessageHeader(
            messageId: "m2", subject: "Garden", from: "Ann", fromAddress: "ann@example.com", to: "me@example.com",
            date: Date().addingTimeInterval(-600), snippet: "Plans", folderId: MessageIdentity.folderId(accountId: id, folderPath: "INBOX"),
            accountId: id, folderPath: "INBOX", isInInbox: true)
        try await pool.write { try email.insert($0) }
        // The screen's own reads, without a try.
        let asked = Mutex(0)
        let alone = MessageDetailViewModel(messageId: email.id, dbPool: pool, fetchBodyOverride: { _ in
            asked.withLock { $0 += 1 }
            throw ProviderError.notConnected
        })
        await Self.ask(alone, way, email)
        #expect(asked.withLock { $0 } == 1, "control: it asks for the text")
        let own = reads.ofText
        await Self.ask(screen(email, pool), way, email)
        #expect(reads.ofText - own == own + 3)
    }

    @Test("Pulling down replaces the stored text")
    func pullReplacesTheText() async throws {
        let (pool, finish) = try environment(Reads())
        defer { finish() }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        let email = Self.email()
        try await pool.write { db in
            try email.insert(db)
            try MessageBody(contentKey: ContentKey(rawValue: email.id), htmlContent: "<p>The old text</p>").insert(db)
        }
        let provider = MockEmailProvider()
        await provider.setFetchMessageResult(FullMessageInfo(
            header: MessageHeaderInfo(
                messageId: "m1", rfc822MessageId: nil, inReplyTo: nil, references: [], threadId: nil, subject: "Garden", from: "Ann",
                fromAddress: "ann@example.com", to: "me@example.com", cc: "", bcc: "", replyTo: nil, date: email.date, snippet: "Plans",
                isRead: true, isFlagged: false, hasAttachments: false, isReplied: false, isForwarded: false, actionTag: nil),
            htmlBody: "<p>The new text</p>", textBody: nil))
        await TestProviderRegistry.withRegisteredProvider(accountId: Self.account, provider: provider) {
            await Self.ask(screen(email, pool), .pulledDown, email)
        }
        let stored = try await pool.read { try MessageBody.fetchOne($0, key: email.id)?.htmlContent }
        #expect(stored?.contains("The new text") == true && stored?.contains("The old text") == false, "\(stored ?? "nothing")")
    }
}
