/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The privacy filter on the single requests (summary, action vote, knowledge base refine, rule updates), app and
/// notification extension: what leaves the device, what the flag says, and what comes back.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A request leaves with every non-structural string variable filtered, all in one call (a value cued in one
///     variable is hidden in every other); structural variables are sent as they are.
///  2. The request is flagged only when it carries a placeholder; an unflagged request's answer is untouched.
///  3. A flagged answer comes back with its real values, read as its caller reads it (JSON decoded first, so a value
///     holding `"` or `\` keeps its exact characters); an unresolved one is an error, never an empty answer.
///  4. Each notification-extension vote is its own request with its own context.
///  5. The queue does not retry an email whose answer the filter refused: one model call per process.
@Suite("Privacy filter, single requests", .serialized, .processGlobalState)
struct PrivacySingleShotTests {
    static let codeText = "Your verification code is 482193."
    static let code = "482193"

    /// A completions answer whose final event carries `fields`.
    static func finalEvent(_ fields: [String: Any]) -> FakeHTTP.CannedResponse {
        let final = String(decoding: try! JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        return .bytes(Data("event: final\ndata: \(final)\n\n".utf8), contentType: "text/event-stream")
    }

    /// The placeholders written into `text`, in order.
    static func placeholders(in text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"\[[A-Z]+_[a-z0-9]+(?: [^\]]+)?\]"#)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    /// A request body as JSON.
    static func object(_ body: Data?) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: try #require(body)) as? [String: Any])
    }

    static func firstMessage(_ body: Data?) throws -> [String: Any] {
        try #require((try object(body)["messages"] as? [[String: Any]])?.first)
    }

    static func request(_ vars: [String: JSONValue]) -> CompletionsRequest {
        CompletionsRequest(messages: [CompletionsMessage(role: "system", content: "system_prompt_summary", vars: vars)],
                           client_timezone: nil, disable_tools: true)
    }

    /// A backend that answers each request with `answer(placeholder)`, `placeholder` the first one the request's
    /// `body` carries (or "" when none).
    static func echoing(_ answer: @escaping @Sendable (String) -> [String: Any]) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { request in
            let message = try? firstMessage(request.body)
            let placeholder = (message?["body"] as? String).flatMap { placeholders(in: $0).first } ?? ""
            return finalEvent(answer(placeholder))
        }
        return http
    }

    // MARK: - 1. What leaves

    @Test("The structural variables are exactly the request's structure")
    func structuralSetIsPinned() {
        #expect(PrivacyRequestFields.structural == [
            "role", "content", "mode", "email_date", "email_day_of_week", "is_noreply_address", "has_unsubscribe_link",
            "recipient_status", "time_stamp", "current_time", "related_date",
        ])
        #expect(PrivacyRequestFields.flagKey == "redacted_placeholders")
    }

    @Test("The app's request hides a cued value in every string variable, keeps structural ones, flags it, and fills the answer")
    func appRequestIsFilteredAndRestored() async throws {
        let http = Self.echoing { ["assistant": "Use \($0) to sign in."] }
        defer { http.close() }
        let client = BackendClient(llmSession: http.session, isAIOff: { false })
        let response = try await client.sendCompletions(Self.request([
            "body": .string(Self.codeText),
            "subject": .string("Code \(Self.code)"),
            "email_date": .string(Self.code),
            "max_bullets": .int(200),
        ]), privacy: try PrivacyExchange.fresh(.text))

        #expect(response.assistant == "Use \(Self.code) to sign in.")
        let body = try #require(http.recordedCalls().first?.body)
        let message = try Self.firstMessage(body)
        let sentBody = try #require(message["body"] as? String)
        let sentSubject = try #require(message["subject"] as? String)
        #expect(!sentBody.contains(Self.code) && !sentSubject.contains(Self.code))
        let placeholder = try #require(Self.placeholders(in: sentBody).first)
        #expect(sentSubject == "Code \(placeholder)", "the bare repeat in another variable is the same placeholder")
        #expect(message["email_date"] as? String == Self.code, "a structural variable is sent as it is")
        #expect(message["max_bullets"] as? Int == 200)
        #expect(try Self.object(body)["redacted_placeholders"] as? Bool == true)
    }

    @Test("A request with nothing to hide is not flagged, and its answer comes back untouched")
    func unflaggedRequestIsUntouched() async throws {
        let http = Self.echoing { _ in ["assistant": "See [CODE_zz9zz] and [Link 1]."] }
        defer { http.close() }
        let client = BackendClient(llmSession: http.session, isAIOff: { false })
        let response = try await client.sendCompletions(
            Self.request(["body": .string("See you at lunch.")]), privacy: try PrivacyExchange.fresh(.text))
        #expect(response.assistant == "See [CODE_zz9zz] and [Link 1].")
        #expect(try Self.object(http.recordedCalls().first?.body)["redacted_placeholders"] == nil)
    }

    // MARK: - 3. What comes back

    @Test("A flagged answer holding a placeholder the request did not carry is an error, not an empty answer")
    func unresolvedAnswerIsAnError() async throws {
        let http = Self.echoing { ["assistant": "Use \($0) or [CODE_zz9zz]."] }
        defer { http.close() }
        let client = BackendClient(llmSession: http.session, isAIOff: { false })
        await #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try await client.sendCompletions(
                Self.request(["body": .string(Self.codeText)]), privacy: try PrivacyExchange.fresh(.text))
        }
    }

    @Test("The refined knowledge base is restored and unresolved is an error; side fields are restored or dropped")
    func sideFieldsAreRestoredOrDropped() async throws {
        let http = Self.echoing { placeholder in
            ["assistant": "", "refined_kb": "- Door code \(placeholder)", "thinking": "About [CODE_zz9zz].",
             "error": "Saw \(placeholder)", "error_detail": "[CODE_zz9zz]"]
        }
        defer { http.close() }
        let client = BackendClient(llmSession: http.session, isAIOff: { false })
        let response = try await client.sendCompletions(
            Self.request(["body": .string(Self.codeText)]), privacy: try PrivacyExchange.fresh(.text))
        #expect(response.refined_kb == "- Door code \(Self.code)")
        #expect(response.error == "Saw \(Self.code)")
        #expect(response.thinking == nil && response.error_detail == nil, "an unresolved side field is dropped")

        let bad = Self.echoing { _ in ["assistant": "", "refined_kb": "- Door code [CODE_zz9zz]"] }
        defer { bad.close() }
        await #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try await BackendClient(llmSession: bad.session, isAIOff: { false }).sendCompletions(
                Self.request(["body": .string(Self.codeText)]), privacy: try PrivacyExchange.fresh(.text))
        }
    }

    @Test("The app summary reads its answer as JSON first: the real value comes back in every field")
    func appSummaryIsRestoredThroughItsReader() async throws {
        let http = Self.echoing { placeholder in
            let summary: [String: Any] = ["summary": "Code \(placeholder).", "todos": ["Enter \(placeholder)"],
                                          "reminder": NSNull(), "text_message": "Your code is \(placeholder)"]
            return ["assistant": String(decoding: try! JSONSerialization.data(withJSONObject: summary), as: UTF8.self)]
        }
        defer { http.close() }
        let service = AIService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
        let result = try await AITestSetting.with(aiOff: false) {
            try await service.generateSummary(subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
                                              date: Date(), bodyText: Self.codeText, htmlContent: nil, userName: "Recipient", kbText: "")
        }
        #expect(result.blurb == "Code \(Self.code).")
        #expect(result.todos == "• Enter \(Self.code)")
        #expect(result.textMessage == "Your code is \(Self.code)")
    }

    /// An exchange whose context holds `original` behind `placeholder`, as the filter would leave it.
    static func exchange(_ reader: PrivacyExchange.Reader, original: String, placeholder: PrivacyPlaceholder) throws
        -> (PrivacyExchange, PrivacyExchange.Sent) {
        let exchange = try PrivacyExchange.fresh(reader)
        try exchange.context.transaction { map in
            map.byOriginal[Array(original.utf16)] = placeholder
            map.tags.insert(placeholder.tag)
        }
        return (exchange, PrivacyExchange.Sent(carried: try PrivacyRestore.Carried([placeholder], context: exchange.context)))
    }

    static let password = PrivacyPlaceholder(kind: "PASSWORD", tag: "h318h", site: nil)

    @Test("Every JSON reader decodes a password holding a quote or a backslash to its exact value",
          arguments: [#"Qv8"rTn3Lw2"#, #"Qv8\rTn3Lw2"#, #"Qv8\"Tn3\\w2"#])
    func jsonReadersKeepExactValues(original: String) throws {
        let (summary, sent) = try Self.exchange(.json { AIResponseParser.jsonObject($0) }, original: original, placeholder: Self.password)
        let summaryAnswer = #"{"summary": "Password [PASSWORD_h318h].", "todos": [], "reminder": null, "text_message": "[PASSWORD_h318h]"}"#
        let parsed = AIResponseParser.parseSummaryResponse(try #require(try summary.restore(answer: summaryAnswer, sent: sent)))
        #expect(parsed.blurb == "Password \(original).")
        #expect(parsed.textMessage == original)

        let (patch, patchSent) = try Self.exchange(.json { AIService.patchJSONObject($0) }, original: original, placeholder: Self.password)
        let patchAnswer = "```json\n{\"patch\": \"ADD\\nUse [PASSWORD_h318h]\", \"reason\": \"merged\"}\n```"
        let restored = try #require(try patch.restore(answer: patchAnswer, sent: patchSent))
        #expect(AIService.parsePatchResponse(restored) == "ADD\nUse \(original)")
        #expect(AIService.parseCompactResponse(restored)?.patch == "ADD\nUse \(original)")
        #expect(AIService.parseCompactResponse(restored)?.reason == "merged")
    }

    @Test("A JSON answer its own reader cannot decode reaches the caller as no answer, never in model form")
    func undecodableJSONIsNoAnswer() throws {
        let (exchange, sent) = try Self.exchange(.json { AIResponseParser.jsonObject($0) }, original: "Qv8rTn3Lw2", placeholder: Self.password)
        #expect(try exchange.restore(answer: "Password [PASSWORD_h318h]", sent: sent) == nil)
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try exchange.restore(answer: #"{"summary": "[PASSWORD_zz9zz]"}"#, sent: sent)
        }
        #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try exchange.restore(answer: #"{"[PASSWORD_h318h]": "x"}"#, sent: sent)
        }
    }

    // MARK: - 4. The notification extension

    /// Runs `body` against an extension transport that records each request and answers with `answer(placeholder)`.
    static func withExtensionBackend<T: Sendable>(
        _ answer: @escaping @Sendable (String) -> String,
        _ body: () async throws -> T
    ) async rethrows -> (result: T, requests: [Data]) {
        let seen = Mutex<[Data]>([])
        let transport: BackendNSEClient.Transport = { request in
            let data = request.httpBody ?? Data()
            seen.withLock { $0.append(data) }
            let message = try? firstMessage(data)
            let placeholder = (message?["body"] as? String).flatMap { placeholders(in: $0).first } ?? ""
            let final = String(decoding: try JSONSerialization.data(withJSONObject: ["assistant": answer(placeholder)]), as: UTF8.self)
            return (Data("event: final\ndata: \(final)\n\n".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = try await BackendNSEClient.$transport.withValue(transport) {
            try await BackendNSEClient.$isAIOff.withValue({ false }) { try await body() }
        }
        return (result, seen.withLock { $0 })
    }

    @Test("Each extension vote is its own filtered, flagged request; a value cued only in the body is hidden in todo and summary")
    func extensionVotesAreFilteredEachWithItsOwnContext() async throws {
        let (vote, requests) = await Self.withExtensionBackend({ _ in #"{"action": "archive"}"# }) {
            await BackendNSEClient.sendActionVote(
                promptAlias: "system_prompt_action",
                variables: BackendNSEClient.Vars(["body": Self.codeText, "todo": "Enter \(Self.code)", "summary": "Code \(Self.code)",
                                                  "has_unsubscribe_link": false]),
                authToken: "synthetic-token", voteCount: 3)
        }
        #expect(vote == "archive")
        #expect(requests.count == 3)
        var tags: Set<String> = []
        for data in requests {
            let message = try Self.firstMessage(data)
            for key in ["body", "todo", "summary"] {
                #expect((message[key] as? String)?.contains(Self.code) == false, "\(key) holds the value")
            }
            tags.formUnion(Self.placeholders(in: message["body"] as? String ?? ""))
            #expect(try Self.object(data)["redacted_placeholders"] as? Bool == true)
        }
        #expect(tags.count > 1, "each vote draws its own placeholder from its own context")
    }

    @Test("The extension summary is restored through its reader; an unresolved one throws, distinct from a failed call")
    func extensionSummaryIsRestoredOrRefused() async throws {
        let vars = BackendNSEClient.Vars(["body": Self.codeText, "email_date": "Mon"])
        let reader = PrivacyExchange.Reader.json { AIResponseParser.jsonObject($0) }
        let (answer, requests) = try await Self.withExtensionBackend({ #"{"summary": "Code \#($0).", "todos": [], "reminder": null, "text_message": "x"}"# }) {
            try await BackendNSEClient.sendCompletions(
                promptAlias: "system_prompt_summary", variables: vars, authToken: "synthetic-token", privacy: try PrivacyExchange.fresh(reader))
        }
        #expect(NSEResponseParser.parseSummary(try #require(answer?.assistant)).blurb == "Code \(Self.code).")
        #expect(try Self.firstMessage(requests.first)["email_date"] as? String == "Mon")

        await #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try await Self.withExtensionBackend({ _ in #"{"summary": "Code [CODE_zz9zz]."}"# }) {
                try await BackendNSEClient.sendCompletions(
                    promptAlias: "system_prompt_summary", variables: vars, authToken: "synthetic-token", privacy: try PrivacyExchange.fresh(reader))
            }
        }
    }

    // MARK: - 5. The queue

    @Test("An email whose summary answer the filter refuses costs one model call per process; AI re-enable asks once more")
    func refusedSummaryIsAskedOncePerProcess() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        _ = try FolderEpochTestFixture.makeAccount(id: "privacy", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "privacy", path: "Archive", role: .archive, pool: pool)
        var email = MessageHeader(
            messageId: "privacy", subject: "Sign in", from: "Sender", fromAddress: "sender@example.com",
            to: "other@example.com", date: Date(), snippet: "", folderId: "privacy:Archive",
            accountId: "privacy", folderPath: "Archive", isInInbox: false)
        email.rfc822MessageId = "<privacy@example.com>"
        email.headerComplete = true
        email.bodyComplete = true
        try await pool.write { [email] in try email.insert($0) }
        let keys = [ContentKey(rawValue: email.id)]
        try await ChatSummaryExecutionTests.index(email, body: Self.codeText)
        defer { Task { try? await SearchIndex.shared.removeMessages(contentKeys: keys) } }

        // Every answer holds a placeholder the request did not carry.
        let http = Self.echoing { _ in ["assistant": #"{"summary": "Code [CODE_zz9zz].", "todos": [], "reminder": null, "text_message": "x"}"#] }
        defer { http.close() }
        try await AITestSetting.with(aiOff: false) {
            let service = AIService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            func askAndDrain() async {
                await queue.enqueueChatSummaries([email])
                for job in await queue.takePendingIntoFlightForTesting() {
                    await queue.executeWholeJobForTesting(job, aiService: service)
                    await queue.finishInFlightWithNotificationsOffForTesting(job)
                }
            }
            for _ in 0..<3 { await askAndDrain() }
            let written = try await pool.read { try MessageHeader.fetchOne($0, key: email.id) }
            #expect(written?.summaryBlurb == nil, "nothing is written")
            #expect(http.recordedCalls().count == 1, "one model call in this process: \(http.recordedCalls().count)")

            await queue.aiReenabled(chatViewActive: true)
            for _ in 0..<3 { await askAndDrain() }
            #expect(http.recordedCalls().count == 2, "one more call after AI re-enable: \(http.recordedCalls().count)")
        }
    }
}
