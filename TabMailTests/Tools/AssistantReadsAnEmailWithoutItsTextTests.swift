/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The assistant reads an email whose text isn't on the phone (#2387).
///
/// THE SYSTEM PROPERTY: the assistant never takes an email whose text it wasn't given for one without words.
///
/// Real: the assistant's tool, the opened email's loader, the Gmail reader, the search index and the database. Made up:
/// Gmail's answers. What the model says about the tool's answer isn't tested.
@Suite("The assistant reads an email whose text isn't on the phone", .serialized, .processGlobalState)
struct AssistantReadsAnEmailWithoutItsTextTests {
    private static let text = #"{"mimeType": "text/plain", "filename": "", "body": {"size": 6, "data": "V29yZHMu"}"#
    /// Gmail sends the text on its own, and doesn't have it.
    private static let lostText = #"{"mimeType": "text/plain", "filename": "", "body": {"size": 3000000, "attachmentId": "a22"}"#
    private static let noText = #"{"mimeType": "text/plain", "filename": "", "body": {"size": 0}"#

    private static func email(_ id: String, _ part: String) -> FakeHTTP.CannedResponse {
        .json(raw: """
        {"id": "\(id)", "threadId": "\(id)", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "",
         "payload": \(part), "headers": [
          {"name": "Message-ID", "value": "<epoch-fixture-\(id)@example.com>"}, {"name": "Subject", "value": "Plans"},
          {"name": "From", "value": "sender@example.com"}, {"name": "Content-Type", "value": "text/plain; charset=UTF-8"}]}}
        """)
    }

    /// Gmail's answer for the email, held back until the test lets it go.
    private final class HeldAnswer: Sendable {
        private let gate = DispatchSemaphore(value: 0), asked = Mutex(false)
        func answer(_ email: FakeHTTP.CannedResponse) -> FakeHTTP.CannedResponse {
            .parked { [self] in
                asked.withLock { $0 = true }
                gate.wait()
                return email
            }
        }
        func waitUntilAsked() async throws {
            for _ in 0..<1000 where !asked.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(asked.withLock { $0 }, "control: the account was asked for the text")
        }
        func letGo() { gate.signal() }
    }

    private struct World {
        let pool: DatabasePool, http: FakeHTTP.Scenario
        func row(_ id: String) throws -> MessageHeader {
            try #require(try pool.read { try MessageHeader.filter(Column("messageId") == id).fetchOne($0) })
        }
        /// What the assistant gets for the email, from the line `body:` on.
        func assistantReads(_ id: String, loadBody: @escaping ToolContext.BodyLoader = ToolContext.loadBody,
                            invocation: ToolInvocation = CardAnswerSink(accept: nil).invocation) async throws -> String {
            let translator = MockChatIdTranslator()
            await translator.seed(try row(id).id, as: 7)
            let answer = try await EmailReadTool(context: ToolContext(db: pool, translator: translator, loadBody: loadBody))
                .execute(arguments: ["unique_id": .int(7)], invocation: invocation)
            guard let start = answer.range(of: "\nbody:") else { return answer }
            return String(answer[start.lowerBound...])
        }
    }

    /// The inbox with emails 21 (has words), 22 (its words can't be loaded), 23 (has none) and 24 (for a test's own answer), none of them read yet.
    private func withWorld(isolation: isolated (any Actor)? = #isolation, _ body: (World) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        let account = "assistant-no-text"
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: account, path: "INBOX", uids: [21, 22, 23, 24], pool: pool)
        try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET isInInbox = 1, snippet = ''") }
        try await SearchIndex.shared.removeMessagesForAccount(accountId: account)
        _ = try await SearchIndex.shared.indexHeaders(try await pool.read { try MessageHeader.fetchAll($0) }.map {
            FTSHeaderRecord(contentKey: ContentKey(rawValue: $0.id), headerId: $0.id, messageId: $0.messageId, subject: $0.subject,
                            from: $0.from, to: $0.to, dateMs: Int64($0.date.timeIntervalSince1970 * 1000))
        })
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/21", response: Self.email("21", Self.text))
        http.register(path: "/messages/22", response: Self.email("22", Self.lostText))
        http.register(path: "/messages/22/attachments/a22", response: .status(404))
        http.register(path: "/messages/23", response: Self.email("23", Self.noText))
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        NetworkMonitor.setConnectedForTesting(true)
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
        try await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
            try await body(World(pool: pool, http: http))
        }
        await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
        try await SearchIndex.shared.removeMessagesForAccount(accountId: account)
    }

    @Test("Control: with its text on the phone, it gets the words")
    func onThePhone() async throws {
        try await withWorld { world in
            try await AccountManager.shared.fetchBody(for: try world.row("21"))
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            let read = try await world.assistantReads("21")
            #expect(read.contains("Words."), "\(read)")
        }
    }

    @Test("What is on the phone is read without asking the account: the page, or the text in the search index")
    func notLoadedAgain() async throws {
        try await withWorld { world in
            try await AccountManager.shared.fetchBody(for: try world.row("21"))
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            let asked = Mutex(0)
            let loader: ToolContext.BodyLoader = { _ in asked.withLock { $0 += 1 } }
            #expect(try await world.assistantReads("21", loadBody: loader).contains("Words."))
            let id = try world.row("21").id
            try await world.pool.write { _ = try MessageBody.deleteOne($0, key: id) }
            #expect(try await world.assistantReads("21", loadBody: loader).contains("Words."), "from the search index")
            #expect(asked.withLock { $0 } == 0)
        }
    }

    @Test("When the account still has the text, it gets the words")
    func notReadYet() async throws {
        try await withWorld { world in
            let read = try await world.assistantReads("21")
            #expect(read.contains("Words."), "the assistant got \(String(reflecting: read))")
        }
    }

    @Test("When the text can't be loaded, it isn't told the same as for an email without words")
    func cannotBeLoaded() async throws {
        try await withWorld { world in
            // Three reads confirm that an email has no words.
            for _ in 1...3 { try? await AccountManager.shared.fetchBody(for: try world.row("23")) }
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            #expect(try world.row("23").bodyEmptyConfirmed, "control: the account says that 23 has no words")
            let empty = try await world.assistantReads("23"), lost = try await world.assistantReads("22")
            #expect(lost != empty, "for both the assistant got \(String(reflecting: lost))")
            #expect(lost == "\nbody:\n(this email's text could not be loaded)")
            #expect(!empty.contains("could not be loaded"), "an email without words reads as one: \(String(reflecting: empty))")
        }
    }

    @Test("The preview of an email whose text can't be loaded stands on a line of its own")
    func previewOfALostText() async throws {
        try await withWorld { world in
            try await world.pool.write { try $0.execute(sql: "UPDATE messageHeader SET snippet = 'See you' WHERE messageId = '22'") }
            #expect(try await world.assistantReads("22") == "\nbody:\n(this email's text could not be loaded)\npreview: See you")
        }
    }

    @Test("An email whose load ends well without words reads as its preview")
    func arrivedWithoutWords() async throws {
        try await withWorld { world in
            try await world.pool.write { try $0.execute(sql: "UPDATE messageHeader SET snippet = 'See you' WHERE messageId = '23'") }
            #expect(try await world.assistantReads("23", loadBody: { _ in }) == "\nbody:\nSee you")
        }
    }

    @Test("An email that is gone from its place when its text has arrived reads as one whose text didn't come")
    func goneMeanwhile() async throws {
        try await withWorld { world in
            let pool = world.pool
            let read = try await world.assistantReads("21", loadBody: { header in
                try await AccountManager.shared.fetchBodyWithRetry(for: header)
                try await pool.write { _ = try MessageHeader.deleteOne($0, key: header.id) }
            })
            #expect(read == "\nbody:\n(this email's text could not be loaded)")
        }
    }

    @Test("A page that can't be shown to be the email's own isn't read: the row has no Message-ID and no known numbering")
    func anotherEmailsPage() async throws {
        try await PrivacyToolSitesTests.withIndexedEmail(provider: .imap, indexed: false) { header, _, pool in
            let translator = MockChatIdTranslator()
            await translator.seed(header.id, as: 7)
            let context = ToolContext(db: pool, translator: translator, loadBody: { header in
                try await pool.write { try MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: "<p>Another email's words.</p>").insert($0) }
            })
            let read = try await EmailReadTool(context: context)
                .execute(arguments: ["unique_id": .int(7)], invocation: CardAnswerSink(accept: nil).invocation)
            #expect(try await pool.read { try MessageBody.fetchCount($0) } == 1, "control: a page was stored")
            #expect(read.contains("subject: Details"), "the email itself is still told: \(read)")
            #expect(read.hasSuffix("\nbody:\n(this email's text could not be loaded)\npreview: Stored preview line"), "\(read)")
        }
    }

    @Test("A request that no chat on the screen made loads nothing: the reply written for new mail by itself")
    func nobodyAsked() async throws {
        try await withWorld { world in
            let asked = Mutex(0)
            let read = try await world.assistantReads("21", loadBody: { _ in asked.withLock { $0 += 1 } }, invocation: .noninteractive)
            #expect(asked.withLock { $0 } == 0)
            #expect(read == "\nbody:\n(this email's text could not be loaded)")
        }
    }

    @Test("A reply written for new mail by itself that reads an email without text asks the mail server nothing and starts no other")
    func replyWrittenByItself() async throws {
        try await AITestSetting.with(aiOff: false) {
            try await withWorld { world in
                let queue = ActiveAIQueue.shared
                await queue.clearForTesting()
                let translator = MockChatIdTranslator()
                await translator.seed(try world.row("21").id, as: 7)
                // The app's own set of tools, with this one on the test's account.
                await ToolRegistry.shared.ensureDefaultToolsRegistered()
                let before = await ToolRegistry.shared.tool(named: "email_read")
                await ToolRegistry.shared.register(EmailReadTool(context: ToolContext(
                    db: world.pool, translator: translator, loadBody: ToolContext.loadBody)))
                let backend = FakeHTTP.Scenario()
                defer { backend.close() }
                let round = Mutex(0)
                backend.register(path: "/completions/chat", method: "POST") { _ in
                    let isFirst = round.withLock { $0 += 1; return $0 == 1 }
                    let final = isFirst
                        ? #"{"tool_calls": [{"id": "c1", "function": {"name": "email_read", "arguments": "{\"unique_id\": 7}"}}], "conversation_state": {"harmony_messages": [], "current_round": 1}}"#
                        : #"{"assistant": "{\"subject\": \"Re: Plans\", \"body\": \"Fine.\", \"text_message\": \"Fine.\"}"}"#
                    return .bytes(Data((":" + String(repeating: " ", count: 600) + "\n\nevent: final\ndata: \(final)\n\n").utf8),
                                  contentType: "text/event-stream")
                }
                let service = AIService(backendClient: BackendClient(llmSession: backend.session, isAIOff: { false }), peerProbe: { _ in nil })
                let reply: AnsweredReply?
                do {
                    reply = try await service.generateReply(
                        subject: "Plans", from: "Sender", fromAddress: "sender@example.com", to: "sender@example.com", cc: "",
                        bodyText: "Did you see my last email?", userName: "Recipient", compositionPrompt: "", kbText: "", currentTime: "",
                        relatedDate: "", relatedSubject: "", relatedFrom: "", relatedTo: "", relatedCc: "")
                } catch {
                    if let before { await ToolRegistry.shared.register(before) }
                    throw error
                }
                if let before { await ToolRegistry.shared.register(before) }
                await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
                #expect(reply?.shown.body == "Fine.", "control: the reply was written")
                let told = backend.recordedCalls().last?.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                #expect(told.contains("text could not be loaded"), "control: it read the email")
                #expect(world.http.recordedCalls().isEmpty, "the mail server is asked nothing")
                let started = await queue.queuedJobsForTesting
                #expect(started.isEmpty, "no summary and no reply is started")

                // Control: a chat on the screen loads the same email, and that starts both.
                #expect(try await world.assistantReads("21").contains("Words."))
                await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
                #expect(!world.http.recordedCalls().isEmpty)
                let startedByTheChat = await queue.queuedJobsForTesting
                #expect(Set(startedByTheChat.map(\.jobType)) == [.summary, .reply])
                await queue.clearForTesting()
            }
        }
    }

    @Test("A stored page without words isn't loaded again")
    func pageWithoutWords() async throws {
        try await withWorld { world in
            let id = try world.row("23").id
            try await world.pool.write { db in
                try MessageBody(contentKey: ContentKey(rawValue: id), htmlContent: "").insert(db)
                try db.execute(sql: "UPDATE messageHeader SET snippet = 'See you' WHERE id = ?", arguments: [id])
            }
            let asked = Mutex(0)
            let read = try await world.assistantReads("23", loadBody: { _ in
                asked.withLock { $0 += 1 }
                throw ProviderError.notConnected
            })
            #expect(asked.withLock { $0 } == 0)
            #expect(read == "\nbody:\nSee you")
        }
    }

    @Test("The files of a loaded email are named with its words")
    func filesOfALoadedEmail() async throws {
        try await withWorld { world in
            let pool = world.pool
            let read = try await world.assistantReads("21", loadBody: { header in
                var page = MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: "<p>See the plan.</p>")
                page.attachmentsJSON = String(data: try JSONEncoder().encode([AttachmentInfo(
                    filename: "plan.pdf", contentType: "application/pdf", section: "2", size: 100, encoding: nil)]), encoding: .utf8)
                try await pool.write { [page] in try page.insert($0) }
            })
            #expect(read == "\nbody:\nSee the plan.\n\nattachments:\n  - plan.pdf (application/pdf, 100 bytes)")
        }
    }

    @Test("An email of the demo is refused outside the demo, before anything is loaded")
    func demoEmailRefused() async throws {
        #expect(!DemoModeStore.isDemoActive)
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db, id: DemoSeed.demoAccountId, email: "demo@example.com")
        try TestDatabase.insertFolder(db, accountId: DemoSeed.demoAccountId)
        let header = try TestDatabase.insertMessageHeader(
            db, messageId: "77", subject: "Plans", folderId: "\(DemoSeed.demoAccountId):INBOX", accountId: DemoSeed.demoAccountId)
        let translator = MockChatIdTranslator()
        await translator.seed(header.id, as: 7)
        let asked = Mutex(0)
        let context = ToolContext(db: db, translator: translator, loadBody: { _ in asked.withLock { $0 += 1 } })
        let read = try await EmailReadTool(context: context)
            .execute(arguments: ["unique_id": .int(7)], invocation: CardAnswerSink(accept: nil).invocation)
        #expect(read == #"{"error": "message not found"}"#)
        #expect(asked.withLock { $0 } == 0)
    }

    @Test("Ending the assistant's answer ends the load that is running", .timeLimit(.minutes(1)))
    func endedWhileLoading() async throws {
        try await withWorld { world in
            let held = HeldAnswer()
            defer { held.letGo() }
            world.http.register(path: "/messages/24", response: held.answer(Self.email("24", Self.text)))
            let reading = Task { try await world.assistantReads("24") }
            try await held.waitUntilAsked()
            reading.cancel()
            // The account has still not answered.
            await #expect(throws: CancellationError.self) { try await reading.value }
        }
    }
}
