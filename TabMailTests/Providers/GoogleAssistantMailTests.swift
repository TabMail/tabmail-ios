/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// What the assistant's archive and trash send to Google, and how each answer is read.
@Suite("The assistant's archive and trash at Google")
struct GoogleAssistantMailTests {
    typealias Connection = GoogleAssistantConnectionTests
    typealias Server = GoogleAssistantConnectionTests.Server

    static let actions: [AssistantMailAction] = [.archive, .trash]
    static let asks = Connection.question()

    private static func mail(_ server: Server) -> GoogleAssistantMail {
        GoogleAssistantMail(accountId: "account", connection: server.connection)
    }

    /// Tool name and arguments of each request that went out.
    private static func sent(_ server: Server) throws -> [(tool: String, arguments: NSDictionary)] {
        try server.sent.map {
            let params = try Connection.params($0)
            return (try #require(params["name"] as? String), try #require(params["arguments"] as? NSDictionary))
        }
    }

    private static func name(_ answer: AssistantMailAnswer) -> String {
        switch answer {
        case .done: "done"
        case .asks: "asks"
        case .refused(let refusal): "refused \(refusal)"
        case .unclear: "unclear"
        }
    }

    @Test("An archive takes away INBOX, and UNREAD when it marks as read; nothing is added", arguments: [true, false])
    func archive(marksRead: Bool) async throws {
        let server = Server { _ in Connection.answer(#"{"structuredContent":{}}"#) }
        #expect(Self.name(await Self.mail(server).request(.archive, messageId: "m1", marksRead: marksRead)) == "done")
        let sent = try Self.sent(server)
        #expect(sent.map(\.tool) == ["update_message_labels"])
        #expect(sent.first?.arguments == ["messageId": "m1", "removeLabelIds": marksRead ? ["INBOX", "UNREAD"] : ["INBOX"]])
    }

    @Test("A trash names the email only, and marking as read afterwards takes away UNREAD only")
    func trash() async throws {
        let server = Server { _ in Connection.answer(#"{"structuredContent":{}}"#) }
        #expect(Self.name(await Self.mail(server).request(.trash, messageId: "m1", marksRead: true)) == "done")
        await Self.mail(server).markRead(messageId: "m1")
        let sent = try Self.sent(server)
        #expect(sent.map(\.tool) == ["trash_message", "update_message_labels"])
        #expect(sent.first?.arguments == ["messageId": "m1"])
        #expect(sent.last?.arguments == ["messageId": "m1", "removeLabelIds": ["UNREAD"]])
    }

    @Test("The user's yes sends the same call once more", arguments: actions)
    func allowed(action: AssistantMailAction) async throws {
        let server = Server { $0 == 1 ? Self.asks : Connection.answer(#"{"structuredContent":{}}"#) }
        guard case .asks(let open) = await Self.mail(server).request(action, messageId: "m1", marksRead: true) else {
            Issue.record("no question")
            return
        }
        #expect(server.sent.count == 1)
        let yes = try #require(open.question.choices.first { $0.id != GoogleQuestion.declineId })
        #expect(Self.name(await open.answer(yes)) == "done")
        let sent = try Self.sent(server)
        #expect(sent.count == 2)
        #expect(sent.first?.tool == sent.last?.tool)
        #expect(sent.first?.arguments == sent.last?.arguments)
    }

    @Test("Only what proves that nothing was changed is a refusal", arguments: [
        (400, "refused other"), (403, "refused other"), (404, "refused other"), (302, "refused other"),
        (429, "refused tooManyRequests"), (401, "refused signInNeeded"),
        (408, "unclear"), (409, "unclear"), (500, "unclear"), (503, "unclear"),
    ])
    func statuses(status: Int, expected: String) async {
        for action in Self.actions {
            let first = Server { _ in .json(raw: "{}", statusCode: status) }
            #expect(Self.name(await Self.mail(first).request(action, messageId: "m1", marksRead: true)) == expected)

            let second = Server { $0 == 1 ? Self.asks : .json(raw: "{}", statusCode: status) }
            guard case .asks(let open) = await Self.mail(second).request(action, messageId: "m1", marksRead: true) else {
                Issue.record("no question")
                continue
            }
            #expect(Self.name(await open.answer(open.question.choices[0])) == expected)
        }
    }

    @Test("A tool error, an unreadable answer and a server's own error number leave it unclear", arguments: [
        #"{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"no"}]}}"#,
        #"{"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#,
        #"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"no"}}"#,
        "not JSON",
    ])
    func unclear(body: String) async {
        let server = Server { _ in .json(raw: body) }
        #expect(Self.name(await Self.mail(server).request(.trash, messageId: "m1", marksRead: true)) == "unclear")
    }

    @Test("Without a connection nothing was changed; a connection that breaks leaves it unclear", arguments: [
        (URLError.Code.notConnectedToInternet, "refused noConnection"), (.cannotConnectToHost, "refused noConnection"),
        (.networkConnectionLost, "unclear"), (.timedOut, "unclear"),
    ])
    func connection(code: URLError.Code, expected: String) async {
        let connection = GoogleAssistantConnection(accessToken: { _, _ in throw URLError(code) }, calls: GoogleAssistantCalls(accountId: "none"))
        let mail = GoogleAssistantMail(accountId: "account", connection: connection)
        #expect(Self.name(await mail.request(.archive, messageId: "m1", marksRead: true)) == expected)
    }

    @Test("At the phone's own limit nothing new goes out and the card says why; what is under way is finished", arguments: actions)
    func usedUp(action: AssistantMailAction) async throws {
        let server = Server { $0 == 1 ? Self.asks : Connection.answer(#"{"structuredContent":{"id":"m1","labelIds":["TRASH"]}}"#) }
        guard case .asks(let open) = await Self.mail(server).request(action, messageId: "m1", marksRead: true) else {
            Issue.record("no question")
            return
        }
        GoogleAssistantCallsTests.fill(server.calls, GoogleAssistantCalls.limit, .mail)
        guard case .refused(.usedUp(let why)) = await Self.mail(server).request(action, messageId: "m2", marksRead: true) else {
            Issue.record("no refusal of its own")
            return
        }
        #expect(why.hasPrefix("the assistant has used up its requests to Gmail for now. It works again on "))
        #expect(server.sent.count == 1, "nothing was sent for it")

        #expect(Self.name(await open.answer(open.question.choices[0])) == "done")
        #expect(await Self.mail(server).place(of: "m1") == .trash)
        await Self.mail(server).markRead(messageId: "m1")
        #expect(server.sent.count == 4)

        // The reserve ends too. No reading is no answer about the change: `staysUnclear` shows what the user reads then.
        GoogleAssistantCallsTests.fill(server.calls, GoogleAssistantCalls.reserve, .mail)
        #expect(await Self.mail(server).place(of: "m1") == nil)
        #expect(server.sent.count == 4)
    }

    @Test("Where an email is comes from its labels alone", arguments: [
        (#"{"id":"m1","labelIds":["INBOX","UNREAD"]}"#, AssistantMailPlace.inbox),
        (#"{"id":"m1","labelIds":["TRASH"]}"#, .trash), (#"{"id":"m1","labelIds":["INBOX","TRASH"]}"#, .trash),
        (#"{"id":"m1","labelIds":["Label_1"]}"#, .elsewhere), (#"{"id":"m1"}"#, .elsewhere),
        (#"{"id":"m2","labelIds":[]}"#, nil), (#"{}"#, nil),
    ] as [(String, AssistantMailPlace?)])
    func place(message: String, expected: AssistantMailPlace?) async throws {
        let server = Server { _ in Connection.answer(#"{"structuredContent":\#(message)}"#) }
        #expect(await Self.mail(server).place(of: "m1") == expected)
        let sent = try Self.sent(server)
        #expect(sent.map(\.tool) == ["get_message"])
        #expect(sent.first?.arguments == ["messageId": "m1", "messageFormat": "METADATA_ONLY"])
    }

    @Test("A question about the reading, an error or no answer says nothing about the place")
    func noPlace() async {
        for reply in [Self.asks, Connection.answer(#"{"isError":true,"content":[]}"#), .json(raw: "{}", statusCode: 404)] {
            let server = Server { _ in reply }
            #expect(await Self.mail(server).place(of: "m1") == nil)
            #expect(server.sent.count == 1)
        }
    }
}
