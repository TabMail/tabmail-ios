/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// Each writer of AI text stores the answer as answered (D13): every hidden value stays its token, and the row keeps
/// the entries for them. What is shown now, and what a writer compares with what was shown, is the decoded form.
@Suite("Stored AI answers: each writer stores the stored form with its entries", .serialized)
struct StoredAnswerWritersTests {
    typealias Caller = PrivacySingleShotCallerTests
    typealias Shot = PrivacySingleShotTests

    static let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")
    static let link = PrivacyValue(kind: "LINK", id: "w9e3tu6p1z", value: "https://example.com/s/Hq72Lm?t=4kT9")

    static func header(_ id: String = "100") -> MessageHeader {
        var header = MessageHeader(messageId: id, subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
                                   to: "recipient@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX",
                                   accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<\(id)@example.com>"
        return header
    }

    private func withAIOn<T>(_ body: () async throws -> T) async rethrows -> T {
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        return try await body()
    }

    // MARK: - Answers

    @Test("A reply answer comes back twice: shown with the password restored, stored with its token and the entry that decodes it")
    @MainActor
    func replyAnswerHasBothForms() async throws {
        let http = Caller.echoing { p in ["assistant": #"{"body": "Use \#(p) to sign in.", "text_message": "Use \#(p)"}"#] }
        defer { http.close() }
        let service = Caller.service(http)
        let answered = try await withAIOn {
            try await service.processReply(
                messageId: "100", rfc822MessageId: nil, accountEmail: "recipient@example.com", subject: "Sign in",
                from: "Sender", fromAddress: "sender@example.com", to: "recipient@example.com", date: Date(),
                bodyText: Caller.passwordText, htmlContent: nil, userName: "Recipient", kbText: "", compositionPrompt: "",
                askPeer: false)
        }
        let reply = try #require(answered)
        #expect(reply.shown.body == "Use \(Caller.password) to sign in.")
        let token = try #require(Shot.placeholders(in: reply.stored.body).first)
        #expect(reply.stored.body == "Use \(token) to sign in.")
        #expect(reply.stored.textMessage == "Use \(token)")
        #expect(reply.stored.decoded(with: reply.values) == reply.shown)
    }

    @Test("A chat answer's turn holds the stored answer and its entries; the text shown now is decoded")
    func chatAnswerTurnIsStored() async throws {
        let stored = PrivacyEncodedText(text: "Your code is [CODE_k3m9q2x7wd].", values: PrivacyValues([Self.code]))
        let response = ChatResponse(text: "Your code is 482913.", thinking: nil, stored: stored)
        let (turn, shown) = await DynamicIslandChat.answerTurn(response, replyText: response.text, sessionId: "s1")
        #expect(turn.content == stored.text)
        #expect(PrivacyValues(json: turn.privacyValues) == stored.values)
        #expect(shown == "Your code is 482913.")
    }

    @Test("A chat answer to a request that hid nothing is stored and shown as it came, with no entries")
    func plainChatAnswerTurn() async throws {
        let response = ChatResponse(text: "Nothing hidden.", thinking: nil)
        let (turn, shown) = await DynamicIslandChat.answerTurn(response, replyText: response.text, sessionId: "s1")
        #expect(turn.content == "Nothing hidden.")
        #expect(turn.privacyValues == nil)
        #expect(shown == "Nothing hidden.")
    }

    @Test("The chat resends a stored answer with its entries, and a user turn as typed")
    func chatHistoryCarriesStoredAnswers() async throws {
        let assistant = ChatTurn(
            id: "t2", timestamp: 2, role: "assistant", content: "Your code is [CODE_k3m9q2x7wd].", userMessage: nil,
            type: "normal", chars: 30, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil, privacyValues: PrivacyValues([Self.code]).json)
        let user = ChatTurn(
            id: "t1", timestamp: 1, role: "user", content: "chat_converse", userMessage: "What was my code?",
            type: "normal", chars: 17, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil)
        let messages = await ChatStore.shared.turnsToMessages([user, assistant])
        guard messages.count == 2 else { Issue.record("expected 2 messages, got \(messages.count)"); return }
        #expect(messages[0].contentValues == nil)
        #expect(messages[1].contentValues == PrivacyValues([Self.code]))
    }

    // MARK: - Sent only through the filter

    @Test("A stored text in a request's variables never encodes unfiltered")
    func encodedVariableNeverEncodesUnfiltered() throws {
        let message = CompletionsMessage(role: "system", content: "system_prompt_action", vars: [
            "summary": .fromAny(PrivacyEncodedText(text: "Code [CODE_k3m9q2x7wd].", values: PrivacyValues([Self.code]))),
        ])
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(message) }
    }

    @Test("A resent stored answer never encodes unfiltered")
    func storedContentNeverEncodesUnfiltered() throws {
        let message = CompletionsMessage(role: "assistant", content: "Code [CODE_k3m9q2x7wd].", vars: [:],
                                         contentValues: PrivacyValues([Self.code]))
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(message) }
        let fresh = CompletionsMessage(role: "assistant", content: "Code [CODE_k3m9q2x7wd].", vars: [:])
        _ = try JSONEncoder().encode(fresh)
    }

    // MARK: - Edits

    @Test("An edit stores its stored answer's body, text version and change command with the entries; one whose request hid nothing stores as shown")
    @MainActor
    func editStoresItsStoredForm() throws {
        let shown = ReplyResult(body: "Use 482913.", textMessage: "Use 482913", changeCommand: "Shorter")
        let answer = PrivacyEncodedText(
            text: #"{"response": "Done.", "add_to": [], "remove_to": [], "add_cc": [], "remove_cc": [], "add_bcc": [], "remove_bcc": [], "subject": "", "body": "Use [CODE_k3m9q2x7wd].", "text_message": "Use [CODE_k3m9q2x7wd]", "change_command": "Shorter"}"#,
            values: PrivacyValues([Self.code]))
        let (stored, values) = try #require(ComposeView.storedEdit(shown, answer: answer))
        #expect(stored == ReplyResult(body: "Use [CODE_k3m9q2x7wd].", textMessage: "Use [CODE_k3m9q2x7wd]", changeCommand: "Shorter"))
        #expect(values == answer.values)
        #expect(stored.decoded(with: values) == shown)
        let (plain, none) = try #require(ComposeView.storedEdit(shown, answer: nil))
        #expect(plain == shown)
        #expect(none.isEmpty)
        let unreadable = ComposeView.storedEdit(shown, answer: PrivacyEncodedText(text: "not the edit", values: .empty))
        #expect(unreadable == nil)
    }

    @Test("A draft's edit history keeps each answer's entries, and resends them with the history")
    func editHistoryKeepsEntries() throws {
        let turn = InlineEditTurn(userRequest: "Add the code", bodyAtRequest: "Hi", subjectAtRequest: "Re",
                                  assistantResponse: #"{"body": "Use [CODE_k3m9q2x7wd]."}"#,
                                  assistantValues: PrivacyValues([Self.code]))
        var draft = Draft(id: "d1", accountId: "acc1", toJSON: "[]", ccJSON: "[]", bccJSON: "[]", subject: "Re", body: "Hi",
                          replyToId: nil, isForward: false, editHistoryJSON: Draft.encodeEditHistory([turn]),
                          createdAt: 0, updatedAt: 0)
        #expect(draft.editHistory.first?.assistantValues == PrivacyValues([Self.code]))
        // History saved before entries were kept decodes with none.
        draft.editHistoryJSON = #"[{"userRequest":"a","bodyAtRequest":"b","subjectAtRequest":"c","assistantResponse":"d"}]"#
        #expect(draft.editHistory.first?.assistantValues.isEmpty == true)
    }

    // MARK: - Header and cache

    @Test("A reply stored after a summary keeps the summary's entries, on the header and the cache")
    func replyKeepsTheSummarysEntries() async throws {
        let db = try TestDatabase.make()
        let header = {
            var header = Self.header()
            header.summaryBlurb = "Your code is [CODE_k3m9q2x7wd]."
            header.privacyValues = PrivacyValues([Self.code]).json
            return header
        }()
        try await db.write { try header.insert($0) }
        try await db.write { db in
            try MessageAICache.writeThrough(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: header.rfc822MessageId,
                                            summaryBlurb: header.summaryBlurb, values: PrivacyValues([Self.code]), db: db)
            let target = try #require(try AIWriteTarget.capture(message: header, db: db))
            let reply = ReplyResult(body: "Open [LINK_w9e3tu6p1z example.com].", textMessage: nil)
            #expect(try AccountManager.storeSuggestion(reply, values: PrivacyValues([Self.link]), replacing: nil,
                                                       target: target, db: db) == .written)
        }
        let both = PrivacyValues([Self.code, Self.link])
        let stored = try await db.read { try MessageHeader.fetchOne($0, key: header.id) }
        #expect(stored?.storedPrivacyValues == both)
        let key = MessageAICache.cacheKey(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: header.rfc822MessageId)
        let cached = try await db.read { try MessageAICache.filter(Column("key") == key).fetchOne($0) }
        #expect(cached?.storedPrivacyValues == both)
    }

    @Test("A suggestion is replaced only over the one that was shown: the stored one decoded, never its token form")
    func replaceComparesTheShownForm() {
        var header = Self.header()
        header.cachedReply = "Use [CODE_k3m9q2x7wd]."
        header.privacyValues = PrivacyValues([Self.code]).json
        let next = ReplyResult(body: "Thanks.", textMessage: nil)
        let overStored = header.replaceSuggestion(with: next, ifStill: ReplyResult(body: "Use [CODE_k3m9q2x7wd].", textMessage: nil))
        #expect(!overStored)
        let overShown = header.replaceSuggestion(with: next, ifStill: ReplyResult(body: "Use 482913.", textMessage: nil))
        #expect(overShown)
        #expect(header.cachedReply == "Thanks.")
    }

    @Test("A header restored from the cache takes the entry's entries with its texts")
    func restoreCarriesEntries() async throws {
        let db = try TestDatabase.make()
        let source = Self.header()
        try await db.write { db in
            try MessageAICache.writeThrough(accountId: "acc1", folderPath: "INBOX", rfc822MessageId: source.rfc822MessageId,
                                            summaryBlurb: "Your code is [CODE_k3m9q2x7wd].",
                                            values: PrivacyValues([Self.code]), db: db)
        }
        let header = try await db.write { db in
            var header = Self.header()
            try MessageAICache.restoreIfCached(into: &header, accountId: "acc1", folderPath: "INBOX", db: db)
            return header
        }
        #expect(header.summaryBlurb == "Your code is [CODE_k3m9q2x7wd].")
        #expect(header.storedPrivacyValues == PrivacyValues([Self.code]))
    }
}
