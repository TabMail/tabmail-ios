/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

private struct LoopToolFailure: Error {}

/// The privacy filter on the tool loop (agent chat, the reply job, compose edits): what each round sends, what the
/// tools get, and what comes back.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. The request's own texts are filtered once, in the first round, and every later round resends them exactly as
///     sent; prompt aliases and structural values pass as they are, a packed field is filtered in its values.
///  2. Each round's tool outputs are filtered in one call, after the tools ran and before any is appended; a round
///     whose handles do not match what its returned calls recorded, or that reveals a value an earlier text holds bare,
///     makes no transport call.
///  3. A flagged chain's tool call runs with restored arguments, or is refused with its fixed result and not run.
///  4. The answer, its thinking and the stream's status texts come back with their real values; unresolved, the
///     answer is an error and a status text is dropped.
///  5. A resume and a 429 retry resend the filtered request; the chain's context outlives neither its bound nor its
///     session's start-over; a compose edit a tool starts filters on the calling round's context.
@Suite("Privacy filter, tool loop", .serialized, .processGlobalState)
struct PrivacyToolLoopTests {
    static let code = "482193"
    static let codeText = "Your verification code is 482193."
    static let laterCode = "739104"
    static let laterCodeText = "Your verification code is 739104."

    // MARK: - Helpers

    static func stream(_ fields: [String: Any], before: String = "") -> FakeHTTP.CannedResponse {
        let final = String(decoding: try! JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        return .bytes(Data((before + "event: final\ndata: \(final)\n\n").utf8), contentType: "text/event-stream")
    }

    /// A round asking for client tool calls, with the assistant turn the backend keeps in the conversation state.
    static func toolRound(_ calls: [(id: String, name: String, arguments: String)]) -> FakeHTTP.CannedResponse {
        let toolCalls: [[String: Any]] = calls.map { ["id": $0.id, "function": ["name": $0.name, "arguments": $0.arguments]] }
        let assistant: [String: Any] = ["role": "assistant", "content": "", "tool_calls": toolCalls]
        return stream(["tool_calls": toolCalls, "conversation_state": ["harmony_messages": [assistant], "current_round": 1]])
    }

    static func placeholders(in text: String) -> [String] {
        PrivacySingleShotTests.placeholders(in: text)
    }

    static func object(_ body: Data?) throws -> [String: Any] {
        try PrivacySingleShotTests.object(body)
    }

    static func messages(_ body: Data?) throws -> [[String: Any]] {
        try #require(try object(body)["messages"] as? [[String: Any]])
    }

    /// The tool results a request carries, in order.
    static func toolResults(_ body: Data?) throws -> [String] {
        let state = try #require(try object(body)["conversation_state"] as? [String: Any])
        let messages = try #require(state["harmony_messages"] as? [[String: Any]])
        return messages.filter { $0["role"] as? String == "tool" }.compactMap { $0["content"] as? String }
    }

    /// The first placeholder a request body carries anywhere, read on a fake transport's thread ("" when none).
    static func firstPlaceholder(_ data: Data?) -> String {
        placeholders(in: String(decoding: data ?? Data(), as: UTF8.self)).first ?? ""
    }

    static func chatRequest(_ userMessage: String, history: [CompletionsMessage] = [],
                            reminders: String = "") -> CompletionsRequest {
        let system = CompletionsMessage(role: "system", content: "system_prompt_agent", vars: [
            "user_name": .string("Sam"), "user_kb_content": .string(""), "user_reminders_json": .string(reminders),
        ])
        let user = CompletionsMessage(role: "user", content: "chat_converse", vars: [
            "user_message": .string(userMessage), "time_stamp": .string(code),
        ])
        return CompletionsRequest(messages: [system] + history + [user], client_timezone: "UTC", disable_tools: nil)
    }

    /// Whether two request bodies send the same round: the same messages, conversation state and flag (each send
    /// stamps its own time).
    static func sameRound(_ first: Data?, _ second: Data?) throws -> Bool {
        let one = try object(first), two = try object(second)
        return ["messages", "conversation_state", "redacted_placeholders"].allSatisfy { key in
            switch (one[key], two[key]) {
            case (nil, nil): true
            case (let a?, let b?): (a as AnyObject).isEqual(b)
            default: false
            }
        }
    }

    static func string(_ value: JSONValue?) -> String? {
        if case .string(let text) = value { text } else { nil }
    }

    /// The `user_message` the last message of a filtered request carries.
    static func userMessage(_ request: CompletionsRequest) -> String {
        string(request.messages.last?.vars["user_message"]) ?? ""
    }

    static func client(_ http: FakeHTTP.Scenario) -> BackendClient {
        BackendClient(llmSession: http.session, isAIOff: { false }, limits: AIRequestLimits())
    }

    static func sessionLoop(_ session: PrivacySessionContext? = nil) throws -> PrivacyToolLoop {
        try PrivacyToolLoop(.text, scope: .session(try session ?? PrivacySessionContext.bundled()))
    }

    // MARK: - 1. The first round

    @Test("The first round hides a value in every text of the request, keeps prompt aliases and structural values, flags it and fills the answer")
    func firstRoundIsFilteredAndRestored() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            Self.stream(["assistant": "Yes, \(Self.firstPlaceholder(request.body)) still works.",
                         "thinking": "Checked \(Self.firstPlaceholder(request.body))."])
        }
        let reminders = #"[{"content":"Use \#(Self.code) to sign in","dueDate":"\#(Self.code)","type":"task"}]"#
        let history = [CompletionsMessage(role: "assistant", content: "Noted, \(Self.code) is the code.", vars: [:])]
        let response = try await Self.client(http).sendCompletionsWithToolsDirect(
            Self.chatRequest("\(Self.codeText) Is \(Self.code) still valid?", history: history, reminders: reminders),
            privacy: try Self.sessionLoop())

        #expect(response.assistant == "Yes, \(Self.code) still works.")
        #expect(response.thinking == "Checked \(Self.code).")
        let body = try #require(http.recordedCalls().first?.body)
        let sent = try Self.object(body)
        #expect(sent["redacted_placeholders"] as? Bool == true)
        let messages = try Self.messages(body)
        #expect(messages.count == 3)
        guard messages.count == 3 else { return }
        let placeholder = try #require(Self.placeholders(in: messages[2]["user_message"] as? String ?? "").first)
        #expect(messages[0]["content"] as? String == "system_prompt_agent", "a prompt alias is sent as it is")
        #expect(messages[1]["content"] as? String == "Noted, \(placeholder) is the code.", "an earlier answer is text")
        #expect(messages[2]["content"] as? String == "chat_converse")
        #expect(messages[2]["time_stamp"] as? String == Self.code, "a structural value is sent as it is")
        let packed = try #require(messages[0]["user_reminders_json"] as? String)
        let items = try #require(try JSONSerialization.jsonObject(with: Data(packed.utf8)) as? [[String: Any]])
        #expect(items.first?["content"] as? String == "Use \(placeholder) to sign in", "a packed field's value is filtered")
        #expect(items.first?["dueDate"] as? String == Self.code, "a packed field's structural key is not")
    }

    @Test("A reminders field given as a tree goes out serialized: a stored reminder's own id carried as written, its value hidden in a bare repeat, and never sent")
    func remindersTreeCarriesStoredIds() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.stream(["assistant": "Noted."]))
        let token = "[CODE_k3m9q2x7wd]"
        let stored = PrivacyEncodedText(text: "Use \(token) to sign in",
                                        values: PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: Self.code)]))
        let tree: JSONValue = .array([.dictionary([
            "content": .encoded(stored), "subject": .string("About \(Self.code)"), "source": .string("message"),
            "type": .string("reminder"), "uniqueId": .int(7),
        ])])
        var request = Self.chatRequest("What is due?")
        var system = request.messages[0].vars
        system["user_reminders_json"] = tree
        request = CompletionsRequest(messages: [CompletionsMessage(role: "system", content: "system_prompt_agent", vars: system)]
                                         + request.messages.dropFirst(), client_timezone: "UTC", disable_tools: nil)
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(request, privacy: try Self.sessionLoop())

        let body = try #require(http.recordedCalls().first?.body)
        let messages = try Self.messages(body)
        let packed = try #require(messages.first?["user_reminders_json"] as? String, "the field goes out as a string")
        // (`chatRequest` sends the code as its structural `time_stamp`, so the field is checked, not the whole body.)
        #expect(!packed.contains(Self.code), "the value is never sent: \(packed)")
        #expect(packed.range(of: "\"content\"")!.lowerBound < packed.range(of: "\"source\"")!.lowerBound, "keys sorted")
        let items = try #require(try JSONSerialization.jsonObject(with: Data(packed.utf8)) as? [[String: Any]])
        #expect(items.first?["content"] as? String == "Use \(token) to sign in", "the stored id is carried as written")
        let subject = items.first?["subject"] as? String ?? ""
        #expect(subject.hasPrefix("About ") && Self.placeholders(in: subject).count == 1, "a bare repeat of the carried value is hidden: \(subject)")
        #expect(items.first?["uniqueId"] as? Int == 7, "a structural key is sent as it is")
    }

    @Test("A single request with nothing to hide is not flagged, and its answer comes back untouched")
    func unflaggedSingleRequestIsUntouched() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.stream(["assistant": "See [CODE_zz9zzq4r7t]."]))
        let response = try await Self.client(http).sendCompletionsWithToolsDirect(
            Self.chatRequest("See you at lunch."), privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(response.assistant == "See [CODE_zz9zzq4r7t].")
        let sent = try Self.object(http.recordedCalls().first?.body)
        #expect(sent["redacted_placeholders"] == nil)
    }

    @Test("A continuing scope flags its request even with nothing to hide")
    func sessionScopeFlagsEveryRequest() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.stream(["assistant": "Hi."]))
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest("Hello."), privacy: try Self.sessionLoop())
        let sent = try Self.object(http.recordedCalls().first?.body)
        #expect(sent["redacted_placeholders"] as? Bool == true)
    }

    @Test("A job's and a nested edit's requests are flagged with nothing to hide; a single request is flagged once it carries a placeholder, from that round on")
    func flagPerScope() async throws {
        let plain = Self.chatRequest("Hello there")
        let job = try PrivacyToolLoop(.text, scope: .job())
        _ = try job.first(plain)
        #expect(job.flagged, "a job flags every request")
        let outer = try Self.sessionLoop()
        _ = try outer.first(plain)
        let nested = try PrivacyToolLoop(.text, scope: .nested(in: outer.roundScope(outer.recorder())))
        _ = try nested.first(plain)
        #expect(nested.flagged, "a nested edit flags every request")
        let single = try PrivacyToolLoop(.text, scope: .single())
        _ = try single.first(plain)
        #expect(!single.flagged, "control: a single request with nothing to hide is not")

        // A single request whose own text carries a placeholder: flagged, and its answer restored.
        let cuedHTTP = FakeHTTP.Scenario()
        defer { cuedHTTP.close() }
        cuedHTTP.register(path: "/completions/chat", method: "POST") { request in
            Self.stream(["assistant": "Code \(Self.firstPlaceholder(request.body))"])
        }
        let cued = try await Self.client(cuedHTTP).sendCompletionsWithToolsDirect(
            Self.chatRequest(Self.codeText), privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(try Self.object(cuedHTTP.recordedCalls().first?.body)["redacted_placeholders"] as? Bool == true)
        #expect(cued.assistant == "Code \(Self.code)")

        // A single request that gains a placeholder only from a tool: round 1 unflagged, round 2 flagged.
        let tool = await LoopTool { _, _ in Self.laterCodeText }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() == 1 ? Self.toolRound([("call-1", tool.name, "{}")]) : Self.stream(["assistant": "Done."])
        }
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(plain, privacy: try PrivacyToolLoop(.text, scope: .single()))
        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        guard calls.count == 2 else { return }
        #expect(try Self.object(calls[0].body)["redacted_placeholders"] as? Bool != true, "nothing hidden yet")
        #expect(try Self.object(calls[1].body)["redacted_placeholders"] as? Bool == true, "the tool's value is hidden")
    }

    @Test("A packed field that is not JSON makes no transport call; an empty one is sent unchanged")
    func packedFieldThatIsNotJSONIsRefused() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.stream(["assistant": "Hi."]))
        await #expect(throws: PrivacyFilterError.packedField) {
            _ = try await Self.client(http).sendCompletionsWithToolsDirect(
                Self.chatRequest("Hello.", reminders: "not json"), privacy: try Self.sessionLoop())
        }
        #expect(http.recordedCalls().isEmpty)

        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest("Hello."), privacy: try Self.sessionLoop())
        let messages = try Self.messages(http.recordedCalls().first?.body)
        #expect(messages.first?["user_reminders_json"] as? String == "")
    }

    @Test("The prompt aliases are exactly the system prompts and the user turns' two")
    func promptAliasesArePinned() {
        #expect(PrivacyRequestFields.userPromptAliases == ["chat_converse", "compose_edit"])
        #expect(PrivacyRequestFields.isPromptAlias("system_prompt_compose_interactive"))
        #expect(!PrivacyRequestFields.isPromptAlias("Noted, chat_converse."))
    }

    // MARK: - 2. Tool rounds

    @Test("A round's outputs are filtered in one call and appended; the first round's texts are resent as sent; the answer fills a later round's placeholder")
    func roundOutputsAreFilteredInOneCall() async throws {
        let first = await LoopTool { _, _ in Self.laterCodeText }.register()
        let second = await LoopTool { _, _ in "Repeat: \(Self.laterCode)" }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { request in
            if rounds.next() == 1 {
                return Self.toolRound([("call-1", first.name, "{}"), ("call-2", second.name, "{}")])
            }
            return Self.stream(["assistant": "The code is \(Self.firstPlaceholder(request.body))."])
        }
        let response = try await Self.client(http).sendCompletionsWithToolsDirect(
            Self.chatRequest("What is my code?"), privacy: try Self.sessionLoop())

        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        guard calls.count == 2 else { return }
        let firstMessages = try Self.messages(calls[0].body) as NSArray
        #expect(firstMessages.isEqual(to: try Self.messages(calls[1].body)), "the first round's texts are resent exactly as sent")
        let results = try Self.toolResults(calls[1].body)
        #expect(results.count == 2)
        guard results.count == 2 else { return }
        let placeholder = try #require(Self.placeholders(in: results[0]).first)
        #expect(results[0] == "Your verification code is \(placeholder).")
        #expect(results[1] == "Repeat: \(placeholder)", "a value cued in one output is hidden in every output of the round")
        #expect(response.assistant == "The code is \(Self.laterCode).")
    }

    @Test("A value cued only in a later output of the round is hidden in an earlier one too: the round is one filter call")
    func laterCueHidesAnEarlierOutput() async throws {
        let bare = await LoopTool { _, _ in "Repeat: \(Self.laterCode)" }.register()
        let cued = await LoopTool { _, _ in Self.laterCodeText }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() == 1 ? Self.toolRound([("call-1", bare.name, "{}"), ("call-2", cued.name, "{}")])
                : Self.stream(["assistant": "Done."])
        }
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest("What is my code?"), privacy: try Self.sessionLoop())
        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        guard calls.count == 2 else { return }
        let results = try Self.toolResults(calls[1].body)
        #expect(results.count == 2)
        guard results.count == 2 else { return }
        let placeholder = try #require(Self.placeholders(in: results[1]).first)
        #expect(results[0] == "Repeat: \(placeholder)", "the bare repeat before the cue is hidden")
        #expect(results[1] == "Your verification code is \(placeholder).")
    }

    @Test("A tool output's IDs are translated before the round is filtered, and the output's values are hidden")
    func outputsAreTranslatedThenFiltered() async throws {
        let realId = "contact-\(UUID().uuidString)"
        let tool = await LoopTool { _, _ in "contact_id: \(realId)\n\(Self.laterCodeText)" }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() == 1 ? Self.toolRound([("call-1", tool.name, "{}")]) : Self.stream(["assistant": "Done."])
        }
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest("Who is it?"), privacy: try Self.sessionLoop())
        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        guard calls.count == 2 else { return }
        let result = try #require(try Self.toolResults(calls[1].body).first)
        let numeric = await ChatIdTranslator.shared.toNumericId(realId)
        #expect(result.hasPrefix("contact_id: \(numeric)\n"), "the model reads the translated ID: \(result)")
        #expect(!result.contains(realId) && !result.contains(Self.laterCode))
        #expect(!Self.placeholders(in: result).isEmpty)
    }

    @Test("A round revealing a value an earlier text holds bare is not sent")
    func frozenPrefixStopsTheRound() async throws {
        let tool = await LoopTool { _, _ in Self.laterCodeText }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.toolRound([("call-1", tool.name, "{}")]))
        await #expect(throws: PrivacyFilterError.frozenPrefix) {
            _ = try await Self.client(http).sendCompletionsWithToolsDirect(
                Self.chatRequest("Is \(Self.laterCode) right?"), privacy: try Self.sessionLoop())
        }
        #expect(tool.received.count == 1)
        #expect(http.recordedCalls().count == 1, "nothing of the round is sent")
    }

    @Test("A tool's recorded cut is sent filtered in the round; a handle missing from its output stops the round")
    func recordedTextIsFilteredAndHandlesAreChecked() async throws {
        let page = "Header\n\(Self.laterCodeText) Footer"
        let cutting = await LoopTool { _, invocation in
            let recorder = try #require(invocation.privacyRound?.recorder)
            return "Page: " + recorder.cut(page, limit: 1_000, keepingEnd: false)
        }.register()
        let dropping = await LoopTool { _, invocation in
            let recorder = try #require(invocation.privacyRound?.recorder)
            _ = recorder.cut(page, limit: 1_000, keepingEnd: false)
            return "Page: (left out)"
        }.register()

        for (tool, passes) in [(cutting, true), (dropping, false)] {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let rounds = Rounds()
            http.register(path: "/completions/chat", method: "POST") { _ in
                rounds.next() == 1 ? Self.toolRound([("call-1", tool.name, "{}")]) : Self.stream(["assistant": "Done."])
            }
            let sending = { try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest("Read it."), privacy: try Self.sessionLoop()) }
            if passes {
                _ = try await sending()
                let calls = http.recordedCalls()
                #expect(calls.count == 2)
                guard calls.count == 2 else { return }
                let result = try #require(try Self.toolResults(calls[1].body).first)
                let placeholder = try #require(Self.placeholders(in: result).first)
                #expect(result == "Page: Header\nYour verification code is \(placeholder). Footer")
            } else {
                await #expect(throws: PrivacyFilterError.toolRoundHandles) { _ = try await sending() }
                #expect(http.recordedCalls().count == 1, "nothing of the round is sent")
            }
        }
    }

    @Test("A call that fails after recording drops its piece; the round goes on with an earlier call's piece")
    func failedCallDropsItsPiece() async throws {
        let recording = await LoopTool { _, invocation in
            let recorder = try #require(invocation.privacyRound?.recorder)
            return recorder.cut(Self.laterCodeText, limit: 1_000, keepingEnd: false)
        }.register()
        let failing = await LoopTool { _, invocation in
            let recorder = try #require(invocation.privacyRound?.recorder)
            _ = recorder.cut("Other text", limit: 1_000, keepingEnd: false)
            throw LoopToolFailure()
        }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() == 1
                ? Self.toolRound([("call-1", recording.name, "{}"), ("call-2", failing.name, "{}")])
                : Self.stream(["assistant": "Done."])
        }
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest("Read both."), privacy: try Self.sessionLoop())
        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        guard calls.count == 2 else { return }
        let results = try Self.toolResults(calls[1].body)
        #expect(results.count == 2)
        guard results.count == 2 else { return }
        let placeholder = try #require(Self.placeholders(in: results[0]).first)
        #expect(results[0] == "Your verification code is \(placeholder).")
        #expect(results[1].hasPrefix("Error executing \(failing.name)"))
    }

    @Test("Each round's tools get that round's recorder, the loop's context and what the chain sent")
    func roundScopeReachesTheTools() async throws {
        let scopes = Mutex<[PrivacyRoundScope]>([])
        let tool = await LoopTool { _, invocation in
            if let round = invocation.privacyRound { scopes.withLock { $0.append(round) } }
            return "ok"
        }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() <= 2 ? Self.toolRound([("call-1", tool.name, "{}")]) : Self.stream(["assistant": "Done."])
        }
        let session = try PrivacySessionContext.bundled()
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop(session))
        let seen = scopes.withLock { $0 }
        #expect(seen.count == 2)
        guard seen.count == 2 else { return }
        #expect(seen[0].recorder !== seen[1].recorder, "a round never inherits a recorder")
        #expect(seen[0].context === session.context)
        #expect(seen[0].sent.contains { $0.contains("Your verification code is [") }, "the first round's texts as sent")
        #expect(seen[1].sent.contains("ok"), "a later round also carries the earlier rounds' outputs")
    }

    // MARK: - 3. Tool calls

    @Test("A flagged call runs with restored arguments; a link holding a placeholder and an unknown placeholder are refused and not run")
    func toolCallsArePrepared() async throws {
        let tool = await LoopTool { _, _ in "ok" }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        let results = Mutex<[String]>([])
        http.register(path: "/completions/chat", method: "POST") { request in
            guard rounds.next() == 1 else {
                results.withLock { $0 = (try? Self.toolResults(request.body)) ?? [] }
                return Self.stream(["assistant": "Done."])
            }
            let placeholder = Self.firstPlaceholder(request.body)
            return Self.toolRound([
                ("call-1", tool.name, #"{"text":"\#(placeholder)"}"#),
                ("call-2", "web_read", #"{"url":"https://example.com/\#(placeholder)"}"#),
                ("call-3", tool.name, #"{"text":"[CODE_qq9qq]"}"#),
                ("call-4", tool.name, "not json"),
            ])
        }
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop())

        #expect(tool.received.count == 1)
        guard tool.received.count == 1 else { return }
        #expect(Self.string(tool.received[0]["text"]) == Self.code, "the tool gets the real value")
        let rules = try PrivacyToolCall(config: PrivacyExchange.Engine.bundled.get().config)
        let sent = results.withLock { $0 }
        #expect(sent.count == 4)
        guard sent.count == 4 else { return }
        #expect(sent[1] == rules.result(.privateLink))
        #expect(sent[2] == rules.result(.unavailable))
        #expect(sent[3] == rules.result(.undecodable))
    }

    @Test("A flagged call's tool gets the arguments as the model wrote them beside the restored ones; the marketplace query uses them")
    func forwardedArgumentsReachTheTool() async throws {
        // The template search is the tool whose rules forward its arguments in the model's form.
        let registry = ToolRegistry.shared
        await registry.ensureDefaultToolsRegistered()
        let registered = try #require(await registry.tool(named: "template_search"))
        let forwarded = Mutex<[String: JSONValue]?>(nil)
        let tool = await LoopTool(name: "template_search") { _, invocation in
            forwarded.withLock { $0 = invocation.forwardedArguments }
            return "ok"
        }.register()

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        let sent = Mutex("")
        http.register(path: "/completions/chat", method: "POST") { request in
            guard rounds.next() == 1 else { return Self.stream(["assistant": "Done."]) }
            let placeholder = Self.firstPlaceholder(request.body)
            sent.withLock { $0 = placeholder }
            return Self.toolRound([("call-1", tool.name, #"{"query":"\#(placeholder)","sort":"popular"}"#)])
        }
        let failure: (any Error)?
        do {
            _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop())
            failure = nil
        } catch {
            failure = error
        }
        await registry.register(registered)
        if let failure { throw failure }
        let placeholder = sent.withLock { $0 }
        #expect(!placeholder.isEmpty)
        #expect(tool.received.first.flatMap { Self.string($0["query"]) } == Self.code, "the tool runs with the real value")
        let modelForm = try #require(forwarded.withLock { $0 })
        #expect(Self.string(modelForm["query"]) == placeholder, "and is handed the model's form")

        let items = TemplateSearchTool.marketplaceQueryItems(
            arguments: ["query": .string(Self.code), "sort": .string("popular")],
            invocation: ToolInvocation.noninteractive.with(forwardedArguments: modelForm, stored: nil))
        #expect(items.first { $0.name == "search" }?.value == placeholder, "the marketplace gets the model's form")
        #expect(items.first { $0.name == "sort" }?.value == "popular", "a value with nothing hidden passes as written")
        let unfiltered = TemplateSearchTool.marketplaceQueryItems(
            arguments: ["query": .string("thanks")], invocation: .noninteractive)
        #expect(unfiltered.first { $0.name == "search" }?.value == "thanks", "control: an unfiltered call sends its arguments")
    }

    @Test("An unflagged call runs as before; a flagged call's empty argument text is the empty object; forwarded arguments stay as written")
    func preparedCallForms() throws {
        let single = try PrivacyToolLoop(.text, scope: .single())
        guard case .run(let unflagged) = BackendClient.preparedCall("any_tool", arguments: "not json", privacy: single) else {
            Issue.record("an unflagged call runs as before")
            return
        }
        #expect(unflagged.arguments.isEmpty && unflagged.forwarded == nil)

        let loop = try Self.sessionLoop()
        let placeholder = try #require(Self.placeholders(in: Self.userMessage(try loop.first(Self.chatRequest(Self.codeText)))).first)
        guard case .run(let empty) = BackendClient.preparedCall("any_tool", arguments: "  ", privacy: loop) else {
            Issue.record("empty argument text runs as the empty object")
            return
        }
        #expect(empty.arguments.isEmpty && empty.forwarded?.isEmpty == true)

        // The marketplace search forwards its query as the model wrote it; its local match gets the real value.
        guard case .run(let search) = BackendClient.preparedCall(
            "template_search", arguments: #"{"query":"\#(placeholder)"}"#, privacy: loop) else {
            Issue.record("the template search runs")
            return
        }
        #expect(Self.string(search.arguments["query"]) == Self.code)
        #expect(Self.string(search.forwarded?["query"]) == placeholder)
    }

    // MARK: - 4. What comes back

    @Test("An answer holding a placeholder the chain did not carry is an error")
    func unresolvedAnswerThrows() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.stream(["assistant": "Use [CODE_qq9qq]."]))
        await #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop())
        }
    }

    /// The two fullwidth bracket pairs: `［` `］` fold to `[` `]` under NFKC, `【` `】` only under `normalizeUnicode`'s
    /// own replacements.
    static let fullwidthBrackets: [(open: String, close: String)] = [("\u{FF3B}", "\u{FF3D}"), ("\u{3010}", "\u{3011}")]

    @Test("A chat answer echoing a token-shaped literal the user quoted in fullwidth brackets is not failed: the wire holds a TEXT placeholder for it and the turn shows the quote as the normalizer shows it",
          arguments: [0, 1])
    func fullwidthLiteralEchoIsShown(pair: Int) async throws {
        let (open, close) = Self.fullwidthBrackets[pair]
        let literal = "\(open)CODE_a1b2c\(close)"
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            Self.stream(["assistant": "You wrote \(Self.firstPlaceholder(request.body))."])
        }
        let response = try await Self.client(http).sendCompletionsWithToolsDirect(
            Self.chatRequest("Please quote \(literal) back to me."), privacy: try Self.sessionLoop())

        #expect(response.assistant == "You wrote \(literal).")
        #expect(AIService.normalizeUnicode(response.assistant ?? "") == "You wrote [CODE_a1b2c].")
        let body = String(decoding: try #require(http.recordedCalls().first?.body), as: UTF8.self)
        #expect(Self.placeholders(in: body).first?.hasPrefix("[TEXT_") == true)
        #expect(!body.contains("CODE_a1b2c"))
    }

    @Test("A chat answer writing a carried token in fullwidth brackets is an error", arguments: [0, 1])
    func fullwidthCarriedTokenThrows(pair: Int) async throws {
        let (open, close) = Self.fullwidthBrackets[pair]
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let token = Self.firstPlaceholder(request.body)
            return Self.stream(["assistant": "Use \(open)\(token.dropFirst().dropLast())\(close)."])
        }
        await #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop())
        }
    }

    @Test("A status label shows its real value; one holding an unresolved match is dropped")
    func statusLabelsAreRestored() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let placeholder = Self.firstPlaceholder(request.body)
            let started = #"{"call_id":"s1","display_label":"Searching the web: \#(placeholder)","tool_name":"search_web"}"#
            let stray = #"{"call_id":"s2","display_label":"Searching the web: [CODE_qq9qq]","tool_name":"search_web"}"#
            return Self.stream(["assistant": "Done."],
                               before: "event: tool_started\ndata: \(started)\n\nevent: tool_started\ndata: \(stray)\n\n")
        }
        let labels = Mutex<[String?]>([])
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(
            Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop(),
            onSSEEvent: { event in
                if case .toolStarted(let status) = event { labels.withLock { $0.append(status.display_label) } }
            })
        let shown = labels.withLock { $0 }
        #expect(shown == ["Searching the web: \(Self.code)", nil])
    }

    // MARK: - 5. Resume, retry, bound, nesting

    @Test("A resume resends the cut-off round as it was filtered and restores against the chain")
    func resumeResendsTheFilteredRound() async throws {
        let tool = await LoopTool { _, _ in Self.laterCodeText }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { request in
            switch rounds.next() {
            case 1: return Self.toolRound([("call-1", tool.name, "{}")])
            case 2: return .transportError(.networkConnectionLost)
            default:
                let text = String(decoding: request.body ?? Data(), as: UTF8.self)
                return Self.stream(["assistant": Self.placeholders(in: text).joined(separator: " ")])
            }
        }
        let client = Self.client(http)
        var lost: ChatConnectionLostError?
        do {
            _ = try await client.sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop())
        } catch let error as ChatConnectionLostError {
            lost = error
        }
        let cutOff = try #require(lost)
        let response = try await client.sendCompletionsWithToolsDirect(cutOff.resumeRequest, privacy: cutOff.privacy)

        let calls = http.recordedCalls()
        #expect(calls.count == 3)
        guard calls.count == 3 else { return }
        #expect(tool.received.count == 1, "the resume runs no tool again")
        #expect(try Self.sameRound(calls[1].body, calls[2].body), "the resumed round is the cut-off one, filtered once")
        #expect(try Self.object(calls[2].body)["redacted_placeholders"] as? Bool == true)
        let restored = Set((response.assistant ?? "").split(separator: " ").map(String.init))
        #expect(restored == [Self.code, Self.laterCode], "both rounds' placeholders come back with their values")
    }

    @Test("A 429 retry resends the same filtered round")
    func throttleRetryResendsTheSameRound() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() == 1 ? .status(429) : Self.stream(["assistant": "Done."])
        }
        _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop())
        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        guard calls.count == 2 else { return }
        #expect(try Self.sameRound(calls[0].body, calls[1].body))
        #expect(try Self.object(calls[1].body)["redacted_placeholders"] as? Bool == true, "the retried round keeps its flag")
        let userMessage = try Self.messages(calls[1].body).last?["user_message"] as? String ?? ""
        #expect(!userMessage.contains(Self.code) && !Self.placeholders(in: userMessage).isEmpty)
    }

    @Test("A value another turn of the session hid while a request waited stops its 429 retry and its resume", arguments: [false, true])
    func waitingRequestIsCheckedBeforeItIsSentAgain(resume: Bool) async throws {
        let session = try PrivacySessionContext.bundled()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            guard rounds.next() == 1 else { return Self.stream(["assistant": "Done."]) }
            if resume { return .transportError(.networkConnectionLost) }
            // Another turn of the session cues the value this request sends bare, during the backoff.
            _ = try? Self.sessionLoop(session).first(Self.chatRequest(Self.laterCodeText))
            return .status(429)
        }
        let client = Self.client(http)
        let request = Self.chatRequest("Is \(Self.laterCode) right?")
        if resume {
            var lost: ChatConnectionLostError?
            do { _ = try await client.sendCompletionsWithToolsDirect(request, privacy: try Self.sessionLoop(session)) }
            catch let error as ChatConnectionLostError { lost = error }
            let cutOff = try #require(lost)
            _ = try Self.sessionLoop(session).first(Self.chatRequest(Self.laterCodeText))
            await #expect(throws: PrivacyFilterError.frozenPrefix) {
                _ = try await client.sendCompletionsWithToolsDirect(cutOff.resumeRequest, privacy: cutOff.privacy)
            }
        } else {
            await #expect(throws: PrivacyFilterError.frozenPrefix) {
                _ = try await client.sendCompletionsWithToolsDirect(request, privacy: try Self.sessionLoop(session))
            }
        }
        #expect(http.recordedCalls().count == 1, "the bare value is not sent again")
    }

    @Test("A later round past the bound sends nothing and gives the session a fresh context; a first round past it is filtered again on one")
    func boundRenewsTheSessionContext() async throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 8, maximumBytes: 1_048_576)
        let session = try PrivacySessionContext(engine: try PrivacyExchange.Engine(config: config))
        let many = (0..<10).map { PrivacyRequestFilterTests.code(String(310_000 + $0 * 7)) }.joined(separator: " ")
        let tool = await LoopTool { _, _ in many }.register()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { _ in
            rounds.next() == 1 ? Self.toolRound([("call-1", tool.name, "{}")]) : Self.stream(["assistant": "Done."])
        }
        let before = session.context
        await #expect(throws: PrivacyFilterError.contextBound) {
            _ = try await Self.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(Self.codeText), privacy: try Self.sessionLoop(session))
        }
        #expect(http.recordedCalls().count == 1, "nothing of the round is sent")
        #expect(session.context !== before, "the session's next turn starts fresh")

        // A turn whose first round would pass the bound on the session's context is filtered once more on a fresh one.
        let filled = session.context
        let six = (0..<6).map { PrivacyRequestFilterTests.code(String(520_000 + $0 * 7)) }.joined(separator: " ")
        _ = try Self.sessionLoop(session).first(Self.chatRequest(six))
        #expect(session.context === filled, "six values fit")
        let nextSix = (0..<6).map { PrivacyRequestFilterTests.code(String(640_000 + $0 * 7)) }.joined(separator: " ")
        let sent = try Self.sessionLoop(session).first(Self.chatRequest(nextSix))
        #expect(session.context !== filled)
        #expect(!Self.userMessage(sent).contains("640000"))
    }

    @Test("A compose edit a tool starts filters on the calling round's context, and the outer chain's texts are its sent-before")
    func nestedEditUsesTheRoundContext() throws {
        let outer = try Self.sessionLoop()
        let outerSent = try outer.first(Self.chatRequest(Self.codeText))
        let placeholder = try #require(Self.placeholders(in: Self.userMessage(outerSent)).first)
        let round = outer.roundScope(outer.recorder())

        let nested = try PrivacyToolLoop(.text, scope: .nested(in: round))
        #expect(nested.scope.context === round.context)
        #expect(nested.scope.outer == round.sent)
        #expect(nested.scope.session == nil, "a nested edit never replaces the session's context")
        let edit = CompletionsRequest(messages: [CompletionsMessage(role: "system", content: "system_prompt_compose_interactive",
                                                                     vars: ["current_body": .string("Send \(Self.code) to Pat.")])],
                                      client_timezone: "UTC", disable_tools: false)
        let nestedSent = try nested.first(edit)
        let body = try #require(Self.string(nestedSent.messages.first?.vars["current_body"]))
        #expect(body == "Send \(placeholder) to Pat.", "the outer turn's value keeps its placeholder")
        #expect(try PrivacyLoopScope.nested(in: nil).outer.isEmpty, "outside a round the edit has its own context")
    }

    /// A compose pill's second edit resends the first edit's restored JSON answer in its history (`editTurn`).
    @Test("A compose edit's history resends the earlier answer's link and a value holding a quote and a backslash hidden")
    func editHistoryKeepsRestoredValuesHidden() async throws {
        let token = "Zq81Lm55x", link = "https://example.com/verify?token=Zq81Lm55x"
        let password = #"Qv8"Tn3\w2"#
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let body = (try? Self.messages(request.body).first?["current_body"] as? String) ?? ""
            return Self.stream(["assistant": ComposeEditJSON.make(response: "Done.", subject: "", body: "Sure. " + body)])
        }
        let service = AIService(backendClient: Self.client(http), peerProbe: { _ in nil })
        let context = ComposeEditContext(
            recipients: ["pat@example.com"], toRecipients: ["pat@example.com"], ccRecipients: [], bccRecipients: [],
            toDisplayNames: [:], ccDisplayNames: [:], bccDisplayNames: [:],
            senderName: "Me", senderEmail: "me@example.com", mode: "edit_new",
            compositionPrompt: "", kbText: "", relatedDate: "", relatedSubject: "",
            relatedFrom: "", relatedTo: "", relatedCc: "", bodyText: "")
        try await AITestSetting.with(aiOff: false) {
            let scope = PrivacyLoopScope.session(try PrivacySessionContext.bundled())
            let firstBody = "Open \(link) to sign in. Password: \(password) please"
            let first = try await service.performInlineEdit(
                currentSubject: "", currentBody: firstBody, context: context, instruction: "Make it friendlier",
                chatHistory: [], privacy: scope)
            #expect(first.body?.contains(link) == true && first.body?.contains(password) == true, "the answer shows the real values")
            #expect(first.raw.contains(#"Qv8\"Tn3\\w2"#), "control: the history carries the value JSON-escaped")

            let history = [DynamicIslandChat.editTurn(instruction: "Make it friendlier", subject: "", body: firstBody,
                                                      atRequest: (nil, nil), assistantResponse: first.raw)]
            _ = try await service.performInlineEdit(
                currentSubject: "", currentBody: first.body ?? "", context: context, instruction: "Shorter",
                chatHistory: history, privacy: scope)
            let calls = http.recordedCalls()
            #expect(calls.count == 2)
            guard calls.count == 2 else { return }
            let second = try #require(try Self.messages(calls[1].body).first)
            let sentHistory = try #require(second["edit_conversation_history"] as? String)
            #expect(sentHistory.contains("Make it friendlier"), "control: the history is sent")
            #expect(!sentHistory.contains(token), "the link is hidden in the resent answer: \(sentHistory)")
            #expect(!sentHistory.contains("verify"), "the whole link is hidden, not only its token: \(sentHistory)")
            #expect(!sentHistory.contains("Tn3"), "the password is hidden in its escaped form too: \(sentHistory)")
            #expect(Self.placeholders(in: sentHistory).count >= 4)
            let body = try #require(second["current_body"] as? String)
            #expect(!body.contains(token) && !body.contains("Tn3"))
        }
    }

    @Test("The session drops its context when it starts over, and makes one on first use")
    @MainActor
    func sessionContextLifecycle() throws {
        let session = ChatPillState.Session()
        #expect(session.privacy == nil)
        let scope = try session.privacyScope()
        let held = try #require(session.privacy)
        #expect(scope.context === held.context)
        #expect(try session.privacyScope().context === held.context, "every turn of the session shares it")
        let island = try String(contentsOfFile: Self.sourcePath("TabMail/Views/Inbox/DynamicIslandChatButton.swift"), encoding: .utf8)
        #expect(island.components(separatedBy: "session.privacy = nil").count - 1 == 3, "expiry, a new session in place, a fork")
    }

    @Test("Chat and the compose pill show their own error for a filter stop, with neither Retry nor a resume")
    func chatShowsItsOwnErrorForAFilterStop() throws {
        let island = try String(contentsOfFile: Self.sourcePath("TabMail/Views/Inbox/DynamicIslandChatButton.swift"), encoding: .utf8)
        let branches = island.components(separatedBy: "} else if error is PrivacyFilterError {").dropFirst()
        #expect(branches.count == 3)
        for branch in branches {
            let body = branch.components(separatedBy: "} else").first ?? ""
            #expect(body.contains("Self.privacyStoppedMessage"))
            #expect(!body.contains("lastFailedSend") && !body.contains("pendingResume"))
        }
        // In both agent turns (send and resume), the filter's branch comes before the connection-lost resume.
        let lostBranches = island.components(separatedBy: "} else if let resumable = error as? ChatConnectionLostError {")
        #expect(lostBranches.count == 3)
        for before in lostBranches.dropLast() {
            let lastCatch = before.components(separatedBy: "} catch {").last ?? ""
            #expect(lastCatch.contains("} else if error is PrivacyFilterError {"), "checked before the connection-lost resume")
        }
        // The compose pill edits on the session's context.
        #expect(island.contains("privacy: try session.privacyScope(),"))
    }

    // MARK: - 6. Each caller's reader, the earlier answers, the escaped forms, the marketplace call

    static let quotedPassword = #"Qv8"Tn3\w2"#
    static let escapedPassword = #"Qv8\"Tn3\\w2"#

    @Test("An earlier answer is filtered whatever it starts with; a system prompt alias is sent as it is")
    func earlierAnswerIsNeverAnAlias() throws {
        let answer = CompletionsMessage(role: "assistant", content: "system_prompt_note \(Self.codeText)", vars: [:])
        let sent = try Self.sessionLoop().first(Self.chatRequest("Thanks", history: [answer]))
        #expect(sent.messages.count == 3)
        guard sent.messages.count == 3 else { return }
        #expect(sent.messages[0].content == "system_prompt_agent", "control: the system prompt alias is sent as it is")
        let resent = sent.messages[1].content
        #expect(resent.hasPrefix("system_prompt_note ") && !resent.contains(Self.code), "the earlier answer is filtered: \(resent)")
        #expect(!Self.placeholders(in: resent).isEmpty)
    }

    @Test("A value a later round cues stops the round when an earlier text holds it JSON-escaped; with no such copy the round goes")
    func escapedCopyInAnEarlierTextStopsTheRound() throws {
        let loop = try Self.sessionLoop()
        _ = try loop.first(Self.chatRequest(#"Earlier: {"note":"see "# + Self.escapedPassword + #" later"}"#))
        #expect(throws: PrivacyFilterError.frozenPrefix) {
            _ = try loop.round(outputs: ["Password: \(Self.quotedPassword)"], recorder: loop.recorder())
        }
        let control = try Self.sessionLoop()
        _ = try control.first(Self.chatRequest("Earlier: nothing"))
        let outputs = try control.round(outputs: ["Password: \(Self.quotedPassword)"], recorder: control.recorder())
        #expect(outputs.count == 1 && outputs.first?.contains("Tn3") == false, "control: the round goes, the value hidden")
    }

    @Test("Compose text reads its answer as JSON: a value holding a quote and a backslash comes back exactly; only a request that hides one is flagged")
    func composeTextRestoresThroughItsReader() async throws {
        try await AITestSetting.with(aiOff: false) {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/completions/chat", method: "POST") { request in
                let words = (try? Self.messages(request.body).first?["user_text"] as? String) ?? ""
                let placeholder = Self.placeholders(in: words).first ?? "none"
                return Self.stream(["assistant": ComposeTextJSON.make(
                    subject: "Re: Test", body: "Use \(placeholder)", textMessage: "Use it", changeCommand: "")])
            }
            let service = AIService(backendClient: Self.client(http), peerProbe: { _ in nil })
            let context = ComposeTextRequestTests.followupContext()
            let hidden = try #require(await service.performComposeText(
                .followup, userText: "Password: \(Self.quotedPassword) please", subject: "Re: Test", context: context))
            #expect(hidden.body == "Use \(Self.quotedPassword)", "the exact value: \(hidden.body)")
            let plain = try await service.performComposeText(.followup, userText: "See you soon", subject: "Re: Test", context: context)
            #expect(plain?.body == "Use none")
            let calls = http.recordedCalls()
            #expect(calls.count == 2)
            guard calls.count == 2 else { return }
            #expect(try Self.object(calls[0].body)["redacted_placeholders"] as? Bool == true)
            #expect(try Self.object(calls[1].body)["redacted_placeholders"] as? Bool != true, "a single request with nothing hidden is not flagged")
        }
    }

    @Test("The template search builds its marketplace query from the call's forwarded arguments and matches local templates on the restored query")
    func templateSearchCallSite() throws {
        let source = try String(contentsOfFile: Self.sourcePath("TabMail/Services/AI/Tools/TemplateSearchTool.swift"), encoding: .utf8)
        let execute = try #require(source.components(
            separatedBy: "func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {").last)
        #expect(execute.contains("let params = Self.marketplaceQueryItems(arguments: arguments, invocation: invocation)"))
        #expect(execute.contains(#"let query = TemplateToolHelpers.stringArg(arguments, "query")"#), "the local match reads the restored query")
        #expect(!execute.contains("URLQueryItem("), "no marketplace parameter is built elsewhere")
    }

    static func sourcePath(_ relative: String) -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(relative).path
    }
}
