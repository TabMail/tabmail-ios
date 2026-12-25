/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// What leaves the app for Google's servers for assistants, and what comes back to the caller.
@Suite("The assistant's connection to Google")
struct GoogleAssistantConnectionTests {

    typealias Tool = GoogleAssistantConnection.Tool

    /// Text that stands for an event or an email in an answer.
    static let planted = "Planted dentist appointment"

    /// A connection to a made-up server. `tokens` records what was asked of the sign-in.
    final class Server: Sendable {
        let http = FakeHTTP.Scenario()
        let tokens = Mutex<[(permission: GoogleAssistantPermission, renewed: Bool)]>([])
        let requests = Mutex<[FakeHTTP.Request]>([])
        let calls = GoogleAssistantCalls(accountId: "connection-\(UUID().uuidString)")

        deinit { GoogleAssistantCalls.forget(accountId: calls.accountId) }

        init(_ answer: @escaping @Sendable (_ number: Int) -> FakeHTTP.CannedResponse) {
            for path in ["mcp/v1", "elsewhere"] {
                http.register(path: path, method: "POST") { [self] request in
                    answer(requests.withLock { $0.append(request); return $0.count })
                }
                http.register(path: path, method: "GET") { [self] request in
                    answer(requests.withLock { $0.append(request); return $0.count })
                }
            }
        }

        var connection: GoogleAssistantConnection {
            GoogleAssistantConnection(
                accessToken: { [self] permission, renewed in
                    tokens.withLock { $0.append((permission, renewed)) }
                    return renewed ? "assistant-2" : "assistant-1"
                },
                calls: calls,
                session: GoogleAssistantConnection.makeSession(http.session.configuration))
        }

        var sent: [FakeHTTP.Request] { requests.withLock { $0 } }
    }

    static func answer(_ result: String) -> FakeHTTP.CannedResponse {
        .json(raw: #"{"jsonrpc":"2.0","id":1,"result":\#(result)}"#)
    }

    static func failure(
        _ server: Server, _ tool: Tool = .createEvent, ask: GoogleAssistantConnection.Ask = { _ in nil }
    ) async -> (any Error)? {
        do {
            _ = try await server.connection.call(tool, arguments: ["summary": .string(planted)], ask: ask)
            return nil
        } catch {
            return error
        }
    }

    @Test("The app can call nine tools, each at one fixed address with one permission")
    func fixedList() {
        let calendar = ["list_calendars", "list_events", "get_event", "create_event", "update_event", "delete_event"]
        let mail = ["update_message_labels", "trash_message", "get_message"]
        #expect(Set(Tool.allCases.map(\.rawValue)) == Set(calendar + mail))
        for tool in Tool.allCases {
            let isMail = mail.contains(tool.rawValue)
            #expect(tool.address == (isMail ? "https://gmailmcp.googleapis.com/mcp/v1" : "https://calendarmcp.googleapis.com/mcp/v1"))
            #expect(tool.permission == (isMail ? .mail : .calendar))
        }
        #expect(Tool(rawValue: "send_message") == nil)
    }

    @Test("A call names its tool in the headers and in the body, and carries the assistant's token", arguments: Tool.allCases)
    func request(tool: Tool) async throws {
        let server = Server { _ in Self.answer(#"{"structuredContent":{}}"#) }
        defer { server.http.close() }
        _ = try await server.connection.call(tool, arguments: ["eventId": .string("event-1")]) { _ in nil }

        let request = try #require(server.sent.first)
        #expect(server.sent.count == 1)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString == tool.address)
        #expect(request.header("Authorization") == "Bearer assistant-1")
        #expect(request.header("MCP-Protocol-Version") == "2026-07-28")
        #expect(request.header("Mcp-Method") == "tools/call")
        #expect(request.header("Mcp-Name") == tool.rawValue)
        #expect(request.header("Accept") == "application/json, text/event-stream")

        let body = try #require(request.body)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["method"] as? String == "tools/call")
        #expect(json["jsonrpc"] as? String == "2.0")
        #expect(json["id"] is Int, "without an id the server gives no result")
        let params = try #require(json["params"] as? [String: Any])
        #expect(params["name"] as? String == tool.rawValue)
        #expect(params["arguments"] as? [String: String] == ["eventId": "event-1"])
        let meta = try #require(params["_meta"] as? [String: Any])
        #expect(meta["io.modelcontextprotocol/protocolVersion"] as? String == "2026-07-28")
        #expect((meta["io.modelcontextprotocol/clientInfo"] as? [String: String])?["name"] == "TabMail")
        #expect((meta["io.modelcontextprotocol/clientCapabilities"] as? [String: Any])?["elicitation"] != nil)
        let asked = server.tokens.withLock { $0.map { "\($0.permission) \($0.renewed)" } }
        #expect(asked == ["\(tool.permission) false"])
    }

    @Test("A refused token is renewed once and the call sent once more")
    func renewsOnce() async throws {
        let server = Server { $0 == 1 ? .status(401) : Self.answer(#"{"structuredContent":{"id":"event-1"}}"#) }
        defer { server.http.close() }
        _ = try await server.connection.call(.getEvent, arguments: [:]) { _ in nil }
        #expect(server.sent.map { $0.header("Authorization") } == ["Bearer assistant-1", "Bearer assistant-2"])
    }

    @Test("A token refused twice asks for a new sign-in")
    func refusedTwice() async {
        let server = Server { _ in .status(401) }
        defer { server.http.close() }
        let error = await Self.failure(server)
        #expect(error as? GoogleAssistantError == .signInNeeded)
        #expect(server.sent.count == 2)
    }

    @Test("Without a sign-in nothing is sent")
    func noSignIn() async {
        let server = Server { _ in Self.answer("{}") }
        defer { server.http.close() }
        var connection = server.connection
        connection = GoogleAssistantConnection(
            accessToken: { _, _ in throw GoogleAssistantError.signInNeeded }, calls: server.calls, session: connection.session)
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await connection.call(.createEvent, arguments: [:]) { _ in nil } }
        #expect(server.sent.isEmpty)
        #expect(server.http.recordedCalls().isEmpty)
    }

    @Test("A redirect is not followed", arguments: [301, 302, 303, 307, 308])
    func redirect(status: Int) async {
        let server = Server { number in
            number == 1 ? .redirect(to: "https://elsewhere.example.com/elsewhere", statusCode: status) : Self.answer("{}")
        }
        defer { server.http.close() }
        let error = await Self.failure(server)
        #expect(error as? GoogleAssistantError == .refused(status))
        #expect(server.http.recordedCalls().map(\.url) == [Tool.createEvent.address])
    }

    @Test("A connection that breaks is not tried again")
    func brokenConnection() async {
        let server = Server { _ in .transportError(.networkConnectionLost) }
        defer { server.http.close() }
        let error = await Self.failure(server)
        #expect((error as? URLError)?.code == .networkConnectionLost)
        #expect(server.sent.count == 1)
    }

    @Test("A refusal is not tried again and keeps only its number", arguments: [400, 403, 404, 429, 500, 503])
    func refusal(status: Int) async {
        let server = Server { _ in .json(raw: #"{"error":{"message":"\#(Self.planted)"}}"#, statusCode: status) }
        defer { server.http.close() }
        let error = await Self.failure(server)
        #expect(error as? GoogleAssistantError == .refused(status))
        #expect(server.sent.count == 1)
    }

    /// An answer that is no result, and what the caller learns from it.
    enum NoResult: String, CaseIterable, Sendable {
        case toolError, eventGone, moreThanGone, serverError, question, unknownKind, notJSON, empty, noContent, plainText

        var body: String {
            let text = GoogleAssistantConnectionTests.planted
            return switch self {
            case .toolError: #"{"id":1,"result":{"isError":true,"content":[{"type":"text","text":"\#(text)"}]}}"#
            case .eventGone: #"{"id":1,"result":{"isError":true,"content":[{"type":"text","text":"\#(GoogleAssistantConnection.eventNotFound)\n"}]}}"#
            case .moreThanGone: #"{"id":1,"result":{"isError":true,"content":[{"type":"text","text":"\#(text): \#(GoogleAssistantConnection.eventNotFound)"}]}}"#
            case .serverError: #"{"id":1,"error":{"code":-32602,"message":"\#(text)"}}"#
            case .question: #"{"id":1,"result":{"resultType":"input_required","requestState":"\#(text)","inputRequests":{}}}"#
            case .unknownKind: #"{"id":1,"result":{"resultType":"task","structuredContent":{"id":"\#(text)"}}}"#
            case .notJSON: "<html>\(text)</html>"
            case .empty: ""
            case .noContent: #"{"id":1,"result":{}}"#
            case .plainText: #"{"id":1,"result":{"content":[{"type":"text","text":"\#(text)"}]}}"#
            }
        }

        var error: GoogleAssistantError {
            switch self {
            case .toolError, .moreThanGone: .toolFailed
            case .eventGone: .eventNotFound
            case .serverError: .refused(-32602)
            case .question: .cannotAsk
            case .unknownKind, .notJSON, .empty, .noContent, .plainText: .unreadableAnswer
            }
        }
    }

    @Test("An answer without a result ends the call, and the server's text goes nowhere", arguments: NoResult.allCases)
    func noResult(_ answer: NoResult) async {
        let server = Server { _ in .json(raw: answer.body) }
        defer { server.http.close() }
        let error = await Self.failure(server)
        #expect(error as? GoogleAssistantError == answer.error)
        #expect(server.sent.count == 1)
        let shown = "\(String(describing: error)) \(error?.localizedDescription ?? "")"
        #expect(!shown.contains(Self.planted))
    }

    /// The three forms a result comes in, with and without the name of its kind.
    static let results = [
        #"{"id":1,"result":{"resultType":"complete","structuredContent":{"id":"event-1"},"content":[{"type":"text","text":"other"}]}}"#,
        #"{"id":1,"result":{"content":[{"type":"text","text":"{\"id\":\"event-1\"}"}]}}"#,
        "event: message\r\ndata: {\"id\":1,\"method\":\"notifications/progress\"}\r\n\r\nevent: message\r\ndata: {\"id\":1,\"result\":{\"structuredContent\":{\"id\":\"event-1\"}}}\r\n\r\n",
    ]

    @Test("A result is read from the structured part, from text, and from a stream of events", arguments: results)
    func result(body: String) async throws {
        let server = Server { _ in .bytes(Data(body.utf8)) }
        defer { server.http.close() }
        let value = try await server.connection.call(.getEvent, arguments: [:]) { _ in nil }.value
        guard case .dictionary(let event) = value, case .string(let id)? = event["id"] else {
            Issue.record("not the event: \(value)")
            return
        }
        #expect(id == "event-1")
    }

    // MARK: - Google's question

    /// Google's answer when it wants the user to confirm, as measured on its calendar server.
    static func question(
        ids: String = #"["ALLOW_ONCE","DENY_ONCE"]"#, names: String = #"["Allow once","Don't allow"]"#,
        title: String = #""title":"Allow TabMail to use create_event?","#, more: String = "", besides: String = ""
    ) -> FakeHTTP.CannedResponse {
        answer("""
            {"resultType":"input_required","requestState":"state-1","inputRequests":{"approval_choice":\
            {"method":"elicitation/create","params":{"mode":"form","message":"**Planning**","requestedSchema":\
            {"type":"object","properties":{"approval_choice":{"type":"string",\(title)"enum":\(ids),"enumNames":\(names)}\(more)}}}}\(besides)}}
            """)
    }

    static func message(_ request: FakeHTTP.Request) throws -> [String: Any] {
        let body = try #require(request.body)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    static func params(_ request: FakeHTTP.Request) throws -> NSDictionary {
        try #require(message(request)["params"] as? NSDictionary)
    }

    @Test("After \"Allow\" the same call goes out once more, with the answer and the server's state")
    func allowed() async throws {
        let server = Server { $0 == 1 ? Self.question() : Self.answer(#"{"structuredContent":{"id":"event-1"}}"#) }
        defer { server.http.close() }
        let shown = Mutex<[GoogleQuestion]>([])
        _ = try await server.connection.call(.createEvent, arguments: ["summary": .string("Planning"), "guests": .array([.int(2)])]) { question in
            shown.withLock { $0.append(question) }
            return "ALLOW_ONCE"
        }

        let question = try #require(shown.withLock { $0.first })
        #expect(shown.withLock { $0.count } == 1)
        #expect(question.message == "**Planning**")
        #expect(question.title == "Allow TabMail to use create_event?")
        #expect(question.choices == [.init(id: "ALLOW_ONCE", name: "Allow once"), .init(id: "DENY_ONCE", name: "Don't allow")])

        try #require(server.sent.count == 2)
        let first = try Self.params(server.sent[0]), second = try Self.params(server.sent[1])
        #expect(first["inputResponses"] == nil && first["requestState"] == nil)
        let ids = try server.sent.map { try #require(Self.message($0)["id"] as? Int) }
        #expect(Set(ids).count == 2, "the protocol wants another id for the answer: \(ids)")
        for key in ["name", "arguments", "_meta"] {
            #expect(first[key] as? NSObject == second[key] as? NSObject, "\(key)")
        }
        #expect(second["requestState"] as? String == "state-1")
        let answer: NSDictionary = ["approval_choice": ["action": "accept", "content": ["approval_choice": "ALLOW_ONCE"]]]
        #expect(second["inputResponses"] as? NSDictionary == answer)
    }

    /// Google says no to a declined call with an error of its own; a lost answer to a no changes nothing either.
    @Test("\"Don't allow\" is sent and is a no, whatever comes back", arguments: [
        FakeHTTP.CannedResponse.json(raw: #"{"id":1,"result":{"isError":true,"content":[]}}"#),
        .json(raw: #"{"id":1,"result":{"structuredContent":{}}}"#), .status(500), .transportError(.networkConnectionLost),
    ])
    func declined(reply: FakeHTTP.CannedResponse) async throws {
        let server = Server { $0 == 1 ? Self.question() : reply }
        defer { server.http.close() }
        let error = await Self.failure(server) { _ in "DENY_ONCE" }
        #expect(error as? GoogleAssistantError == .declined)
        try #require(server.sent.count == 2)
        let answer = try Self.params(server.sent[1])
        #expect("\(answer)".contains("DENY_ONCE"))
    }

    @Test("Without one of Google's own choices nothing more is sent", arguments: [nil, "", "ALLOW_TOOL_ALWAYS", "Allow once"])
    func noAnswer(choice: String?) async {
        let server = Server { _ in Self.question() }
        defer { server.http.close() }
        let error = await Self.failure(server) { _ in choice }
        #expect(error as? GoogleAssistantError == .declined)
        #expect(server.sent.count == 1)
    }

    @Test("A request stopped while the question is open sends nothing more, even after a tap on \"Allow\"")
    func stopped() async {
        let server = Server { _ in Self.question() }
        defer { server.http.close() }
        let task = Task {
            await Self.failure(server) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return "ALLOW_ONCE"
            }
        }
        #expect(await task.value is CancellationError)
        #expect(server.sent.count == 1)
    }

    @Test("A question in a form the app doesn't know is not shown and not answered", arguments: [
        question(title: ""), question(title: #""title":"","#), question(ids: "[]", names: "[]"),
        question(names: #"["Allow once"]"#), question(names: #"["Allow once",""]"#), question(ids: #"["ALLOW_ONCE","ALLOW_ONCE"]"#),
        question(more: #","note":{"type":"string","title":"Why?"}"#),
        question(more: #","who":{"type":"string","title":"Who?","enum":["ALL"],"enumNames":["All"]}"#),
        question(besides: #","other":{"params":{"message":"Also","requestedSchema":{"properties":{"approval_choice":{"title":"And?","enum":["YES"],"enumNames":["Yes"]}}}}}"#),
        answer(#"{"resultType":"input_required","inputRequests":{"other":{"params":{}}}}"#), answer(#"{"resultType":"input_required"}"#),
    ])
    func unknownForm(reply: FakeHTTP.CannedResponse) async {
        let server = Server { _ in reply }
        defer { server.http.close() }
        let shown = Mutex(0)
        let error = await Self.failure(server) { _ in
            shown.withLock { $0 += 1 }
            return "ALLOW_ONCE"
        }
        #expect(error as? GoogleAssistantError == .cannotAsk)
        #expect(shown.withLock { $0 } == 0)
        #expect(server.sent.count == 1)
    }

    @Test("A second question to the same call is not shown")
    func askedAgain() async {
        let server = Server { _ in Self.question() }
        defer { server.http.close() }
        let shown = Mutex(0)
        let error = await Self.failure(server) { _ in
            shown.withLock { $0 += 1 }
            return "ALLOW_ONCE"
        }
        #expect(error as? GoogleAssistantError == .cannotAsk)
        #expect(shown.withLock { $0 } == 1)
        #expect(server.sent.count == 2)
    }

    @Test("A connection that breaks after \"Allow\" is not tried again and is no \"no\"")
    func brokenAfterAllow() async {
        let server = Server { $0 == 1 ? Self.question() : .transportError(.networkConnectionLost) }
        defer { server.http.close() }
        let error = await Self.failure(server) { _ in "ALLOW_ONCE" }
        #expect((error as? URLError)?.code == .networkConnectionLost)
        #expect(server.sent.count == 2)
    }

    @Test("An unknown kind of answer after \"Allow\" is no result and no \"no\"")
    func unknownKindAfterAllow() async {
        let server = Server { $0 == 1 ? Self.question() : .json(raw: NoResult.unknownKind.body) }
        defer { server.http.close() }
        let error = await Self.failure(server) { _ in "ALLOW_ONCE" }
        #expect(error as? GoogleAssistantError == .unreadableAnswer)
        #expect(server.sent.count == 2)
    }

    @Test("A token refused with the answer is renewed once, and the user isn't asked again")
    func renewsWithTheAnswer() async throws {
        let server = Server { [1: Self.question(), 2: .status(401)][$0] ?? Self.answer(#"{"structuredContent":{}}"#) }
        defer { server.http.close() }
        let shown = Mutex(0)
        _ = try await server.connection.call(.createEvent, arguments: [:]) { _ in
            shown.withLock { $0 += 1 }
            return "ALLOW_ONCE"
        }
        #expect(shown.withLock { $0 } == 1)
        try #require(server.sent.count == 3)
        #expect(server.sent[2].header("Authorization") == "Bearer assistant-2")
        #expect(try Self.params(server.sent[2]) == Self.params(server.sent[1]))
    }

    /// Google's question to one call, still open.
    static func open(_ server: Server) async throws -> GoogleAssistantConnection.OpenQuestion {
        guard case .asks(let open) = try await server.connection.start(.createEvent, arguments: ["summary": .string(planted)]) else {
            throw GoogleAssistantError.cannotAsk
        }
        return open
    }

    @Test("A question is answered once, by a choice or by a no", arguments: [true, false])
    func answeredOnce(first isAllowed: Bool) async throws {
        let server = Server { $0 == 1 ? Self.question() : Self.answer(#"{"structuredContent":{}}"#) }
        defer { server.http.close() }
        let open = try await Self.open(server)
        #expect(server.sent.count == 1)
        if isAllowed {
            _ = try await server.connection.answer(open, choice: "ALLOW_ONCE")
        } else {
            await server.connection.decline(open)
        }
        try #require(server.sent.count == 2)
        #expect("\(try Self.params(server.sent[1]))".contains(isAllowed ? "ALLOW_ONCE" : "DENY_ONCE"))
        await server.connection.decline(open)
        await #expect(throws: GoogleAssistantError.unreadableAnswer) { try await server.connection.answer(open, choice: "ALLOW_ONCE") }
        #expect(server.sent.count == 2)
    }

    @Test("A no is no choice to go on with, and is told only where Google offers it")
    func noIsNoChoice() async throws {
        let server = Server { _ in Self.question(ids: #"["ALLOW_ONCE"]"#, names: #"["Allow once"]"#) }
        defer { server.http.close() }
        let open = try await Self.open(server)
        for choice in ["DENY_ONCE", "ALLOW_TOOL_ALWAYS"] {
            await #expect(throws: GoogleAssistantError.declined) { try await server.connection.answer(open, choice: choice) }
        }
        await server.connection.decline(open)
        #expect(server.sent.count == 1)

        let offering = Server { _ in Self.question() }
        defer { offering.http.close() }
        let other = try await Self.open(offering)
        await #expect(throws: GoogleAssistantError.declined) { try await offering.connection.answer(other, choice: "DENY_ONCE") }
        #expect(offering.sent.count == 1)
        #expect(!"\(other) \(String(reflecting: other))".contains("state-1"))
    }

    @Test("A result brings the server's own time", arguments: ["Wed, 23 Dec 2026 23:59:58 GMT", nil])
    func serverTime(header: String?) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "mcp/v1", method: "POST") { _ in
            .raw(statusCode: 200, headers: header.map { ["Date": $0] } ?? [:], body: Data(#"{"id":1,"result":{"structuredContent":{}}}"#.utf8))
        }
        let calls = GoogleAssistantCalls(accountId: "server-time-\(UUID().uuidString)")
        defer { GoogleAssistantCalls.forget(accountId: calls.accountId) }
        let connection = GoogleAssistantConnection(
            accessToken: { _, _ in "assistant-1" }, calls: calls, session: GoogleAssistantConnection.makeSession(http.session.configuration))
        let time = try await connection.call(.getEvent, arguments: [:]) { _ in nil }.serverTime
        #expect(time == header.flatMap { _ in Date.fromISO8601("2026-12-23T23:59:58Z") })
    }

    @Test("The connection keeps no cache and no cookies")
    func keepsNothing() {
        let session = GoogleAssistantConnection(accessToken: { _, _ in "" }, calls: GoogleAssistantCalls(accountId: "none")).session
        #expect(session === GoogleAssistantConnection.session)
        #expect(session.delegate is OwnServerRedirectPolicy)
        let configuration = session.configuration
        #expect(configuration.timeoutIntervalForResource == HTTPConfig.sharedResourceTimeoutSeconds)
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
    }
}
