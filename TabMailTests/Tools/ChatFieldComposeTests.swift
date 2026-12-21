/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import os
import Testing
@testable import TabMail

/// The chat view's closed field's Send (ADR-IOS-114 decision 10, amended 2026-11-26 and 2026-12-09), through
/// `ChatFieldCompose` with the compose-text request answered as the backend would.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. The words are the user's own message: they reach the request exactly as sent, in the mode
///     the email shown asks for (a reply to someone else's email, a follow-up to the user's own,
///     a new email), and the card opens with the email written, its text version the words.
///  2. The email written stays to be read (`ToolInvocation.fieldWritten`) before any card is
///     queued; Stop during that hold opens nothing.
///  3. Nothing is stored: the AI Suggestion and the on-device AI cache are as they were, whatever
///     the Send came to.
///  4. Nothing written opens nothing: a failed request, an answer with no email, or a row that is
///     no longer the email shown (a UIDVALIDITY reset), which is never even asked about.
///  5. The card goes to whom the field's reply goes, and no one else: the suggestion's envelope, or
///     only the people chosen in Reply to; a new email to the people picked in the chat. The words
///     are a message to those people, so a recipient change in the answer changes nothing ("Thanks,
///     CC Priya" asks Sam to cc Priya). Each card saves to a draft of its own.
// A new email's account check reads the app-wide demo mode, which other suites turn on; one test here does too.
@Suite("The closed field's words are the user's own message", .serialized, .processGlobalState)
@MainActor
struct ChatFieldComposeTests {

    static let asked = ComposeOrigin(sessionKey: "thread:chat", screen: .chat)
    static let chatHost = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [asked.sessionKey])

    nonisolated static let shown = ReplyResult(body: "Hi Sam,\n\nCount me in!\n\nAlex", textMessage: "Count me in!")
    nonisolated static let words = "did the first test go through?"
    nonisolated static let writtenBody = "Hi Sam,\n\nDid my first test email come through?\n\nBest,\nAlex"
    nonisolated static let alternative = "No rush, reply whenever you can"

    /// The compose-text requests asked, in order.
    final class Asked: @unchecked Sendable {
        struct Call { let mode: ComposeTextMode; let words: String; let subject: String; let context: ComposeEditContext }
        private let lock = NSLock()
        private var items: [Call] = []
        func add(_ call: Call) { lock.withLock { items.append(call) } }
        var all: [Call] { lock.withLock { items } }
    }

    /// What the hold saw: the cards queued each time the email written was held.
    @MainActor
    final class Hold {
        var queuedAtHold: [Int] = []
    }

    struct Fixture {
        let db: DatabaseQueue
        let router: AgentToolRouter
        let header: MessageHeader
        let ctx: ToolContext
    }

    /// The email the field shows, holding an AI Suggestion. `imap`: at a numeric UID whose
    /// numbering the folder and the row both observed, so another email seated at the row is told
    /// apart by its identity. `fromAddress`/`folder`: whose email it is.
    func fixture(imap: Bool = false, fromAddress: String = "sender@example.com", sent: Bool = false) async throws -> Fixture {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db, provider: imap ? .imap : .gmail)
        try TestDatabase.insertFolder(db)
        if sent { try TestDatabase.insertFolder(db, name: "Sent", path: "Sent", role: .sent) }
        var header = try TestDatabase.insertMessageHeader(
            db, messageId: imap ? "7" : "s1", subject: "Offsite", from: fromAddress, fromAddress: fromAddress,
            folderId: sent ? "acc1:Sent" : "acc1:INBOX", folderPath: sent ? "Sent" : "INBOX", isInInbox: !sent,
            rfc822MessageId: "<offsite@example.com>")
        let id = header.id, folderId = header.folderId
        try await db.write { db in
            try db.execute(sql: "UPDATE messageHeader SET cachedReply = ?, replyTextMessage = ? WHERE id = ?",
                           arguments: [Self.shown.body, Self.shown.textMessage, id])
            if imap {
                try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 111 WHERE id = ?", arguments: [folderId])
                try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = 111 WHERE id = ?", arguments: [id])
            }
        }
        header = try await row(db, id)
        let router = AgentToolRouter()
        return Fixture(db: db, router: router, header: header,
                       ctx: ToolContext(db: db, translator: MockChatIdTranslator(), router: router))
    }

    /// The backend's answer, read by the app's one reader. `stray`: every recipient change a
    /// compose edit can carry, which this answer never applies.
    nonisolated static func answer(subject: String = "Re: Offsite", stray: Bool = false) -> ComposeTextResult {
        AIService.parseComposeTextResponse(ComposeTextJSON.make(
            subject: subject, body: writtenBody, textMessage: "Did my first test email come through?",
            changeCommand: alternative, extra: stray ? ComposeTextJSON.strayRecipients : [:]))!
    }

    /// How the compose-text request answers.
    enum Reply: Sendable {
        case email(ComposeTextResult)
        /// AI turned off: no email.
        case aiOff
        /// The request fails.
        case fails
    }

    /// The field's compose, the request answered with `answer` (nil: it fails).
    func compose(_ fixture: Fixture, asked: Asked, answer: ComposeTextResult?) -> ChatFieldCompose {
        compose(fixture, asked: asked, reply: answer.map(Reply.email) ?? .fails)
    }

    func compose(_ fixture: Fixture, asked: Asked, reply: Reply) -> ChatFieldCompose {
        ChatFieldCompose(context: fixture.ctx, composeText: { mode, words, subject, context in
            asked.add(.init(mode: mode, words: words, subject: subject, context: context))
            switch reply {
            case .email(let answer): return answer
            case .aiOff: return nil
            case .fails: throw InlineEditFailure(message: "The email could not be read. Please try again.")
            }
        })
    }

    /// The closed field's Send on `header`: who was chosen in Reply to, and the hold.
    func invocation(
        _ header: MessageHeader, onlyTo: [String]? = nil, origin: ComposeOrigin = asked,
        fieldWritten: (@MainActor @Sendable () async -> Void)? = nil
    ) -> ToolInvocation {
        ToolInvocation(
            fieldReply: ChatFieldReply(email: header, onlyTo: onlyTo), composeOrigin: origin, fieldWritten: fieldWritten)
    }

    func row(_ db: DatabaseQueue, _ id: MessageHeader.ID) async throws -> MessageHeader {
        let fetched = try await db.read { try MessageHeader.fetchOne($0, key: id) }
        return try #require(fetched)
    }

    func cache(_ db: DatabaseQueue) async throws -> [String] {
        try await db.read { db in try MessageAICache.fetchAll(db).map { "\($0.cachedReply ?? "")|\($0.replyTextMessage ?? "")" } }
    }

    func waitForCard(_ router: AgentToolRouter, host: AgentToolRouter.ComposeHost = chatHost) async -> AgentToolRouter.ComposeRequest? {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let request = router.takeCompose(for: host) { return request }
            await Task.yield()
        }
        return router.takeCompose(for: host)
    }

    // MARK: - The words and the email written

    @Test("A reply: the words reach the request as sent, the email written opens on its card with the words as its text version, nothing stored")
    func replyWritesTheWords() async throws {
        let fixture = try await fixture()
        let cacheBefore = try await cache(fixture.db)
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let router = fixture.router
        let hold = Hold()
        let invocation = invocation(fixture.header, fieldWritten: { hold.queuedAtHold.append(router.composeQueueDepth) })
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = try #require(await waitForCard(router), "the card opens")

        #expect(hold.queuedAtHold == [0], "the email written is held once, before its card is queued")
        let call = try #require(asked.all.first)
        #expect(asked.all.count == 1)
        #expect(call.mode == .reply, "someone else's email: a reply")
        #expect(call.words == Self.words, "the words as sent, never wrapped")
        #expect(call.subject == "Re: Offsite")
        let envelope = ChatReplyCompose.suggestionEnvelope(for: fixture.header, accounts: [])
        #expect(call.context.toRecipients == envelope.to && call.context.ccRecipients == envelope.cc, "the suggestion's envelope, by role")
        #expect(call.context.senderEmail == "test@example.com", "the email's own account sends it")
        #expect(call.context.relatedSubject == "Offsite" && call.context.mode == "text_reply")

        #expect(card.mode == .reply && card.replyTo?.id == fixture.header.id)
        #expect(card.body == Self.writtenBody)
        #expect(card.suggestion == ReplyResult(body: Self.writtenBody, textMessage: Self.words, changeCommand: Self.alternative),
                "the card's text version is the words themselves; the alternative rides with it")
        #expect(card.subject == "Re: Offsite" && card.isReplyAll, "the whole audience: a Reply All")
        #expect(card.isFieldsOwnReply && card.fieldReply == ChatFieldReply(email: fixture.header, onlyTo: nil))
        let parent = "\(fixture.header.accountId):\(fixture.header.stableId)"
        let key = try #require(card.draftId, "a draft of its own")
        #expect(key != "reply:\(parent)" && Draft.replyKeyTail(draftKey: key, isForward: false).map(String.init) == parent)

        card.onOutcome(.cancelled)
        let written = await task.value
        #expect(written == .done(ComposeOutcome.cancelled.describeForLLM), "closed unsent: the words stay")
        #expect(try await row(fixture.db, fixture.header.id).suggestion == Self.shown, "the AI Suggestion is not touched")
        #expect(try await cache(fixture.db) == cacheBefore, "nor the on-device AI cache")
    }

    /// ios#1890: a card is signed as the account it sends from, whatever From says.
    @Test("A reply after a From pick is written and signed as the picked account and its card sends from it; with no pick, both are the email's own account",
          arguments: [true, false])
    func replySignsAsTheAccountItSendsFrom(picked: Bool) async throws {
        let fixture = try await fixture()
        try TestDatabase.insertAccount(fixture.db, id: "acc2", email: "second@example.com")
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let thread = try #require(fixture.header.rfc822MessageId.map(EmailFilter.normalizeMessageId))
        let origin = ComposeOrigin(sessionKey: Self.asked.sessionKey, screen: .chat, fromAccountId: "acc2",
                                   pick: picked ? ComposeOrigin.Pick(accountId: "acc2", threadMessageIds: [thread]) : nil)
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation(fixture.header, origin: origin)) }
        let card = try #require(await waitForCard(fixture.router), "the card opens")
        let call = try #require(asked.all.first)
        let expected = picked ? "second@example.com" : "test@example.com"
        #expect(call.context.senderEmail == expected, "the words are signed as the account the card sends from")
        #expect(card.fromAccountId == (picked ? "acc2" : nil), "the card opens from the pick, else from its email's account")
        #expect(card.replyTo?.accountId == "acc1")
        card.onOutcome(.cancelled)
        _ = await task.value
    }

    /// Whose email the field shows decides the mode (`PromptVariables.isSentByUser`).
    enum Whose: String, CaseIterable, CustomTestStringConvertible {
        case someoneElses, usersOwnAddress, inSentFolder
        var testDescription: String { rawValue }
    }

    @Test("The user's own email, by its sender or its Sent folder, is followed up; someone else's is replied to",
          arguments: Whose.allCases)
    func modeFollowsWhoseEmail(_ whose: Whose) async throws {
        let fixture = try await fixture(
            fromAddress: whose == .usersOwnAddress ? "TEST@example.com" : "sender@example.com", sent: whose == .inSentFolder)
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let invocation = invocation(fixture.header)
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = await waitForCard(fixture.router)
        card?.onOutcome(.cancelled)
        _ = await task.value
        #expect(card != nil, "control: the card opened")
        let expected: ComposeTextMode = whose == .someoneElses ? .reply : .followup
        #expect(asked.all.map(\.mode) == [expected])
        #expect(asked.all.first?.context.mode == expected.rawValue)
    }

    @Test("Stop while the email written is held opens no card and stores nothing")
    func stopDuringTheHoldOpensNothing() async throws {
        let fixture = try await fixture()
        let compose = compose(fixture, asked: Asked(), answer: Self.answer())
        let hold = Hold()
        let router = fixture.router
        let invocation = invocation(fixture.header, fieldWritten: {
            hold.queuedAtHold.append(router.composeQueueDepth)
            // Stop, while the email is held to be read.
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        // A card that opens anyway is taken and closed, so a failure never leaves the run waiting.
        let opened = await waitForCard(router)
        opened?.onOutcome(.cancelled)
        _ = await task.value
        #expect(hold.queuedAtHold == [0], "control: the email was written and held")
        #expect(opened == nil && router.composeQueueDepth == 0, "no card opens")
        #expect(try await row(fixture.db, fixture.header.id).suggestion == Self.shown)
    }

    // MARK: - Nothing written

    /// An answer with no email: what the request returns with AI turned off.
    @Test("A failed request, or an answer with no email (AI off), opens nothing: no hold, no card, nothing stored", arguments: [false, true])
    func failureOpensNothing(answersWithNoEmail: Bool) async throws {
        let fixture = try await fixture()
        let asked = Asked()
        let compose = compose(fixture, asked: asked, reply: answersWithNoEmail ? .aiOff : .fails)
        let hold = Hold()
        let invocation = invocation(fixture.header, fieldWritten: { hold.queuedAtHold.append(0) })
        let written = await compose.reply(Self.words, invocation: invocation)
        #expect(asked.all.count == 1, "control: the request was asked")
        guard case .nothing = written else {
            Issue.record("nothing written: \(written)")
            return
        }
        #expect(hold.queuedAtHold.isEmpty, "no email, no hold")
        #expect(fixture.router.composeQueueDepth == 0, "no card")
        #expect(try await row(fixture.db, fixture.header.id).suggestion == Self.shown)
    }

    @Test("On IMAP, another email seated at the row the field showed is never asked about: nothing written, no card",
          arguments: [true, false])
    func swappedRowWritesNothing(swapped: Bool) async throws {
        let fixture = try await fixture(imap: true)
        if swapped {
            // After the Send read the row, the folder's numbering is reset and a resync seats
            // another email at the same row and UID, under the new numbering.
            try await fixture.db.write { db in
                try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 222 WHERE id = ?", arguments: [fixture.header.folderId])
                try db.execute(sql: "UPDATE messageHeader SET rfc822MessageId = '<other@example.com>', observedUidValidity = 222 WHERE id = ?",
                               arguments: [fixture.header.id])
            }
        }
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let invocation = invocation(fixture.header)
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = await waitForCard(fixture.router)
        card?.onOutcome(.cancelled)
        let written = await task.value
        if swapped {
            #expect(asked.all.isEmpty, "the AI is never asked about another email")
            #expect(card == nil, "no card opens for another email")
            #expect(written == .failed("the email changed since the message was sent; nothing was done"))
        } else {
            #expect(asked.all.count == 1 && card != nil, "control: the same email under the same numbering is written")
        }
    }

    /// A failed read of the email's body is not a missing body: the field's reply is refused, so
    /// its failure path keeps the user's words, and the AI is never asked from the snippet instead.
    /// (The agent's reply and forward tools alone read a failed body as missing,
    /// `ComposeEditRecipientRolesTests.replyAndForwardSurviveAFailedBodyRead`.)
    @Test("A failed read of the email's body asks nothing and opens no card", arguments: [true, false])
    func failedBodyReadWritesNothing(fails: Bool) async throws {
        let fixture = try await fixture()
        if fails {
            try await fixture.db.write { db in try db.execute(sql: "DROP TABLE messageBody") }
        }
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let invocation = invocation(fixture.header)
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = await waitForCard(fixture.router)
        card?.onOutcome(.cancelled)
        let written = await task.value
        if fails {
            #expect(asked.all.isEmpty, "the AI was asked without the email's body")
            #expect(card == nil, "a card opened from a failed read")
            #expect(written == .failed("the email could not be read; nothing was done"))
        } else {
            #expect(asked.all.count == 1 && card != nil, "control: with the body readable the reply is written")
        }
    }

    @Test("A Send with no screen to open the card on asks nothing")
    func noOriginAsksNothing() async throws {
        let fixture = try await fixture()
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let invocation = ToolInvocation(fieldReply: ChatFieldReply(email: fixture.header, onlyTo: nil))
        let written = await compose.reply(Self.words, invocation: invocation)
        #expect(written == .failed(ComposeOrigin.noScreenReason))
        #expect(asked.all.isEmpty)
        let newEmail = await compose.newEmail(Self.words, to: ["pat@example.com"], subject: "", invocation: .noninteractive)
        #expect(newEmail == .failed(ComposeOrigin.noScreenReason))
        #expect(asked.all.isEmpty)
    }

    @Test("The card's outcome: nothing written only when it never opened")
    func cardOutcome() {
        let refusal = ComposeOutcome.failed("the account was removed")
        #expect(ChatFieldCompose.Written.card(refusal) == .nothing(refusal.describeForLLM), "refused before it showed: nothing written")
        #expect(ChatFieldCompose.Written.card(.sent) == .sent(ComposeOutcome.sent.describeForLLM))
        #expect(ChatFieldCompose.Written.card(.cancelled) == .done(ComposeOutcome.cancelled.describeForLLM))
        // The card's Discard is its own outcome, never a plain close: a new email's chat empties its
        // field for it (`DynamicIslandChat.composeNewEmailFromField`).
        #expect(ChatFieldCompose.Written.card(.discarded) == .discarded(ComposeOutcome.discarded.describeForLLM))
        #expect(ComposeOutcome.discarded.describeForLLM != ComposeOutcome.cancelled.describeForLLM)
        // The card's Save as a draft is done with the email too: the draft holds it, so the field
        // empties as after a Discard, and the agent hears it was saved.
        #expect(ChatFieldCompose.Written.card(.savedDraft) == .discarded(ComposeOutcome.savedDraft.describeForLLM))
        #expect(ComposeOutcome.savedDraft.describeForLLM == "User saved the email as a draft.")
    }

    // MARK: - Who the card goes to

    @Test("Only the people chosen in Reply to: the request and the card go to them alone, a plain reply")
    func onlyToChosen() async throws {
        let fixture = try await fixture()
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let invocation = invocation(fixture.header, onlyTo: ["sender@example.com"])
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = try #require(await waitForCard(fixture.router))
        let call = try #require(asked.all.first)
        #expect(call.context.toRecipients == ["sender@example.com"] && call.context.ccRecipients.isEmpty)
        #expect(RecipientEntry(card.to).addresses.map { $0.lowercased() } == ["sender@example.com"] && card.cc.isEmpty)
        #expect(!card.isReplyAll && card.fieldReply?.onlyTo == ["sender@example.com"])
        card.onOutcome(.cancelled)
        _ = await task.value
    }

    /// What the card for one answer holds.
    struct Envelope: Sendable, CustomTestStringConvertible {
        let name: String
        let answer: ComposeTextResult
        let subject: String
        var testDescription: String { name }
    }

    /// Every card goes to the suggestion's envelope, its kind as it is: a Reply All to both.
    nonisolated static let envelopes: [Envelope] = [
        Envelope(name: "unchanged", answer: answer(), subject: "Re: Offsite"),
        // No subject from the model (blank): the card keeps the draft's "Re:" subject.
        Envelope(name: "no subject", answer: answer(subject: ""), subject: "Re: Offsite"),
        // A subject written: the card takes it, its people and kind as they are.
        Envelope(name: "subject only", answer: answer(subject: "Plans for Friday"), subject: "Plans for Friday"),
        // An answer carrying recipient changes ("Thanks, CC Priya"): none of them reaches the card.
        Envelope(name: "stray recipient changes", answer: answer(stray: true), subject: "Re: Offsite"),
        Envelope(name: "stray recipient changes, subject written", answer: answer(subject: "Plans for Friday", stray: true),
                 subject: "Plans for Friday"),
    ]

    @Test("The card goes to the suggestion's envelope and no one else, whatever the answer holds, on a draft of its own each time",
          arguments: envelopes)
    func cardEnvelope(_ expected: Envelope) async throws {
        let fixture = try await fixture()
        var keys: [String] = []
        for _ in 0..<2 {
            let compose = compose(fixture, asked: Asked(), answer: expected.answer)
            let invocation = invocation(fixture.header)
            let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
            let card = try #require(await waitForCard(fixture.router))
            // Through the presenter every host uses.
            let view = card.composeView(account: nil, onOutcome: { _ in })
            #expect(view.prefillSubject == expected.subject)
            #expect(RecipientEntry(view.prefillTo ?? []).addresses.map { $0.lowercased() } == ["sender@example.com", "recipient@example.com"])
            #expect(RecipientEntry(view.prefillCc ?? []).addresses.isEmpty)
            #expect(view.prefillBcc == [])
            #expect(view.isReplyAll && card.isReplyAll)
            keys.append(try #require(view.prefillDraftId))
            card.onOutcome(.cancelled)
            _ = await task.value
            fixture.router.resetComposeQueueForTesting()
        }
        #expect(Set(keys).count == 2, "each card has its own draft: \(keys)")
    }

    @Test("Only the people chosen in Reply to, whatever recipient changes the answer holds: a plain reply to them")
    func onlyToIgnoresStrayRecipients() async throws {
        let fixture = try await fixture()
        let compose = compose(fixture, asked: Asked(), answer: Self.answer(stray: true))
        let invocation = invocation(fixture.header, onlyTo: ["sender@example.com"])
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = try #require(await waitForCard(fixture.router))
        #expect(RecipientEntry(card.to).addresses.map { $0.lowercased() } == ["sender@example.com"])
        #expect(card.cc.isEmpty && card.bcc.isEmpty && !card.isReplyAll)
        card.onOutcome(.cancelled)
        _ = await task.value
    }

    @Test("A Reply-To that is the user's own address with an outside Cc: the request's draft keeps To empty, never refilled")
    func ownReplyToKeepsToEmpty() async throws {
        let fixture = try await fixture()
        try await fixture.db.write { db in
            try db.execute(sql: "UPDATE messageHeader SET replyTo = 'test@example.com', \"to\" = 'test@example.com', cc = 'pat@example.com' WHERE id = ?",
                           arguments: [fixture.header.id])
        }
        let email = try await row(fixture.db, fixture.header.id)
        let asked = Asked()
        let compose = compose(fixture, asked: asked, answer: Self.answer())
        let invocation = invocation(email)
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = await waitForCard(fixture.router)
        card?.onOutcome(.cancelled)
        _ = await task.value
        let call = try #require(asked.all.first)
        #expect(call.context.toRecipients.isEmpty && call.context.ccRecipients == ["pat@example.com"])
        #expect(card?.to == [] && card?.cc == ["pat@example.com"])
    }

    /// The user forwards an email from their other account (b@) to this one and writes in the field
    /// on the copy this account received. Its Reply All holds nobody, so the field's reply goes to
    /// b@, then this account (`ChatThread.replyAllAudience`), and stays so: an answer carrying a
    /// recipient change adds nobody who would be shown the user's other addresses.
    @Test("An own-only email's field reply goes to the user's own addresses, whatever recipient changes the answer holds",
          arguments: [false, true])
    func ownOnlyKeepsItsAudience(stray: Bool) async throws {
        let fixture = try await fixture()
        try TestDatabase.insertAccount(fixture.db, id: "acc2", email: "b@example.com")
        try await fixture.db.write { db in
            try db.execute(sql: "UPDATE messageHeader SET \"from\" = 'b@example.com', fromAddress = 'b@example.com', \"to\" = 'test@example.com' WHERE id = ?",
                           arguments: [fixture.header.id])
        }
        let email = try await row(fixture.db, fixture.header.id)
        let compose = compose(fixture, asked: Asked(), answer: Self.answer(stray: stray))
        let invocation = invocation(email)
        let task = Task { @MainActor in await compose.reply(Self.words, invocation: invocation) }
        let card = try #require(await waitForCard(fixture.router))
        let to = RecipientEntry(card.to).addresses.map { $0.lowercased() }
        let cc = RecipientEntry(card.cc).addresses.map { $0.lowercased() }
        #expect(to == ["b@example.com", "test@example.com"] && cc.isEmpty && card.bcc.isEmpty, "To \(to), Cc \(cc), Bcc \(card.bcc)")
        #expect(card.isReplyAll)
        card.onOutcome(.cancelled)
        _ = await task.value
    }

    // MARK: - A new email's chat

    @Test("A new email: the words written into a new email to the people picked and no one else, from the account bound, under the chat's subject or the one written",
          arguments: ["", "Friday plans"])
    func newEmailWritesTheWords(subject: String) async throws {
        let fixture = try await fixture()
        try TestDatabase.insertAccount(fixture.db, id: "acc2", email: "second@example.com")
        let asked = Asked()
        // The answer carries recipient changes too: the card still goes to the people picked alone.
        let written = ComposeTextJSON.make(
            subject: subject.isEmpty ? "Quick question" : subject, body: Self.writtenBody,
            textMessage: "Did my first test email come through?", changeCommand: Self.alternative,
            extra: ComposeTextJSON.strayRecipients)
        let compose = compose(fixture, asked: asked, answer: AIService.parseComposeTextResponse(written))
        let origin = ComposeOrigin(sessionKey: "new:chat", screen: .chat, fromAccountId: "acc2")
        let host = AgentToolRouter.ComposeHost(screen: .chat, sessionKeys: [origin.sessionKey])
        let hold = Hold()
        let router = fixture.router
        let invocation = ToolInvocation(
            composeOrigin: origin, fieldWritten: { hold.queuedAtHold.append(router.composeQueueDepth) })
        let task = Task { @MainActor in
            await compose.newEmail(Self.words, to: ["Pat Lee <pat@example.com>"], subject: subject, invocation: invocation)
        }
        let card = try #require(await waitForCard(router, host: host))
        #expect(hold.queuedAtHold == [0], "held before the card is queued")
        let call = try #require(asked.all.first)
        #expect(call.mode == .new && call.words == Self.words && call.subject == subject)
        #expect(call.context.senderEmail == "second@example.com", "the account bound as the Send started")
        #expect(call.context.toRecipients == ["pat@example.com"] && call.context.toDisplayNames["pat@example.com"] == "Pat Lee")
        #expect(call.context.bodyText.isEmpty && call.context.relatedSubject.isEmpty, "no email")
        #expect(card.mode == .compose && card.replyTo == nil && card.to == ["Pat Lee <pat@example.com>"])
        #expect(card.cc.isEmpty && card.bcc.isEmpty, "no recipient change from the answer")
        #expect(card.subject == (subject.isEmpty ? "Quick question" : subject))
        #expect(card.suggestion == ReplyResult(body: Self.writtenBody, textMessage: Self.words, changeCommand: Self.alternative))
        #expect(card.fromAccountId == "acc2")
        card.onOutcome(.sent)
        #expect(await task.value == .sent(ComposeOutcome.sent.describeForLLM))
    }

    /// The account a new email's chat binds as its Send starts.
    enum BoundAccount: String, CaseIterable, Sendable { case none, missing, calendarOnly, inactive }

    /// INVARIANT (#1660): a new email is written as, and opens from, only the account bound as its
    /// Send started while the sidebar lists it; without one nothing is written and no card opens,
    /// so no screen falls back to its first account.
    @Test("A new email bound to no listed account writes nothing and opens no card", arguments: BoundAccount.allCases)
    func newEmailWithoutItsAccountWritesNothing(bound: BoundAccount) async throws {
        let fixture = try await fixture()
        var unlisted = Account(emailAddress: "second@example.com", displayName: "Second", provider: .gmail)
        unlisted.id = "acc2"
        unlisted.calendarOnly = bound == .calendarOnly
        unlisted.isActive = bound != .inactive
        try await fixture.db.write { [unlisted] in try unlisted.insert($0) }
        let asked = Asked()
        let compose = compose(fixture, asked: asked, reply: .fails)
        let boundId: String? = switch bound {
        case .none: nil
        case .missing: "acc-gone"
        case .calendarOnly, .inactive: "acc2"
        }
        let hold = Hold()
        let invocation = ToolInvocation(
            composeOrigin: ComposeOrigin(sessionKey: "new:chat", screen: .chat, fromAccountId: boundId),
            fieldWritten: { hold.queuedAtHold.append(0) })
        let written = await compose.newEmail(Self.words, to: ["pat@example.com"], subject: "", invocation: invocation)
        #expect(asked.all.isEmpty, "nothing is written")
        #expect(written == .failed(EmailComposeTool.noSendingAccountReason))
        #expect(hold.queuedAtHold.isEmpty)
        #expect(fixture.router.composeQueueDepth == 0, "no card")
    }

    /// INVARIANT (#1660): in demo mode the sidebar lists only the demo account, so a new email bound
    /// to a real account writes nothing, and one bound to the demo account is written.
    @Test("In demo mode a new email is written only as the demo account", arguments: [false, true])
    func newEmailInDemoIsWrittenOnlyAsTheDemoAccount(boundToDemo: Bool) async throws {
        let fixture = try await fixture()
        var demo = Account(emailAddress: "demo@example.com", displayName: "Demo", provider: .gmail)
        demo.id = DemoSeed.demoAccountId
        try await fixture.db.write { [demo] in try demo.insert($0) }
        let prior = DemoModeStore.shared.isActive
        DemoModeStore.shared.isActive = true
        defer { DemoModeStore.shared.isActive = prior }
        #expect(DemoModeStore.isDemoActive, "control: demo mode is on")
        let asked = Asked()
        let compose = compose(fixture, asked: asked, reply: .fails)
        let invocation = ToolInvocation(
            composeOrigin: ComposeOrigin(sessionKey: "new:chat", screen: .chat, fromAccountId: boundToDemo ? DemoSeed.demoAccountId : "acc1"),
            fieldWritten: {})
        let written = await compose.newEmail(Self.words, to: ["pat@example.com"], subject: "", invocation: invocation)
        if boundToDemo {
            #expect(asked.all.map(\.mode) == [.new], "the demo account's new email is written")
        } else {
            #expect(asked.all.isEmpty, "a real account's new email is not written in demo")
            #expect(written == .failed(EmailComposeTool.noSendingAccountReason))
        }
        #expect(fixture.router.composeQueueDepth == 0)
    }

    @Test("A new email whose request fails, or answers with no email (AI off), opens nothing: no hold, no card", arguments: [false, true])
    func newEmailFailureOpensNothing(answersWithNoEmail: Bool) async throws {
        let fixture = try await fixture()
        let asked = Asked()
        let compose = compose(fixture, asked: asked, reply: answersWithNoEmail ? .aiOff : .fails)
        let hold = Hold()
        let invocation = ToolInvocation(
            composeOrigin: ComposeOrigin(sessionKey: "new:chat", screen: .chat, fromAccountId: "acc1"),
            fieldWritten: { hold.queuedAtHold.append(0) })
        let written = await compose.newEmail(Self.words, to: ["pat@example.com"], subject: "", invocation: invocation)
        #expect(asked.all.map(\.mode) == [.new], "control: the request was asked once, for a new email")
        guard case .nothing = written else {
            Issue.record("nothing written: \(written)")
            return
        }
        #expect(hold.queuedAtHold.isEmpty, "no email, no hold")
        #expect(fixture.router.composeQueueDepth == 0, "no card")
    }
}
