/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// One kind the filter writes, with a text it detects and the exact value it hides there.
struct RoundTripKind: Sendable, CustomTestStringConvertible {
    let kind: String
    let text: String
    let original: String
    /// Which shape of the kind the row is, when the kind has several.
    var shape: String?

    var testDescription: String { shape.map { "\(kind) (\($0))" } ?? kind }
    /// The value as a one-line field shows it: a summary's blurb and each to-do turn a line break into a space after
    /// the value is restored (a private key's lines).
    var oneLine: String { original.replacingOccurrences(of: "\n", with: " ") }
    /// The rows whose value fits on one line, for a store that keeps one rule per line.
    static let singleLine = all.filter { !$0.original.contains("\n") }

    /// Every kind a detector or the literal rule writes. A new kind is one more row here.
    static let all: [RoundTripKind] = [
        RoundTripKind(kind: "CODE", text: "Your verification code is 482193.", original: "482193"),
        RoundTripKind(kind: "LINK", text: "Sign in: https://login.example.com/magic?token=7f3a9c2e11. Thanks",
                      original: "https://login.example.com/magic?token=7f3a9c2e11"),
        // A quote and a backslash: a JSON answer read as plain text would break or change it.
        RoundTripKind(kind: "PASSWORD", text: #"Password: Xk7"mQ2\p"#, original: #"Xk7"mQ2\p"#),
        RoundTripKind(kind: "CARD", text: "Card 4111 1111 1111 1111 was charged.", original: "4111 1111 1111 1111"),
        // Text already shaped like a placeholder travels as its own placeholder and comes back as written.
        RoundTripKind(kind: "TEXT", text: "Quoted: [TEXT_a1b2c] here", original: "[TEXT_a1b2c]"),
        // Credentials found by their shape with no label, and a recovery code after its cue. Key-shaped
        // strings are built from pieces so no scanner reads a whole one in this file.
        RoundTripKind(kind: "PASSWORD", text: "Use " + Self.prefixedKey + " in your app.", original: Self.prefixedKey, shape: "prefixed key"),
        RoundTripKind(kind: "PASSWORD", text: "Authorization: Bearer " + Self.bearer, original: Self.bearer, shape: "bearer token"),
        RoundTripKind(kind: "PASSWORD", text: "Session " + Self.webToken + " for you.", original: Self.webToken, shape: "JSON web token"),
        RoundTripKind(kind: "PASSWORD", text: "Your key:\n" + Self.privateKey + "\nKeep it safe.", original: Self.privateKey, shape: "private key"),
        RoundTripKind(kind: "PASSWORD", text: "DATABASE_URL=postgres://app:Xk7mQ2pL9r@db.example.com/app", original: "Xk7mQ2pL9r", shape: "connection string"),
        RoundTripKind(kind: "CODE", text: "Your recovery codes:\n1f3a2-7b9cd\nae41b-90c3f", original: "1f3a2-7b9cd", shape: "recovery code"),
        // A random-looking value with no cue, and one holding `+`, `/` and `=`, which JSON may escape.
        RoundTripKind(kind: "ID", text: "Customer cus_NffrFeUfNV2Hib was charged.", original: "cus_NffrFeUfNV2Hib", shape: "prefixed id"),
        RoundTripKind(kind: "ID", text: "Key a1b2c3d4+e5f6g7h8/i9j0k1l2== here.", original: "a1b2c3d4+e5f6g7h8/i9j0k1l2==", shape: "base64"),
    ]

    static let prefixedKey = "sk" + "-" + "proj" + "Xk7mQ2pL9rTz4Wb8Nc3VaB6d"
    static let bearer = "Xk7mQ2pL9rTz4Wb8" + "Nc3VaB6dEf1Gh5Jk"
    static let webToken = "eyJ" + "hbGciOiJIUzI1NiJ9." + "eyJ" + "zdWIiOiIxMjM0NTY3ODkwIn0." + "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
    static let privateKey = ["-----BEGIN " + "PRIVATE KEY-----", "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC" + "BKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj",
                             "MZx3Xk7mQ2pL9rTz4Wb8Nc3VaB6dEf1Gh5Jk", "-----END " + "PRIVATE KEY-----"].joined(separator: "\n")

    /// Whether any request body holds the value, as written or JSON-escaped once or twice (a packed field).
    func leaks(in bodies: [Data?]) -> Bool {
        let once = Self.escaped(original), twice = Self.escaped(once)
        return bodies.contains { body in
            let raw = String(decoding: body ?? Data(), as: UTF8.self).replacingOccurrences(of: #"\/"#, with: "/")
            return raw.contains(original) || raw.contains(once) || raw.contains(twice)
        }
    }

    /// Checks the requests left with the value hidden behind a placeholder of this kind, flagged.
    func expectHidden(_ bodies: [Data?], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!bodies.isEmpty, "control: a request went out", sourceLocation: sourceLocation)
        #expect(!leaks(in: bodies), "the \(kind) value left in the clear", sourceLocation: sourceLocation)
        let first = String(decoding: bodies.first.flatMap { $0 } ?? Data(), as: UTF8.self)
        #expect(first.contains("[\(kind)_"), "the request carries a \(kind) placeholder", sourceLocation: sourceLocation)
        #expect(first.contains(#""redacted_placeholders":true"#), "the request is flagged", sourceLocation: sourceLocation)
    }

    private static func escaped(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])
        return String(String(decoding: data, as: UTF8.self).dropFirst(2).dropLast(2))
    }
}

/// The privacy filter both ways, for every kind it writes: the value is hidden in every byte sent to the AI, and the
/// placeholder the model writes back is the exact original wherever the app reads it.
///
/// THE SYSTEM PROPERTIES pinned here, each for every kind in `RoundTripKind.all`:
///  1. A single request's answer, refined knowledge base and error line come back with the exact value.
///  2. The notification extension's summary comes back with the exact value through its JSON reader.
///  3. A chat answer, its thinking, and every text the stream shows (status label, tool result, tool error, error
///     line) come back with the exact value.
///  4. Each tool that gets restored arguments runs with the exact value (search terms, draft and reply text, events,
///     reminders, knowledge base); a device-URL tool holding any placeholder is refused and not run.
///  5. A card-shaped memory timestamp the model copies reaches memory_read as the exact digits.
@Suite("Privacy filter round trip, every kind", .serialized, .processGlobalState)
struct PrivacyRoundTripTests {
    typealias Shot = PrivacySingleShotTests
    typealias Loop = PrivacyToolLoopTests

    static func bodies(_ http: FakeHTTP.Scenario) -> [Data?] { http.recordedCalls().map(\.body) }

    /// A chat request whose structural time stamp is no kind's value, so the leak check reads only filtered text.
    static func chatRequest(_ userMessage: String) -> CompletionsRequest {
        let system = CompletionsMessage(role: "system", content: "system_prompt_agent", vars: [
            "user_name": .string("Sam"), "user_kb_content": .string(""), "user_reminders_json": .string(""),
        ])
        let user = CompletionsMessage(role: "user", content: "chat_converse", vars: [
            "user_message": .string(userMessage), "time_stamp": .string(ISO8601DateFormatter().string(from: Date())),
        ])
        return CompletionsRequest(messages: [system, user], client_timezone: "UTC", disable_tools: nil)
    }

    @Test("A single request hides the value and fills it back exactly in the answer, the refined knowledge base and the error line",
          arguments: RoundTripKind.all)
    func singleRequest(kind: RoundTripKind) async throws {
        let http = Shot.echoing { p in ["assistant": "Got \(p).", "refined_kb": "- Note \(p)", "error": "Saw \(p)"] }
        defer { http.close() }
        let response = try await BackendClient(llmSession: http.session, isAIOff: { false }).sendCompletions(
            Shot.request(["body": .string(kind.text)]), privacy: try PrivacyExchange.fresh(.text))
        kind.expectHidden(Self.bodies(http))
        #expect(response.assistant == "Got \(kind.original).")
        #expect(response.refined_kb == "- Note \(kind.original)")
        #expect(response.error == "Saw \(kind.original)")
    }

    @Test("The extension's summary hides the value and reads it back exactly through its JSON reader", arguments: RoundTripKind.all)
    func extensionSummary(kind: RoundTripKind) async throws {
        let (answer, requests) = try await Shot.withExtensionBackend({
            #"{"summary": "About \#($0).", "todos": ["Use \#($0)"], "reminder": null, "text_message": "\#($0)"}"#
        }) {
            try await BackendNSEClient.sendCompletions(
                promptAlias: "system_prompt_summary", variables: BackendNSEClient.Vars(["body": kind.text]),
                authToken: "synthetic-token", privacy: try PrivacyExchange.fresh(.json { AIResponseParser.jsonObject($0) }))
        }
        kind.expectHidden(requests)
        let summary = NSEResponseParser.parseSummary(try #require(answer?.assistant))
        #expect(summary.blurb == "About \(kind.oneLine).")
    }

    @Test("A chat answer, its thinking and every text the stream shows come back with the exact value", arguments: RoundTripKind.all)
    func chatAnswerAndStream(kind: RoundTripKind) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let p = Loop.firstPlaceholder(request.body)
            func event(_ name: String, _ fields: [String: Any]) -> String {
                let data = String(decoding: try! JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
                return "event: \(name)\ndata: \(data)\n\n"
            }
            let before = event("tool_started", ["call_id": "s1", "tool_name": "search_web", "display_label": "Looking up \(p)"])
                + event("tool_completed", ["call_id": "s1", "tool_name": "search_web", "success": true, "result": "Found \(p)"])
                + event("tool_failed", ["call_id": "s2", "tool_name": "search_web", "success": false, "error": "No page for \(p)"])
                + "event: error\ndata: Saw \(p)\n\n"
            return Loop.stream(["assistant": "Yes, \(p).", "thinking": "Checked \(p)."], before: before)
        }
        let shown = Mutex<[String]>([])
        let response = try await Loop.client(http).sendCompletionsWithToolsDirect(
            Self.chatRequest(kind.text), privacy: try Loop.sessionLoop(),
            onSSEEvent: { event in
                let text: String? = switch event {
                case .toolStarted(let status): status.display_label
                case .toolCompleted(let status): status.result
                case .toolFailed(let status): status.error
                case .error(let line): line
                default: nil
                }
                if let text { shown.withLock { $0.append(text) } }
            })
        kind.expectHidden(Self.bodies(http))
        #expect(response.assistant == "Yes, \(kind.original).")
        #expect(response.thinking == "Checked \(kind.original).")
        #expect(shown.withLock { $0 } == [
            "Looking up \(kind.original)", "Found \(kind.original)", "No page for \(kind.original)", "Saw \(kind.original)",
        ])
    }

    /// The tools that get restored arguments, each with an argument it reads.
    static let restoredTools: [(name: String, key: String)] = [
        ("email_search", "query"), ("memory_search", "query"), ("email_compose", "body"), ("email_reply", "body"),
        ("email_forward", "body"), ("calendar_event_create", "title"), ("reminder_add", "text"), ("kb_add", "statement"),
    ]

    /// Runs `body` with a recording stand-in registered under each of `names` (answering its `outputs` entry, or a
    /// plain success), then puts the production tools back.
    static func withStandIns<T>(_ names: [String], outputs: [String: String] = [:],
                                _ body: ([String: LoopTool]) async throws -> T) async throws -> T {
        let registry = ToolRegistry.shared
        await registry.ensureDefaultToolsRegistered()
        var saved: [any AgentTool] = []
        for name in names { saved.append(try #require(await registry.tool(named: name), "control: \(name) is registered")) }
        var standIns: [String: LoopTool] = [:]
        for name in names {
            let output = outputs[name] ?? #"{"ok": true}"#
            standIns[name] = await LoopTool(name: name) { _, _ in output }.register()
        }
        let result: Result<T, any Error>
        do { result = .success(try await body(standIns)) } catch { result = .failure(error) }
        for tool in saved { await registry.register(tool) }
        return try result.get()
    }

    @Test("Each tool that gets restored arguments runs with the exact value; a device-URL tool holding the placeholder is refused and not run",
          arguments: RoundTripKind.all)
    func toolArguments(kind: RoundTripKind) async throws {
        let names = Self.restoredTools.map(\.name) + ["web_read"]
        try await Self.withStandIns(names) { tools in
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let rounds = Rounds()
            let results = Mutex<[String]>([])
            http.register(path: "/completions/chat", method: "POST") { request in
                guard rounds.next() == 1 else {
                    results.withLock { $0 = (try? Loop.toolResults(request.body)) ?? [] }
                    return Loop.stream(["assistant": "Done."])
                }
                let p = Loop.firstPlaceholder(request.body)
                func arguments(_ object: [String: String]) -> String {
                    String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                }
                var calls = Self.restoredTools.enumerated().map { index, tool in
                    (id: "call-\(index)", name: tool.name, arguments: arguments([tool.key: "About \(p) here"]))
                }
                calls.append((id: "url-1", name: "web_read", arguments: arguments(["url": "https://example.com/p?q=\(p)"])))
                calls.append((id: "url-2", name: "web_read", arguments: arguments(["url": p])))
                return Loop.toolRound(calls)
            }
            _ = try await Loop.client(http).sendCompletionsWithToolsDirect(Self.chatRequest(kind.text), privacy: try Loop.sessionLoop())
            kind.expectHidden(Self.bodies(http))
            for tool in Self.restoredTools {
                let received = tools[tool.name]?.received ?? []
                #expect(received.count == 1, "\(tool.name) ran once")
                #expect(received.first.flatMap { Loop.string($0[tool.key]) } == "About \(kind.original) here",
                        "\(tool.name) runs with the exact value")
            }
            #expect(tools["web_read"]?.received.isEmpty == true, "a link holding a placeholder is never fetched")
            let refusal = try PrivacyToolCall(config: PrivacyExchange.Engine.bundled.get().config).result(.privateLink)
            let sent = results.withLock { $0 }
            #expect(sent.count == Self.restoredTools.count + 2)
            #expect(Array(sent.suffix(2)) == [refusal, refusal])
        }
    }

    @Test("A card-shaped memory timestamp the model copies from a search result reaches memory_read as the exact digits")
    func memoryReadTimestamp() async throws {
        // A 13-digit epoch-millisecond time passing the Luhn check is hidden as a card.
        var dateMs = Int64(Date().timeIntervalSince1970 * 1000) - 3 * 86_400_000
        while !Self.passesLuhn(String(dateMs)) { dateMs += 1 }
        let digits = String(dateMs)
        let found = String(decoding: try JSONSerialization.data(withJSONObject: ["results": "1. [timestamp: \(digits)] kinkajou plan"]),
                           as: UTF8.self)
        try await Self.withStandIns(["memory_search", "memory_read"], outputs: ["memory_search": found]) { tools in
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let rounds = Rounds()
            let written = Mutex("")
            http.register(path: "/completions/chat", method: "POST") { request in
                switch rounds.next() {
                case 1:
                    return Loop.toolRound([("call-1", "memory_search", #"{"query":"kinkajou"}"#)])
                case 2:
                    let output = (try? Loop.toolResults(request.body))?.first ?? ""
                    let p = Loop.placeholders(in: output).first { $0.hasPrefix("[CARD_") } ?? ""
                    written.withLock { $0 = p }
                    return Loop.toolRound([("call-2", "memory_read", #"{"timestamp":"\#(p)","tolerance_minutes":1}"#)])
                default:
                    return Loop.stream(["assistant": "Done."])
                }
            }
            _ = try await Loop.client(http).sendCompletionsWithToolsDirect(Loop.chatRequest("What was the kinkajou plan?"),
                                                                        privacy: try Loop.sessionLoop())
            #expect(!written.withLock { $0 }.isEmpty, "control: the search result's timestamp was hidden as a card")
            #expect(!Self.bodies(http).contains { String(decoding: $0 ?? Data(), as: UTF8.self).contains(digits) },
                    "the timestamp left in the clear")
            let read = tools["memory_read"]?.received ?? []
            #expect(read.count == 1)
            #expect(read.first.flatMap { Loop.string($0["timestamp"]) } == digits, "memory_read gets the exact digits")
        }
    }

    static func passesLuhn(_ digits: String) -> Bool {
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let digit = Int(String(item.element))! * (item.offset % 2 == 1 ? 2 : 1)
            return total + (digit > 9 ? digit - 9 : digit)
        }
        return sum % 10 == 0
    }
}

/// The same round trip through the app's own callers: what they store and what the chat shows.
///
/// THE SYSTEM PROPERTIES pinned here, each for every kind in `RoundTripKind.all`:
///  1. The summary stores the exact value in its blurb, todos and text message.
///  2. The rule compaction stores the value as its id with its entry, and the rule reads as the exact value.
///  3. The reply job stores the exact value in the cached reply.
///  4. The chat pill shows the exact value in the answer.
@MainActor
@Suite("Privacy filter round trip through the callers, every kind", .serialized, .processGlobalState)
struct PrivacyRoundTripCallerTests {
    typealias Caller = PrivacySingleShotCallerTests
    typealias Loop = PrivacyToolLoopTests

    private func withAIOn<T>(_ body: () async throws -> T) async rethrows -> T {
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        return try await body()
    }

    @Test("The summary stores the value as its id with its entry, and its blurb, todos and text message read as the exact value", arguments: RoundTripKind.all)
    func summary(kind: RoundTripKind) async throws {
        let http = Caller.echoing { p in
            ["assistant": #"{"summary": "About \#(p).", "todos": ["Use \#(p)"], "reminder": null, "text_message": "\#(p)"}"#]
        }
        defer { http.close() }
        let result = try await withAIOn {
            try await Caller.service(http).generateSummary(
                subject: "Sign in", from: "Sender", fromAddress: "sender@example.com", date: Date(), bodyText: kind.text,
                htmlContent: nil, userName: "Recipient", kbText: "")
        }
        kind.expectHidden(PrivacyRoundTripTests.bodies(http))
        // Stored AI text: each field keeps the id, never the value; the result's entries decode it. The parser makes a
        // blurb and each to-do one line before the value is put back, so a value spanning lines reads as it was sent.
        for field in [result.blurb, result.todos, result.textMessage] {
            #expect(field?.contains("[\(kind.kind)_") == true, "the field holds the id: \(field ?? "nil")")
            #expect(field?.contains(kind.original) == false, "the stored field holds no value")
        }
        #expect(PrivacyStoredText.decode(result.blurb ?? "", values: result.values) == "About \(kind.original).")
        #expect(PrivacyStoredText.decode(result.todos ?? "", values: result.values) == "• Use \(kind.original)")
        #expect(PrivacyStoredText.decode(result.textMessage ?? "", values: result.values) == kind.original)
    }

    // Rules are one per line, so a value spanning lines (a private key) cannot be one rule; its row is left out here.
    @Test("The rule compaction stores the value as its id with its entry, and the rule reads as the exact value", arguments: RoundTripKind.singleLine)
    func ruleCompaction(kind: RoundTripKind) async throws {
        let key = "device_sync_auto_enabled"
        let savedSync = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        DeviceSyncService.shared.disconnect()
        defer { UserDefaults.standard.set(savedSync, forKey: key) }
        let store = PromptStore.shared
        let tag = Caller.tag()
        let before = store.shown(.deleteRules).map(\.text)
        #expect(await store.edit("seed rule") { try $0.addBullet("\(tag) \(kind.text)", to: .deleteRules) } == .saved)
        let http = Caller.echoing { p in ["assistant": #"{"patch": "ADD\ndelete\n\#(tag) merged \#(p)", "reason": "merged"}"#] }
        defer { http.close() }
        let result = await withAIOn { await Caller.service(http).compactActionRulesNow() }
        let rules = PromptStore.storedSnapshot(.action)
        // By what was there before, not by the tag: a text of several lines comes back as a rule per line, the tag in one of them.
        for shown in store.shown(.deleteRules) where !before.contains(shown.text) {
            _ = await store.edit("test cleanup") { try $0.deleteShown(shown, from: .deleteRules) }
        }
        #expect(store.shown(.deleteRules).map(\.text) == before, "no rule is left for the next test")
        guard case .applied = result else {
            Issue.record("not applied: \(result)")
            return
        }
        kind.expectHidden(PrivacyRoundTripTests.bodies(http))
        let line = rules.text.components(separatedBy: "\n").first { $0.contains("\(tag) merged") } ?? ""
        // Stored AI text: the rule keeps the id, never the value; its entry decodes it. The store writes each rule as a
        // bullet ending in a period.
        #expect(line.hasPrefix("- \(tag) merged [\(kind.kind)_"), "the rule holds the id: \(line)")
        #expect(!line.contains(kind.original), "the stored rule holds no value")
        #expect(PrivacyStoredText.decode(line, values: rules.values) == "- \(tag) merged \(kind.original).", "the rule reads as the exact value")
    }

    @Test("The summary job stores the value as its id with the entry beside it, on the header and the cache")
    func summaryJob() async throws {
        let kind = RoundTripKind.all[0]
        try await withAIOn {
            let fixture = try AITextMessageCallerTests.Fixture(messageId: UUID().uuidString)
            let http = FakeHTTP.Scenario()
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
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "\(kind.text)\nPlease confirm the budget.")

            http.register(path: "/completions/chat", method: "POST") { request in
                let p = Loop.firstPlaceholder(request.body)
                let summary: [String: Any] = ["summary": "About \(p).", "todos": ["Use \(p)"], "reminder": NSNull(), "text_message": "Use \(p)"]
                let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: summary)) ?? Data(), as: UTF8.self)
                return Loop.stream(["assistant": assistant])
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            await queue.executeWholeJobForTesting(
                ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .summary, windowExempt: true), aiService: service)

            kind.expectHidden(PrivacyRoundTripTests.bodies(http))
            let row = try #require(try fixture.row())
            #expect(row.summaryBlurb?.contains("[\(kind.kind)_") == true, "the summary holds the id")
            #expect(row.storedPrivacyValues.entries.map(\.value) == [kind.original], "the header keeps the entry")
            #expect(row.shown(row.summaryBlurb) == "About \(kind.original).")
            #expect(row.shown(row.summaryTextMessage) == "Use \(kind.original)")
            let cache = try #require(try fixture.cache())
            #expect(cache.storedPrivacyValues.entries.map(\.value) == [kind.original], "the cache keeps the entry")
            #expect(cache.shown(cache.summaryBlurb) == "About \(kind.original).")
        }
    }

    @Test("The reply job stores the value as its id with its entry, and the cached reply reads as the exact value", arguments: RoundTripKind.all)
    func reply(kind: RoundTripKind) async throws {
        try await withAIOn {
            let fixture = try AITextMessageCallerTests.Fixture(summarized: true, messageId: UUID().uuidString)
            let http = FakeHTTP.Scenario()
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
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "\(kind.text)\nPlease confirm the budget.")

            http.register(path: "/completions/chat", method: "POST") { request in
                let p = Loop.firstPlaceholder(request.body)
                let reply: [String: Any] = ["subject": "Re: Plans", "body": "Use \(p)", "text_message": "Use it"]
                let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: reply)) ?? Data(), as: UTF8.self)
                return Loop.stream(["assistant": assistant])
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            await queue.executeWholeJobForTesting(
                ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .reply, windowExempt: true), aiService: service)

            kind.expectHidden(PrivacyRoundTripTests.bodies(http))
            let row = try fixture.row()
            #expect(row?.cachedReply?.contains("[\(kind.kind)_") == true, "the reply holds the id")
            #expect(row?.cachedReply?.contains(kind.original) == false, "the stored reply holds no value")
            #expect(row?.shown(row?.cachedReply) == "Use \(kind.original)", "the reply reads as the exact value")
        }
    }

    @Test("The chat pill shows the answer with the exact value", arguments: RoundTripKind.all)
    func chatPill(kind: RoundTripKind) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted chat")
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            Loop.stream(["assistant": "You sent \(Loop.firstPlaceholder(request.body))."])
        }
        try await ChatPrivacyRuntimeTests().withInboxPill(http) { view, session in
            try await ChatPrivacyRuntimeTests.send(kind.text, in: view)
            try await ChatPrivacyRuntimeTests.settled(http, count: 1)
            try await ChatReplyRecoveryTests.waitUntil { session.chatMessages.last?.role == .agent }
            kind.expectHidden(PrivacyRoundTripTests.bodies(http))
            #expect(session.chatMessages.last?.content == "You sent \(kind.original).",
                    "the answer shows the exact value: \(session.chatMessages.last?.content ?? "")")
        }
    }
}
