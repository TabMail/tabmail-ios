/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Testing
@testable import TabMail

/// THE SYSTEM PROPERTY: a link the AI takes over from an email into a text it writes is the email's own address when a
/// person reads that text in a bubble and when it leaves as an email, on every way an AI text gets there: a prepared
/// reply, an edit, the closed field's email and the chat's email tools. Words a person typed leave as typed.
///
/// Fakes: the model, which copies the address as it was given (or its placeholder, when the app hid it), and the mail
/// server. The email's text, the request, the store, the send queue and the SMTP client are the app's own.
@Suite("A link the AI takes over from an email stays the email's own address", .serialized, .processGlobalState)
struct ExactAddressInAITextsTests {
    typealias Fixture = AITextMessageCallerTests.Fixture

    /// A backend whose model answers with `answer`, given the address as the model can write it.
    private static func backend(_ given: String, _ answer: @escaping @Sendable (String) -> String) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { request in
            let hidden = PrivacyToolLoopTests.firstPlaceholder(request.body)
            return PrivacyToolLoopTests.stream(["assistant": answer(hidden.isEmpty ? given : hidden)])
        }
        return http
    }

    private static func service(_ http: FakeHTTP.Scenario) -> AIService {
        AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
    }

    private static func sent(_ http: FakeHTTP.Scenario) -> String {
        String(decoding: http.recordedCalls().first?.body ?? Data(), as: UTF8.self)
    }

    /// The line with `mark` in the email the mail server received for `body`, sent from compose. `row` sees the queued email.
    private static func arrived(
        _ body: String, mark: String, textVersion: String? = nil, fixture: Fixture,
        row: @Sendable (OutboxMessage, Database) throws -> Void = { _, _ in }
    ) async throws -> String {
        var saved = Draft(
            id: UUID().uuidString, accountId: "acc1", toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
            subject: "Re: Plans", body: body, replyToId: nil, isForward: false,
            editHistoryJSON: nil, createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970)
        saved.instanceEpoch = "E1"
        let draft = saved
        try await fixture.pool.write { try draft.insert($0) }
        _ = try await AccountManager.persistQueuedSend(
            draft: DraftMessage(to: ["recipient@example.com"], subject: "Re: Plans", body: body),
            accountId: "acc1", replyToHeaderId: nil, isForward: false, serverDraftId: nil,
            draftId: draft.id, instanceEpoch: "E1", holdsForUndo: false, textVersion: textVersion)
        try await fixture.pool.write { db in try row(try #require(try OutboxMessage.fetchOne(db)), db) }

        let server = FakeSMTPServer()
        try server.start()
        defer { server.stop() }
        let port = server.port
        let provider = IMAPProvider(
            host: "127.0.0.1", port: 1, username: fixture.account.emailAddress, password: "synthetic-password",
            senderEmail: fixture.account.emailAddress, smtpHost: "127.0.0.1", smtpPort: port)
        provider.setSMTPSessionFactoryForTesting {
            SMTPServer(host: "127.0.0.1", port: port, transportSecurity: .plainText)
        }
        try await TestProviderRegistry.withRegisteredProvider(accountId: "acc1", provider: provider) {
            try #require(await OutboxDrainLatch.waitForClear(), "an earlier drain still owns the outbox")
            await AccountManager.shared.drainOutbox()
        }
        try #require(await OutboxDrainLatch.waitForClear(), "the drain never let the outbox go")
        // Quoted-printable, read back.
        let received = server.receivedLines().joined(separator: "\n")
            .replacingOccurrences(of: "=\n", with: "").replacingOccurrences(of: "=3D", with: "=")
            .replacingOccurrences(of: "=5C", with: "\\")
        return try #require(received.components(separatedBy: "\n").first { $0.contains(mark) }, "the email arrived")
    }

    /// An email with a link, its prepared reply, "Use Suggestion", Send, and what the mail server receives.
    /// `asWords`: the email shows the address itself as the link's words, and the model copies those.
    @Test("A prepared reply shows and sends the email's own address", arguments: ExactAddressCases.addresses, [false, true])
    func preparedReply(address: String, asWords: Bool) async throws {
        try await AITestSetting.with(aiOff: false) {
            let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
            let given = try ExactAddressCases.given(address), words = try ExactAddressCases.givenAsWords(address)
            let http = Self.backend(given) {
                let copied = asWords && $0 == given ? words : $0
                return ComposeEditJSON.make(
                    subject: "Re: Plans", body: "Here it is: \(copied) or [\(asWords ? copied : "the plan")](\($0))",
                    textMessage: "Here: \(copied) or [the plan](\($0))", changeCommand: "send \($0)")
            }
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                http.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            var local = fixture.header
            local.headerComplete = true
            local.bodyComplete = true
            let seeded = local
            try await fixture.pool.write { try seeded.update($0) }
            let text = try #require(EmailFilter.extractPlainText(
                htmlBody: "<p>Can you send me the trip plan again?</p><p>" + ExactAddressCases.link(address, asWords: asWords) + "</p>", textBody: nil))
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: text)

            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            await queue.executeWholeJobForTesting(
                ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .reply, windowExempt: true),
                aiService: Self.service(http))
            let request = Self.sent(http)
            #expect(request.contains(asWords ? "](" : "[Trip plan]("), "control: the model read the email's link")
            #expect(!request.contains(ExactAddressCases.code), "control: a code in it was hidden from the model")

            let row = try #require(try fixture.row())
            let suggestion = try #require(row.suggestionAsShown)
            // What the model was given first: the hidden value of the words, else the link's address.
            let written = asWords && address.contains(ExactAddressCases.code) ? words : given
            let stored = PrivacyStoredText.decode(try #require(row.cachedReply), values: row.storedPrivacyValues)
            #expect(stored.contains("](\(written))"), "the row keeps the reply as answered")
            #expect(suggestion.textMessage == "Here: \(address) or [the plan](\(written))", "the bubble: a whole link as written")
            #expect(suggestion.changeCommand == "send \(written)", "the change command stays as written")
            let accepted = ComposeDraftGuards.acceptingVisibleSuggestion(.init(
                messageBody: "", showingSuggestion: true, currentSuggestion: suggestion.body))
            let line = try await Self.arrived(accepted.messageBody, mark: "Here it is", fixture: fixture)
            #expect(line.contains("Here it is: \(address) or [\(asWords ? ExactAddressCases.shownAsWords(address, given: words) : "the plan")](\(address))"), "the email the server received")
        }
    }

    @Test("Words a person typed leave as typed, in the email and in its bubble")
    func typedWords() async throws {
        let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
        defer { fixture.close() }
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "Sent", role: .sent, pool: fixture.pool)
        let typed = #"I typed https://files.example.com/a\(1\)/b\;c"#
        let accepted = ComposeDraftGuards.acceptingVisibleSuggestion(.init(
            messageBody: typed, showingSuggestion: false, currentSuggestion: nil))
        let line = try await Self.arrived(accepted.messageBody, mark: "I typed", textVersion: typed, fixture: fixture) { row, db in
            // Kept as a send with the chat view on keeps them.
            let words = try #require(SentEmailSummary.textVersionToWrite(typed, summarizes: true))
            try SentEmailSummary.writeTextVersion(words, outboxId: row.id, db: db)
            let bubble = try SentEmailSummary.texts(of: row, db: db).shown
            #expect(bubble == typed, "the bubble")
        }
        #expect(line.contains(typed), "the email the server received")
    }

    /// Recompute shows the answer itself, not the stored suggestion (`AnsweredReply.shown`).
    @Test("Recompute shows the exact address, and the row reads the same", arguments: ExactAddressCases.addresses, [false, true])
    func recompute(address: String, fromAnotherDevice: Bool) async throws {
        try await AITestSetting.with(aiOff: false) {
            let fixture = try Fixture(summarized: true)
            let given = try ExactAddressCases.given(address)
            let http = Self.backend(given) {
                ComposeEditJSON.make(body: "Here it is: \($0) or [the plan](\($0))", textMessage: "Here: \($0)")
            }
            defer { http.close(); fixture.close() }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { keys in
                guard fromAnotherDevice else { return nil }
                return Dictionary(uniqueKeysWithValues: keys.map {
                    ($0, AICacheResult(summary: nil, action: nil, reply: "Here it is: \(given) or [the plan](\(given))"))
                })
            })
            let html = "<p>Can you send me the trip plan again?</p><p>" + ExactAddressCases.link(address, asWords: false) + "</p>"
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE messageBody SET htmlContent = ?", arguments: [html])
            }
            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: service, dbPool: AppDatabase.dbPool)
            #expect(http.recordedCalls().isEmpty == fromAnotherDevice, "control: who wrote the reply")
            #expect(suggestion?.body == "Here it is: \(address) or [the plan](\(address))")
            #expect(suggestion?.textMessage == (fromAnotherDevice ? nil : "Here: \(address)"))
            #expect(try fixture.row()?.suggestionAsShown == suggestion, "the card and the chat show the same suggestion")
        }
    }

    /// The suggestion shown is what the card edits, what the model is asked about and what the store compares.
    @Test("An answer that comes without a stored form of its own shows the exact address and is stored as answered")
    func plainAnswer() throws {
        let address = "https://en.example.org/wiki/Name_(city)", given = try ExactAddressCases.given(address)
        let reply = ReplyResult(body: "Here it is: \(given)", textMessage: "Here: \(given)")
        let answered = AnsweredReply(plain: reply)
        #expect(answered.shown == ReplyResult(body: "Here it is: \(address)", textMessage: "Here: \(address)"))
        #expect(answered.stored == reply)
    }

    @Test("An edit of a suggestion gets the exact address, keeps its code hidden and replaces the stored suggestion",
          arguments: ExactAddressCases.addresses)
    func editOfASuggestion(address: String) async throws {
        try await AITestSetting.with(aiOff: false) {
            let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
            let given = try ExactAddressCases.given(address)
            let http = Self.backend(given) {
                ComposeEditJSON.make(
                    body: "Sure, here it is: \($0) or [the plan](\($0))", textMessage: "Sure: \($0) or [the plan](\($0))")
            }
            defer { http.close(); fixture.close() }
            // The suggestion as the AI wrote it, stored as answered.
            _ = await ComposeView.writeOverCurrent(
                ReplyResult(body: "Here it is: \(given)", textMessage: "Here: \(given)"), replyTo: fixture.header, db: fixture.pool)
            let shown = try #require(try fixture.row()?.suggestionAsShown)
            #expect(shown == ReplyResult(body: "Here it is: \(address)", textMessage: "Here: \(address)"))

            let result = try await Self.service(http).performInlineEdit(
                currentSubject: "Re: Plans", currentBody: shown.body, context: ComposeEditMarkerTests.context,
                instruction: "friendlier", chatHistory: [], privacy: try .job())
            #expect(!Self.sent(http).contains(ExactAddressCases.code), "a code in the shown address is hidden again")
            #expect(result.body == "Sure, here it is: \(address) or [the plan](\(address))")
            // A hidden value comes from the shown suggestion, where the address is exact already.
            let written = address.contains(ExactAddressCases.code) ? address : given
            #expect(result.textMessage == "Sure: \(address) or [the plan](\(written))", "the bubble: a whole link as written")

            let edited = ReplyResult(body: try #require(result.body), textMessage: result.textMessage, changeCommand: result.changeCommand)
            let storedEdit = await ComposeView.storedEdit(edited, answer: result.stored)
            let (stored, values) = try #require(storedEdit)
            let outcome = await ComposeView.writeCachedReplyToDB(
                stored, values: values, replacing: shown, replyTo: fixture.header, db: fixture.pool)
            #expect(outcome == .written, "the edit finds the suggestion it was made on")
            #expect(try fixture.row()?.suggestionAsShown == edited, "a reopened card shows the same edit")
        }
    }

    /// The address is read whole again, so its code is replaced, also where only the marks show where the link ends.
    @Test("A link with brackets in its address reads back whole when its draft goes to the AI", arguments: [
        ("https://files.example.com/a(1)/b?invite=K7Q2M9", "https://files.example.com/a(1)/b?invite=K7Q2M9"),
        ("https://files.example.com/a)1/b?invite=K7Q2M9", #"https://files.example.com/a\)1/b?invite=K7Q2M9"#),
    ])
    func draftLinkReadsBackWhole(address: String, inLink: String) async throws {
        let given = try ExactAddressCases.given(address)
        try await AITestSetting.with(aiOff: false) {
            let http = Self.backend(given) { ComposeEditJSON.make(body: "Sure, [the plan](\($0))", textMessage: "Sure") }
            defer { http.close() }
            let shown = ReplyResult(body: "Here is [the plan](\(given)).", textMessage: nil).decoded(with: .empty)
            #expect(shown.body == "Here is [the plan](\(inLink)).")
            let result = try await Self.service(http).performInlineEdit(
                currentSubject: "Re: Plans", currentBody: shown.body, context: ComposeEditMarkerTests.context,
                instruction: "friendlier", chatHistory: [], privacy: try .job())
            let request = String(decoding: http.recordedCalls().last?.body ?? Data(), as: UTF8.self)
            #expect(!PrivacyToolLoopTests.firstPlaceholder(Data(request.utf8)).isEmpty, "control: the draft's link was read")
            #expect(!request.contains("K7Q2M9"), "its code is replaced")
            #expect(result.body == "Sure, [the plan](\(inLink))")
        }
    }

    @Test("The email the closed field has written gets the exact address; the person's own words stay as typed")
    func closedField() async throws {
        let address = ExactAddressCases.addresses[4], given = try ExactAddressCases.given(address)
        try await AITestSetting.with(aiOff: false) {
            let words = "Look at \(given)"
            let http = Self.backend(given) { ComposeTextJSON.make(body: "Have a look: \($0) or [the plan](\($0))", textMessage: words) }
            defer { http.close() }
            let written = try await Self.service(http).performComposeText(
                .followup, userText: words, subject: "Re: Test", context: ComposeTextRequestTests.followupContext())
            #expect(written?.body == "Have a look: \(address) or [the plan](\(address))")
            #expect(written?.textMessage == words)
        }
    }

    /// The chat's model writes the email itself (`body`), with no compose request.
    @Test("An email the chat's AI writes itself opens its card with the exact address", arguments: ["compose", "reply", "forward"])
    @MainActor
    func chatTools(kind: String) async throws {
        let address = ExactAddressCases.addresses[4], given = try ExactAddressCases.given(address)
        let db = try TestDatabase.make()
        let translator = MockChatIdTranslator()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let header = try TestDatabase.insertMessageHeader(db, messageId: "exact-\(kind)", subject: "Plans")
        await translator.seed(header.id, as: 30)
        let router = AgentToolRouter()
        let context = ToolContext(db: db, translator: translator, router: router)
        let to = JSONValue.array([.string("sam@example.com")]), body = JSONValue.string("Here it is: \(given) or [this](\(given))")
        let (tool, arguments): (any AgentTool, [String: JSONValue]) = switch kind {
        case "compose": (EmailComposeTool(context: context), ["to": to, "subject": .string("Plans"), "body": body])
        case "reply": (EmailReplyTool(context: context), ["unique_id": .int(30), "body": body])
        default: (EmailForwardTool(context: context), ["unique_id": .int(30), "to": to, "body": body])
        }
        let task = Task { @MainActor in try await tool.execute(arguments: arguments, invocation: ComposeTestOrigin.invocation) }
        let deadline = Date().addingTimeInterval(5)
        while router.composeQueueDepth == 0, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let request = router.takeCompose(for: ComposeTestOrigin.inboxHost)
        if request == nil { task.cancel() }
        request?.onOutcome(.cancelled)
        _ = try? await task.value
        #expect(request?.body == "Here it is: \(address) or [this](\(address))")
    }

    @Test("A summary's bubble shows the exact address; a link with words stays as written")
    func summaryBubble() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let address = ExactAddressCases.addresses[4], given = try ExactAddressCases.given(address)
        #expect(fixture.header.shown("See \(given)") == "See \(address)")
        #expect(fixture.header.shown("See [the page](\(given))") == "See [the page](\(given))")
        let words = try ExactAddressCases.givenAsWords(address)
        #expect(fixture.header.shown("See \(words)") == "See \(address)")
        #expect(fixture.header.shown("See [\(words)](\(given))") == "See [\(words)](\(given))", "a bubble shows a whole link's marks")
        #expect(fixture.header.shown(nil) == nil)
        // An address that was hidden from the model as a whole: exact once its value is back.
        var hidden = fixture.header
        let entries = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: given)])
        hidden.privacyValues = entries.json
        #expect(hidden.shown("See [CODE_k3m9q2x7wd]") == "See \(address)")
        #expect(ReplyResult(body: "[CODE_k3m9q2x7wd]", textMessage: "[CODE_k3m9q2x7wd]").decoded(with: entries)
            == ReplyResult(body: address, textMessage: address))
    }
}
