/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// Each writer of AI text stores the answer as answered: every hidden value stays its token, and the row keeps
/// the entries for them. What is shown now, and what a writer compares with what was shown, is the decoded form.
@Suite("Stored AI answers: each writer stores the stored form with its entries", .serialized)
struct StoredAnswerWritersTests {
    typealias Caller = PrivacySingleShotCallerTests
    typealias Shot = PrivacySingleShotTests

    static let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")
    static let link = PrivacyValue(kind: "LINK", id: "w9e3t46p1z", value: "https://example.com/s/Hq72Lm?t=4kT9")

    static func header(_ id: String = "100") -> MessageHeader {
        var header = MessageHeader(messageId: id, subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
                                   to: "recipient@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX",
                                   accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<\(id)@example.com>"
        return header
    }

    // MARK: - Answers

    @Test("A reply answer comes back twice: shown with the password restored, stored with its token and the entry that decodes it")
    @MainActor
    func replyAnswerHasBothForms() async throws {
        let http = Caller.echoing { p in ["assistant": #"{"body": "Use \#(p) to sign in.", "text_message": "Use \#(p)"}"#] }
        defer { http.close() }
        let service = Caller.service(http)
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        let answered = try await service.processReply(
            messageId: "100", rfc822MessageId: nil, accountEmail: "recipient@example.com", subject: "Sign in",
            from: "Sender", fromAddress: "sender@example.com", to: "recipient@example.com", cc: "", date: Date(),
            bodyText: Caller.passwordText, htmlContent: nil, userName: "Recipient", kbText: "", compositionPrompt: "",
            askPeer: false)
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

    @Test("A chat answer to a request that hid nothing is stored and shown as it came, with an empty entry list")
    func plainChatAnswerTurn() async throws {
        let response = ChatResponse(text: "Nothing hidden.", thinking: nil)
        let (turn, shown) = await DynamicIslandChat.answerTurn(response, replyText: response.text, sessionId: "s1")
        #expect(turn.content == "Nothing hidden.")
        #expect(turn.privacyValues == "[]", "nil would drop the answer from every later request")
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

    /// An answer with `values` as its stored entries.
    private static func answer(_ values: String?, thinking: String? = nil, type: String = "normal") -> ChatTurn {
        ChatTurn(
            id: "a", timestamp: 2, role: "assistant", content: "Your code is 482913.", userMessage: nil,
            type: type, chars: 20, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: thinking, privacyValues: values)
    }

    private static let question = ChatTurn(
        id: "q", timestamp: 1, role: "user", content: "chat_converse", userMessage: "What was my code?",
        type: "normal", chars: 17, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
        emailContextJSON: nil, thinkingContent: nil)

    @Test("An answer stored before entries were kept is not resent, nor its reasoning; the user's words are")
    func answerWithoutEntriesIsNotResent() async {
        let messages = await ChatStore.shared.turnsToMessages([Self.question, Self.answer(nil, thinking: "The code is 482913")])
        #expect(messages.map(\.role) == ["user"])
        #expect(ThreadChatReader.chatMessages(for: [Self.answer(nil)]).map(\.content) == ["Your code is 482913."],
                "the chat still shows it")
    }

    @Test("An answer stored with an empty entry list is resent, with its reasoning")
    func answerWithEmptyEntriesIsResent() async throws {
        let messages = await ChatStore.shared.turnsToMessages([Self.question, Self.answer("[]", thinking: "I looked it up")])
        #expect(messages.map(\.role) == ["user", "assistant"])
        let sent = try #require(messages.last)
        #expect(sent.content == "Your code is 482913.")
        guard case .encoded(let reasoning) = sent.vars["thinking"] else { Issue.record("the reasoning is not sent as a stored text"); return }
        #expect(reasoning.text == "I looked it up")
        #expect(reasoning.values == .empty)
        #expect(sent.contentValues == .empty)
    }

    @Test("The KB refine leaves out an answer stored before entries were kept, also after its snapshot was queued; one with an empty list goes")
    func refineLeavesOutAnswersWithoutEntries() throws {
        for (values, isSent) in [(nil, false), ("[]", true)] as [(String?, Bool)] {
            let turns = [Self.question, Self.answer(values)]
            let row = try PendingAIRefinement.make(
                KBRefineSnapshot(sessionId: "s1", enqueuedAt: 0, turns: turns.map(KBRefineSnapshot.Turn.from)), now: 0)
            for (form, input) in [("live", turns), ("queued", try row.decodeKBRefine().toChatTurns())] {
                let text = KBRefinementService.buildChatHistory(from: input).text
                #expect(text.contains("[USER]: What was my code?"), "\(form)")
                #expect(text.contains("482913") == isSent, "\(form), entries \(values ?? "nil")")
            }
        }
    }

    @Test("A turn moved to another session keeps whether it has an entry list")
    func movedTurnKeepsTheEntryList() {
        let turn = Self.answer("[]").inSession("s2")
        #expect(turn.privacyValues == "[]")
        #expect(Self.answer(nil).inSession("s2").privacyValues == nil)
    }

    /// Every place in the app that builds a chat turn, read from the source: an answer stored without
    /// `ChatTurn.storedValues` would be nil when nothing was hidden, and would vanish from every later request.
    @Test("Every writer of an assistant turn stores its entry list, and every copy of a turn passes it on")
    func everyAnswerWriterStoresItsEntryList() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TabMail")
        let walk = try #require(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        let call = try NSRegularExpression(pattern: #"(?<![A-Za-z.])Chat(?:History)?Turn\("#)
        var writers: [String] = [], copies: [String] = []
        for case let url as URL in walk where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            for match in call.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                guard let open = Range(match.range, in: source) else { continue }
                var depth = 1
                let arguments = source[open.upperBound...].prefix { character in
                    if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
                    return depth > 0
                }
                if arguments.contains(#"role: "user""#) { continue }
                if arguments.contains(#"role: "assistant""#) {
                    let found = arguments.range(of: "privacyValues: ChatTurn.storedValues(")
                    writers.append(found.map { String(arguments[$0.upperBound...].prefix { $0 != "\n" }) } ?? "none: \(arguments)")
                } else {
                    let found = arguments.range(of: "privacyValues: ")
                    copies.append(found.map { String(arguments[$0.upperBound...].prefix { $0 != "\n" }) } ?? "none: \(arguments)")
                }
            }
        }
        // The chat's answer, the inline edit's answer and the focus test scene, each with its own answer's entries; the
        // session move, the history copy and the queued refine, each with its turn's. A new one is added here once it is
        // checked.
        #expect(writers.sorted() == [".empty)", "result.stored?.values ?? .empty)", "values)"])
        #expect(copies.sorted() == ["privacyValues", "turn.privacyValues", "turn.values"])
    }

    @Test("After the chat's filter context renews, an earlier answer's value hidden only on a cue stays hidden in what the chat resends",
          .processGlobalState)
    func renewedContextKeepsAnAnswersCuedValueHidden() async throws {
        typealias Loop = PrivacyToolLoopTests
        let session = try PrivacySessionContext.bundled()
        // Turn 1: only a tool's output cues the code; the answer repeats it bare, as its placeholder. The tool output
        // is not part of the chat's history, so a later turn sees the code only in the answer.
        let tool = await LoopTool { _, _ in Loop.codeText }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { request in
            rounds.next() == 1 ? Loop.toolRound([("call-1", tool.name, "{}")])
                : Loop.stream(["assistant": "It is \(Loop.firstPlaceholder(request.body))."])
        }
        let answered = try await Loop.client(http).sendCompletionsWithToolsDirect(
            Loop.chatRequest("What is my sign-in number?"), privacy: try Loop.sessionLoop(session))
        #expect(answered.assistant == "It is \(Loop.code).", "control: the answer shows the real value")
        let stored = try #require(AIService.storedChatAnswer(answered), "control: the answer comes back in its stored form")
        #expect(!stored.text.contains(Loop.code), "control: the stored answer holds the placeholder")
        let (turn, _) = await DynamicIslandChat.answerTurn(
            ChatResponse(text: answered.assistant ?? "", thinking: nil, stored: stored),
            replyText: answered.assistant ?? "", sessionId: "s1")
        let user = ChatTurn(
            id: "t1", timestamp: 1, role: "user", content: "chat_converse", userMessage: "What is my sign-in number?",
            type: "normal", chars: 26, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil)
        let plain = CompletionsMessage(role: "assistant", content: "It is \(Loop.code).", vars: [:])

        /// The earlier answer as the next turn's request sends it.
        func resent(_ answer: CompletionsMessage) throws -> String {
            let userMessage = CompletionsMessage(role: "user", content: "chat_converse",
                                                 vars: ["user_message": .string("What is my sign-in number?")])
            let sent = try Loop.sessionLoop(session).first(Loop.chatRequest("Thanks", history: [userMessage, answer]))
            guard sent.messages.count == 4 else { Issue.record("expected 4 messages, got \(sent.messages.count)"); return "" }
            return sent.messages[2].content
        }
        // Before the renewal the context knows the code, so even a bare copy of the answer goes hidden.
        #expect(!(try resent(plain)).contains(Loop.code), "control: the session's context hides a bare repeat")

        try session.renew()
        // After it, a bare copy carries the code with no cue: the gap a restored plain answer leaves.
        #expect((try resent(plain)).contains(Loop.code), "control: a fresh context does not hide a bare repeat")
        // What the chat sends is the stored answer with its entries, so the code stays hidden.
        let history = await ChatStore.shared.turnsToMessages([user, turn])
        guard history.count == 2 else { Issue.record("expected 2 history messages, got \(history.count)"); return }
        #expect(history[1].contentValues != nil, "control: the answer is resent with its entries")
        let sent = try resent(history[1])
        #expect(!sent.contains(Loop.code), "the earlier answer's code stays hidden after the renewal: \(sent)")
        let token = try #require(Loop.placeholders(in: stored.text).first, "control: the stored answer holds a token")
        #expect(sent.contains(token), "it goes as the token it was stored with: \(sent)")
    }

    /// A code hidden only because a tool's output cued it, and a card number hidden wherever it stands. The tool output
    /// is not part of the chat's history, so a later request sees the value only in the reasoning.
    @Test("A chat opened again sends an earlier answer's reasoning whole, with the value it names hidden",
          .processGlobalState, arguments: [
            (PrivacyToolLoopTests.codeText, PrivacyToolLoopTests.code),
            ("Card number: 4111 1111 1111 1111, expires soon.", "4111 1111 1111 1111"),
          ])
    func resentReasoningKeepsItsValueHidden(toolOutput: String, value: String) async throws {
        typealias Loop = PrivacyToolLoopTests
        let tool = await LoopTool { _, _ in toolOutput }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { request in
            let p = Loop.firstPlaceholder(request.body)
            return rounds.next() == 1 ? Loop.toolRound([("call-1", tool.name, "{}")])
                : Loop.stream(["assistant": "I checked it.", "thinking": "First \(p) came up. Then I compared \(p) again."])
        }
        let answered = try await Loop.client(http).sendCompletionsWithToolsDirect(
            Loop.chatRequest("Read my last email"), privacy: try Loop.sessionLoop())
        #expect(answered.thinking == "First \(value) came up. Then I compared \(value) again.", "control: the model named the value")

        let (turn, shown) = await DynamicIslandChat.answerTurn(
            AIService.chatResponse(answered, text: "I checked it."), replyText: "I checked it.", sessionId: "s1")
        #expect(shown == "I checked it.")
        let stored = try #require(turn.thinkingContent)
        #expect(!stored.contains(value), "stored with its token: \(stored)")
        #expect(PrivacyStoredText.decode(stored, values: PrivacyValues(json: turn.privacyValues)) == answered.thinking)

        // The chat opened again: a new session context, which never saw the email.
        let history = await ChatStore.shared.turnsToMessages([turn])
        let sent = try Loop.sessionLoop().first(Loop.chatRequest("Thanks", history: history))
        guard sent.messages.count == 3 else { Issue.record("expected 3 messages, got \(sent.messages.count)"); return }
        let reasoning = try #require(Loop.string(sent.messages[1].vars["thinking"]))
        #expect(reasoning == stored, "all of it goes, each value as the token it was stored with")
        #expect(!String(decoding: try JSONEncoder().encode(sent.messages[1]), as: UTF8.self).contains(value))
    }

    enum ChatCall: String, CaseIterable, Sendable {
        case send, resume
    }

    /// The two calls the chat makes, through to the answer they return: neither hands on the reasoning's real values.
    @Test("A sent and a resumed chat message both return the reasoning in its stored form",
          .processGlobalState, arguments: ChatCall.allCases)
    func chatCallsReturnTheReasoningInItsStoredForm(call: ChatCall) async throws {
        typealias Loop = PrivacyToolLoopTests
        #expect(await MainActor.run { !DemoModeStore.shared.isActive })
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let typed = (try? Loop.messages(request.body))?.last?["user_message"] as? String ?? ""
            return Loop.stream(["assistant": "Done.", "thinking": "It says \(Loop.placeholders(in: typed).first ?? "")."])
        }
        let service = AIService(backendClient: Loop.client(http))
        let answered = try await AITestSetting.with(aiOff: false) { () async throws -> ChatResponse? in
            switch call {
            case .send:
                return try await service.sendChatMessage(
                    userText: Loop.codeText, history: [], privacy: .session(try PrivacySessionContext.bundled()))
            case .resume:
                return try await service.resumeChatMessage(
                    request: Loop.chatRequest(Loop.codeText), privacy: try Loop.sessionLoop())
            }
        }
        let reasoning = try #require(answered?.thinking)
        #expect(!reasoning.text.contains(Loop.code), "the token, not the value: \(reasoning.text)")
        #expect(PrivacyStoredText.decode(reasoning.text, values: reasoning.values) == "It says \(Loop.code).")
    }

    @Test("Reasoning that cannot be shown is stored and sent back whole", .processGlobalState)
    func unresolvedReasoningIsKept() async throws {
        typealias Loop = PrivacyToolLoopTests
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            Loop.stream(["assistant": "Done.", "thinking": "Not \(Loop.firstPlaceholder(request.body)) but [CODE_zz9zzq4r7t]."])
        }
        let answered = try await Loop.client(http).sendCompletionsWithToolsDirect(
            Loop.chatRequest(Loop.codeText), privacy: try Loop.sessionLoop())
        #expect(answered.thinking == nil, "control: a token this chain never sent leaves nothing to show")
        let (turn, _) = await DynamicIslandChat.answerTurn(
            AIService.chatResponse(answered, text: "Done."), replyText: "Done.", sessionId: "s1")
        let stored = try #require(turn.thinkingContent)
        #expect(stored.hasPrefix("Not [CODE_") && stored.hasSuffix(" but [CODE_zz9zzq4r7t]."))
        #expect(PrivacyValues(json: turn.privacyValues).entries.map(\.value) == [Loop.code])
        let history = await ChatStore.shared.turnsToMessages([turn])
        let sent = try Loop.sessionLoop().first(Loop.chatRequest("Thanks", history: history))
        guard sent.messages.count == 3 else { Issue.record("expected 3 messages, got \(sent.messages.count)"); return }
        let reasoning = try #require(Loop.string(sent.messages[1].vars["thinking"]))
        #expect(reasoning.hasPrefix("Not [CODE_") && reasoning.contains(" but ") && !reasoning.contains(Loop.code))
    }

    @Test("Reasoning from a request that hid nothing is stored as it came; an answer with none stores none")
    func plainReasoningIsStoredAsItCame() async {
        let plain = CompletionsResponse(assistant: "Hi", token_usage: nil, error: nil, thinking: "A greeting.")
        let (turn, _) = await DynamicIslandChat.answerTurn(AIService.chatResponse(plain, text: "Hi"), replyText: "Hi", sessionId: "s1")
        #expect(turn.thinkingContent == "A greeting.")
        #expect(turn.privacyValues == "[]")
        let none = CompletionsResponse(assistant: "Hi", token_usage: nil, error: nil)
        let (bare, _) = await DynamicIslandChat.answerTurn(AIService.chatResponse(none, text: "Hi"), replyText: "Hi", sessionId: "s1")
        #expect(bare.thinkingContent == nil)
    }

    @Test("A turn holding both an answer's and its reasoning's tokens keeps one list with the entries of both")
    func turnKeepsTheEntriesOfBothTexts() async {
        let response = ChatResponse(
            text: "Your code is 482913.",
            thinking: PrivacyEncodedText(text: "From [LINK_w9e3t46p1z].", values: PrivacyValues([Self.link])),
            stored: PrivacyEncodedText(text: "Your code is [CODE_k3m9q2x7wd].", values: PrivacyValues([Self.code])))
        let (turn, shown) = await DynamicIslandChat.answerTurn(response, replyText: response.text, sessionId: "s1")
        #expect(shown == "Your code is 482913.")
        #expect(turn.thinkingContent == "From [LINK_w9e3t46p1z].")
        #expect(PrivacyValues(json: turn.privacyValues) == PrivacyValues([Self.code, Self.link]))
    }

    @Test("Reasoning stored with its real values, before it was kept encoded, is still sent, filtered as new text")
    func olderReasoningIsSentFiltered() async throws {
        typealias Loop = PrivacyToolLoopTests
        let history = await ChatStore.shared.turnsToMessages([Self.answer("[]", thinking: "It says: \(Loop.codeText) Good.")])
        let sent = try Loop.sessionLoop().first(Loop.chatRequest("Thanks", history: history))
        guard sent.messages.count == 3 else { Issue.record("expected 3 messages, got \(sent.messages.count)"); return }
        let reasoning = try #require(Loop.string(sent.messages[1].vars["thinking"]))
        #expect(reasoning.hasPrefix("It says: Your verification code is [CODE_") && reasoning.hasSuffix(" Good."))
    }

    @Test("A chat reloaded from storage shows each answer decoded with its own entries, as it showed live; a user turn as typed")
    func reloadedChatShowsAnswersDecoded() {
        let answer = ChatTurn(
            id: "t2", timestamp: 2, role: "assistant", content: "Your code is [CODE_k3m9q2x7wd].", userMessage: nil,
            type: "normal", chars: 30, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil, privacyValues: PrivacyValues([Self.code]).json)
        // An answer whose display form was rendered (an inline edit's answer, an email link) decodes the same.
        let rendered = ChatTurn(
            id: "t3", timestamp: 3, role: "assistant", content: "Open [LINK_w9e3t46p1z] now.", userMessage: nil,
            type: "normal", chars: 30, renderedContent: "Open [LINK_w9e3t46p1z] today.", sessionId: "s1",
            remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: PrivacyValues([Self.link]).json)
        let user = ChatTurn(
            id: "t1", timestamp: 1, role: "user", content: "chat_converse", userMessage: "What was [CODE_k3m9q2x7wd]?",
            type: "normal", chars: 17, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil)
        let messages = ThreadChatReader.chatMessages(for: [user, answer, rendered])
        guard messages.count == 3 else { Issue.record("expected 3 messages, got \(messages.count)"); return }
        #expect(messages[0].content == "What was [CODE_k3m9q2x7wd]?", "a user's words are shown as typed")
        #expect(messages[1].content == "Your code is 482913.")
        #expect(messages[2].content == "Open \(Self.link.value) today.")
    }

    @Test("The inbox row's chat-view line shows the summary's text message decoded with the row's entries")
    func rowPreviewShowsTheTextMessageDecoded() {
        var header = Self.header()
        header.snippet = "Sign in to continue"
        header.summaryTextMessage = "Use [CODE_k3m9q2x7wd] to sign in"
        header.privacyValues = PrivacyValues([Self.code]).json
        let row = MessageSnapshot(from: header)
        #expect(row.preview(chatViewActive: true) == "Use 482913 to sign in")
        #expect(row.preview(chatViewActive: false) == "Sign in to continue", "control: the classic line is the snippet")
    }

    @Test("The KB refine's chat history vouches only for each answer's own ids; the user's words are fresh")
    func refineHistoryVouchesOnlyForAnswers() throws {
        let user = ChatTurn(
            id: "t1", timestamp: 1, role: "user", content: "chat_converse", userMessage: "My code is 482913",
            type: "normal", chars: 17, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil)
        let answer = ChatTurn(
            id: "t2", timestamp: 2, role: "assistant", content: "Noted [CODE_k3m9q2x7wd].", userMessage: nil,
            type: "normal", chars: 30, renderedContent: nil, sessionId: "s1", remindersSnapshot: nil,
            emailContextJSON: nil, thinkingContent: nil, privacyValues: PrivacyValues([Self.code]).json)
        guard case .encoded(let history) = KBRefinementService.buildChatHistory(from: [user, answer]) else {
            Issue.record("an answer with entries makes an encoded history"); return
        }
        let userPart = "[USER]: My code is 482913\n\n"
        #expect(history.text == userPart + "[AGENT]: Noted [CODE_k3m9q2x7wd].")
        let start = userPart.utf16.count
        #expect(history.regions == [PrivacyEncodedText.Region(range: start..<history.text.utf16.count, values: PrivacyValues([Self.code]))])
        // With no answer holding entries, the whole history is fresh.
        guard case .fresh = KBRefinementService.buildChatHistory(from: [user]) else { Issue.record("a user turn alone is fresh"); return }
    }

    @Test("An inline edit's history vouches only for each answer's own ids; the draft and the user's words are fresh, the text unchanged")
    func editHistoryVouchesOnlyForAnswers() throws {
        let first = InlineEditTurn(userRequest: "Add 482913", bodyAtRequest: "Hi", subjectAtRequest: "Re",
                                   assistantResponse: "Use [CODE_k3m9q2x7wd].", assistantValues: PrivacyValues([Self.code]))
        let second = InlineEditTurn(userRequest: "Shorter", bodyAtRequest: "Hi there", subjectAtRequest: "Re",
                                    assistantResponse: "Done.", assistantValues: .empty)
        guard case .encoded(let history) = AIService.editConversationHistory([first, second]) else {
            Issue.record("an answer with entries makes an encoded history"); return
        }
        // The text the history always sent, line for line.
        var lines: [String] = []
        for (idx, turn) in [first, second].enumerated() {
            lines += ["--- Edit Turn \(idx + 1) ---", "Draft at time of request:", "Subject: \(turn.subjectAtRequest)",
                      "Body:\n\(turn.bodyAtRequest)", "", "User request: \(turn.userRequest)", "",
                      "Assistant response:\n\(turn.assistantResponse)", ""]
        }
        #expect(history.text == lines.joined(separator: "\n"))
        let answer = (history.text as NSString).range(of: "Use [CODE_k3m9q2x7wd].")
        #expect(history.regions == [PrivacyEncodedText.Region(range: answer.location..<(answer.location + answer.length), values: PrivacyValues([Self.code]))])
        guard case .string("") = AIService.editConversationHistory([]) else { Issue.record("no turns sends an empty history"); return }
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
        // The header's account and folder rows (its foreign keys).
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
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
            let reply = ReplyResult(body: "Open [LINK_w9e3t46p1z example.com].", textMessage: nil)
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
