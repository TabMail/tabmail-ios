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
                session: GoogleAssistantConnection.makeSession(http.session.configuration))
        }

        var sent: [FakeHTTP.Request] { requests.withLock { $0 } }
    }

    static func answer(_ result: String) -> FakeHTTP.CannedResponse {
        .json(raw: #"{"jsonrpc":"2.0","id":1,"result":\#(result)}"#)
    }

    static func failure(_ server: Server, _ tool: Tool = .createEvent) async -> (any Error)? {
        do {
            _ = try await server.connection.call(tool, arguments: ["summary": .string(planted)])
            return nil
        } catch {
            return error
        }
    }

    @Test("The app can call eight tools, each at one fixed address with one permission")
    func fixedList() {
        let calendar = ["list_calendars", "list_events", "get_event", "create_event", "update_event", "delete_event"]
        let mail = ["update_message_labels", "trash_message"]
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
        _ = try await server.connection.call(tool, arguments: ["eventId": .string("event-1")])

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
        _ = try await server.connection.call(.getEvent, arguments: [:])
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
            accessToken: { _, _ in throw GoogleAssistantError.signInNeeded }, session: connection.session)
        await #expect(throws: GoogleAssistantError.signInNeeded) { try await connection.call(.createEvent, arguments: [:]) }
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
        case toolError, serverError, question, notJSON, empty, noContent, plainText

        var body: String {
            let text = GoogleAssistantConnectionTests.planted
            return switch self {
            case .toolError: #"{"id":1,"result":{"isError":true,"content":[{"type":"text","text":"\#(text)"}]}}"#
            case .serverError: #"{"id":1,"error":{"code":-32602,"message":"\#(text)"}}"#
            case .question: #"{"id":1,"result":{"resultType":"input_required","requestState":"\#(text)","inputRequests":{}}}"#
            case .notJSON: "<html>\(text)</html>"
            case .empty: ""
            case .noContent: #"{"id":1,"result":{}}"#
            case .plainText: #"{"id":1,"result":{"content":[{"type":"text","text":"\#(text)"}]}}"#
            }
        }

        var error: GoogleAssistantError {
            switch self {
            case .toolError: .toolFailed
            case .serverError: .refused(-32602)
            case .question: .confirmationNeeded
            case .notJSON, .empty, .noContent, .plainText: .unreadableAnswer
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

    /// The three forms a result comes in.
    static let results = [
        #"{"id":1,"result":{"structuredContent":{"id":"event-1"},"content":[{"type":"text","text":"other"}]}}"#,
        #"{"id":1,"result":{"content":[{"type":"text","text":"{\"id\":\"event-1\"}"}]}}"#,
        "event: message\r\ndata: {\"id\":1,\"method\":\"notifications/progress\"}\r\n\r\nevent: message\r\ndata: {\"id\":1,\"result\":{\"structuredContent\":{\"id\":\"event-1\"}}}\r\n\r\n",
    ]

    @Test("A result is read from the structured part, from text, and from a stream of events", arguments: results)
    func result(body: String) async throws {
        let server = Server { _ in .bytes(Data(body.utf8)) }
        defer { server.http.close() }
        let value = try await server.connection.call(.getEvent, arguments: [:])
        guard case .dictionary(let event) = value, case .string(let id)? = event["id"] else {
            Issue.record("not the event: \(value)")
            return
        }
        #expect(id == "event-1")
    }

    @Test("The connection keeps no cache and no cookies")
    func keepsNothing() {
        let session = GoogleAssistantConnection(accessToken: { _, _ in "" }).session
        #expect(session === GoogleAssistantConnection.session)
        #expect(session.delegate is OwnServerRedirectPolicy)
        let configuration = session.configuration
        #expect(configuration.timeoutIntervalForResource == HTTPConfig.sharedResourceTimeoutSeconds)
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
    }
}
