/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import Synchronization
@testable import TabMail

/// The chat a compose tool test asks from: the inbox's own chat, the host its pill stands for, and
/// the invocation of a turn sent there (ADR-IOS-053 Phase 2).
enum ComposeTestOrigin {
    static let inbox = ComposeOrigin(sessionKey: "inbox", screen: .inbox)
    static let inboxHost = AgentToolRouter.ComposeHost(screen: .inbox, sessionKeys: ["inbox"])
    static let invocation = ToolInvocation(composeOrigin: inbox)

    /// Runs `tool` with no compose origin for at most five seconds: a tool that waits for a card no
    /// screen can take throws `BoundedWait.DeadlineExpired`, so a regression fails instead of
    /// hanging the run.
    static func runWithoutOrigin(_ tool: any AgentTool, arguments: [String: JSONValue]) async throws -> String {
        let run = Task { try await tool.execute(arguments: arguments, invocation: .noninteractive) }
        guard let result = await BoundedWait.result(of: run, within: .seconds(5)) else {
            throw BoundedWait.DeadlineExpired()
        }
        return try result.get()
    }
}

/// Awaits a task for a bounded time. The task is cancelled at the deadline and the wait returns
/// nil even when the task ignores the cancellation, so a waiter left unresolved fails its test
/// instead of hanging the whole run.
enum BoundedWait {
    struct DeadlineExpired: Error {}

    static func result<T: Sendable, Failure: Error>(of task: Task<T, Failure>, within limit: Duration) async -> Result<T, Failure>? {
        let once = ResumeOnce<Result<T, Failure>?>()
        return await withCheckedContinuation { continuation in
            once.store(continuation)
            Task { once.resume(await task.result) }
            Task {
                try? await Task.sleep(for: limit)
                task.cancel()
                once.resume(nil)
            }
        }
    }

    private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
        private var continuation: CheckedContinuation<Value, Never>?
        private let lock = NSLock()

        func store(_ continuation: CheckedContinuation<Value, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func resume(_ value: Value) {
            let continuation: CheckedContinuation<Value, Never>? = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: value)
        }
    }
}

// MARK: - ComposeRequest Tests

@Suite("AgentToolRouter.ComposeRequest")
struct ComposeRequestTests {

    @Test("ComposeRequest has unique IDs")
    func uniqueIds() {
        let r1 = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [], cc: [], bcc: [],
            subject: nil, body: nil, origin: ComposeTestOrigin.inbox
        )
        let r2 = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [], cc: [], bcc: [],
            subject: nil, body: nil, origin: ComposeTestOrigin.inbox
        )
        #expect(r1.id != r2.id)
    }

    @Test("ComposeRequest stores compose mode fields")
    func composeMode() {
        let request = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil,
            to: ["alice@test.com", "bob@test.com"],
            cc: ["cc@test.com"], bcc: [],
            subject: "Meeting Notes", body: "<p>Hello</p>", origin: ComposeTestOrigin.inbox
        )
        #expect(request.to == ["alice@test.com", "bob@test.com"])
        #expect(request.cc == ["cc@test.com"])
        #expect(request.bcc.isEmpty)
        #expect(request.subject == "Meeting Notes")
        #expect(request.body == "<p>Hello</p>")
        #expect(request.replyTo == nil)
    }

    @Test("ComposeRequest reply mode")
    func replyMode() {
        let request = AgentToolRouter.ComposeRequest(
            mode: .reply, replyTo: nil,
            to: ["sender@test.com"], cc: [], bcc: [],
            subject: "Re: Original", body: nil, origin: ComposeTestOrigin.inbox
        )
        // Mode is a value type — just verify it was set
        switch request.mode {
        case .reply: break // expected
        default: Issue.record("Expected reply mode")
        }
    }

    @Test("ComposeRequest forward mode")
    func forwardMode() {
        let request = AgentToolRouter.ComposeRequest(
            mode: .forward, replyTo: nil,
            to: ["fwd@test.com"], cc: [], bcc: ["secret@test.com"],
            subject: "Fwd: Important", body: "See below", origin: ComposeTestOrigin.inbox
        )
        switch request.mode {
        case .forward: break // expected
        default: Issue.record("Expected forward mode")
        }
        #expect(request.bcc == ["secret@test.com"])
    }

    @Test("ComposeRequest Mode enum has three cases")
    func modeEnumCases() {
        // Exhaustive switch verifies all cases exist
        let modes: [AgentToolRouter.ComposeRequest.Mode] = [.compose, .reply, .forward]
        #expect(modes.count == 3)
    }
}

// MARK: - ActionConfirmation Type Tests

@Suite("AgentToolRouter.ActionConfirmation Types")
struct ActionConfirmationTypeTests {

    @Test("ActionType enum has all expected cases")
    func actionTypeCases() {
        let types: [AgentToolRouter.ActionConfirmation.ActionType] = [
            .archive, .delete, .contactEdit, .contactDelete,
            .calendarEventCreate, .calendarEventEdit, .calendarEventDelete,
        ]
        #expect(types.count == 7)
    }

    @Test("EmailDetail stores all fields")
    func emailDetailFields() {
        let detail = AgentToolRouter.ActionConfirmation.EmailDetail(
            numericId: 42,
            subject: "Important Email",
            from: "sender@test.com",
            date: Date(timeIntervalSince1970: 1710000000)
        )
        #expect(detail.numericId == 42)
        #expect(detail.subject == "Important Email")
        #expect(detail.from == "sender@test.com")
        #expect(detail.date != nil)
    }

    @Test("EmailDetail with nil date")
    func emailDetailNilDate() {
        let detail = AgentToolRouter.ActionConfirmation.EmailDetail(
            numericId: 1, subject: "Test", from: "a@b.com", date: nil
        )
        #expect(detail.date == nil)
    }

    @Test("ContactDetail stores fields and changes")
    func contactDetailFields() {
        var detail = AgentToolRouter.ActionConfirmation.ContactDetail(
            contactId: "c1", name: "Alice", email: "alice@test.com"
        )
        detail.changes = ["name: Bob → Alice", "email: old@test.com → alice@test.com"]
        #expect(detail.contactId == "c1")
        #expect(detail.name == "Alice")
        #expect(detail.changes.count == 2)
    }

    @Test("ContactDetail default changes is empty")
    func contactDetailDefaultChanges() {
        let detail = AgentToolRouter.ActionConfirmation.ContactDetail(
            contactId: "c1", name: "Bob", email: "bob@test.com"
        )
        #expect(detail.changes.isEmpty)
    }

    @Test("CalendarEventDetail stores all fields including attendees")
    func calendarEventDetailFields() {
        var detail = AgentToolRouter.ActionConfirmation.CalendarEventDetail(
            eventId: "e1", calendarId: "cal1", title: "Standup",
            startDate: Date(timeIntervalSince1970: 1710000000),
            endDate: Date(timeIntervalSince1970: 1710003600),
            isAllDay: false
        )
        detail.changes = ["title: Meeting → Standup"]
        detail.attendees = ["alice@test.com", "bob@test.com"]
        #expect(detail.eventId == "e1")
        #expect(detail.calendarId == "cal1")
        #expect(detail.title == "Standup")
        #expect(detail.isAllDay == false)
        #expect(detail.changes.count == 1)
        #expect(detail.attendees.count == 2)
    }

    @Test("CalendarEventDetail all-day event")
    func calendarEventAllDay() {
        let detail = AgentToolRouter.ActionConfirmation.CalendarEventDetail(
            eventId: "e2", calendarId: "cal1", title: "Holiday",
            startDate: Date(), endDate: Date(), isAllDay: true
        )
        #expect(detail.isAllDay == true)
    }

    @Test("CalendarEventDetail default changes and attendees are empty")
    func calendarEventDefaults() {
        let detail = AgentToolRouter.ActionConfirmation.CalendarEventDetail(
            eventId: "e1", calendarId: "c1", title: "T",
            startDate: Date(), endDate: Date(), isAllDay: false
        )
        #expect(detail.changes.isEmpty)
        #expect(detail.attendees.isEmpty)
    }
}

// MARK: - ResponseState Tests

@Suite("AgentToolRouter.ActionConfirmation.ResponseState")
struct ResponseStateTests {

    @Test("ResponseState initial values")
    @MainActor func initialValues() {
        let state = AgentToolRouter.ActionConfirmation.ResponseState()
        #expect(state.responded == false)
        #expect(state.accepted == false)
    }

    @Test("ResponseState can be set to accepted")
    @MainActor func setAccepted() {
        let state = AgentToolRouter.ActionConfirmation.ResponseState()
        state.responded = true
        state.accepted = true
        #expect(state.responded == true)
        #expect(state.accepted == true)
    }

    @Test("ResponseState can be set to declined")
    @MainActor func setDeclined() {
        let state = AgentToolRouter.ActionConfirmation.ResponseState()
        state.responded = true
        state.accepted = false
        #expect(state.responded == true)
        #expect(state.accepted == false)
    }
}


// MARK: - ActionConfirmation Identifiable Tests

@Suite("AgentToolRouter.ActionConfirmation Identifiable")
struct ActionConfirmationIdentifiableTests {

    @Test("ActionConfirmation has unique ID")
    @MainActor func uniqueId() {
        let c1 = AgentToolRouter.ActionConfirmation(
            action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }
        )
        let c2 = AgentToolRouter.ActionConfirmation(
            action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }
        )
        #expect(c1.id != c2.id)
    }

    @Test("ActionConfirmation stores correct action type and details")
    @MainActor func storesFields() {
        let emails = [
            AgentToolRouter.ActionConfirmation.EmailDetail(
                numericId: 1, subject: "S1", from: "a@b.com", date: nil
            ),
            AgentToolRouter.ActionConfirmation.EmailDetail(
                numericId: 2, subject: "S2", from: "c@d.com", date: Date()
            ),
        ]
        var responded = false
        let confirmation = AgentToolRouter.ActionConfirmation(
            action: .delete, emails: emails, contacts: [], calendarEvents: [], templates: [],
            onRespond: { accepted in responded = accepted }
        )

        switch confirmation.action {
        case .delete: break
        default: Issue.record("Expected delete action")
        }
        #expect(confirmation.emails.count == 2)
        #expect(confirmation.contacts.isEmpty)
        #expect(confirmation.calendarEvents.isEmpty)

        // Verify onRespond callback works
        confirmation.onRespond(true)
        #expect(responded == true)
    }

    @Test("ActionConfirmation ResponseState is shared reference")
    @MainActor func responseStateShared() {
        let confirmation = AgentToolRouter.ActionConfirmation(
            action: .archive, emails: [], contacts: [], calendarEvents: [], templates: [],
            onRespond: { _ in }
        )
        let state1 = confirmation.responseState
        let state2 = confirmation.responseState
        state1.responded = true
        state1.accepted = true
        // state2 is the same object
        #expect(state2.responded == true)
        #expect(state2.accepted == true)
    }
}

// MARK: - Sendable Conformance Tests

@Suite("AgentToolRouter Detail Sendable")
struct AgentToolRouterSendableTests {

    @Test("EmailDetail is Sendable across isolation boundaries")
    func emailDetailSendable() async {
        let detail = AgentToolRouter.ActionConfirmation.EmailDetail(
            numericId: 1, subject: "Test", from: "a@b.com", date: Date()
        )
        let result = await Task.detached {
            // Access from different isolation
            detail.numericId
        }.value
        #expect(result == 1)
    }

    @Test("ContactDetail is Sendable across isolation boundaries")
    func contactDetailSendable() async {
        var detail = AgentToolRouter.ActionConfirmation.ContactDetail(
            contactId: "c1", name: "Alice", email: "alice@test.com"
        )
        detail.changes = ["name changed"]
        let result = await Task.detached {
            detail.name
        }.value
        #expect(result == "Alice")
    }

    @Test("CalendarEventDetail is Sendable across isolation boundaries")
    func calendarEventDetailSendable() async {
        var detail = AgentToolRouter.ActionConfirmation.CalendarEventDetail(
            eventId: "e1", calendarId: "c1", title: "Standup",
            startDate: Date(), endDate: Date(), isAllDay: false
        )
        detail.attendees = ["alice@test.com"]
        let result = await Task.detached {
            detail.title
        }.value
        #expect(result == "Standup")
    }
}

// MARK: - Compose FIFO Queue Tests (ADR-IOS-030, taken by the asking screen per ADR-IOS-053 Phase 2)

/// Each test owns a fresh `AgentToolRouter` — no `.shared` access. This makes
/// the suite safe to run in parallel with anything else that touches the
/// singleton (compose tool tests, blocking-helper tests below, etc.). See
/// `EmailReplyToolTests` suite header for the original cross-suite flake story.
///
/// THE SYSTEM PROPERTIES pinned here: one compose window at a time, in FIFO order per screen
/// (ADR-IOS-030); and a request is only ever taken by the kind of screen that asked, showing the
/// chat that asked, whichever screens look first; a request whose screen is not showing never
/// holds another screen's request (ADR-IOS-053 Phase 2).
@Suite("AgentToolRouter Compose Queue")
@MainActor
struct AgentToolRouterComposeQueueTests {
    private static let chatKey = "thread:acc1:t-1"
    private static let chat = ComposeOrigin(sessionKey: chatKey, screen: .chat)
    private static let chatHost = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [chatKey])
    private static let inboxHost = ComposeTestOrigin.inboxHost

    /// Build a unique ComposeRequest for queue tests, asked from `origin`.
    private func makeRequest(_ subject: String, origin: ComposeOrigin = ComposeTestOrigin.inbox) -> AgentToolRouter.ComposeRequest {
        AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil,
            to: ["test@example.com"], cc: [], bcc: [],
            subject: subject, body: nil, origin: origin
        )
    }

    @Test("A request is taken at once by the screen that asked when no compose is on screen")
    func takenImmediatelyWhenIdle() {
        let router = AgentToolRouter()
        let req = makeRequest("First")

        router.enqueueCompose(req)
        let taken = router.takeCompose(for: Self.inboxHost)

        #expect(taken?.id == req.id)
        #expect(router.composeQueueDepth == 0)
        #expect(router.composeAwaitingAppear, "its window has not appeared yet")
    }

    /// A new email's chat asks about its loading photos only while its own card waits (ios#2181).
    @Test("A chat is told of a request it asked for while it waits, never of another chat's, a stopped or a taken one")
    func holdsComposeOnlyForTheChatThatAsked() {
        let router = AgentToolRouter()
        #expect(!router.holdsCompose(askedBy: Self.chatKey), "nothing waits")
        router.enqueueCompose(makeRequest("Another screen's"))
        #expect(!router.holdsCompose(askedBy: Self.chatKey), "another screen's request is not this chat's")
        let stopped = makeRequest("Stopped", origin: Self.chat)
        router.enqueueCompose(stopped)
        #expect(router.holdsCompose(askedBy: Self.chatKey), "its own request waits")
        #expect(stopped.outcomeState.tryResolve(.cancelled), "control: Stop ends it first")
        #expect(!router.holdsCompose(askedBy: Self.chatKey), "a stopped one no longer counts, still in the queue or not")
        router.enqueueCompose(makeRequest("Taken", origin: Self.chat))
        #expect(router.holdsCompose(askedBy: Self.chatKey), "control: the next one waits")
        #expect(router.takeCompose(for: Self.chatHost) != nil, "control: the chat takes it")
        #expect(!router.holdsCompose(askedBy: Self.chatKey), "a taken one no longer waits")
    }

    @Test("A request waits in the queue while a compose is on screen")
    func holdsWhenPresented() {
        let router = AgentToolRouter()
        // Simulate that a ComposeView is currently on screen (manual or agent).
        router.composePresentationDidBegin()

        let req = makeRequest("Held")
        router.enqueueCompose(req)

        let taken = router.takeCompose(for: Self.inboxHost)
        #expect(taken == nil, "nothing is taken while a compose is on screen")
        #expect(router.composeQueueDepth == 1)
    }

    /// Whether something is presented over the screen is asked of UIKit (`PresentedOverScreen`), so
    /// only when the answer decides: a request this screen asked for could open now.
    @Test("A screen with something over it takes nothing and changes nothing, and is asked only when it could take")
    func waitsWhileSomethingIsOverTheScreen() {
        let router = AgentToolRouter()
        var asked = 0
        func take(clear: Bool, for host: AgentToolRouter.ComposeHost = Self.inboxHost) -> AgentToolRouter.ComposeRequest? {
            router.takeCompose(for: host, screenIsClear: { asked += 1; return clear })
        }
        #expect(take(clear: true) == nil, "nothing is queued")
        let first = makeRequest("First")
        let second = makeRequest("Second")
        router.enqueueCompose(first)
        router.enqueueCompose(second)
        #expect(take(clear: true, for: Self.chatHost) == nil, "another screen's requests")
        #expect(asked == 0, "nothing to take: the screen is not asked")

        #expect(take(clear: false) == nil)
        #expect(asked == 1)
        #expect(router.composeQueueDepth == 2, "both stay in the queue")
        #expect(!router.composeAwaitingAppear, "no card is on its way, so nothing else is held")

        let opened = take(clear: true)
        #expect(opened?.id == first.id, "the oldest keeps its place")
        router.composePresentationDidBegin()
        let askedBefore = asked
        #expect(take(clear: true) == nil, "a compose is up")
        #expect(asked == askedBefore, "and decides without asking")
    }

    @Test("Offering the queue again moves the offer only while a request waits")
    func offersAgainOnlyWhileARequestWaits() {
        let router = AgentToolRouter()
        let idle = router.composeOffer
        router.offerQueuedCompose()
        #expect(router.composeOffer == idle, "nothing waits: no screen is woken")
        router.enqueueCompose(makeRequest("Held"))
        let queued = router.composeOffer
        router.offerQueuedCompose()
        #expect(router.composeOffer != queued, "every screen's pill looks again")
    }

    @Test("The queue is taken in FIFO order as each compose closes")
    func drainsFIFOOnDismiss() {
        let router = AgentToolRouter()
        router.composePresentationDidBegin()

        let r1 = makeRequest("First")
        let r2 = makeRequest("Second")
        let r3 = makeRequest("Third")
        router.enqueueCompose(r1)
        router.enqueueCompose(r2)
        router.enqueueCompose(r3)
        #expect(router.composeQueueDepth == 3)

        // The manual compose closes: the first request is taken, and its window appears.
        router.composePresentationDidEnd()
        let first = router.takeCompose(for: Self.inboxHost)
        #expect(first?.id == r1.id)
        router.composePresentationDidBegin()
        let whileFirstShows = router.takeCompose(for: Self.inboxHost)
        #expect(whileFirstShows == nil, "r2 and r3 wait while r1 is on screen")
        #expect(router.composeQueueDepth == 2)

        router.composePresentationDidEnd()
        let second = router.takeCompose(for: Self.inboxHost)
        #expect(second?.id == r2.id)
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        let third = router.takeCompose(for: Self.inboxHost)
        #expect(third?.id == r3.id)
        #expect(router.composeQueueDepth == 0)

        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        let none = router.takeCompose(for: Self.inboxHost)
        #expect(none == nil, "the queue is empty")
    }

    @Test("A manual compose holds queued agent requests until it closes")
    func manualComposeBlocksAgentQueue() {
        let router = AgentToolRouter()
        // User opens compose manually — ComposeView.onAppear fires
        router.composePresentationDidBegin()

        let r1 = makeRequest("Agent 1")
        let r2 = makeRequest("Agent 2")
        router.enqueueCompose(r1)
        router.enqueueCompose(r2)
        let held = router.takeCompose(for: Self.inboxHost)
        #expect(held == nil)
        #expect(router.composeQueueDepth == 2)

        // User closes their manual compose: the first agent request is taken.
        router.composePresentationDidEnd()
        let taken = router.takeCompose(for: Self.inboxHost)
        #expect(taken?.id == r1.id)
        #expect(router.composeQueueDepth == 1)
    }

    @Test("A request queued between a take and its window appearing waits, and is taken after that window closes")
    func raceBetweenTakeAndAppear() {
        // The take ↔ onAppear window: r1 is taken, its cover is still presenting
        // (presentationCount == 0), and r2 arrives. r2 must wait, not open a second window.
        let router = AgentToolRouter()
        let r1 = makeRequest("First")
        let r2 = makeRequest("Second")

        router.enqueueCompose(r1)
        let first = router.takeCompose(for: Self.inboxHost)
        #expect(first?.id == r1.id)
        #expect(router.composeAwaitingAppear == true)

        router.enqueueCompose(r2)
        let early = router.takeCompose(for: Self.inboxHost)
        #expect(early == nil, "r2 must not open while r1's window is still presenting")
        #expect(router.composeQueueDepth == 1, "r2 must be queued")

        // r1's ComposeView appears, then closes.
        router.composePresentationDidBegin()
        #expect(router.composeAwaitingAppear == false)
        #expect(router.composePresentationCount == 1)
        router.composePresentationDidEnd()

        let second = router.takeCompose(for: Self.inboxHost)
        #expect(second?.id == r2.id)
        #expect(router.composeQueueDepth == 0)
        #expect(router.composeAwaitingAppear == true)
    }

    @Test("presentationCount never goes negative")
    func presentationCountClamped() {
        let router = AgentToolRouter()
        // Defensive: even if End is called more times than Begin
        router.composePresentationDidEnd()
        router.composePresentationDidEnd()
        #expect(router.composePresentationCount == 0)

        router.composePresentationDidBegin()
        #expect(router.composePresentationCount == 1)

        router.composePresentationDidEnd()
        #expect(router.composePresentationCount == 0)
    }

    @Test("Only the kind of screen that asked, showing the chat that asked, takes a request, whichever screens look first")
    func onlyTheAskingScreenTakes() {
        let router = AgentToolRouter()
        let req = makeRequest("Reply", origin: Self.chat)
        router.enqueueCompose(req)

        // Every other screen looks first: the inbox, the email screen of the same thread, another chat.
        let inbox = router.takeCompose(for: Self.inboxHost)
        #expect(inbox == nil, "the inbox never takes the chat's request")
        let email = router.takeCompose(for: AgentToolRouter.ComposeHost(screen: .email, sessionKeys: [Self.chatKey]))
        #expect(email == nil, "the email screen of the same thread never takes it")
        let otherChat = router.takeCompose(for: AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: ["thread:acc1:other"]))
        #expect(otherChat == nil, "another chat never takes it")
        #expect(router.composeQueueDepth == 1, "the request is still waiting")
        #expect(router.composeAwaitingAppear == false, "a take that found nothing holds nothing")

        // The chat that asked takes it, by any key of its thread.
        let host = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: ["thread:acc1:newer", Self.chatKey])
        let taken = router.takeCompose(for: host)
        #expect(taken?.id == req.id)
    }

    @Test("A request whose screen is not showing never holds another screen's request")
    func otherScreensRequestIsNotBlocked() {
        let router = AgentToolRouter()
        let forChat = makeRequest("For the chat", origin: Self.chat)
        let forInbox = makeRequest("For the inbox")
        router.enqueueCompose(forChat)
        router.enqueueCompose(forInbox)

        // Only the inbox shows: it takes its own request, behind the chat's.
        let inbox = router.takeCompose(for: Self.inboxHost)
        #expect(inbox?.id == forInbox.id)
        #expect(router.composeQueueDepth == 1, "the chat's request waits for its chat")
        #expect(router.firstQueuedRequestForTesting?.id == forChat.id)

        // The inbox's compose comes and goes; the chat shows again and takes its request.
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        let chat = router.takeCompose(for: Self.chatHost)
        #expect(chat?.id == forChat.id)
    }

    @Test("A screen takes its own requests oldest first")
    func oneScreenIsFIFO() {
        let router = AgentToolRouter()
        let r1 = makeRequest("First", origin: Self.chat)
        let r2 = makeRequest("Second", origin: Self.chat)
        router.enqueueCompose(r1)
        router.enqueueCompose(r2)

        let first = router.takeCompose(for: Self.chatHost)
        #expect(first?.id == r1.id)
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        let second = router.takeCompose(for: Self.chatHost)
        #expect(second?.id == r2.id)
    }

    @Test("The offer moves when a request is queued and when the last compose closes, so the screens look again")
    func offerMovesWhenTakeable() {
        let router = AgentToolRouter()
        let start = router.composeOffer

        router.enqueueCompose(makeRequest("First"))
        #expect(router.composeOffer == start + 1, "a queued request is offered")

        router.composePresentationDidBegin()
        router.composePresentationDidBegin()
        #expect(router.composeOffer == start + 1, "a compose appearing offers nothing")
        router.composePresentationDidEnd()
        #expect(router.composeOffer == start + 1, "one compose is still on screen")
        router.composePresentationDidEnd()
        #expect(router.composeOffer == start + 2, "the last compose closed: the queue is offered again")
    }

    // MARK: - A presenter of a chat (ADR-IOS-030 amendment 2026-12-09, ios#1861)

    /// A new email's chat, shown by a presenter (its cover, or a draft's presenter).
    private static let newEmailKey = "new-email:presented"
    private static let newEmail = ComposeOrigin(sessionKey: newEmailKey, screen: .chat)

    @Test("A presenter's hold does not hold the chat it presents: that chat's request is taken while every other screen's waits")
    func presenterHoldLetsItsOwnChatTake() {
        let router = AgentToolRouter()
        let presenter = UUID()
        router.composePresentationDidBegin(presenter: presenter)
        #expect(router.isComposeUp, "control: the presenter counts as a compose up")
        let inside = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.newEmailKey], presenters: [presenter])

        let listRequest = makeRequest("The list's")
        router.enqueueCompose(listRequest)
        #expect(router.takeCompose(for: Self.inboxHost) == nil, "the list's chat, outside the presenter, waits")
        let elsewhere = AgentToolRouter.ComposeHost(screen: .inbox, sessionKeys: ["inbox"], presenters: [UUID()])
        #expect(router.takeCompose(for: elsewhere) == nil, "a screen inside another presenter waits too")
        let unnamed = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.newEmailKey])
        let own = makeRequest("The chat's own", origin: Self.newEmail)
        router.enqueueCompose(own)
        #expect(router.takeCompose(for: unnamed) == nil, "the same chat not inside the presenter waits")

        let taken = router.takeCompose(for: inside)
        #expect(taken?.id == own.id, "the chat inside the presenter takes its own request")
        #expect(router.composeQueueDepth == 1, "the list's request still waits")
        #expect(router.composeAwaitingAppear, "its card has not appeared yet")
    }

    @Test("Once the presented chat's card is up nothing is taken, that chat's next request included; when the card closes the offer moves and that chat takes its next")
    func presentedChatsCardHoldsEverything() {
        let router = AgentToolRouter()
        let presenter = UUID()
        router.composePresentationDidBegin(presenter: presenter)
        let inside = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.newEmailKey], presenters: [presenter])
        router.enqueueCompose(makeRequest("First", origin: Self.newEmail))
        #expect(router.takeCompose(for: inside) != nil, "control: the first is taken")
        #expect(router.takeCompose(for: inside) == nil, "nothing more while its card has not appeared")

        // The card appears: a compose window, holding every request.
        router.composePresentationDidBegin()
        let next = makeRequest("Next", origin: Self.newEmail)
        router.enqueueCompose(next)
        router.enqueueCompose(makeRequest("The list's"))
        #expect(router.takeCompose(for: inside) == nil, "the chat's next request waits for its card")
        #expect(router.takeCompose(for: Self.inboxHost) == nil, "and so does every other screen's")

        let offer = router.composeOffer
        router.composePresentationDidEnd()
        #expect(router.composeOffer == offer + 1, "the card closed with only the presenter left: the queue is offered again")
        #expect(router.takeCompose(for: Self.inboxHost) == nil, "the presenter still holds the list's")
        #expect(router.takeCompose(for: inside)?.id == next.id, "the chat takes its next request")
    }

    @Test("A presenter that appears twice before it disappears holds twice: its own chat still takes throughout, and every other screen waits until both ends")
    func presenterAppearingTwiceCountsBoth() {
        let router = AgentToolRouter()
        let presenter = UUID()
        router.composePresentationDidBegin(presenter: presenter)
        router.composePresentationDidBegin(presenter: presenter)
        let inside = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.newEmailKey], presenters: [presenter])
        let own = makeRequest("Own", origin: Self.newEmail)
        router.enqueueCompose(own)
        #expect(router.takeCompose(for: inside)?.id == own.id, "both holds are the chat's own presenter's")
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()

        router.composePresentationDidEnd(presenter: presenter)
        let list = makeRequest("The list's")
        router.enqueueCompose(list)
        let again = makeRequest("Own again", origin: Self.newEmail)
        router.enqueueCompose(again)
        #expect(router.takeCompose(for: Self.inboxHost) == nil, "one end: the presenter still holds the list's")
        #expect(router.takeCompose(for: inside)?.id == again.id, "and its own chat still takes")
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()

        router.composePresentationDidEnd(presenter: presenter)
        #expect(!router.isComposeUp, "both ends: nothing is up")
        #expect(router.takeCompose(for: Self.inboxHost)?.id == list.id, "the list's is taken")
    }

    @Test("A presenter's hold ends with it: once it closes, every screen takes again; another presenter's hold is its own")
    func presenterHoldEndsWithIt() {
        let router = AgentToolRouter()
        let outer = UUID()
        let inner = UUID()
        router.composePresentationDidBegin(presenter: outer)
        router.composePresentationDidBegin(presenter: inner)
        let request = makeRequest("Nested", origin: Self.newEmail)
        router.enqueueCompose(request)
        let innerOnly = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.newEmailKey], presenters: [inner])
        #expect(router.takeCompose(for: innerOnly) == nil, "the outer presenter it is not inside still holds it")

        let offer = router.composeOffer
        router.composePresentationDidEnd(presenter: inner)
        #expect(router.composeOffer == offer + 1, "only a presenter's hold is left: the queue is offered")
        router.composePresentationDidEnd(presenter: outer)
        #expect(!router.isComposeUp, "control: both closed")
        let plain = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.newEmailKey])
        #expect(router.takeCompose(for: plain)?.id == request.id, "nothing holds once both closed")
    }

    @Test("Two compose windows on screen need two closes before a request is taken")
    func twoSimultaneousPresentations() {
        // E.g. two screens briefly have a ComposeView mounted during a transition.
        let router = AgentToolRouter()
        router.composePresentationDidBegin()
        router.composePresentationDidBegin()

        let req = makeRequest("Pending")
        router.enqueueCompose(req)

        router.composePresentationDidEnd()
        let early = router.takeCompose(for: Self.inboxHost)
        #expect(early == nil, "one compose is still on screen")
        #expect(router.composeQueueDepth == 1)

        router.composePresentationDidEnd()
        let taken = router.takeCompose(for: Self.inboxHost)
        #expect(taken?.id == req.id)
        #expect(router.composeQueueDepth == 0)
    }
}

// MARK: - Removed Account Tests

/// THE SYSTEM PROPERTY pinned here: a compose card waiting for its screen never opens for an
/// account whose removal has committed, and its turn never hangs on it. A request depends on the
/// account of the email it answers or forwards, the account a new email is sent from (bound when
/// the turn started), and the account whose thread key the asking turn ran under. Once one of them
/// is removed the request ends with a plain failure the model reads, and nothing opens; requests of
/// other accounts, and new emails asked in the inbox, are untouched. The router reads the removal
/// from the committed-removal fence (`AccountManager.isRuntimeRemoved`), here a set the test owns.
@Suite("AgentToolRouter compose requests of a removed account")
@MainActor
struct AgentToolRouterRemovedAccountTests {
    private static let gone = "acc-gone"
    private static let kept = "acc-kept"
    private static let goneThread = ChatThreadKey.key(accountId: gone, threadId: "t-1")
    private static let keptThread = ChatThreadKey.key(accountId: kept, threadId: "t-2")

    /// The fence a test router reads: the accounts whose removal has committed.
    private final class Fence: Sendable {
        private let removed = Mutex<Set<String>>([])
        func remove(_ accountId: String) { _ = removed.withLock { $0.insert(accountId) } }
        func isRemoved(_ accountId: String) -> Bool { removed.withLock { $0.contains(accountId) } }
    }

    private static func router(_ fence: Fence) -> AgentToolRouter {
        AgentToolRouter(isAccountRemoved: { fence.isRemoved($0) })
    }

    /// The outcomes each request's tool received, by request subject.
    @MainActor
    private final class Outcomes {
        var bySubject: [String: ComposeOutcome] = [:]
    }

    /// The outcome state of the request a tool queued.
    @MainActor
    private final class HeldState {
        var state: ComposeOutcomeState?
    }

    private static func header(account: String) -> MessageHeader {
        MessageHeader(
            messageId: "1", subject: "Lunch", from: "Alex", fromAddress: "alex@example.com",
            to: "me@example.com", date: Date(), snippet: "",
            folderId: "\(account):INBOX", accountId: account, folderPath: "INBOX", isInInbox: true)
    }

    private static func request(
        _ subject: String, mode: AgentToolRouter.ComposeRequest.Mode, replyTo: MessageHeader?,
        origin: ComposeOrigin, outcomes: Outcomes
    ) -> AgentToolRouter.ComposeRequest {
        AgentToolRouter.ComposeRequest(
            mode: mode, replyTo: replyTo, to: ["alex@example.com"], cc: [], bcc: [],
            subject: subject, body: nil, origin: origin,
            onOutcome: { outcomes.bySubject[subject] = $0 })
    }

    private static func isRemovedFailure(_ outcome: ComposeOutcome?) -> Bool {
        if case .failed(let reason)? = outcome { return reason == AgentToolRouter.removedAccountReason }
        return false
    }

    @Test("A request depends on its email's account, a new email's bound From account, and the asking key's account")
    func requestAccounts() {
        let fromGone = ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.gone)
        let newEmail = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [], cc: [], bcc: [], subject: nil, body: nil, origin: fromGone)
        #expect(newEmail.fromAccountId == Self.gone, "a new email is sent from the account bound at turn start")
        #expect(Set(newEmail.accountIds) == [Self.gone, Self.kept])

        let reply = AgentToolRouter.ComposeRequest(
            mode: .reply, replyTo: Self.header(account: Self.kept), to: [], cc: [], bcc: [],
            subject: nil, body: nil, origin: fromGone)
        #expect(reply.fromAccountId == nil, "a reply is sent from its email's account, never the bound one")
        #expect(Set(reply.accountIds) == [Self.kept])
        let forward = AgentToolRouter.ComposeRequest(
            mode: .forward, replyTo: Self.header(account: Self.kept), to: [], cc: [], bcc: [],
            subject: nil, body: nil, origin: fromGone)
        #expect(forward.fromAccountId == nil && Set(forward.accountIds) == [Self.kept])

        let inboxNew = AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: [], cc: [], bcc: [], subject: nil, body: nil, origin: ComposeTestOrigin.inbox)
        #expect(inboxNew.accountIds.isEmpty, "a new email asked in the inbox depends on no account")
    }

    @Test("Removing an account ends its waiting requests, from any screen, and leaves the others waiting")
    func endsTheRemovedAccountsRequests() {
        let fence = Fence()
        let router = Self.router(fence)
        let outcomes = Outcomes()
        let fromChat = ComposeOrigin(sessionKey: Self.goneThread, screen: .chat, fromAccountId: Self.gone)
        let fromEmail = ComposeOrigin(sessionKey: Self.goneThread, screen: .email, fromAccountId: Self.gone)
        // A merged chat shown through the kept account's email, opened on the removed account's.
        let mergedFromGone = ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.gone)
        let mergedFromKept = ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.kept)
        router.enqueueCompose(Self.request("inbox reply to gone", mode: .reply, replyTo: Self.header(account: Self.gone),
                                           origin: ComposeTestOrigin.inbox, outcomes: outcomes))
        router.enqueueCompose(Self.request("chat email of gone", mode: .compose, replyTo: nil, origin: fromChat, outcomes: outcomes))
        router.enqueueCompose(Self.request("email screen forward of gone", mode: .forward, replyTo: Self.header(account: Self.gone),
                                           origin: fromEmail, outcomes: outcomes))
        router.enqueueCompose(Self.request("merged chat email from gone", mode: .compose, replyTo: nil,
                                           origin: mergedFromGone, outcomes: outcomes))
        router.enqueueCompose(Self.request("merged chat email from kept", mode: .compose, replyTo: nil,
                                           origin: mergedFromKept, outcomes: outcomes))
        router.enqueueCompose(Self.request("merged chat reply to kept", mode: .reply, replyTo: Self.header(account: Self.kept),
                                           origin: mergedFromGone, outcomes: outcomes))
        router.enqueueCompose(Self.request("inbox reply to kept", mode: .reply, replyTo: Self.header(account: Self.kept),
                                           origin: ComposeTestOrigin.inbox, outcomes: outcomes))
        router.enqueueCompose(Self.request("inbox new email", mode: .compose, replyTo: nil,
                                           origin: ComposeTestOrigin.inbox, outcomes: outcomes))
        #expect(router.composeQueueDepth == 8)

        fence.remove(Self.gone)
        router.endComposeRequestsOfRemovedAccounts()

        #expect(Self.isRemovedFailure(outcomes.bySubject["inbox reply to gone"]), "the email it answers is gone")
        #expect(Self.isRemovedFailure(outcomes.bySubject["chat email of gone"]), "its key and its From are the removed account's")
        #expect(Self.isRemovedFailure(outcomes.bySubject["email screen forward of gone"]))
        #expect(Self.isRemovedFailure(outcomes.bySubject["merged chat email from gone"]),
                "its From account is gone, though its chat still shows through the kept account's email")
        #expect(outcomes.bySubject["merged chat email from kept"] == nil && outcomes.bySubject["merged chat reply to kept"] == nil,
                "a request of the kept account's chat keeps waiting; a reply never reads the bound From")
        #expect(outcomes.bySubject["inbox reply to kept"] == nil && outcomes.bySubject["inbox new email"] == nil,
                "another account's requests, and a new email from the inbox, still wait")
        #expect(router.composeQueueDepth == 4)

        // The inbox shows again: it opens the kept account's reply, never the removed one's.
        let first = router.takeCompose(for: ComposeTestOrigin.inboxHost)
        #expect(first?.subject == "inbox reply to kept")
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        let second = router.takeCompose(for: ComposeTestOrigin.inboxHost)
        #expect(second?.subject == "inbox new email")
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        #expect(router.takeCompose(for: ComposeTestOrigin.inboxHost) == nil)
        #expect(router.takeCompose(for: AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.goneThread])) == nil)
        // The merged chat shows again: the kept account's new email, then its reply.
        let merged = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.keptThread])
        #expect(router.takeCompose(for: merged)?.subject == "merged chat email from kept")
        router.composePresentationDidBegin()
        router.composePresentationDidEnd()
        #expect(router.takeCompose(for: merged)?.subject == "merged chat reply to kept")
    }

    @Test("A request of a removed account that arrives later ends at once, and no screen is asked to look")
    func laterRequestEndsAtOnce() {
        let fence = Fence()
        let router = Self.router(fence)
        let outcomes = Outcomes()
        fence.remove(Self.gone)
        let offer = router.composeOffer

        router.enqueueCompose(Self.request("late reply to gone", mode: .reply, replyTo: Self.header(account: Self.gone),
                                           origin: ComposeTestOrigin.inbox, outcomes: outcomes))
        router.enqueueCompose(Self.request("late chat email of gone", mode: .compose, replyTo: nil,
                                           origin: ComposeOrigin(sessionKey: Self.goneThread, screen: .chat), outcomes: outcomes))
        router.enqueueCompose(Self.request("late merged chat email from gone", mode: .compose, replyTo: nil,
                                           origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.gone),
                                           outcomes: outcomes))

        #expect(Self.isRemovedFailure(outcomes.bySubject["late reply to gone"]))
        #expect(Self.isRemovedFailure(outcomes.bySubject["late chat email of gone"]))
        #expect(Self.isRemovedFailure(outcomes.bySubject["late merged chat email from gone"]))
        #expect(router.composeQueueDepth == 0)
        #expect(router.composeOffer == offer)
        #expect(router.takeCompose(for: ComposeTestOrigin.inboxHost) == nil)

        // Another account's request still queues as before.
        router.enqueueCompose(Self.request("late reply to kept", mode: .reply, replyTo: Self.header(account: Self.kept),
                                           origin: ComposeTestOrigin.inbox, outcomes: outcomes))
        #expect(outcomes.bySubject["late reply to kept"] == nil)
        #expect(router.takeCompose(for: ComposeTestOrigin.inboxHost)?.subject == "late reply to kept")
    }

    /// The fence is set before the drain `disconnectAccount` schedules has run: a screen that
    /// looks in between never takes the removed account's request.
    @Test("A screen that looks after the removal committed, before its waiting requests ended, never takes one of them")
    func takeAfterTheFenceEndsTheRequest() {
        let fence = Fence()
        let router = Self.router(fence)
        let outcomes = Outcomes()
        router.enqueueCompose(Self.request("merged chat email from gone", mode: .compose, replyTo: nil,
                                           origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.gone),
                                           outcomes: outcomes))
        router.enqueueCompose(Self.request("merged chat email from kept", mode: .compose, replyTo: nil,
                                           origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.kept),
                                           outcomes: outcomes))
        fence.remove(Self.gone)

        let taken = router.takeCompose(for: AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.keptThread]))
        #expect(taken?.subject == "merged chat email from kept", "the removed From account's card never opens")
        #expect(Self.isRemovedFailure(outcomes.bySubject["merged chat email from gone"]), "its tool hears of the removal")
        #expect(router.composeQueueDepth == 0)
    }

    @Test("The tool waiting on a removed account's card returns a plain failure: its turn ends")
    func waitingToolReturnsFailure() async {
        let fence = Fence()
        let router = Self.router(fence)
        let chat = ComposeOrigin(sessionKey: Self.goneThread, screen: .chat)
        let held = HeldState()
        let task = Task { @MainActor () -> ComposeOutcome in
            await router.enqueueComposeAndAwaitOutcome { onOutcome, state in
                held.state = state
                return AgentToolRouter.ComposeRequest(
                    mode: .reply, replyTo: Self.header(account: Self.gone),
                    to: ["alex@example.com"], cc: [], bcc: [], subject: "Re: Lunch", body: nil,
                    origin: chat, onOutcome: onOutcome, outcomeState: state)
            }
        }
        // Never hang the run on a regression: every wait is bounded, and a request left
        // unresolved is cancelled before the test returns.
        let admitted = await Self.eventually { router.composeQueueDepth == 1 }
        guard admitted else {
            Issue.record("the tool's request was never queued")
            task.cancel()
            _ = await task.value
            return
        }

        fence.remove(Self.gone)
        router.endComposeRequestsOfRemovedAccounts()

        guard held.state?.resolved == true else {
            Issue.record("the removal left the tool waiting")
            task.cancel()
            _ = await task.value
            return
        }
        let outcome = await task.value
        #expect(outcome.describeForLLM == ComposeOutcome.failed(AgentToolRouter.removedAccountReason).describeForLLM)
        #expect(router.composeQueueDepth == 0)
    }

    /// Polls `condition` for up to five seconds, giving way between checks; stops early when the
    /// test is cancelled.
    private static func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !Task.isCancelled {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// The production router reads AccountManager's fence, and the removal ends the waiting
    /// requests from `disconnectAccount`, right after the fence is set and before its first
    /// suspension; account removal itself schedules nothing of its own
    /// (`DestructiveCleanupReliabilityTests` runs a committed and an aborted removal).
    @Test("The router reads the committed-removal fence, and the fence's setter ends the waiting requests")
    func removalEndsRequestsAtTheFence() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            let raw = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
            return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let router = try source("TabMail/Services/AI/AgentToolRouter.swift")
        #expect(router.components(separatedBy: "init(isAccountRemoved: @escaping @Sendable (String) -> Bool = { AccountManager.shared.isRuntimeRemoved($0) })").count - 1 == 1,
                "the shared router reads AccountManager's fence")
        let manager = try source("TabMail/Services/Account/AccountManager.swift")
        let drain = "Task { @MainActor in AgentToolRouter.shared.endComposeRequestsOfRemovedAccounts() }"
        #expect(manager.components(separatedBy: drain).count - 1 == 1)
        let body = try #require(manager.range(of: "func disconnectAccount("))
        let fence = try #require(manager.range(of: "_ = removedAccountRuntimeFence.withLock { $0.insert(account.id) }", range: body.upperBound..<manager.endIndex))
        let ends = try #require(manager.range(of: drain, range: body.upperBound..<manager.endIndex))
        let firstAwait = try #require(manager.range(of: "await ", range: body.upperBound..<manager.endIndex))
        #expect(fence.upperBound <= ends.lowerBound, "the drain runs once the fence refuses new requests and takes")
        #expect(ends.upperBound <= firstAwait.lowerBound, "scheduled before disconnectAccount first suspends")
        let between = manager[fence.upperBound..<ends.lowerBound]
        #expect(!between.contains("}"), "inside the committed-removal branch that sets the fence")
        let setup = try source("TabMail/Services/Account/AccountManagerSetup.swift")
        #expect(!setup.contains("endComposeRequests"), "account removal schedules no drain of its own")
    }

    /// A fence that a second removal sets while a drain is reading it: once armed, the first read
    /// of the armed account finds it not removed and then sets it, as a removal that commits on
    /// the AccountManager actor in the middle of the drain does.
    private final class FenceSetMidDrain: Sendable {
        private struct State {
            var removed: Set<String> = []
            var armed: String?
        }
        private let state = Mutex(State())
        func remove(_ accountId: String) { state.withLock { _ = $0.removed.insert(accountId) } }
        func arm(_ accountId: String) { state.withLock { $0.armed = accountId } }
        func isRemoved(_ accountId: String) -> Bool {
            state.withLock { state in
                if state.removed.contains(accountId) { return true }
                if state.armed == accountId {
                    state.removed.insert(accountId)
                    state.armed = nil
                }
                return false
            }
        }
    }

    /// How many outcomes each request's tool received, by request subject.
    @MainActor
    private final class OutcomeCounts {
        var bySubject: [String: [ComposeOutcome]] = [:]
    }

    /// INVARIANT: a request leaves the queue only together with its outcome. Two removals: the
    /// second commits while the drain of the first runs. Every removed request's tool hears of its
    /// removal exactly once, in that drain or the next; none is dropped and left waiting.
    @Test("A removal that commits while another removal's drain runs drops no request without its outcome")
    func removalDuringTheDrainLosesNoOutcome() {
        let second = "acc-second"
        let fence = FenceSetMidDrain()
        let router = AgentToolRouter(isAccountRemoved: { fence.isRemoved($0) })
        let counts = OutcomeCounts()
        func request(_ subject: String, origin: ComposeOrigin) -> AgentToolRouter.ComposeRequest {
            AgentToolRouter.ComposeRequest(
                mode: .compose, replyTo: nil, to: ["alex@example.com"], cc: [], bcc: [],
                subject: subject, body: nil, origin: origin,
                onOutcome: { counts.bySubject[subject, default: []].append($0) })
        }
        router.enqueueCompose(request("from gone", origin: ComposeOrigin(sessionKey: Self.goneThread, screen: .chat, fromAccountId: Self.gone)))
        // Asked in the kept account's chat, sent from the second account: only its From depends on it.
        router.enqueueCompose(request("from second", origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: second)))
        router.enqueueCompose(request("from kept", origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.kept)))
        let queued = router.composeQueueDepth
        #expect(queued == 3, "control: all three wait")

        fence.remove(Self.gone)
        fence.arm(second)
        router.endComposeRequestsOfRemovedAccounts()
        // The second removal's own drain, scheduled when its fence was set.
        router.endComposeRequestsOfRemovedAccounts()

        let goneOutcomes = counts.bySubject["from gone"] ?? []
        let secondOutcomes = counts.bySubject["from second"] ?? []
        let keptOutcomes = counts.bySubject["from kept"] ?? []
        #expect(goneOutcomes.count == 1 && Self.isRemovedFailure(goneOutcomes.first), "the first removal's request ends once: \(goneOutcomes)")
        #expect(secondOutcomes.count == 1 && Self.isRemovedFailure(secondOutcomes.first),
                "the second removal's request ends once, never dropped without an answer: \(secondOutcomes)")
        #expect(keptOutcomes.isEmpty, "the kept account's request keeps waiting")
        let left = router.composeQueueDepth
        #expect(left == 1, "only the kept account's request is left")
        let leftSubject = router.firstQueuedRequestForTesting?.subject
        #expect(leftSubject == "from kept")
    }

    private static func account(_ id: String, _ address: String) -> Account {
        var account = Account(emailAddress: address, displayName: "Account", provider: .imap)
        account.id = id
        return account
    }

    /// INVARIANT: a new email's card opens only from the account bound when its turn started.
    /// When that account is not among the app's accounts as its screen takes the card, the
    /// request ends with a plain failure the model reads, nothing opens, and the take's hold is
    /// released so the next card can open.
    @Test("A new email whose bound account is not among the app's accounts ends as its screen takes it, and frees the queue")
    func missingBoundAccountEndsTheTakenRequest() throws {
        let router = Self.router(Fence())
        let outcomes = Outcomes()
        let host = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [Self.keptThread])
        router.enqueueCompose(Self.request("from a missing account", mode: .compose, replyTo: nil,
                                           origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: "acc-missing"),
                                           outcomes: outcomes))
        router.enqueueCompose(Self.request("from kept", mode: .compose, replyTo: nil,
                                           origin: ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: Self.kept),
                                           outcomes: outcomes))
        let accounts = [Self.account(Self.kept, "kept@example.com")]
        let offerBefore = router.composeOffer

        let first = router.takeCompose(for: host)
        let taken = try #require(first, "control: the screen takes the first card")
        let opened = router.opening(taken, accounts: accounts)
        #expect(opened == nil, "a card bound to an account that is not there never opens")
        let ended = outcomes.bySubject["from a missing account"]
        var reason: String?
        if case .failed(let text)? = ended { reason = text }
        #expect(reason == AgentToolRouter.fromAccountMissingReason, "its tool hears why: \(String(describing: ended))")
        let holding = router.composeAwaitingAppear
        #expect(!holding, "the take's hold is released")
        let offerAfter = router.composeOffer
        #expect(offerAfter > offerBefore, "and the screens are asked to look again")

        let next = router.takeCompose(for: host)
        #expect(next?.subject == "from kept", "the next card can open")
        if let next {
            let nextOpened = router.opening(next, accounts: accounts)
            #expect(nextOpened?.openingAccount?.id == Self.kept, "control: a card bound to an account that is there opens from it")
        }
        let keptOutcome = outcomes.bySubject["from kept"]
        #expect(keptOutcome == nil)
    }

    /// INVARIANT (#1660): a card opens only from an account found among the app's accounts as its
    /// screen takes it, never from whichever account comes first. A reply or forward with no From
    /// pick opens from its email's account.
    @Test("A reply or forward with no pick opens from its email's account, and ends when that account is not listed")
    func unpickedReplyOpensFromItsEmailsAccount() {
        let router = Self.router(Fence())
        let outcomes = Outcomes()
        let fromMissing = ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: "acc-missing")
        let accounts = [Self.account("acc-first", "first@example.com"), Self.account(Self.kept, "kept@example.com")]
        for mode in [AgentToolRouter.ComposeRequest.Mode.reply, .forward] {
            let request = Self.request("\(mode) listed", mode: mode, replyTo: Self.header(account: Self.kept), origin: fromMissing, outcomes: outcomes)
            let opened = router.opening(request, accounts: accounts)
            #expect(opened?.openingAccount?.id == Self.kept, "\(mode): from its email's account, not the first listed")
            let gone = Self.request("\(mode) gone", mode: mode, replyTo: Self.header(account: Self.kept), origin: fromMissing, outcomes: outcomes)
            let refused = router.opening(gone, accounts: [Self.account("acc-first", "first@example.com")])
            #expect(refused == nil, "\(mode): its email's account is not listed, so nothing opens")
            var reason: String?
            if case .failed(let text)? = outcomes.bySubject["\(mode) gone"] { reason = text }
            #expect(reason == AgentToolRouter.fromAccountMissingReason)
        }
        #expect(outcomes.bySubject["reply listed"] == nil)
        #expect(outcomes.bySubject["forward listed"] == nil)
    }

    /// INVARIANT (#1660): a reply or forward whose email is one of the chat's From pick's thread opens
    /// from the picked account, not its email's own; when the picked account is not listed, it ends
    /// instead of opening from its email's account or the first one.
    @Test("A reply or forward of an email in the From pick's thread opens from the pick, and ends when the pick is not listed")
    func pickedReplyOpensFromThePick() {
        let router = Self.router(Fence())
        let outcomes = Outcomes()
        var email = Self.header(account: Self.kept)
        email.rfc822MessageId = "<lunch@example.com>"
        let picked = ComposeOrigin(sessionKey: Self.keptThread, screen: .chat, fromAccountId: nil,
                                   pick: ComposeOrigin.Pick(accountId: "acc-picked", threadMessageIds: ["lunch@example.com"]))
        let listed = [Self.account("acc-first", "first@example.com"), Self.account(Self.kept, "kept@example.com"),
                      Self.account("acc-picked", "picked@example.com")]
        for mode in [AgentToolRouter.ComposeRequest.Mode.reply, .forward] {
            let request = Self.request("\(mode) picked", mode: mode, replyTo: email, origin: picked, outcomes: outcomes)
            #expect(request.fromAccountId == "acc-picked", "control: the email is one of the pick's thread")
            let opened = router.opening(request, accounts: listed)
            #expect(opened?.openingAccount?.id == "acc-picked", "\(mode): from the pick, not its email's account or the first")
            let unlisted = Self.request("\(mode) pick gone", mode: mode, replyTo: email, origin: picked, outcomes: outcomes)
            let refused = router.opening(unlisted, accounts: [Self.account("acc-first", "first@example.com"), Self.account(Self.kept, "kept@example.com")])
            #expect(refused == nil, "\(mode): the pick is not listed, so nothing opens, even with its email's account listed")
            var reason: String?
            if case .failed(let text)? = outcomes.bySubject["\(mode) pick gone"] { reason = text }
            #expect(reason == AgentToolRouter.fromAccountMissingReason)
        }
        #expect(outcomes.bySubject["reply picked"] == nil)
        #expect(outcomes.bySubject["forward picked"] == nil)
    }

    /// INVARIANT (#1660): a new email bound to no account never opens from the first listed one.
    @Test("A new email bound to no account ends as its screen takes it instead of opening from the first account")
    func unboundNewEmailNeverTakesTheFirstAccount() {
        let router = Self.router(Fence())
        let outcomes = Outcomes()
        let request = Self.request("unbound new email", mode: .compose, replyTo: nil, origin: ComposeTestOrigin.inbox, outcomes: outcomes)
        let opened = router.opening(request, accounts: [Self.account(Self.kept, "kept@example.com")])
        #expect(opened == nil)
        var reason: String?
        if case .failed(let text)? = outcomes.bySubject["unbound new email"] { reason = text }
        #expect(reason == AgentToolRouter.fromAccountMissingReason)
    }
}

// MARK: - Blocking Compose Helper Tests

/// Tests the outcome-awaiting helper `enqueueComposeAndAwaitOutcome` — the
/// entry point the three email_* tools use to block on the user's send/cancel
/// decision and return a real outcome string to the LLM.
///
/// Each test owns a fresh `AgentToolRouter` so there's no shared state to
/// reset and no contention with parallel suites that touch the singleton.
@Suite("AgentToolRouter Blocking Compose Helper")
@MainActor
struct AgentToolRouterBlockingComposeTests {

    /// Shared helper: queues a request behind a compose window on screen
    /// (`presentationCount == 1`), waits until it is in the queue, then cancels its task.
    /// Returns the outcome after the cancellation has propagated and the task has completed.
    private func enqueueAndCancelTaskForTesting(router: AgentToolRouter) async -> ComposeOutcome {
        // Block the queue so the helper's request stays queued, not dispatched.
        router.composePresentationDidBegin()

        let task = Task { @MainActor () -> ComposeOutcome in
            await router.enqueueComposeAndAwaitOutcome { onOutcome, state in
                AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil,
                    to: ["t@example.com"], cc: [], bcc: [],
                    subject: "Queued", body: nil,
                    origin: ComposeTestOrigin.inbox,
                    onOutcome: onOutcome, outcomeState: state
                )
            }
        }
        // Wait, for a bounded time, until the helper has queued its request, so the cancel stops
        // a request that really waits in the queue, never a task cancelled before it ran.
        let deadline = ContinuousClock.now + .seconds(5)
        while router.composeQueueDepth == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(router.composeQueueDepth == 1, "control: the request waits in the queue before it is stopped")
        #expect(router.firstQueuedRequestForTesting?.subject == "Queued", "control: the waiting request is the helper's")
        task.cancel()
        return await task.value
    }

    @Test("Outcome fires exactly once (send + onDisappear double-call dedupes)")
    func composeOutcomeFiresOnce() async {
        let router = AgentToolRouter()

        let task = Task { @MainActor () -> ComposeOutcome in
            await router.enqueueComposeAndAwaitOutcome { onOutcome, state in
                AgentToolRouter.ComposeRequest(
                    mode: .reply, replyTo: nil,
                    to: ["a@b.com"], cc: [], bcc: [],
                    subject: "Re: test", body: nil,
                    origin: ComposeTestOrigin.inbox,
                    onOutcome: onOutcome, outcomeState: state
                )
            }
        }
        // Wait for the helper to enqueue (queue is idle, so the asking
        // screen can take the request on the same run).
        await Task.yield()
        await Task.yield()

        guard let req = router.takeCompose(for: ComposeTestOrigin.inboxHost) else {
            Issue.record("the asking screen should take the request after the helper enqueues")
            task.cancel()
            _ = await task.value
            return
        }

        // Simulate ComposeView.send() firing .sent followed by .onDisappear
        // firing .cancelled. Only the first should register.
        req.onOutcome(.sent)
        req.onOutcome(.cancelled)

        let outcome = await task.value
        switch outcome {
        case .sent: break  // expected
        default: Issue.record("Expected .sent, got \(outcome)")
        }
    }

    @Test("A request stopped while it waits leaves the queue with its outcome, though no screen looks again")
    func composeOutcomeOnTaskCancellation() async {
        let router = AgentToolRouter()

        let outcome = await enqueueAndCancelTaskForTesting(router: router)

        switch outcome {
        case .cancelled: break  // expected
        default: Issue.record("Expected .cancelled, got \(outcome)")
        }
        // The window still holds the queue and nothing takes, yet the stopped request (its
        // recipients and body) is gone: nothing keeps it until some later take.
        #expect(router.composeQueueDepth == 0)
        #expect(router.composePresentationCount == 1)
    }

    @Test("A request cancelled before it was taken is dropped, never taken")
    func staleCancelledRequestSkippedOnDispatch() async {
        let router = AgentToolRouter()

        // A request whose tool was cancelled but which is still queued: the cancellation has
        // resolved it on another thread and its wait has not ended yet.
        let state = ComposeOutcomeState()
        _ = state.tryResolve(.cancelled)
        router.enqueueCompose(AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil,
            to: ["t@example.com"], cc: [], bcc: [],
            subject: "Queued", body: nil,
            origin: ComposeTestOrigin.inbox,
            onOutcome: { _ in }, outcomeState: state
        ))
        #expect(router.composeQueueDepth == 1)
        #expect(router.firstQueuedRequestResolvedForTesting == true)

        // The asking screen looks: the resolved request is dropped, not taken.
        let taken = router.takeCompose(for: ComposeTestOrigin.inboxHost)

        #expect(taken == nil)
        #expect(router.composeQueueDepth == 0)
        #expect(router.composeAwaitingAppear == false, "nothing waits for a window that will not open")
    }

    @Test("Task already cancelled before helper entry resumes cleanly (no hang)")
    func composeOutcomeOnAlreadyCancelledTask() async {
        let router = AgentToolRouter()

        // Pre-cancel the task wrapper so `withTaskCancellationHandler` sees
        // isCancelled==true at entry. Per Swift docs, onCancel fires BEFORE
        // the operation closure in this case, so the in-operation
        // `Task.isCancelled` branch must still resume the continuation —
        // previously `tryResolve` returned false (already flipped by onCancel)
        // and the guard's resume was skipped, leaking the continuation.
        let task = Task { @MainActor () -> ComposeOutcome in
            await router.enqueueComposeAndAwaitOutcome { onOutcome, state in
                AgentToolRouter.ComposeRequest(
                    mode: .reply, replyTo: nil,
                    to: ["a@b.com"], cc: [], bcc: [],
                    subject: "Pre-cancelled", body: nil,
                    origin: ComposeTestOrigin.inbox,
                    onOutcome: onOutcome, outcomeState: state
                )
            }
        }
        task.cancel()  // fires before the helper's operation closure runs
        // If this test times out waiting, the bug has regressed. Swift
        // Testing doesn't offer a timeout primitive here, so a hang would
        // surface as the entire test process hanging (manually terminable).
        let outcome = await task.value
        switch outcome {
        case .cancelled: break  // expected
        default: Issue.record("Expected .cancelled, got \(outcome)")
        }
        // No request should have been enqueued.
        #expect(router.composeQueueDepth == 0)
    }

    /// The card reports no failure of its own: a Send it could not save leaves it open, and what the
    /// user does next is its outcome (ios#1232).
    @Test("A card whose Send could not be saved reports nothing and stays open: only Send, Discard, Save and closing end it")
    func aFailedSendIsNoOutcome() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("TabMail/Views/Compose/ComposeView.swift"), encoding: .utf8)
        let reported = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("onAgentOutcome?(") }.sorted()
        #expect(reported == ["onAgentOutcome?(.cancelled)", "onAgentOutcome?(.discarded)", "onAgentOutcome?(.savedDraft)", "onAgentOutcome?(.sent)"])
        let failure = try #require(text.range(of: "problem = .notQueued(error)"))
        let handler = try #require(text[failure.upperBound...].range(of: "return\n"))
        let ending = text[failure.lowerBound..<handler.lowerBound]
        #expect(!ending.contains("dismiss()"), "the card stays open: \(ending)")
    }

    @Test("The first outcome wins: one that failed is not overwritten by a later .cancelled")
    func failedOutcomeBlocksLaterCancel() async {
        let router = AgentToolRouter()

        let task = Task { @MainActor () -> ComposeOutcome in
            await router.enqueueComposeAndAwaitOutcome { onOutcome, state in
                AgentToolRouter.ComposeRequest(
                    mode: .compose, replyTo: nil,
                    to: ["x@y.com"], cc: [], bcc: [],
                    subject: nil, body: nil,
                    origin: ComposeTestOrigin.inbox,
                    onOutcome: onOutcome, outcomeState: state
                )
            }
        }
        await Task.yield()
        await Task.yield()
        guard let req = router.takeCompose(for: ComposeTestOrigin.inboxHost) else {
            Issue.record("the asking screen should take the request")
            task.cancel(); _ = await task.value; return
        }

        req.onOutcome(.failed("out of disk"))
        req.onOutcome(.cancelled)

        let outcome = await task.value
        switch outcome {
        case .failed(let reason):
            #expect(reason == "out of disk")
        default:
            Issue.record("Expected .failed, got \(outcome)")
        }
    }
}

// MARK: - ComposeLifecycleTracker Tests

@Suite("ComposeLifecycleTracker deinit fallback")
struct ComposeLifecycleTrackerTests {

    @Test("Fallback fires on deinit when .onDisappear didn't mark the tracker")
    func fallbackFiresWhenDisappearMissed() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        // Create + release the tracker inside a scope so deinit runs
        // immediately on scope exit.
        do {
            let tracker = ComposeLifecycleTracker()
            tracker.armFallback {
                counter.increment()
            }
            // Note: we do NOT call markDisappearedNormally — simulating the
            // SwiftUI-didn't-fire-onDisappear case.
            _ = tracker
        }

        // deinit runs synchronously on the releasing thread (here:
        // whichever thread ARC released on). The fallback itself may
        // dispatch to MainActor — our counter increment is sync + thread-
        // safe, so we can read immediately.
        #expect(counter.value == 1)
    }

    @Test("Fallback does NOT fire on deinit when markDisappearedNormally was called")
    func fallbackSkippedWhenDisappearFired() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        do {
            let tracker = ComposeLifecycleTracker()
            tracker.armFallback {
                counter.increment()
            }
            tracker.markDisappearedNormally()  // simulates .onDisappear
            _ = tracker
        }

        #expect(counter.value == 0)
    }

    @Test("armFallback on re-appearance resets the disappeared flag")
    func rearmAfterDisappearResetsFlag() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let counter = Counter()

        do {
            let tracker = ComposeLifecycleTracker()
            tracker.armFallback { counter.increment() }
            tracker.markDisappearedNormally()  // first disappear
            tracker.armFallback { counter.increment() }  // re-appearance
            // Do NOT call markDisappearedNormally again — simulating the
            // view being destroyed silently after re-appearance.
            _ = tracker
        }

        #expect(counter.value == 1)
    }
}

// MARK: - ComposeOutcome Describe Tests

@Suite("ComposeOutcome.describeForLLM")
struct ComposeOutcomeDescribeTests {

    @Test("sent → 'Email sent successfully.'")
    func sentDescription() {
        #expect(ComposeOutcome.sent.describeForLLM == "Email sent successfully.")
    }

    @Test("cancelled → 'User closed the compose window without sending.'")
    func cancelledDescription() {
        #expect(ComposeOutcome.cancelled.describeForLLM == "User closed the compose window without sending.")
    }

    @Test("savedDraft → 'User saved the email as a draft.'")
    func savedDraftDescription() {
        #expect(ComposeOutcome.savedDraft.describeForLLM == "User saved the email as a draft.")
    }

    @Test("failed(reason) → 'Failed: <reason>'")
    func failedDescription() {
        let desc = ComposeOutcome.failed("invalid unique_id").describeForLLM
        #expect(desc == "Failed: invalid unique_id")
        #expect(desc.hasPrefix("Failed: "))
    }
}
