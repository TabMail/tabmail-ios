/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// #923: an email opened while its background summary is still running gets two summaries.
/// THE INVARIANT: the todos and reminder an email shows are those of the summary it shows, also
/// after its row was built again from the AI cache.
@Suite("An email summarized twice", .serialized, .processGlobalState)
struct SummarizedTwiceTests {
    private static let rfc = "plans@example.com"

    private static func message(uid: Int, id: String) -> FakeIMAPServer.Message {
        FakeIMAPServer.makeMessage(uid: uid, rfc822Text: "From: Sender <sender@example.com>\r\nTo: acc1@example.com\r\nSubject: Plans\r\nDate: \(date)\r\nMessage-ID: <\(id)>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nCan you send the budget?\r\n")
    }

    private static let date: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: Date())
    }()

    private static func answer(todo: Bool) -> FakeHTTP.CannedResponse {
        AITextMessageCallerTests.Backend.streamed([
            "summary": todo ? "First: the budget is due." : "Second: the budget is wanted.",
            "todos": todo ? ["Send the budget"] : [],
            "reminder": todo ? ["due_date": "2099-01-02", "due_time": "09:00", "content": "Budget due"]
                : ["due_date": NSNull(), "due_time": NSNull(), "content": NSNull()],
            "text_message": "Can you send the budget?",
        ])
    }

    private static func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while try !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test("The todo and reminder of the summary shown are its own, also after the email came back")
    func anEmailThatCameBackShowsItsOwnSummary() async throws {
        try await AITestSetting.with(aiOff: false) {
            let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
            defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
            let account = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool, lastKnownUidValidity: 10)
            let server = FakeIMAPServer(mailboxes: ["INBOX": [Self.message(uid: 1, id: Self.rfc), Self.message(uid: 2, id: "other@example.com")]])
            server.setUidValidity(10, for: "INBOX")
            try server.start()
            defer { server.stop() }
            let provider = IMAPProvider(
                host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
            try await provider.connect()
            func sync() async throws {
                let folder = try #require(try await pool.read { db in try Folder.fetchOne(db, key: "acc1:INBOX") })
                _ = try await SyncEngine().syncFolderMessages(folder: folder, provider: provider)
            }
            func row(_ uid: Int) throws -> MessageHeader? {
                try pool.read { db in try MessageHeader.fetchOne(db, key: "acc1:INBOX:\(uid)") }
            }

            try await sync()
            let header = try #require(try row(1), "control: the email is on the phone")
            try await pool.write { db in
                try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [header.id])
                try MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: "<p>Can you send the budget?</p>").insert(db)
            }
            let target = try #require(try await pool.read { db in try AIWriteTarget.capture(message: header, db: db) })
            let body = try #require(try await pool.read { db in try MessageBody.fetchOne(db, key: ContentKey(rawValue: header.id)) })

            // The background summary (asked first, answers first, with a todo) and the opened email's.
            let asked = Mutex(0)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/completions/chat", method: "POST") { request in
                guard AITextMessageCallerTests.Backend.prompt(request.body) == "system_prompt_summary" else {
                    return AITextMessageCallerTests.Backend.streamed(["action": "none", "body": "Sure.", "text_message": "Sure."])
                }
                let mine = asked.withLock { $0 += 1; return $0 }
                return .parked {
                    let deadline = Date().addingTimeInterval(15)
                    while Date() < deadline {
                        if mine == 1, asked.withLock({ $0 }) > 1 { break }
                        if mine > 1, (try? pool.read { db in try MessageHeader.fetchOne(db, key: header.id)?.summaryBlurb }) != nil { break }
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                    return Self.answer(todo: mine == 1)
                }
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let background = Task {
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                return await queue.executeJobForTesting(
                    ActiveAIQueue.AIJob(headerId: header.id, accountId: "acc1", jobType: .summary),
                    message: header, plainText: "Can you send the budget?", account: account,
                    target: target, aiService: service)
            }
            try await Self.waitUntil { asked.withLock { $0 } == 1 }
            await AccountManager.shared.processMessage(header, body: body, account: account, target: target, prompts: await .current(), aiService: service)
            _ = await background.value
            try await Self.waitUntil { try row(1)?.summaryBlurb?.hasPrefix("Second") == true }
            let shown = try #require(try row(1))
            #expect(asked.withLock { $0 } == 2, "control: the email was summarized twice")
            #expect(shown.summaryBlurb?.hasPrefix("Second") == true && shown.summaryTodos == nil && shown.reminderContent == nil)

            // Another app moves the email out of the Inbox and back: it has a new number.
            server.setMessages([Self.message(uid: 2, id: "other@example.com")], in: "INBOX")
            try await sync()
            #expect(try row(1) == nil, "control: the email left")
            server.setMessages([Self.message(uid: 2, id: "other@example.com"), Self.message(uid: 3, id: Self.rfc)], in: "INBOX")
            try await sync()
            let back = try #require(try row(3), "control: the email is back")
            #expect(back.summaryBlurb == shown.summaryBlurb)
            #expect(back.summaryTodos == nil)
            #expect(back.reminderContent == nil && back.reminderDate == nil && back.reminderTime == nil)
            try? await provider.disconnect()
        }
    }
}
