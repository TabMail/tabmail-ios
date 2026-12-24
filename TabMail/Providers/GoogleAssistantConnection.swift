/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// What the assistant may do in a Google account. The value is Google's name for the permission. Sending
/// is not among them.
enum GoogleAssistantPermission: String, CaseIterable, Sendable {
    case calendar = "https://www.googleapis.com/auth/calendar"
    case mail = "https://www.googleapis.com/auth/gmail.modify"

    /// The ones in Google's answer to a sign-in. An answer that names no permissions at all gave every one
    /// that was asked for (RFC 6749, section 5.1).
    static func granted(_ scope: String?) -> Set<GoogleAssistantPermission> {
        guard let scope else { return Set(allCases) }
        let names = Set(scope.split(separator: " ").map(String.init))
        return Set(allCases.filter { names.contains($0.rawValue) })
    }
}

/// Why the assistant got nothing from Google. No case carries Google's own text: it can quote an event or
/// an email, and the caller has its own sentence for each.
enum GoogleAssistantError: Error, Equatable {
    /// The account has no sign-in for the assistant, or Google no longer accepts it. The account's mail
    /// sign-in is not affected, so this is never an account that must sign in again.
    case signInNeeded
    /// The user left this permission out when signing in.
    case permissionMissing(GoogleAssistantPermission)
    /// The user signed in with another Google account than the one asked for.
    case wrongAccount
    /// Google didn't say which account signed in, or gave a sign-in that can't be renewed.
    case signInIncomplete
    /// The server refused the request with this HTTP status, or with this error number of its own.
    case refused(Int)
    /// The server answered that the tool failed. Nothing is known about why.
    case toolFailed
    /// The server asked the user to confirm, and the user said no or gave no answer. Nothing was changed.
    case declined
    /// The server asked in a form the app can't show, or asked again after the answer. Nothing was changed.
    case cannotAsk
    /// The answer can't be read, so what happened is not known.
    case unreadableAnswer
}

/// What Google wants the user to confirm before it carries out a call. It exists only if the app understands
/// the whole form: one field with a title, and a name for every choice.
struct GoogleQuestion: Equatable, Sendable {
    struct Choice: Equatable, Sendable {
        let id: String
        let name: String
    }

    /// Google's Markdown text, with what is to be changed.
    let message: String
    let title: String
    let choices: [Choice]

    /// Google's name for the one request in its answer and for the one field in that.
    static let key = "approval_choice"
    /// Google's ID for "Don't allow".
    static let declineId = "DENY_ONCE"

    init?(_ requests: JSONValue?) {
        guard let requests, let data = try? JSONEncoder().encode(requests),
              let decoded = try? JSONDecoder().decode([String: Request].self, from: data), decoded.count == 1,
              let params = decoded[Self.key]?.params, params.requestedSchema.properties.count == 1,
              let field = params.requestedSchema.properties[Self.key],
              !field.title.isEmpty, !field.enum.isEmpty, field.enum.count == field.enumNames.count,
              Set(field.enum).count == field.enum.count, !field.enumNames.contains("") else { return nil }
        message = params.message
        title = field.title
        choices = zip(field.enum, field.enumNames).map { Choice(id: $0, name: $1) }
    }

    private struct Request: Decodable {
        let params: Params

        struct Params: Decodable {
            let message: String
            let requestedSchema: Schema
        }
        struct Schema: Decodable { let properties: [String: Field] }
        struct Field: Decodable {
            let title: String
            let `enum`: [String]
            let enumNames: [String]
        }
    }
}

/// Calls a fixed list of tools on Google's two servers for assistants (Model Context Protocol, one POST per
/// call), with the assistant's own sign-in only (`AccountManager.makeAssistantAccessor`).
///
/// A call is sent once. It is never repeated after a broken connection or an error, because a change may
/// have been made all the same; the caller looks first. There are two exceptions. A 401: the server refused
/// the token before it looked at the call. And a question of the server's: it has changed nothing yet, and the
/// same call goes out once more with the user's answer.
struct GoogleAssistantConnection: Sendable {

    /// Every tool the app can call. A name that is not here can't be sent.
    enum Tool: String, CaseIterable, Sendable {
        case listCalendars = "list_calendars"
        case listEvents = "list_events"
        case getEvent = "get_event"
        case createEvent = "create_event"
        case updateEvent = "update_event"
        case deleteEvent = "delete_event"
        case updateMessageLabels = "update_message_labels"
        case trashMessage = "trash_message"

        var permission: GoogleAssistantPermission {
            switch self {
            case .listCalendars, .listEvents, .getEvent, .createEvent, .updateEvent, .deleteEvent: .calendar
            case .updateMessageLabels, .trashMessage: .mail
            }
        }

        /// The only two addresses the assistant's token is sent to.
        var address: String {
            switch permission {
            case .calendar: "https://calendarmcp.googleapis.com/mcp/v1"
            case .mail: "https://gmailmcp.googleapis.com/mcp/v1"
            }
        }
    }

    static let protocolVersion = "2026-07-28"

    /// Follows no redirect, so the token reaches no other address, and keeps no cache and no cookies.
    static let session = makeSession(.ephemeral)

    static func makeSession(_ configuration: URLSessionConfiguration) -> URLSession {
        configuration.timeoutIntervalForResource = HTTPConfig.sharedResourceTimeoutSeconds
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(
            configuration: configuration, delegate: OwnServerRedirectPolicy(isOwnServer: { _ in true }), delegateQueue: nil)
    }

    /// The assistant's token for a permission; `true` asks for a new one.
    let accessToken: @Sendable (GoogleAssistantPermission, Bool) async throws -> String
    var session: URLSession = Self.session

    /// Shows Google's question to the user and returns the ID of the choice they tapped. Nil when they gave no
    /// answer, or when the caller no longer wants the change; then nothing more is sent.
    typealias Ask = @Sendable (GoogleQuestion) async -> String?

    /// The tool's result. `arguments` are the values of this one call. A read can be asked about too: a
    /// company can set that for its accounts.
    func call(_ tool: Tool, arguments: [String: JSONValue], ask: Ask) async throws -> JSONValue {
        var result = try await exchange(tool, id: 1, .init(name: tool.rawValue, arguments: arguments))
        if result.asks {
            guard let question = GoogleQuestion(result.inputRequests) else { throw GoogleAssistantError.cannotAsk }
            let choice = await ask(question)
            try Task.checkCancellation()
            guard let choice, question.choices.contains(where: { $0.id == choice }) else {
                throw GoogleAssistantError.declined
            }
            let answer = Request.Params(
                name: tool.rawValue, arguments: arguments,
                inputResponses: .dictionary([GoogleQuestion.key: .dictionary([
                    "action": .string("accept"),
                    "content": .dictionary([GoogleQuestion.key: .string(choice)]),
                ])]),
                requestState: result.requestState)
            // A no is a no whatever comes back, or doesn't.
            if choice == GoogleQuestion.declineId {
                _ = try? await exchange(tool, id: 2, answer)
                throw GoogleAssistantError.declined
            }
            result = try await exchange(tool, id: 2, answer)
            if result.asks { throw GoogleAssistantError.cannotAsk }
        }
        if result.isError == true { throw GoogleAssistantError.toolFailed }
        guard let value = result.value else { throw GoogleAssistantError.unreadableAnswer }
        return value
    }

    /// The answer to a question is a request of its own, so it needs another `id` than the call it belongs to.
    private func exchange(_ tool: Tool, id: Int, _ params: Request.Params) async throws -> Answer.ToolResult {
        let body = try JSONEncoder().encode(Request(id: id, params: params))
        var result = try await send(tool, body: body, token: accessToken(tool.permission, false))
        if result.statusCode == 401 {
            result = try await send(tool, body: body, token: accessToken(tool.permission, true))
            if result.statusCode == 401 { throw GoogleAssistantError.signInNeeded }
        }
        guard let data = result.data else { throw GoogleAssistantError.refused(result.statusCode) }
        guard let answer = Self.answer(in: data) else { throw GoogleAssistantError.unreadableAnswer }
        if let error = answer.error { throw GoogleAssistantError.refused(error.code) }
        // An older server names no kind. One the app doesn't know is no result: the change isn't reported as made, but it may have been.
        guard let toolResult = answer.result, [nil, "complete", "input_required"].contains(toolResult.resultType) else {
            throw GoogleAssistantError.unreadableAnswer
        }
        return toolResult
    }

    /// The three `M…` headers repeat what the body says; the server refuses a call where they differ.
    private func send(_ tool: Tool, body: Data, token: String) async throws -> HTTPRequestResult {
        try await performHTTPRequest(
            url: tool.address, method: "POST", body: body, token: token,
            extraHeaders: [
                "Accept": "application/json, text/event-stream",
                "MCP-Protocol-Version": Self.protocolVersion,
                "Mcp-Method": Request.method,
                "Mcp-Name": tool.rawValue,
            ],
            session: session, logLabel: "GoogleAssistant \(tool.rawValue)")
    }

    // MARK: - Wire format

    private struct Request: Encodable {
        static let method = "tools/call"
        let jsonrpc = "2.0"
        let id: Int
        let method = Self.method
        let params: Params

        struct Params: Encodable {
            let name: String
            let arguments: [String: JSONValue]
            var inputResponses: JSONValue?
            var requestState: String?
            let _meta: JSONValue = .dictionary([
                "io.modelcontextprotocol/protocolVersion": .string(GoogleAssistantConnection.protocolVersion),
                "io.modelcontextprotocol/clientInfo": .dictionary([
                    "name": .string("TabMail"),
                    "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""),
                ]),
                // The app can show the server's question to the user.
                "io.modelcontextprotocol/clientCapabilities": .dictionary([
                    "elicitation": .dictionary(["form": .dictionary([:])]),
                ]),
            ])
        }
    }

    private struct Answer: Decodable {
        let result: ToolResult?
        let error: ServerError?

        struct ServerError: Decodable { let code: Int }

        struct ToolResult: Decodable {
            let resultType: String?
            let isError: Bool?
            let structuredContent: JSONValue?
            let content: [Content]?
            /// The question, and what the server wants back with the answer.
            let inputRequests: JSONValue?
            let requestState: String?

            var asks: Bool { resultType == "input_required" }

            struct Content: Decodable { let text: String? }

            /// The structured result, or else the text one, which is the same as JSON.
            var value: JSONValue? {
                if let structuredContent { return structuredContent }
                let text = (content ?? []).compactMap(\.text).joined(separator: "\n")
                return try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            }
        }
    }

    /// The answer is plain JSON, or a stream of events whose last one with a result or an error counts.
    private static func answer(in data: Data) -> Answer? {
        if let plain = try? JSONDecoder().decode(Answer.self, from: data) { return plain }
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .compactMap { event in
                let lines = event.components(separatedBy: "\n").filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5) }
                return try? JSONDecoder().decode(Answer.self, from: Data(lines.joined(separator: "\n").utf8))
            }
            .last { $0.result != nil || $0.error != nil }
    }
}
