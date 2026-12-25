/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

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
    /// The server answered that the calendar has no such event, or has it no more.
    case eventNotFound
    /// The server asked the user to confirm, and the user said no or gave no answer. Nothing was changed.
    case declined
    /// The server asked in a form the app can't show, or asked again after the answer. Nothing was changed.
    case cannotAsk
    /// The answer can't be read, so what happened is not known.
    case unreadableAnswer
    /// This phone has sent as many calls as it may (`GoogleAssistantCalls`), until that day. Nothing was sent.
    case usedUp(GoogleAssistantPermission, until: Date)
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
    static let allowOnceId = "ALLOW_ONCE"
    /// "Always allow …", each for something else.
    static let alwaysIds: Set = ["ALLOW_TOOL_ALWAYS", "ALLOW_RESOURCE_ALWAYS", "ALLOW_AUDIENCE_ALWAYS", "ALLOW_OWNER_ALWAYS"]

    /// "Allow once", which stands out from the others. Nil when it or "Don't allow" is missing or a choice isn't
    /// known: then no choice may stand out.
    var mainChoice: Choice? {
        guard choices.contains(where: { $0.id == Self.declineId }),
              choices.allSatisfy({ [Self.allowOnceId, Self.declineId].contains($0.id) || Self.alwaysIds.contains($0.id) }) else { return nil }
        return choices.first { $0.id == Self.allowOnceId }
    }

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
        case getMessage = "get_message"

        var permission: GoogleAssistantPermission {
            switch self {
            case .listCalendars, .listEvents, .getEvent, .createEvent, .updateEvent, .deleteEvent: .calendar
            case .updateMessageLabels, .trashMessage, .getMessage: .mail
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
    /// What the calendar server says of an event that was deleted or never was (measured 2026-12-23).
    static let eventNotFound = "The requested event could not be found or has been deleted."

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
    let calls: GoogleAssistantCalls
    var session: URLSession = Self.session
    /// Also sends calls from the reserve when the phone has used up its number: for what is already under way.
    private(set) var isFinishing = false

    /// This connection for something already under way: a change the user has answered Google's question about, or
    /// finding out how a sent one ended.
    func finishing() -> Self {
        var connection = self
        connection.isFinishing = true
        return connection
    }

    /// Shows Google's question to the user and returns the ID of the choice they tapped. Nil when they gave no
    /// answer, or when the caller no longer wants the change; then nothing more is sent.
    typealias Ask = @Sendable (GoogleQuestion) async -> String?

    /// What a tool gave back, and the server's own time then.
    struct Completed: Sendable {
        let value: JSONValue
        let serverTime: Date?
    }

    enum Reply: Sendable {
        case completed(Completed)
        /// Nothing was changed yet. The call goes on only with `answer` or `decline`.
        case asks(OpenQuestion)
    }

    /// A question of Google's and the call it belongs to. It is answered once, and only this running app can do
    /// that: what Google wants back with the answer can't be read from outside.
    final class OpenQuestion: Sendable {
        let question: GoogleQuestion
        let tool: Tool
        fileprivate let arguments: [String: JSONValue]
        fileprivate let requestState: String?
        private let isAnswered = Mutex(false)

        fileprivate init(_ question: GoogleQuestion, tool: Tool, arguments: [String: JSONValue], requestState: String?) {
            self.question = question
            self.tool = tool
            self.arguments = arguments
            self.requestState = requestState
        }

        /// What the waiting call does, for the app's own words above the question.
        var eventId: String? {
            if case .string(let id)? = arguments["eventId"] { id } else { nil }
        }
        var emailsGuests: Bool {
            if case .string("ALL")? = arguments["notificationLevel"] { true } else { false }
        }

        /// Whether this is the first answer.
        fileprivate func take() -> Bool {
            isAnswered.withLock { answered in
                defer { answered = true }
                return !answered
            }
        }
    }

    /// The tool's result, with `ask` showing a question that comes first. `arguments` are the values of this one
    /// call. A read can be asked about too: a company can set that for its accounts.
    func call(_ tool: Tool, arguments: [String: JSONValue], ask: Ask) async throws -> Completed {
        switch try await start(tool, arguments: arguments) {
        case .completed(let completed): return completed
        case .asks(let open):
            let choice = await ask(open.question)
            try Task.checkCancellation()
            guard let choice else { throw GoogleAssistantError.declined }
            if choice == GoogleQuestion.declineId {
                await decline(open)
                throw GoogleAssistantError.declined
            }
            return try await answer(open, choice: choice)
        }
    }

    /// The first request of a call. The only place where the phone's own limit holds: an answer to a question that is
    /// open still goes out.
    func start(_ tool: Tool, arguments: [String: JSONValue]) async throws -> Reply {
        if let day = calls.usedUpUntil(tool.permission, finishing: isFinishing) { throw GoogleAssistantError.usedUp(tool.permission, until: day) }
        let result = try await exchange(tool, id: 1, .init(name: tool.rawValue, arguments: arguments))
        guard result.asks else { return .completed(try result.completed()) }
        guard let question = GoogleQuestion(result.inputRequests) else { throw GoogleAssistantError.cannotAsk }
        return .asks(OpenQuestion(question, tool: tool, arguments: arguments, requestState: result.requestState))
    }

    /// Sends the call `open` belongs to again, with a choice the user tapped. A no is no choice here (`decline`),
    /// nor is one Google didn't offer: nothing is sent then.
    func answer(_ open: OpenQuestion, choice: String) async throws -> Completed {
        guard choice != GoogleQuestion.declineId, open.question.choices.contains(where: { $0.id == choice }) else {
            throw GoogleAssistantError.declined
        }
        // An earlier answer may have made the change.
        guard open.take() else { throw GoogleAssistantError.unreadableAnswer }
        let result = try await respond(open, choice: choice)
        if result.asks { throw GoogleAssistantError.cannotAsk }
        return try result.completed()
    }

    /// Tells Google "Don't allow", if it offered that. A no is a no whatever comes back, or doesn't.
    func decline(_ open: OpenQuestion) async {
        guard open.question.choices.contains(where: { $0.id == GoogleQuestion.declineId }), open.take() else { return }
        _ = try? await respond(open, choice: GoogleQuestion.declineId)
    }

    /// The answer to a question is a request of its own, so it needs another `id` than the call it belongs to.
    private func respond(_ open: OpenQuestion, choice: String) async throws -> Answer.ToolResult {
        try await exchange(open.tool, id: 2, .init(
            name: open.tool.rawValue, arguments: open.arguments,
            inputResponses: .dictionary([GoogleQuestion.key: .dictionary([
                "action": .string("accept"),
                "content": .dictionary([GoogleQuestion.key: .string(choice)]),
            ])]),
            requestState: open.requestState))
    }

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
        guard var toolResult = answer.result, [nil, "complete", "input_required"].contains(toolResult.resultType) else {
            throw GoogleAssistantError.unreadableAnswer
        }
        toolResult.serverTime = result.serverDate.flatMap {
            FixedDateFormat.formatter("EEE, dd MMM yyyy HH:mm:ss zzz", timeZone: .gmt).date(from: $0)
        }
        return toolResult
    }

    /// The three `M…` headers repeat what the body says; the server refuses a call where they differ.
    private func send(_ tool: Tool, body: Data, token: String) async throws -> HTTPRequestResult {
        calls.add(tool.permission)
        return try await performHTTPRequest(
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
            /// When the server answered, by its own clock. Not part of the body.
            var serverTime: Date?

            private enum CodingKeys: String, CodingKey {
                case resultType, isError, structuredContent, content, inputRequests, requestState
            }

            var asks: Bool { resultType == "input_required" }

            struct Content: Decodable { let text: String? }

            private var text: String { (content ?? []).compactMap(\.text).joined(separator: "\n") }

            /// The structured result, or else the text one, which is the same as JSON. Of an error's text only
            /// Google's one sentence for an event that isn't there is understood; no text leaves here.
            func completed() throws -> Completed {
                if isError == true {
                    let isGone = text.trimmingCharacters(in: .whitespacesAndNewlines) == GoogleAssistantConnection.eventNotFound
                    throw isGone ? GoogleAssistantError.eventNotFound : .toolFailed
                }
                guard let value = structuredContent ?? (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) else {
                    throw GoogleAssistantError.unreadableAnswer
                }
                return Completed(value: value, serverTime: serverTime)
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
