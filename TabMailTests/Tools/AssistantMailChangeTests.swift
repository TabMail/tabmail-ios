/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// `email_archive` and `email_delete` on an account whose mail service has a server for assistants: one card and one
/// tap per email, nothing in the mail queue, and nothing said that isn't known.
@Suite("The assistant's archive and delete on a server for assistants", .serialized, .processGlobalState)
@MainActor
struct AssistantMailChangeTests {
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    // MARK: - Fakes

    /// The server. It asks about every change unless told otherwise, and records what reached it.
    final class Server: AssistantMail {
        enum Call: Equatable {
            case request(AssistantMailAction, String, marksRead: Bool)
            case answer(String, String)
            case decline(String)
            case markRead(String)
            case place(String)
        }
        struct State {
            var calls: [Call] = []
            var signIn: String? = "sign-in 1"
            var first: [String: AssistantMailAnswer] = [:]
            var afterAllow: [String: AssistantMailAnswer] = [:]
            var places: [String: [AssistantMailPlace?]] = [:]
        }
        let state = Mutex(State())
        /// Runs inside the answer to the user's yes, before the server replies.
        let onAnswer: (@Sendable () async -> Void)?
        /// Runs inside the first request, before the server replies.
        let onRequest: (@Sendable () async -> Void)?
        /// Runs each time the app looks where the email is, before the server replies.
        let onPlace: (@Sendable () async -> Void)?

        init(
            onAnswer: (@Sendable () async -> Void)? = nil, onRequest: (@Sendable () async -> Void)? = nil,
            onPlace: (@Sendable () async -> Void)? = nil
        ) {
            self.onAnswer = onAnswer
            self.onRequest = onRequest
            self.onPlace = onPlace
        }

        var calls: [Call] { state.withLock { $0.calls } }
        var requested: [String] {
            calls.compactMap { if case .request(_, let id, _) = $0 { id } else { nil } }
        }
        var answered: [String] { calls.compactMap { if case .answer(let id, _) = $0 { id } else { nil } } }

        let inboxPath = "INBOX"
        func folderPath(after action: AssistantMailAction) -> String { action == .archive ? "ALL" : "TRASH" }
        func signIn() async -> String? { state.withLock { $0.signIn } }

        func request(_ action: AssistantMailAction, messageId: String, marksRead: Bool) async -> AssistantMailAnswer {
            let first = state.withLock { state in
                state.calls.append(.request(action, messageId, marksRead: marksRead))
                return state.first[messageId]
            }
            await onRequest?()
            if let first { return first }
            return .asks(AssistantMailQuestion(
                question: AssistantMailChangeTests.question,
                answer: { choice in
                    self.state.withLock { $0.calls.append(.answer(messageId, choice.id)) }
                    await self.onAnswer?()
                    return self.state.withLock { $0.afterAllow[messageId] ?? .done }
                },
                decline: { self.state.withLock { $0.calls.append(.decline(messageId)) } }))
        }
        func markRead(messageId: String) async { state.withLock { $0.calls.append(.markRead(messageId)) } }
        func place(of messageId: String) async -> AssistantMailPlace? {
            await onPlace?()
            return state.withLock { state in
                state.calls.append(.place(messageId))
                guard state.places[messageId]?.isEmpty == false else { return nil }
                return state.places[messageId]?.removeFirst()
            }
        }
    }

    @MainActor
    final class Chat: AgentUISink {
        var isOpen = true
        var cards: [Confirmation] = []
        var notes: [String] = []
        /// Called for each card with something to tap.
        var onCard: (Confirmation, Int) -> Void = { card, _ in Chat.allow(card) }
        private var asked = 0

        func deliverConfirmation(_ confirmation: Confirmation) {
            cards.append(confirmation)
            guard !confirmation.responseState.responded else { return }
            asked += 1
            onCard(confirmation, asked)
        }
        func deliverNote(_ text: String) { notes.append(text) }

        static func allow(_ card: Confirmation) { choose(card, 0) }
        static func refuse(_ card: Confirmation) { choose(card, 1) }
        private static func choose(_ card: Confirmation, _ index: Int) {
            if let question = card.question { return card.choose(question.choices[index]) }
            card.responseState.responded = true
            card.responseState.accepted = index == 0
            card.onRespond(index == 0)
        }
        var outcomes: [String?] { cards.map(\.responseState.outcome) }
        /// The first line of each card.
        var headlines: [String] { cards.map { ActionConfirmationCard(confirmation: $0).headerText } }
    }

    nonisolated static let question = GoogleQuestion(.dictionary(["approval_choice": .dictionary(["params": .dictionary([
        "message": .string("Google's own text"),
        "requestedSchema": .dictionary(["properties": .dictionary(["approval_choice": .dictionary([
            "title": .string("Allow TabMail to change this message?"),
            "enum": .array([.string("ALLOW_ONCE"), .string("DENY_ONCE")]),
            "enumNames": .array([.string("Allow once"), .string("Don't allow")]),
        ])])]),
    ])])]))!

    // MARK: - Setup

    struct Setup {
        let action: AssistantMailAction
        let accountId = "assistant-mail-\(UUID().uuidString)"
        let db: DatabaseQueue
        let translator = MockChatIdTranslator()
        let server: Server
        let chat: Chat
        let synced = Counter()
        let offered = Counter()
        let undone = Undone()
        /// What the user does when the chat offers the missing sign-in: nil is a no.
        var signsInAs: String?
        /// What else happens while Google's sign-in page is open, in the request's own task.
        var whileSigningIn: @MainActor @Sendable () -> Void = {}
        var isActive: @MainActor @Sendable () -> Bool = { true }

        final class Counter: Sendable {
            let value = Mutex<[String]>([])
            var ids: [String] { value.withLock { $0 } }
        }
        final class Undone: Sendable {
            let value = Mutex<(asked: [AssistantMailUndo], end: AssistantMailUndo.End)>(([], .done))
        }

        @MainActor
        init(_ action: AssistantMailAction, emails count: Int = 1, server: Server = Server(), isRead: Bool = false) async throws {
            self.action = action
            self.server = server
            chat = Chat()
            db = try TestDatabase.make()
            try TestDatabase.insertAccount(db, id: accountId, email: "ann@example.com")
            try TestDatabase.insertFolder(db, accountId: accountId)
            for number in 1...count { try await add(number, isRead: isRead) }
        }

        func add(_ number: Int, isRead: Bool = false, folder: String = "INBOX") async throws {
            if folder != "INBOX" { try TestDatabase.insertFolder(db, name: folder, path: folder, role: .custom, accountId: accountId) }
            let header = try TestDatabase.insertMessageHeader(
                db, messageId: "m\(number)", subject: "Subject \(number)", folderId: "\(accountId):\(folder)",
                accountId: accountId, folderPath: folder, isInInbox: folder == "INBOX", isRead: isRead)
            await translator.seed(number, realId: header.id)
        }

        /// A move by hand as Gmail's rows keep it until a listing names the email: another folder, the same id.
        func moveByHand(_ headerId: String, to folder: String) throws {
            let folderId = "\(accountId):\(folder)"
            if try db.read({ try Folder.fetchOne($0, key: folderId) }) == nil {
                try TestDatabase.insertFolder(db, name: folder, path: folder, role: .custom, accountId: accountId)
            }
            try db.write { db in
                let changed = try MessageHeader.filter(key: headerId).updateAll(
                    db, Column("folderId").set(to: folderId), Column("folderPath").set(to: folder),
                    Column("isInInbox").set(to: folder == "INBOX"))
                #expect(changed == 1)
            }
        }

        func headerId(_ number: Int) -> String {
            MessageIdentity.headerId(accountId: accountId, folderPath: "INBOX", messageId: "m\(number)")
        }

        var context: ToolContext {
            let (server, synced, offered, undone, own, signsInAs) = (server, synced, offered, undone, accountId, signsInAs)
            let whileSigningIn = whileSigningIn
            return ToolContext(db: db, translator: translator, assistantMail: AssistantMailSupport(
                mail: { $0.id == own ? server : nil },
                askToSignIn: { account, _ in
                    offered.value.withLock { $0.append(account.id) }
                    server.state.withLock { $0.signIn = signsInAs }
                    await whileSigningIn()
                    return signsInAs != nil
                },
                isActive: isActive,
                sync: { account in synced.value.withLock { $0.append(account.id) } },
                undo: { undo in undone.value.withLock { $0.asked.append(undo); return $0.end } },
                readingPause: .zero))
        }

        /// The tool's own output, whether it returned or was declined.
        @MainActor
        func run(_ ids: [Int]? = nil, sink: (any AgentUISink)? = nil) async throws -> [String: Any] {
            var numbers = ids ?? []
            if ids == nil { numbers = try await allIds() }
            let arguments: [String: JSONValue] = ["unique_ids": .array(numbers.map { .int($0) })]
            let invocation = ToolInvocation(uiSink: sink ?? chat)
            let output: String
            do {
                switch action {
                case .archive: output = try await EmailArchiveTool(context: context).execute(arguments: arguments, invocation: invocation)
                case .trash: output = try await EmailDeleteTool(context: context).execute(arguments: arguments, invocation: invocation)
                }
            } catch let declined as ToolDeclinedError {
                output = declined.output
            }
            #expect(!output.contains("Google's own text") && !output.contains("ALLOW_ONCE") && !output.contains("Allow once"))
            return try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        }

        private func allIds() async throws -> [Int] {
            let count = try await db.read { try MessageHeader.fetchCount($0) }
            return Array(1...count)
        }

        /// Nothing about the emails is written on the device.
        func expectNothingWritten() async throws {
            let (waiting, inInbox) = try await db.read { db in
                (try PendingOperation.fetchCount(db), try MessageHeader.filter(Column("isInInbox") == true).fetchCount(db))
            }
            #expect(waiting == 0)
            #expect(inInbox == (try await allIds()).count)
        }

        var done: String { action == .archive ? "Archived in Gmail" : "Moved to Trash in Gmail" }
        var unclear: String {
            action == .archive ? "I can't tell yet whether this was archived." : "I can't tell yet whether this was moved to Trash."
        }
        var asks: String { action == .archive ? "Archive this email?" : "Delete this email?" }
        var made: String { action == .archive ? "Archived this email" : "Deleted this email" }
        var notMade: String { action == .archive ? "Not archived" : "Not deleted" }
        /// The card after the second look didn't tell either.
        var notConfirmed: String { action == .archive ? "Archive not confirmed" : "Delete not confirmed" }
        static let cantConfirm = "TabMail couldn't confirm that the email was moved."
        var countKey: String { action == .archive ? "archived_count" : "deleted_count" }
        var moved: AssistantMailPlace { action == .archive ? .elsewhere : .trash }
    }

    private func eventually(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "\(what)")
    }

    nonisolated static let actions: [AssistantMailAction] = [.archive, .trash]

    // MARK: - One card, one tap

    @Test("Each email gets its own card, one after the other, and each yes moves exactly that one", arguments: actions)
    func oneCardEach(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 3)
        setup.chat.onCard = { card, number in
            #expect(setup.server.requested.count == number, "the next email waits for the answer before it")
            #expect(card.emails.map(\.subject) == ["Subject \(number)"])
            #expect(card.step == .init(number: number, count: 3))
            Chat.allow(card)
        }
        let result = try await setup.run()

        #expect(setup.server.answered == ["m1", "m2", "m3"])
        #expect(setup.chat.outcomes == [setup.done, setup.done, setup.done])
        #expect(result[setup.countKey] as? Int == 3)
        #expect(result["success"] as? Bool == true)
        #expect(setup.chat.notes.isEmpty)
        try await setup.expectNothingWritten()
        try await eventually("one sync per change") { setup.synced.ids == Array(repeating: setup.accountId, count: 3) }
    }

    @Test("The first line names the change that is sent, and how it ended, or that nobody knows",
          arguments: actions)
    func headline(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 3)
        setup.server.state.withLock {
            $0.afterAllow["m3"] = .unclear
            $0.places["m3"] = [nil, nil]
        }
        setup.chat.onCard = { card, number in
            #expect(setup.server.calls.last == .request(action, "m\(number)", marksRead: true))
            #expect(setup.chat.headlines.last == setup.asks)
            number == 2 ? Chat.refuse(card) : Chat.allow(card)
            #expect(setup.chat.headlines.last == setup.asks, "the tap is not yet a change")
        }
        _ = try await setup.run()
        #expect(setup.chat.headlines == [setup.made, setup.notMade, setup.notConfirmed])
        #expect(setup.chat.outcomes.last == Setup.cantConfirm)
    }

    @Test("After the yes on our own card its first line stays the question until the request has ended", arguments: actions)
    func ownCardWhileItRuns(action: AssistantMailAction) async throws {
        let chat = Mutex<Chat?>(nil), seen = Mutex<[String?]>([])
        let server = Server(onRequest: {
            await MainActor.run {
                guard let chat = chat.withLock({ $0 }) else { return }
                seen.withLock { $0 = chat.headlines + chat.outcomes }
            }
        })
        let setup = try await Setup(action, server: server)
        AssistantAsksFirst.fromNowOn(.mail, accountId: setup.accountId)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        chat.withLock { [shown = setup.chat] in $0 = shown }
        server.state.withLock { $0.first["m1"] = .done }
        _ = try await setup.run()
        #expect(seen.withLock { $0 } == [setup.asks, "Asking Google…"])
        #expect(setup.chat.headlines == [setup.made])
    }

    @Test("An archive marks as read in the same request, a delete in one of its own after it", arguments: actions)
    func marksRead(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        _ = try await setup.run()
        #expect(setup.server.calls.first == .request(action, "m1", marksRead: true))
        try await eventually("synced") { !setup.synced.ids.isEmpty }
        #expect(setup.server.calls.contains(.markRead("m1")) == (action == .trash))
    }

    @Test("With the setting off nothing is marked as read, and Undo marks nothing unread", arguments: actions)
    func marksNothingRead(action: AssistantMailAction) async throws {
        let key = AccountManager.markReadOnArchiveDeleteKey, before = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let setup = try await Setup(action)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.server.state.withLock { $0.first["m1"] = .done }
        _ = try await setup.run()
        try await eventually("synced") { !setup.synced.ids.isEmpty }
        #expect(setup.server.calls == [.request(action, "m1", marksRead: false)])
        await setup.chat.cards.first?.responseState.undo?()
        #expect(setup.undone.value.withLock { $0.asked.map(\.marksUnread) } == [false])
    }

    @Test("An email already read is not marked again, and Undo leaves it read", arguments: actions)
    func alreadyRead(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, isRead: true)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.server.state.withLock { $0.first["m1"] = .done }
        _ = try await setup.run()
        try await eventually("synced") { !setup.synced.ids.isEmpty }
        #expect(!setup.server.calls.contains(.markRead("m1")))
        await setup.chat.cards.first?.responseState.undo?()
        #expect(setup.undone.value.withLock { $0.asked.map(\.marksUnread) } == [false])
    }

    @Test("Don't allow changes nothing, also not to read, and the next email's turn comes", arguments: actions)
    func refused(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 2)
        setup.chat.onCard = { card, number in number == 1 ? Chat.refuse(card) : Chat.allow(card) }
        let result = try await setup.run()

        #expect(setup.server.answered == ["m2"])
        #expect(!setup.server.calls.contains(.markRead("m1")))
        #expect(setup.chat.outcomes == ["Nothing was changed.", setup.done])
        #expect(result["declined_ids"] as? [Int] == [1])
        #expect(result["success"] as? Bool == false)
        try await eventually("Google hears the no") { setup.server.calls.contains(.decline("m1")) }
    }

    // MARK: - What ends the rest

    @Test("Stop on the third of ten: the two allowed ones moved, no further call, and the chat says how many are untouched",
          arguments: actions)
    func stopOnThird(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 10)
        setup.chat.onCard = { card, number in number == 3 ? card.stop() : Chat.allow(card) }
        let result = try await setup.run()

        #expect(setup.server.answered == ["m1", "m2"])
        #expect(setup.server.requested == ["m1", "m2", "m3"])
        #expect(setup.chat.outcomes == [setup.done, setup.done, "Nothing was changed."])
        #expect(setup.chat.notes == ["7 of 10 emails were not touched."])
        #expect(result[setup.countKey] as? Int == 2)
        #expect(result["not_asked_ids"] as? [Int] == Array(4...10))
        #expect(result["success"] as? Bool == false)
    }

    @Test("A refusal ends the rest and says that nothing was changed", arguments: actions, [
        (AssistantMailRefusal.noConnection, "No connection, so nothing was changed."),
        (.tooManyRequests, "Google takes no more requests from TabMail right now. Nothing was changed."),
        (.signInNeeded, "The assistant isn't connected to Gmail. Nothing was changed."),
        (.usedUp("the assistant works again on a day"), "The assistant works again on a day. Nothing was changed."),
        (.other, "Nothing was changed."),
    ])
    func refusals(action: AssistantMailAction, refusal: (AssistantMailRefusal, String)) async throws {
        for afterAllow in [false, true] {
            let setup = try await Setup(action, emails: 3)
            setup.server.state.withLock {
                if afterAllow { $0.afterAllow["m1"] = .refused(refusal.0) } else { $0.first["m1"] = .refused(refusal.0) }
            }
            let result = try await setup.run()
            #expect(setup.server.requested == ["m1"])
            #expect(setup.chat.outcomes == [refusal.1])
            #expect(setup.chat.headlines == [setup.notMade])
            #expect(setup.chat.notes == ["2 of 3 emails were not touched."])
            #expect(result["not_changed_ids"] as? [Int] == [1])
            #expect(result["not_changed_message"] as? String == refusal.1, "the assistant hears why too")
            #expect(setup.synced.ids.isEmpty)
        }
    }

    @Test("An unclear answer is looked up, and only a clear sign of the change counts as done", arguments: actions)
    func unclearButMoved(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 2)
        setup.server.state.withLock {
            $0.afterAllow["m1"] = .unclear
            $0.places["m1"] = [.inbox, setup.moved]
        }
        let result = try await setup.run()
        #expect(setup.server.requested == ["m1", "m2"], "the change is not sent again")
        #expect(setup.chat.outcomes == [setup.done, setup.done])
        #expect(result[setup.countKey] as? Int == 2)
    }

    @Test("Still unclear: the card says so, nothing is sent again and the rest ends", arguments: actions, [
        [AssistantMailPlace.inbox, .inbox], [nil, nil],
    ] as [[AssistantMailPlace?]])
    func staysUnclear(action: AssistantMailAction, places: [AssistantMailPlace?]) async throws {
        let setup = try await Setup(action, emails: 3)
        setup.server.state.withLock {
            $0.afterAllow["m1"] = .unclear
            $0.places["m1"] = places
        }
        let result = try await setup.run()
        #expect(setup.server.requested == ["m1"])
        #expect(setup.server.calls.filter { $0 == .place("m1") }.count == 2)
        #expect(setup.chat.headlines == [setup.notConfirmed])
        #expect(setup.chat.outcomes == [Setup.cantConfirm], "no \"yet\": nobody looks again")
        #expect(setup.chat.notes == ["2 of 3 emails were not touched."])
        #expect(result["pending_ids"] as? [Int] == [1])
        #expect(result["cancelled"] == nil, "not known is not a no")
        #expect((result["pending_message"] as? String)?.contains("Do not repeat") == true)
        #expect(result[setup.countKey] as? Int == 0)
    }

    @Test("While Gmail is looked at again the card says that nobody knows yet, and no longer that Google is asked", arguments: actions)
    func whileItLooks(action: AssistantMailAction) async throws {
        let chat = Mutex<Chat?>(nil), seen = Mutex<[[String?]]>([])
        let server = Server(onPlace: {
            await MainActor.run {
                guard let chat = chat.withLock({ $0 }) else { return }
                seen.withLock { $0.append(chat.headlines + chat.outcomes) }
            }
        })
        let setup = try await Setup(action, server: server)
        chat.withLock { [shown = setup.chat] in $0 = shown }
        server.state.withLock { $0.afterAllow["m1"] = .unclear }
        _ = try await setup.run()
        #expect(seen.withLock { $0 } == [[setup.asks, setup.unclear], [setup.asks, setup.unclear]])
        #expect(setup.chat.outcomes == [Setup.cantConfirm])
    }

    @Test("In the Trash is not archived, and out of the inbox is not deleted", arguments: actions)
    func otherPlace(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        let other: AssistantMailPlace = action == .archive ? .trash : .elsewhere
        setup.server.state.withLock {
            $0.afterAllow["m1"] = .unclear
            $0.places["m1"] = [other, other]
        }
        _ = try await setup.run()
        #expect(setup.chat.outcomes == [Setup.cantConfirm])
    }

    @Test("Stop right after Allow once: the request runs to its end, the card says it, and nothing more is sent", arguments: actions)
    func stopAfterAllow(action: AssistantMailAction) async throws {
        let entered = AsyncStream<Void>.makeStream(), leave = AsyncStream<Void>.makeStream()
        let server = Server(onAnswer: {
            entered.continuation.yield()
            for await _ in leave.stream { break }
        })
        let setup = try await Setup(action, emails: 2, server: server)
        let request = Task { try await setup.run().count }
        for await _ in entered.stream { break }
        let card = try #require(setup.chat.cards.first)
        #expect(ActionConfirmationCard(confirmation: card).resultText == "Asking Google…")
        request.cancel()
        leave.continuation.yield()
        _ = try await request.value

        #expect(setup.chat.outcomes == [setup.done])
        #expect(server.requested == ["m1"])
        #expect(setup.chat.notes == ["1 of 2 emails were not touched."])
    }

    @Test("Stop while a card is open answers nothing, and the card closes", arguments: actions, [false, true])
    func cancelledWhileOpen(action: AssistantMailAction, ownCard: Bool) async throws {
        let setup = try await Setup(action, emails: 2)
        if ownCard { AssistantAsksFirst.fromNowOn(.mail, accountId: setup.accountId) }
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        let shown = AsyncStream<Void>.makeStream()
        setup.chat.onCard = { _, _ in shown.continuation.yield() }
        let request = Task { try await setup.run().count }
        for await _ in shown.stream { break }
        request.cancel()
        _ = try await request.value
        #expect(setup.server.calls == (ownCard ? [] : [.request(action, "m1", marksRead: true)]))
        #expect(setup.chat.outcomes == ["Nothing was changed."])
        #expect(setup.chat.headlines == [setup.notMade])
        #expect(setup.chat.cards.first?.responseState.responded == true)
    }

    // MARK: - Before anything is sent

    @Test("Without a chat, with the chat closed or the app in the background nothing is sent", arguments: actions, 0..<3)
    func notInFrontOfTheUser(action: AssistantMailAction, which: Int) async throws {
        var setup = try await Setup(action)
        if which == 1 { setup.chat.isOpen = false }
        if which == 2 { setup.isActive = { false } }
        struct NoChat: AgentUISink { @MainActor func deliverConfirmation(_ confirmation: Confirmation) {} }
        let result = try await which == 0 ? setup.run(sink: NoChat()) : setup.run()
        #expect(setup.server.calls.isEmpty)
        #expect(setup.chat.cards.isEmpty)
        #expect(setup.chat.notes == (which == 0 ? [] : ["Nothing was changed."]))
        #expect(result["cancelled"] as? Bool == true)
        try await setup.expectNothingWritten()
    }

    @Test("A chat that closes between two emails ends the rest", arguments: actions)
    func closedInBetween(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 3)
        setup.chat.onCard = { card, _ in
            Chat.allow(card)
            setup.chat.isOpen = false
        }
        _ = try await setup.run()
        #expect(setup.server.requested == ["m1"])
        #expect(setup.chat.notes == ["2 of 3 emails were not touched."])
    }

    @Test("Without the assistant's sign-in nothing is sent anywhere and nothing waits", arguments: actions)
    func notSignedIn(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        setup.server.state.withLock { $0.signIn = nil }
        let result = try await setup.run()
        #expect(setup.server.calls.isEmpty)
        #expect(setup.chat.notes.isEmpty, "the sign-in's own card has said it")
        #expect(setup.offered.ids == [setup.accountId])
        #expect(result["cancelled"] as? Bool == true)
        try await setup.expectNothingWritten()
    }

    @Test("Without the sign-in, a request for several emails says how many are untouched, and why", arguments: actions)
    func notSignedInForSeveral(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 3)
        setup.server.state.withLock { $0.signIn = nil }
        _ = try await setup.run()
        #expect(setup.chat.notes == ["The assistant isn't connected to Gmail. 3 of 3 emails were not touched."])
    }

    @Test("Stop, or a chat that closes, while the sign-in page is open: nothing is sent, also when the sign-in works",
          arguments: actions, [false, true])
    func endsDuringTheSignIn(action: AssistantMailAction, stops: Bool) async throws {
        var setup = try await Setup(action)
        setup.server.state.withLock { $0.signIn = nil }
        setup.signsInAs = "sign-in 2"
        setup.whileSigningIn = { [chat = setup.chat] in
            if stops { withUnsafeCurrentTask { $0?.cancel() } } else { chat.isOpen = false }
        }
        let request = Task { [setup] in try await setup.run()["not_asked_ids"] as? [Int] }
        #expect(try await request.value == [1])
        #expect(setup.offered.ids == [setup.accountId])
        #expect(setup.server.calls.isEmpty)
        #expect(setup.chat.cards.isEmpty)
        #expect(setup.chat.notes == ["Nothing was changed."], "the assistant is connected by now")
    }

    @Test("Another sign-in at the tap than at the question: nothing is answered", arguments: actions)
    func signInChanged(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        setup.chat.onCard = { card, _ in
            setup.server.state.withLock { $0.signIn = "sign-in 2" }
            Chat.allow(card)
        }
        _ = try await setup.run()
        #expect(setup.server.answered.isEmpty)
        #expect(setup.chat.outcomes == ["The assistant's sign-in changed in the meantime. Nothing was changed."])
    }

    @Test("Only an email in the inbox can be archived; the others go on")
    func notInInbox() async throws {
        let setup = try await Setup(.archive, emails: 2)
        let header = try TestDatabase.insertMessageHeader(
            setup.db, messageId: "m9", folderId: "\(setup.accountId):LABEL", accountId: setup.accountId,
            folderPath: "LABEL", isInInbox: false)
        await setup.translator.seed(9, realId: header.id)
        let result = try await setup.run([9, 1])
        #expect(setup.server.requested == ["m1"])
        #expect(setup.chat.outcomes == ["This email isn't in the inbox, so there is nothing to archive.", setup.done])
        #expect(setup.chat.headlines == ["Not archived", "Archived this email"])
        #expect(result["not_changed_ids"] as? [Int] == [9])
    }

    @Test("An email the assistant found under a label is archived when it is in the inbox too, and a change to either row wins")
    func underALabel() async throws {
        let setup = try await Setup(.archive)
        let label = try TestDatabase.insertMessageHeader(
            setup.db, messageId: "m1", folderId: "\(setup.accountId):LABEL", accountId: setup.accountId,
            folderPath: "LABEL", isInInbox: false)
        await setup.translator.seed(9, realId: label.id)
        for id in [setup.headerId(1), label.id] {
            defer { AccountManager.shared.removeOverlayEntries(ids: [id]) }
            AccountManager.shared.registerMutation(id: id, mutation: .init(isFlagged: true))
            _ = try await setup.run([9])
            #expect(setup.server.calls.isEmpty)
        }
        _ = try await setup.run([9])
        #expect(setup.server.answered == ["m1"])
        #expect(setup.chat.outcomes.last == setup.done)
    }

    @Test("An email that can't be found is named, and the others go on", arguments: actions)
    func unknownEmail(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        let result = try await setup.run([1, 99])
        #expect(result["success"] as? Bool == false)
        #expect(result["failed_ids"] as? [Int] == [99])
        #expect(result[setup.countKey] as? Int == 1)
        #expect(setup.server.answered == ["m1"])
    }

    enum UserChange: CaseIterable { case queued, onScreen }

    @Test("The user's own change to the same email wins, before the question and while its card is open",
          arguments: actions, UserChange.allCases)
    func userChangeWaits(action: AssistantMailAction, change: UserChange) async throws {
        for whileOpen in [false, true] {
            let setup = try await Setup(action, emails: 2)
            let id = setup.headerId(1)
            defer { AccountManager.shared.removeOverlayEntries(ids: [id]) }
            @MainActor func make() {
                switch change {
                case .queued:
                    let accountId = setup.accountId
                    #expect(throws: Never.self) {
                        try setup.db.write { db in
                            var operation = PendingOperation(
                                type: .markFlagged, messageIds: ["m1"], accountId: accountId, folderPath: "INBOX")
                            try operation.insert(db)
                        }
                    }
                case .onScreen:
                    AccountManager.shared.registerMutation(id: id, mutation: .init(isFlagged: true))
                }
            }
            if !whileOpen { make() }
            setup.chat.onCard = { card, number in
                if whileOpen, number == 1 { make() }
                Chat.allow(card)
            }
            _ = try await setup.run()
            #expect(setup.server.answered == ["m2"])
            #expect(setup.server.requested == (whileOpen ? ["m1", "m2"] : ["m2"]))
            #expect(setup.chat.outcomes == [
                "Your own change to this email is still waiting. Nothing was changed.", setup.done,
            ])
        }
    }

    @Test("An email moved into the inbox by hand is archived and deleted while its row still has its old folder's id",
          arguments: actions)
    func movedInByHand(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        try await setup.add(2, folder: "LABEL")
        let id = MessageIdentity.headerId(accountId: setup.accountId, folderPath: "LABEL", messageId: "m2")
        try setup.moveByHand(id, to: "INBOX")
        _ = try await setup.run([2])
        #expect(setup.server.answered == ["m2"])
        #expect(setup.chat.outcomes == [setup.done])
    }

    @Test("An email moved out of the inbox by hand has nothing to archive, though its row still has the inbox's id")
    func movedOutByHand() async throws {
        let setup = try await Setup(.archive)
        try setup.moveByHand(setup.headerId(1), to: "LABEL")
        _ = try await setup.run([1])
        #expect(setup.server.calls.isEmpty)
        #expect(setup.chat.outcomes == ["This email isn't in the inbox, so there is nothing to archive."])
    }

    enum Departure: CaseIterable { case gone, movedByHand }

    @Test("The email left its place while the card was open: nothing is answered", arguments: actions, Departure.allCases)
    func movedWhileOpen(action: AssistantMailAction, departure: Departure) async throws {
        let setup = try await Setup(action)
        let id = setup.headerId(1)
        setup.chat.onCard = { card, _ in
            #expect(throws: Never.self) {
                switch departure {
                case .gone: _ = try setup.db.write { try MessageHeader.deleteOne($0, key: id) }
                case .movedByHand: try setup.moveByHand(id, to: "LABEL")
                }
            }
            Chat.allow(card)
        }
        _ = try await setup.run([1])
        #expect(setup.server.requested == ["m1"])
        #expect(setup.server.answered.isEmpty)
        #expect(setup.synced.ids.isEmpty)
        #expect(setup.chat.outcomes == [action == .archive
            ? "This email isn't in the inbox, so there is nothing to archive."
            : "This email was moved in the meantime. Nothing was changed."])
    }

    @Test("The device's own data can't be read at the tap: nothing is answered", arguments: actions)
    func unreadableAtTheTap(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        setup.chat.onCard = { card, _ in
            #expect(throws: Never.self) { try setup.db.write { try $0.execute(sql: "DROP TABLE pendingOperation") } }
            Chat.allow(card)
        }
        _ = try await setup.run([1])
        #expect(setup.server.requested == ["m1"])
        #expect(setup.server.answered.isEmpty)
        #expect(setup.chat.outcomes == ["Nothing was changed."])
    }

    // MARK: - A change without a question

    @Test("Done without a question: the note is kept, the notice has Undo, and our own card asks first from then on",
          arguments: actions)
    func unasked(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 3)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.server.state.withLock { state in for id in ["m1", "m2", "m3"] { state.first[id] = .done } }
        setup.chat.onCard = { card, _ in
            #expect(card.question == nil, "the app's own card")
            #expect(AssistantAsksFirst.holds(.mail, accountId: setup.accountId))
            card.emails.first?.subject == "Subject 2" ? Chat.refuse(card) : Chat.allow(card)
        }
        let result = try await setup.run()

        #expect(setup.server.requested == ["m1", "m3"], "no request before the own card's yes")
        #expect(setup.chat.cards.count == 3)
        #expect(setup.chat.outcomes == [
            action == .archive ? "Archived without Google's question" : "Moved to Trash without Google's question",
            "Nothing was changed.", setup.done,
        ])
        #expect(setup.chat.headlines == [setup.made, setup.notMade, setup.made])
        #expect(setup.chat.cards.map { $0.responseState.undo != nil } == [true, false, false])
        #expect(result["declined_ids"] as? [Int] == [2])

        // The next request of the account, as after a restart: only the stored note is left of the first.
        try await setup.add(4)
        setup.chat.onCard = { card, _ in card.stop() }
        _ = try await setup.run([4])
        #expect(!setup.server.requested.contains("m4"))
    }

    @Test("Unclear and not asked about: once the change shows, the note is kept and the notice has Undo", arguments: actions)
    func unaskedAndUnclear(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.server.state.withLock {
            $0.first["m1"] = .unclear
            $0.places["m1"] = [setup.moved]
        }
        let result = try await setup.run()
        #expect(result[setup.countKey] as? Int == 1)
        #expect(AssistantAsksFirst.holds(.mail, accountId: setup.accountId))
        let state = try #require(setup.chat.cards.first).responseState
        #expect(state.outcome == (action == .archive ? "Archived without Google's question" : "Moved to Trash without Google's question"))
        setup.undone.value.withLock { $0.end = .userChangeWaits }
        await state.undo?()
        #expect(state.outcome == "Your own change to this email is still waiting. Nothing was changed.")
        #expect(state.undo == nil)
    }

    @Test("Our own card first, and Google asks too: both are answered, and the first one says why", arguments: actions)
    func bothAsk(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 2)
        AssistantAsksFirst.fromNowOn(.mail, accountId: setup.accountId)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.chat.onCard = { card, number in number == 4 ? Chat.refuse(card) : Chat.allow(card) }
        let result = try await setup.run()
        #expect(setup.chat.cards.map { $0.question != nil } == [false, true, false, true])
        #expect(setup.chat.cards.map(\.step?.number) == [1, 1, 2, 2])
        #expect(setup.chat.outcomes == ["Google asks too.", setup.done, "Google asks too.", "Nothing was changed."])
        #expect(setup.chat.headlines == [setup.asks, setup.made, setup.asks, setup.notMade])
        #expect(setup.server.answered == ["m1"], "a yes to our own card is no answer to Google's question")
        #expect(result["declined_ids"] as? [Int] == [2])
    }

    @Test("Stop on our own card ends the rest, and nothing was sent", arguments: actions)
    func stopOnOwnCard(action: AssistantMailAction) async throws {
        let setup = try await Setup(action, emails: 3)
        AssistantAsksFirst.fromNowOn(.mail, accountId: setup.accountId)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.chat.onCard = { card, _ in card.stop() }
        let result = try await setup.run()
        #expect(setup.server.calls.isEmpty)
        #expect(setup.chat.outcomes == ["Nothing was changed."])
        #expect(setup.chat.notes == ["2 of 3 emails were not touched."])
        #expect(result["not_changed_ids"] as? [Int] == [1])
        #expect(result["not_asked_ids"] as? [Int] == [2, 3])
    }

    enum WhileOwnCardOpen: CaseIterable { case changed, moved, otherSignIn }

    @Test("What happens while our own card is open counts at the tap: nothing is sent for that email",
          arguments: actions, WhileOwnCardOpen.allCases)
    func meanwhileOnOwnCard(action: AssistantMailAction, what: WhileOwnCardOpen) async throws {
        let setup = try await Setup(action, emails: 2)
        AssistantAsksFirst.fromNowOn(.mail, accountId: setup.accountId)
        let id = setup.headerId(1)
        defer {
            AssistantAsksFirst.forget(accountId: setup.accountId)
            AccountManager.shared.removeOverlayEntries(ids: [id])
        }
        setup.chat.onCard = { card, number in
            if number == 1 {
                switch what {
                case .changed: AccountManager.shared.registerMutation(id: id, mutation: .init(isFlagged: true))
                case .moved: #expect(throws: Never.self) { try setup.db.write { _ = try MessageHeader.deleteOne($0, key: id) } }
                case .otherSignIn: setup.server.state.withLock { $0.signIn = "sign-in 2" }
                }
            }
            Chat.allow(card)
        }
        let result = try await setup.run([1, 2])
        #expect(setup.server.requested == ["m2"])
        let expected = switch what {
        case .changed: "Your own change to this email is still waiting. Nothing was changed."
        case .moved where action == .archive: "This email isn't in the inbox, so there is nothing to archive."
        case .moved: "This email was moved in the meantime. Nothing was changed."
        case .otherSignIn: "The assistant's sign-in changed in the meantime. Nothing was changed."
        }
        #expect(setup.chat.outcomes.first == expected)
        #expect(result["not_changed_ids"] as? [Int] == [1])
    }

    @Test("The note is the account's and the mail's alone, and goes with the account")
    func forgotten() {
        let id = "assistant-mail-\(UUID().uuidString)"
        AssistantAsksFirst.fromNowOn(.mail, accountId: id)
        #expect(AssistantAsksFirst.holds(.mail, accountId: id))
        #expect(!AssistantAsksFirst.holds(.calendar, accountId: id) && !AssistantAsksFirst.holds(.mail, accountId: id + "2"))
        AssistantAsksFirst.forget(accountId: id)
        #expect(!AssistantAsksFirst.holds(.mail, accountId: id))
    }

    @Test("Undo is only the user's tap, takes back exactly that change, and stays when it fails", arguments: actions)
    func undo(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.server.state.withLock { $0.first["m1"] = .done }
        _ = try await setup.run()
        #expect(setup.undone.value.withLock { $0.asked.isEmpty }, "the request itself never undoes")

        let state = try #require(setup.chat.cards.first).responseState
        setup.undone.value.withLock { $0.end = .failed }
        await state.undo?()
        #expect(state.outcome == "Not moved back. Check your connection and try again.")
        #expect(setup.chat.headlines == [setup.made])
        setup.undone.value.withLock { $0.end = .done }
        await state.undo?()
        #expect(state.outcome == "Moved back to the inbox.")
        #expect(setup.chat.headlines == [setup.notMade])
        #expect(state.undo == nil)
        let asked = setup.undone.value.withLock { $0.asked }
        #expect(asked.map(\.account.id) == [setup.accountId, setup.accountId])
        let expected = AssistantMailUndo(
            account: try #require(asked.first).account, messageId: "m1", from: action == .archive ? "ALL" : "TRASH", to: "INBOX", marksUnread: true)
        #expect(asked == [expected, expected])
    }

    @Test("Undo of a delete puts the email back where it was, not into the inbox")
    func undoGoesBack() async throws {
        let setup = try await Setup(.trash)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        try await setup.add(2, folder: "Label_1")
        setup.server.state.withLock { $0.first["m2"] = .done }
        _ = try await setup.run([2])
        let state = try #require(setup.chat.cards.first).responseState
        await state.undo?()
        #expect(setup.undone.value.withLock { $0.asked.map(\.to) } == ["Label_1"])
        #expect(state.outcome == "Moved back.")
    }

    @Test("Undo goes over the account's own mail connection, and a change of the user's own wins")
    func undoOnTheAccount() async throws {
        let id = "assistant-mail-\(UUID().uuidString)", provider = MockEmailProvider()
        let account = try TestDatabase.insertAccount(TestDatabase.make(), id: id, email: "ann@example.com")
        let undo = AssistantMailUndo(account: account, messageId: "m1", from: "TRASH", to: "INBOX", marksUnread: true)
        #expect(await AccountManager.shared.undoAssistantChange(undo) == .failed, "not connected")

        await AccountManager.shared.registerProviderForTesting(accountId: id, provider: provider)
        let headerId = MessageIdentity.headerId(accountId: id, folderPath: "INBOX", messageId: "m1")
        AccountManager.shared.registerMutation(id: headerId, mutation: .init(isFlagged: true))
        #expect(await AccountManager.shared.undoAssistantChange(undo) == .userChangeWaits)
        #expect(await provider.movedIds.isEmpty)
        AccountManager.shared.removeOverlayEntries(ids: [headerId])

        await provider.setMoveThrows(URLError(.timedOut))
        let before = UserUnread.current()
        #expect(await AccountManager.shared.undoAssistantChange(undo) == .failed, "the move failed")
        #expect(await provider.markedUnreadIds.isEmpty, "what wasn't moved back isn't marked either")
        let nothingNoted = !UserUnread.wasSet(headerId, after: before)
        #expect(nothingNoted, "nor counts as the user's Unread")
        await provider.setMoveThrows(nil)

        #expect(await AccountManager.shared.undoAssistantChange(undo) == .done)
        // The try that failed, and the one that moved it.
        let moved = await provider.movedIds
        #expect(moved.map(\.ids) == [["m1"], ["m1"]])
        #expect(moved.map(\.from) == ["TRASH", "TRASH"])
        #expect(moved.map(\.to) == ["INBOX", "INBOX"])
        #expect(await provider.markedUnreadIds.map(\.ids) == [["m1"]])
        // An open screen can still show the email where it was before the Undo.
        for shownId in [headerId, MessageIdentity.headerId(accountId: id, folderPath: "TRASH", messageId: "m1")] {
            let isTheUsers = UserUnread.wasSet(shownId, after: before)
            #expect(isTheUsers, "\(shownId): an open screen's own mark as read leaves it alone (#1021)")
            UserUnread.forget(shownId)
        }
        await AccountManager.shared.unregisterProviderForTesting(accountId: id)
    }

    // MARK: - The open chat

    @Test("The chat closes, or the app leaves the screen, while the first request runs: no question is shown",
          arguments: actions, [false, true])
    func leftDuringTheRequest(action: AssistantMailAction, appLeaves: Bool) async throws {
        final class Screen: Sendable {
            let chat = Mutex<Chat?>(nil), active = Mutex(true)
        }
        let screen = Screen()
        let server = Server(onRequest: {
            if appLeaves { screen.active.withLock { $0 = false } } else { await MainActor.run { screen.chat.withLock { $0 }?.isOpen = false } }
        })
        var setup = try await Setup(action, emails: 2, server: server)
        screen.chat.withLock { [chat = setup.chat] in $0 = chat }
        setup.isActive = { screen.active.withLock { $0 } }
        let result = try await setup.run()
        #expect(server.requested == ["m1"])
        #expect(server.answered.isEmpty)
        #expect(setup.chat.cards.isEmpty)
        #expect(setup.chat.notes == ["2 of 2 emails were not touched."])
        #expect(result["not_asked_ids"] as? [Int] == [1, 2])
    }

    @Test("The chat closes after the yes on our own card and before Google's question: the card says nothing was changed",
          arguments: actions)
    func closedAfterOwnCard(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        AssistantAsksFirst.fromNowOn(.mail, accountId: setup.accountId)
        defer { AssistantAsksFirst.forget(accountId: setup.accountId) }
        setup.chat.onCard = { card, _ in
            Chat.allow(card)
            setup.chat.isOpen = false
        }
        _ = try await setup.run()
        #expect(setup.server.calls == [.request(action, "m1", marksRead: true)])
        #expect(setup.chat.outcomes == ["Nothing was changed."])
        #expect(setup.chat.headlines == [setup.notMade])
        #expect(setup.chat.notes.isEmpty, "the card has said it")
    }

    // MARK: - Every other account

    @Test("An account without such a server gets one card for all its emails, as before; a mixed request gets it first",
          arguments: actions)
    func others(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        let other = "assistant-mail-other-\(UUID().uuidString)"
        try TestDatabase.insertAccount(setup.db, id: other, email: "bob@example.com")
        try TestDatabase.insertFolder(setup.db, accountId: other)
        for number in 7...8 {
            let header = try TestDatabase.insertMessageHeader(
                setup.db, messageId: "m\(number)", subject: "Subject \(number)", folderId: "\(other):INBOX", accountId: other)
            await setup.translator.seed(number, realId: header.id)
        }
        setup.chat.onCard = { card, _ in Chat.refuse(card) }
        let result = try await setup.run([1, 7, 8])
        let card = try #require(setup.chat.cards.first)
        #expect(setup.chat.cards.count == 1, "a no to it ends the whole request")
        #expect(card.emails.map(\.subject) == ["Subject 7", "Subject 8"])
        #expect(card.step == nil && card.question == nil)
        #expect(result["cancelled"] as? Bool == true)
        #expect(setup.server.calls.isEmpty)
    }

    @Test("Unclear in both halves of a mixed request: the assistant hears about both")
    func bothUnclear() {
        var result: [String: Any] = ["pending_ids": [7], "pending_message": "1 email action(s) are still outstanding."]
        AssistantMailChange.Report(unclear: [1]).add(to: &result, verb: "archived")
        #expect(result["pending_ids"] as? [Int] == [7, 1])
        let message = result["pending_message"] as? String ?? ""
        #expect(message.hasPrefix("1 email action(s) are still outstanding. It is not known yet"))
    }

    @Test("An account that can't be read ends the request: nothing is asked, sent or put into the mail queue", arguments: actions)
    func unreadableAccount(action: AssistantMailAction) async throws {
        let setup = try await Setup(action)
        let id = setup.accountId
        try await setup.db.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "DELETE FROM account WHERE id = ?", arguments: [id])
        }
        await #expect(throws: AssistantMailChange.AccountUnreadable.self) { _ = try await setup.run() }
        #expect(setup.chat.notes == ["Nothing was changed."])
        #expect(setup.chat.cards.isEmpty)
        #expect(setup.server.calls.isEmpty)
        #expect(try await setup.db.read { try PendingOperation.fetchCount($0) } == 0)
    }

    @Test("After the sign-in the same request goes on, and the next email isn't asked about it again", arguments: actions)
    func signsIn(action: AssistantMailAction) async throws {
        var setup = try await Setup(action, emails: 2)
        setup.signsInAs = "sign-in 2"
        setup.server.state.withLock { $0.signIn = nil }
        _ = try await setup.run()
        #expect(setup.offered.ids == [setup.accountId])
        #expect(setup.server.answered == ["m1", "m2"])
        #expect(setup.chat.notes.isEmpty)
    }
}
