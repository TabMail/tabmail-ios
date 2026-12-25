/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

// Which chats are open on the screen (`ChatPillState.chatShows`): the assistant sends nothing that only Google asks
// about for a closed one, and a question of Google's doesn't outlive the open chat.

@Suite("The open chat", .serialized, .processGlobalState)
@MainActor
struct OpenChatTests {
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    nonisolated static let question = GoogleQuestion(.dictionary(["approval_choice": .dictionary(["params": .dictionary([
        "message": .string("Google's own text"),
        "requestedSchema": .dictionary(["properties": .dictionary(["approval_choice": .dictionary([
            "title": .string("Allow TabMail to change this message?"),
            "enum": .array([.string("ALLOW_ONCE"), .string("DENY_ONCE")]),
            "enumNames": .array([.string("Allow once"), .string("Don't allow")]),
        ])])]),
    ])])]))!

    private func eventually(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "\(what)")
    }

    @Test("Two chats can be open, one over the other: each counts for itself, and idle clean-up keeps both")
    func twoOpenChats() throws {
        let store = ChatPillState(), below = "message:acc1:below", above = "message:acc1:above"
        let (first, second, third) = (UUID(), UUID(), UUID())
        let session = store.session(for: below), sink = SessionUISink(session: session)
        func card() -> Confirmation {
            let card = Confirmation(
                action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
                onRespond: { _ in }, responseState: Confirmation.ResponseState(), question: Self.question)
            sink.deliverConfirmation(card)
            return card
        }

        store.chatShows([below], in: first)
        let open = card()
        store.chatShows([above], in: second)
        store.evictIdleSessions(maxIdleSeconds: 0)
        #expect(store.session(for: below) === session)
        #expect(sink.isOpen && SessionUISink(session: store.session(for: above)).isOpen)
        store.chatShows([], in: second)
        #expect(sink.isOpen)
        #expect(!open.responseState.responded, "the other chat's closing ends no card here")

        // The same chat in a second view: it is open until both are closed. Closing twice counts once.
        store.chatShows([below], in: third)
        store.chatShows([], in: first)
        store.chatShows([], in: first)
        #expect(sink.isOpen && !open.responseState.responded)
        store.chatShows([], in: third)
        #expect(!sink.isOpen && open.responseState.stopped)
    }

    @Test("An email that gets a new id keeps its chat open, and the question in it stays")
    func rekeyedWhileOpen() {
        let store = ChatPillState(), place = UUID()
        let old = ChatStore.messageSessionId(accountId: "acc1", stableId: "old@example.com")
        let new = ChatStore.messageSessionId(accountId: "acc1", stableId: "new@example.com")
        let session = store.session(for: old), sink = SessionUISink(session: session)
        let card = Confirmation(
            action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }, responseState: Confirmation.ResponseState(), question: Self.question)
        sink.deliverConfirmation(card)
        store.chatShows([old], in: place)
        store.followRekeyedEmails([HeaderRekeyRecord(
            oldHeaderId: "acc1:INBOX:100", newHeaderId: "acc1:INBOX:200", newProviderMessageId: "200",
            carriesProviderAuthority: false,
            stableIds: StableIds(accountId: "acc1", old: "old@example.com", new: "new@example.com"))])
        store.chatShows([new], in: place)
        #expect(sink.isOpen && !card.responseState.responded)
        store.chatShows([], in: place)
        #expect(!sink.isOpen && card.responseState.stopped)
    }

    @Test("A chat with several keys is open under each of them, and a key it no longer shows is closed")
    func severalKeys() {
        let store = ChatPillState(), place = UUID(), first = "thread:acc1:first", second = "thread:acc2:second"
        let sink = SessionUISink(session: store.session(for: first))
        let other = SessionUISink(session: store.session(for: second))
        let card = Confirmation(
            action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }, responseState: Confirmation.ResponseState(), question: Self.question)
        store.chatShows([first], in: place)
        sink.deliverConfirmation(card)
        #expect(sink.isOpen && !other.isOpen)
        store.chatShows([second, first], in: place)
        #expect(sink.isOpen && other.isOpen && !card.responseState.responded, "the question is still in the chat")
        store.evictIdleSessions(maxIdleSeconds: 0)
        #expect(SessionUISink(session: store.session(for: first)).isOpen, "an open chat stays in memory under each key")
        store.chatShows([second], in: place)
        #expect(!sink.isOpen && other.isOpen && card.responseState.stopped)
    }

    @Test("Opening or closing one chat leaves the question in a chat that no view shows")
    func questionInAClosedChat() {
        let store = ChatPillState(), place = UUID()
        let sink = SessionUISink(session: store.session(for: "message:acc1:closed"))
        // Google asks after its chat was closed: the question waits there.
        let card = Confirmation(
            action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }, responseState: Confirmation.ResponseState(), question: Self.question)
        sink.deliverConfirmation(card)
        store.chatShows(["message:acc1:other"], in: place)
        #expect(!sink.isOpen && !card.responseState.stopped, "another chat opened")
        store.chatShows([], in: place)
        #expect(!card.responseState.stopped, "another chat closed")
    }

    @Test("A newer email from another account joins the open chat: the question in it stays until the chat closes")
    func aNewerEmailJoins() async throws {
        typealias Pills = ChatFieldWordsRuntimeTests
        let (pool, directory, previous) = try ThreadChatTests.install()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let store = ChatPillState.shared
        store.removeAllSessions()
        defer { store.removeAllSessions() }
        let (older, newer) = ThreadChatTests.twoKeyThread("open")
        try ThreadChatTests.insert(older, pool: pool)
        // Read anew each time: a chat that opens drops the idle ones from memory.
        @MainActor func isOpen(_ email: MessageHeader) -> Bool {
            SessionUISink(session: store.session(for: ChatThreadKey.key(for: email))).isOpen
        }
        let host = Pills.Host(older, expanded: true)
        let pill = try await Pills.mount(Pills.PillView(host: host, replyField: false))
        try await eventually("the chat is open") { isOpen(older) && !isOpen(newer) }
        let session = store.session(for: ChatThreadKey.key(for: older))
        let asked = Task {
            await Confirmation.askGoogle(
                Self.question, action: .archive,
                emails: [.init(numericId: 1, subject: "Planning", from: "Ann", date: nil)],
                via: SessionUISink(session: session)).choice
        }
        try await eventually("the card shows") { !session.chatMessages.isEmpty }
        let card = try #require(session.chatMessages.first?.actionConfirmation)

        try ThreadChatTests.insert(newer, pool: pool)
        host.message = newer
        try await eventually("the chat is about the newer email") { isOpen(newer) }
        #expect(isOpen(older) && !card.responseState.stopped, "the question ended without a tap")

        host.expanded = false
        try await eventually("closed") { !isOpen(older) && !isOpen(newer) }
        try #require(card.responseState.stopped, "the question outlived the chat")
        #expect(await asked.value == nil)

        // Opened on the newer email: the older one's requests go on in it too.
        host.expanded = true
        try await eventually("open under both keys") { isOpen(older) && isOpen(newer) }
        pill.close()
        try await eventually("gone with its screen") { !isOpen(older) && !isOpen(newer) }
    }

    @Test("The chat view on screen reports its chat: opened, moved to another email, closed, and gone")
    func theChatViewReports() async throws {
        typealias Pills = ChatFieldWordsRuntimeTests
        try await Pills.withDatabase { _ in
            let first = Pills.header("open-1", thread: "open-thread-A"), second = Pills.header("open-2", thread: "open-thread-B")
            // Read anew each time: a chat that opens drops the idle ones from memory.
            @MainActor func isOpen(_ email: MessageHeader) -> Bool {
                SessionUISink(session: ChatPillState.shared.session(for: ChatThreadKey.key(for: email))).isOpen
            }
            @MainActor func shows(_ open: [Bool], _ what: String) async throws {
                try await eventually(what) { [isOpen(first), isOpen(second)] == open }
            }
            let host = Pills.Host(first)
            let pill = try await Pills.mount(Pills.PillView(host: host, replyField: false))
            try await shows([false, false], "mounted closed")
            host.expanded = true
            try await shows([true, false], "opened")
            host.message = second
            try await shows([false, true], "moved to another email")
            host.expanded = false
            try await shows([false, false], "closed")
            pill.close()

            // Mounted open, as when a chat's screen opens with it, and gone with its screen.
            let open = try await Pills.mount(Pills.PillView(host: Pills.Host(first, expanded: true), replyField: false))
            try await shows([true, false], "mounted open")
            open.close()
            try await shows([false, false], "gone with its screen")
        }
    }

    @Test("Closing the chat ends an open question, and only that chat counts as open")
    func closingTheChat() async throws {
        let place = UUID()
        let key = "open-chat-\(UUID().uuidString)", store = ChatPillState.shared
        defer { store.removeSession(for: key) }
        let session = store.session(for: key), sink = SessionUISink(session: session)
        #expect(!sink.isOpen)
        store.chatShows([key], in: place)
        #expect(sink.isOpen)

        let asked = Task {
            await Confirmation.askGoogle(
                Self.question, action: .archive,
                emails: [.init(numericId: 1, subject: "Planning", from: "Ann", date: nil)], via: sink).choice
        }
        try await eventually("the card shows") { !session.chatMessages.isEmpty }
        // The app's own card waits for its answer, also when the chat is opened again.
        let own = Confirmation(
            action: .calendarEventDelete, emails: [], contacts: [], calendarEvents: [], templates: [], onRespond: { _ in },
            responseState: Confirmation.ResponseState(), step: .init(number: 1, count: 2))
        sink.deliverConfirmation(own)
        store.chatShows([], in: place)
        #expect(!own.responseState.responded && !own.responseState.stopped)
        let card = try #require(session.chatMessages.first?.actionConfirmation)
        try #require(card.responseState.stopped, "the question outlived the chat")
        #expect(await asked.value == nil)
        #expect(!sink.isOpen)
        card.choose(Self.question.choices[0])
        #expect(card.responseState.choice == nil)
    }
}
