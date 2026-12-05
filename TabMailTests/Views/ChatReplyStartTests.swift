/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Observation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114 decision 13: the inbox's Reply tag in the chat view does what opening the chat and
/// tapping its AI Suggestion does (`ChatReplyStart`).
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. An open the Reply tag asked for ends with the chat in the state a tap on its AI Suggestion
///     leaves: the same compose card is open (the same email, suggestion, envelope, and a draft of
///     its own naming the same email), and nothing is sent. It opens once: closing the card does
///     not open it again. It does so in a chat pushed as the app pushes it, and when the tag is
///     tapped again on a chat already open.
///  1a. The Reply tag on the chat's email card does the same: the email card closes, then the
///     same compose card opens, and nothing is sent. With no suggestion the card closes and the
///     chat stays.
///  1c. On iPhone the collapsed split view builds the chat, sends it a disappear and builds it
///     again for the same open (ADR-IOS-054): the chat built again still opens the card.
///  2. A suggestion that is not ready yet: the card opens once it shows, while the chat stays.
///  3. A chat the user left (back, or a screen pushed over it), had something come up over it, or
///     whose user answered in the field's own words before the suggestion was ready never opens
///     the card when it shows; a plain open of the email later opens none either.
///  4. The request is taken at most once; it ends unfired when the chat's newest email changes, or
///     something comes up over the chat, before the suggestion is ready; a plain open asks nothing.
///  (Its open keeps it only while that open is the selection: `NotificationTapResolveTests`, the
///  shared `MessageDetailViewModel.keptAfterSelecting`.)
///
/// The open runs through `MessageOpenView`, as the inbox's selection opens it, in a real window.
/// The card is read from what `openSuggestion` opened (`ChatThreadView.openedSuggestionForTesting`)
/// and from the chat's presented view controller.
@Suite("The Reply tag starts the reply", .serialized, .processGlobalState)
@MainActor
struct ChatReplyStartTests {
    private static let account = "acc-reply-start"
    private static let ready = "Yes, Tuesday works for me."
    private static let fullReply = "Hello Sam,\n\nYes, Tuesday works for me.\n\nThanks."

    // MARK: - 4 and 5. The request's rules

    private static func input(landed: Bool = true, newest: String? = "e1", ready: Bool = false,
                              presenting: Bool = false) -> ChatReplyStart.Input {
        ChatReplyStart.Input(landed: landed, newestId: newest, suggestionReady: ready, presenting: presenting)
    }

    @Test("Taken once the open has landed and the suggestion is ready, and never again")
    func takenOnceWhenReady() {
        var start = ChatReplyStart(requested: true)
        let startTaken1 = start.take(Self.input(landed: false, ready: true))
        #expect(!startTaken1, "not before the open lands")
        #expect(start.isPending, "still waiting")
        let startTaken2 = start.take(Self.input())
        #expect(!startTaken2, "not before the suggestion is ready")
        #expect(start.isPending, "still waiting")
        let startTaken3 = start.take(Self.input(ready: true))
        #expect(startTaken3, "taken once the suggestion is ready")
        #expect(!start.isPending, "taking it ends it")
        let startTaken4 = start.take(Self.input(ready: true))
        #expect(!startTaken4, "never a second time")
    }

    @Test("A plain open asks nothing")
    func plainOpenAsksNothing() {
        var start = ChatReplyStart(requested: false)
        let startTaken1 = start.take(Self.input(ready: true))
        #expect(!startTaken1)
        #expect(!start.isPending)
    }

    @Test("Ended unfired: the chat left, its newest email changed, or something came up over it")
    func endedUnfired() {
        var left = ChatReplyStart(requested: true)
        let leftTaken1 = left.take(Self.input())
        #expect(!leftTaken1)
        left.drop()
        let leftTaken2 = left.take(Self.input(ready: true))
        #expect(!leftTaken2, "the chat left before the suggestion was ready")

        var newer = ChatReplyStart(requested: true)
        let newerTaken1 = newer.take(Self.input(newest: "e1"))
        #expect(!newerTaken1)
        let newerTaken2 = newer.take(Self.input(newest: "e2", ready: true))
        #expect(!newerTaken2, "a newer email's suggestion is not the one asked for")
        #expect(!newer.isPending)

        var covered = ChatReplyStart(requested: true)
        let coveredTaken1 = covered.take(Self.input(presenting: true))
        #expect(!coveredTaken1)
        #expect(!covered.isPending, "a card or sheet the user opened ends it")
        let coveredTaken2 = covered.take(Self.input(ready: true))
        #expect(!coveredTaken2)

        var notLanded = ChatReplyStart(requested: true)
        let notLandedTaken1 = notLanded.take(Self.input(landed: false, newest: "e0"))
        #expect(!notLandedTaken1)
        let notLandedTaken2 = notLanded.take(Self.input(newest: "e1", ready: true))
        #expect(notLandedTaken2, "control: the newest before the landing is not the one the request binds")
    }

    // MARK: - The chat, opened for real

    @Observable
    final class Cover {
        /// Another screen pushed over the chat.
        var pushed = false
        /// The chat pushed over the list, as the app opens it on iPhone.
        var chatPushed = false
        /// The open's request (the Reply tag; set again, the tag tapped again on the open chat).
        var startsReply = false
        /// The email is the selection; false is the user going back.
        var selected = true
        /// The chat is built; false, then true again, is the collapsed split view building the
        /// chat again for the same open after a disappear (ADR-IOS-054), as the phone does.
        var built = true
    }

    /// The open as the inbox's selection makes it, inside a stack a test can push over: the chat
    /// is the stack's root, or (`pushesChat`) pushed over a list with `navigationDestination`. That
    /// is a NavigationStack stand-in for the app's push: the app's compact `NavigationSplitView`
    /// driven by `List(selection:)` is not hosted here; its disappear and second build of the
    /// chat are (`built`). The host keeps the request as `MailNavigationView` keeps `replyStartId`:
    /// cleared when the chat says it ended, when the selection ends (`keptAfterSelecting`), and
    /// when a screen is pushed over the chat.
    private struct Host: View {
        @Bindable var cover: Cover
        let messageId: String
        let pushesChat: Bool
        /// The iPad list's own sheet beside the detail, as the detail column reads it.
        let listPresentation: ListPresentationState?
        let ended: () -> Void

        var body: some View {
            NavigationStack {
                if pushesChat {
                    Text(ChatReplyStartTests.listScreen)
                        .navigationDestination(isPresented: $cover.chatPushed) { chat }
                } else {
                    chat
                }
            }
        }

        private var chat: some View {
            ZStack {
                if cover.selected && cover.built {
                    MessageOpenView(messageId: messageId, startsReply: cover.startsReply, replyStartEnded: {
                        cover.startsReply = false
                        ended()
                    })
                }
            }
            .navigationDestination(isPresented: $cover.pushed) {
                Text(ChatReplyStartTests.otherScreen)
            }
            .environment(\.listPresentationBesideDetail, listPresentation)
            .onChange(of: cover.selected) { _, selected in
                let held = cover.startsReply ? messageId : nil
                cover.startsReply = MessageDetailViewModel.keptAfterSelecting(selected ? messageId : nil, held: held) != nil
            }
            .onChange(of: cover.pushed) { _, pushed in
                if pushed { cover.startsReply = false }
            }
        }
    }

    nonisolated static let otherScreen = "Another screen"
    nonisolated static let listScreen = "The list"
    private static let attachedName = "plan.eml"

    @MainActor
    final class Chat {
        let controller: UIHostingController<AnyView>
        let pool: DatabasePool
        let email: MessageHeader
        let cover: Cover
        var ended = 0
        var view: UIView { controller.view }
        var presented: UIViewController? { controller.presentedViewController }

        init(controller: UIHostingController<AnyView>, pool: DatabasePool, email: MessageHeader, cover: Cover) {
            self.controller = controller
            self.pool = pool
            self.email = email
            self.cover = cover
        }
    }

    private static func header(ready: Bool) -> MessageHeader {
        var header = MessageHeader(
            messageId: "reply-start-1", subject: "Lunch plans", from: "Sam Lee <sam@example.com>",
            fromAddress: "sam@example.com", to: "me@example.com", date: Date().addingTimeInterval(-600),
            snippet: "Lunch on Tuesday?",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<reply-start-1@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = true
        header.summaryTextMessage = "Lunch on Tuesday?"
        header.actionTag = .reply
        if ready {
            header.cachedReply = fullReply
            header.replyTextMessage = Self.ready
        }
        return header
    }

    /// Opens the email's chat as the selection opens it and runs `body`; every exit gives the
    /// queue and the settings back as they were.
    private func withChat<T>(ready: Bool, startsReply: Bool, pushesChat: Bool = false,
                             listPresentation: ListPresentationState? = nil,
                             _ body: @MainActor (Chat) async throws -> T) async throws -> T {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        let router = AgentToolRouter.shared
        router.resetComposeQueueForTesting()
        ChatPillState.shared.removeAllSessions()
        // The field's compose asks this fake, which answers nothing (every request fails at once):
        // nothing reaches the network.
        let http = FakeHTTP.Scenario()
        ChatPillState.shared.aiService = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
        ChatFieldWords.shared = ChatFieldWords()
        ChatThreadView.openedSuggestionForTesting = nil
        defer {
            ChatThreadView.openedSuggestionForTesting = nil
            ChatPillState.shared.removeAllSessions()
            ChatPillState.shared.aiService = .shared
            ChatFieldWords.shared = ChatFieldWords()
            http.close()
            router.resetComposeQueueForTesting()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        do {
            let result = try await runChat(pool: pool, saved: saved, ready: ready, startsReply: startsReply,
                                           pushesChat: pushesChat, listPresentation: listPresentation, body)
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            return result
        } catch {
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            throw error
        }
    }

    private func runChat<T>(
        pool: DatabasePool, saved: ChatSummaryQueueTests.SavedChatViewState, ready: Bool, startsReply: Bool,
        pushesChat: Bool, listPresentation: ListPresentationState?, _ body: @MainActor (Chat) async throws -> T
    ) async throws -> T {
        saved.setChatView(on: true)
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        let email = Self.header(ready: ready)
        // An attached email, whose chip opens the email's card.
        var messageBody = MessageBody(contentKey: ContentKey(rawValue: email.id), htmlContent: "<p>Lunch on Tuesday?</p>")
        let attached = [AttachmentInfo(filename: Self.attachedName, contentType: "message/rfc822", section: "2",
                                       size: 10, encoding: nil)]
        messageBody.attachmentsJSON = String(decoding: try JSONEncoder().encode(attached), as: UTF8.self)
        let bodyRow = messageBody
        try await pool.write { db in
            try email.insert(db)
            try bodyRow.insert(db)
        }
        // The compose card reads the app's accounts from the navigation store, as in the app.
        let navigationStore = NavigationStore()
        navigationStore.accounts = try await pool.read { try Account.fetchAll($0) }

        let cover = Cover()
        cover.startsReply = startsReply
        var chatRef: Chat?
        let host = Host(cover: cover, messageId: email.id, pushesChat: pushesChat,
                        listPresentation: listPresentation) { chatRef?.ended += 1 }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: AnyView(
            host.environment(navigationStore).environment(\.hasTabMailSession, true)))
        let chat = Chat(controller: controller, pool: pool, email: email, cover: cover)
        chatRef = chat
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            if controller.presentedViewController != nil { controller.dismiss(animated: false) }
            ActiveAgentTracker.shared.clearWorking(ChatThreadKey.key(for: email))
            window.isHidden = true
            window.rootViewController = nil
        }
        if pushesChat {
            try await Self.waitUntil { Self.labels(chat.view).contains(Self.listScreen) }
            #expect(Self.labels(chat.view).contains(Self.listScreen), "control: the list shows")
            cover.chatPushed = true
        }
        // The open has landed once the email's bubble shows.
        try await Self.waitUntil { Self.labels(chat.view).contains { $0.contains("Lunch on Tuesday?") } }
        return try await body(chat)
    }

    private static func labels(_ view: UIView) -> [String] { HostedAccessibility.labels(in: view) }

    @discardableResult
    private static func waitUntil(seconds: Int = 5, _ condition: @MainActor () async throws -> Bool) async throws -> Bool {
        for _ in 0..<(seconds * 10) {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private static func ghost(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first {
            HostedAccessibility.identifier(of: $0) == ChatSuggestionBubble.bubbleId
        }
    }

    /// The AI writes the suggestion: stored on the email's row, then the row-change event its
    /// writers post.
    private static func writeSuggestion(_ chat: Chat) async throws {
        let id = chat.email.id
        let reply = fullReply
        let text = ready
        try await chat.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET cachedReply = ?, replyTextMessage = ? WHERE id = ?",
                           arguments: [reply, text, id])
        }
        NotificationCenter.default.post(name: .messageDataDidChange, object: id)
    }

    private static func sentCount(_ chat: Chat) async throws -> Int {
        try await chat.pool.read { try OutboxMessage.fetchCount($0) }
    }

    // MARK: - 1. The same card as the tap

    /// The compose card a tap on the AI Suggestion opens, in a plain open of the same chat.
    private func tappedCard() async throws -> ChatThreadView.OpenedSuggestion? {
        try await withChat(ready: true, startsReply: false) { chat in
            try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
            let ghost = try #require(Self.ghost(in: chat.view), "control: the AI Suggestion shows")
            #expect(chat.presented == nil, "control: a plain open opens no card")
            #expect(ghost.accessibilityActivate(), "control: the ghost takes a tap")
            try await Self.waitUntil { chat.presented != nil }
            #expect(chat.presented != nil, "control: the tap opens the card")
            #expect(chat.ended == 0, "control: a plain open asks nothing")
            return ChatThreadView.openedSuggestionForTesting
        }
    }

    @Test("A Reply-tag open opens the card a tap on the AI Suggestion opens, once, and sends nothing")
    func replyTagOpensTheTapsCard() async throws {
        try await HostedAccessibility.withAutomation { try await replyTagOpensTheTapsCardBody() }
    }

    private func replyTagOpensTheTapsCardBody() async throws {
        let tapped = try await tappedCard()
        let started = try await withChat(ready: true, startsReply: true) { chat in
            try await Self.waitUntil { chat.presented != nil }
            #expect(chat.presented != nil, "the Reply tag's open opens the card")
            let sent = try await Self.sentCount(chat)
            #expect(sent == 0, "nothing was sent")
            #expect(chat.ended == 1, "the open is told its request ended")
            let opened = ChatThreadView.openedSuggestionForTesting
            // Closed, the card stays closed: the request was taken.
            ChatThreadView.openedSuggestionForTesting = nil
            chat.controller.dismiss(animated: false)
            try await Self.waitUntil { chat.presented == nil }
            try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
            #expect(Self.ghost(in: chat.view) != nil, "control: back at the chat with the AI Suggestion")
            let reopened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
            #expect(!reopened, "closing the card does not open it again")
            #expect(ChatThreadView.openedSuggestionForTesting == nil, "no second open")
            #expect(chat.ended == 1, "told once")
            return opened
        }
        #expect(tapped != nil, "control: the tap opened a card")
        #expect(tapped?.suggestion?.textMessage == Self.ready, "control: the tap's card holds the suggestion")
        #expect(started == tapped, "the Reply tag's card is the tap's: \(String(describing: started)) vs \(String(describing: tapped))")
        Self.expectOwnDraft(started, beside: tapped)
    }

    /// Each card's draft is its own (a separate reply's key, never the email's saved reply draft),
    /// naming the email the card answers, as the tap's does.
    private static func expectOwnDraft(_ card: ChatThreadView.OpenedSuggestion?, beside tapped: ChatThreadView.OpenedSuggestion?) {
        let ownKey = card?.draftId.hasPrefix(Draft.separateReplyPrefix) ?? false
        #expect(ownKey, "the card's draft is its own: \(String(describing: card?.draftId))")
        #expect(card?.draftParent != nil, "its draft names the email it answers")
        #expect(card?.draftParent == tapped?.draftParent, "the same email as the tap's card's draft")
        #expect(card?.draftId != tapped?.draftId, "a draft of its own, not the tap's card's")
    }

    /// The Reply tag on the email card: a tag chip labelled Reply, not the bottom bar's Reply menu.
    private static func cardReplyTag(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first {
            $0.accessibilityLabel == ActionTag.reply.displayName && HostedAccessibility.identifier(of: $0) != "replyMenu"
        }
    }

    @Test("The email card's Reply tag closes the card, then opens the card a tap on the AI Suggestion opens")
    func cardReplyTagOpensTheTapsCard() async throws {
        try await HostedAccessibility.withAutomation { try await cardReplyTagOpensTheTapsCardBody() }
    }

    private func cardReplyTagOpensTheTapsCardBody() async throws {
        let tapped = try await tappedCard()
        let fromCard = try await withChat(ready: true, startsReply: false) { chat in
            let emailCard = try await Self.openEmailCard(chat)
            try await Self.waitUntil { Self.cardReplyTag(in: emailCard.view) != nil }
            let tag = try #require(Self.cardReplyTag(in: emailCard.view),
                                   "control: the card shows its Reply tag: \(Self.labels(emailCard.view))")
            #expect(ChatThreadView.openedSuggestionForTesting == nil, "control: no compose card yet")
            #expect(tag.accessibilityActivate(), "the card's Reply tag takes a tap")
            try await Self.waitUntil { ChatThreadView.openedSuggestionForTesting != nil && chat.presented != nil }
            #expect(chat.presented != nil, "the compose card opens")
            #expect(chat.presented !== emailCard, "the email card closed first")
            let sent = try await Self.sentCount(chat)
            #expect(sent == 0, "nothing was sent")
            return ChatThreadView.openedSuggestionForTesting
        }
        #expect(tapped != nil, "control: the tap opened a card")
        #expect(fromCard == tapped, "the card's Reply tag opens the tap's card: \(String(describing: fromCard)) vs \(String(describing: tapped))")
        Self.expectOwnDraft(fromCard, beside: tapped)
    }

    /// Opens the attached email's card with its chip, as the user presses it.
    private static func openEmailCard(_ chat: Chat) async throws -> UIViewController {
        // The chip shows once the email's body has loaded, after its bubble.
        let chipLabel = "Attachment \(attachedName)"
        try await waitUntil { HostedAccessibility.labels(in: chat.view).contains(chipLabel) }
        let chip = try #require(HostedAccessibility.elements(under: chat.view).first {
            $0.accessibilityLabel == chipLabel
        }, "control: the attached email's chip shows: \(labels(chat.view))")
        #expect(chip.accessibilityActivate(), "control: the chip takes a press")
        try await waitUntil { chat.presented != nil }
        return try #require(chat.presented, "control: the email's card opened")
    }

    @Test("The email card's Reply tag with no suggestion: the card closes and the chat stays")
    func cardReplyTagWithNoSuggestion() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: false) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion")
                let emailCard = try await Self.openEmailCard(chat)
                try await Self.waitUntil { Self.cardReplyTag(in: emailCard.view) != nil }
                let tag = try #require(Self.cardReplyTag(in: emailCard.view),
                                       "control: the card shows its Reply tag: \(Self.labels(emailCard.view))")
                #expect(tag.accessibilityActivate(), "the card's Reply tag takes a tap")
                try await Self.waitUntil { chat.presented == nil }
                #expect(chat.presented == nil, "the email card closed")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no compose card: there is no suggestion")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened a card")
                #expect(Self.labels(chat.view).contains { $0.contains("Lunch on Tuesday?") }, "the chat stays")
            }
        }
    }

    /// The card's tag asks from a chat already on screen, so leaving that chat ends its request,
    /// as the inbox tag's open ends the open's.
    @Test("The email card's Reply tag, then a screen pushed over the chat before the suggestion is ready: no card on the return")
    func cardReplyTagThenLeftOpensNothing() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: false) { chat in
                let emailCard = try await Self.openEmailCard(chat)
                try await Self.waitUntil { Self.cardReplyTag(in: emailCard.view) != nil }
                let tag = try #require(Self.cardReplyTag(in: emailCard.view),
                                       "control: the card shows its Reply tag: \(Self.labels(emailCard.view))")
                #expect(tag.accessibilityActivate(), "the card's Reply tag takes a tap")
                try await Self.waitUntil { chat.presented == nil }
                #expect(chat.presented == nil, "control: the email card closed")
                chat.cover.pushed = true
                try await Self.waitUntil { Self.labels(chat.view).contains(Self.otherScreen) }
                #expect(Self.labels(chat.view).contains(Self.otherScreen), "control: another screen is over the chat")
                try await Self.writeSuggestion(chat)
                chat.cover.pushed = false
                try await Self.waitUntil { !Self.labels(chat.view).contains(Self.otherScreen) }
                NotificationCenter.default.post(name: .messageDataDidChange, object: chat.email.id)
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: back at the chat, the AI Suggestion shows")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: the chat was left before the suggestion was ready")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
            }
        }
    }

    // MARK: - 1b. Pushed, and asked again

    /// A NavigationStack push (`Host`), standing in for the app's split-view push.
    @Test("A chat pushed over a list opens the tap's card for the Reply tag")
    func pushedChatOpensTheCard() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: true, startsReply: true, pushesChat: true) { chat in
                try await Self.waitUntil { chat.presented != nil }
                #expect(chat.presented != nil, "the card opens in the pushed chat")
                #expect(ChatThreadView.openedSuggestionForTesting?.messageId == chat.email.id, "for its email")
                #expect(ChatThreadView.openedSuggestionForTesting?.suggestion?.textMessage == Self.ready)
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "the open is told its request ended")
            }
        }
    }

    @Test("The Reply tag tapped again on the chat already open opens the tap's card")
    func askedAgainOnTheOpenChat() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: true, startsReply: false) { chat in
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the AI Suggestion shows")
                let early = try await Self.waitUntil(seconds: 1) { chat.presented != nil }
                #expect(!early, "control: a plain open opens no card")
                chat.cover.startsReply = true
                try await Self.waitUntil { chat.presented != nil }
                #expect(chat.presented != nil, "asked again, the card opens")
                #expect(ChatThreadView.openedSuggestionForTesting?.suggestion?.textMessage == Self.ready)
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "the open is told its request ended")
            }
        }
    }

    // MARK: - 2. Not ready yet

    @Test("A suggestion not ready yet: the card opens once it shows, while the chat stays")
    func waitsForTheSuggestion() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                let early = try await Self.waitUntil(seconds: 1) { chat.presented != nil }
                #expect(!early, "no card before the suggestion")
                try await Self.writeSuggestion(chat)
                try await Self.waitUntil { chat.presented != nil }
                #expect(chat.presented != nil, "the card opens once the suggestion shows")
                #expect(ChatThreadView.openedSuggestionForTesting?.suggestion?.textMessage == Self.ready)
                #expect(chat.ended == 1)
            }
        }
    }

    // MARK: - 1c. The phone's second build, and going back

    /// The email's bubble shows: the chat is built and its open has landed.
    private static func bubbleShows(_ chat: Chat) -> Bool {
        labels(chat.view).contains { $0.contains("Lunch on Tuesday?") }
    }

    /// On iPhone, for a Reply-tag open, the collapsed split view builds the chat, sends it a
    /// disappear and builds it again for the same open (ADR-IOS-054). The disappear is not the user
    /// leaving.
    @Test("A chat built again for the same open after a disappear still opens the card for the Reply tag")
    func rebuiltChatKeepsTheRequest() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                chat.cover.built = false
                try await Self.waitUntil { !Self.bubbleShows(chat) }
                #expect(!Self.bubbleShows(chat), "control: the first chat is gone")
                chat.cover.built = true
                try await Self.waitUntil { Self.bubbleShows(chat) }
                #expect(Self.bubbleShows(chat), "control: the chat is built again")
                #expect(chat.cover.startsReply, "the disappear did not end the open's request")
                try await Self.writeSuggestion(chat)
                try await Self.waitUntil { chat.presented != nil }
                #expect(chat.presented != nil, "the chat built again opens the card once the suggestion shows")
                #expect(ChatThreadView.openedSuggestionForTesting?.suggestion?.textMessage == Self.ready)
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "the open is told its request ended, once")
            }
        }
    }

    @Test("Back before the suggestion is ready ends the request: a plain open of the email later opens no card")
    func backThenPlainOpenOpensNothing() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                chat.cover.selected = false
                try await Self.waitUntil { !Self.bubbleShows(chat) }
                #expect(!Self.bubbleShows(chat), "control: the user went back")
                #expect(!chat.cover.startsReply, "going back ends the open's request")
                chat.cover.selected = true
                try await Self.waitUntil { Self.bubbleShows(chat) }
                #expect(Self.bubbleShows(chat), "control: the email opened again, by a plain open")
                try await Self.writeSuggestion(chat)
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the AI Suggestion shows")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: the plain open asked for none")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
            }
        }
    }

    // MARK: - 3. Left before ready

    @Test("A chat that left before the suggestion was ready never opens the card on its return")
    func leftBeforeReadyOpensNothing() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                chat.cover.pushed = true
                try await Self.waitUntil { Self.labels(chat.view).contains(Self.otherScreen) }
                #expect(Self.labels(chat.view).contains(Self.otherScreen), "control: another screen is over the chat")
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "leaving ends the request")
                try await Self.writeSuggestion(chat)
                chat.cover.pushed = false
                try await Self.waitUntil { !Self.labels(chat.view).contains(Self.otherScreen) }
                NotificationCenter.default.post(name: .messageDataDidChange, object: chat.email.id)
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: back at the chat, the AI Suggestion shows")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: the chat left before the suggestion was ready")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
                #expect(chat.ended == 1, "told once")
            }
        }
    }

    @Test("Something up over the chat before the suggestion is ready ends the request: no card when it shows")
    func sheetBeforeReadyEndsTheRequest() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                let emailCard = try await Self.openEmailCard(chat)
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "a card over the chat ends the request")
                emailCard.dismiss(animated: false)
                try await Self.waitUntil { chat.presented == nil }
                #expect(chat.presented == nil, "control: the email card closed")
                try await Self.writeSuggestion(chat)
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the AI Suggestion shows")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: something came up over the chat before the suggestion was ready")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
                #expect(chat.ended == 1, "told once")
            }
        }
    }

    @Test("The user's own words sent from the field end the request: no card when the suggestion shows")
    func fieldSendEndsTheRequest() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                try await Self.waitUntil { ThreadChatTests.type("", in: chat.view) }
                #expect(ThreadChatTests.type("Tuesday is fine", in: chat.view), "control: the field takes words")
                try await Task.sleep(for: .milliseconds(300))
                #expect(chat.ended == 0, "control: the request still waits")
                #expect(HostedAccessibility.activate("chatSend", in: chat.view),
                        "control: the field's Send takes a tap: \(HostedAccessibility.identifiers(in: chat.view))")
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "the user's own words end the request")
                try await Self.writeSuggestion(chat)
                // The field's send ended (nothing written): the row is the AI Suggestion again, ready
                // to be tapped, so a waiting request would open its card now.
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the AI Suggestion shows, ready")
                let opened = try await Self.waitUntil(seconds: 3) { chat.presented != nil }
                #expect(!opened, "no card: the user already answered in their own words")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
                #expect(chat.ended == 1, "told once")
            }
        }
    }

    // MARK: - 5. What the chat reads the request against

    @Test("A newer email arriving before the suggestion is ready ends the request: no card for its suggestion")
    func newerEmailEndsTheRequest() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                var newer = MessageHeader(
                    messageId: "reply-start-2", subject: "Re: Lunch plans", from: "Sam Lee <sam@example.com>",
                    fromAddress: "sam@example.com", to: "me@example.com", date: Date(),
                    snippet: "Or Wednesday?",
                    folderId: MessageIdentity.folderId(accountId: Self.account, folderPath: "INBOX"),
                    accountId: Self.account, folderPath: "INBOX", isInInbox: true)
                newer.rfc822MessageId = "<reply-start-2@example.com>"
                newer.inReplyTo = chat.email.rfc822MessageId
                newer.headerComplete = true
                newer.bodyComplete = true
                newer.isRead = true
                newer.summaryTextMessage = "Or Wednesday?"
                newer.cachedReply = Self.fullReply
                newer.replyTextMessage = Self.ready
                let row = newer
                try await chat.pool.write { db in
                    try row.insert(db)
                    try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Or Wednesday?</p>").insert(db)
                }
                // Announced as a mail merge announces new mail.
                NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
                try await Self.waitUntil { Self.labels(chat.view).contains { $0.contains("Or Wednesday?") } }
                #expect(Self.labels(chat.view).contains { $0.contains("Or Wednesday?") }, "control: the newer email joined the chat")
                // Its suggestion is ready and shows: a request bound to it would open the card now.
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the newer email's AI Suggestion shows, ready")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: the request was for the email the chat landed on")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
                try await Self.waitUntil { chat.ended == 1 }
                #expect(chat.ended == 1, "the newer email ends the request")
            }
        }
    }

    @Test("The iPad list's own sheet up beside the chat ends the request: no card when the suggestion shows")
    func listSheetEndsTheRequest() async throws {
        let list = ListPresentationState()
        list.isUp = true
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true, listPresentation: list) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                try await Self.writeSuggestion(chat)
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the AI Suggestion shows, ready")
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: the list's sheet is up beside the chat")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
                #expect(chat.ended == 1, "the list's sheet ends the request")
            }
        }
    }

    @Test("A compose up elsewhere ends the request: no card when the suggestion shows")
    func composeElsewhereEndsTheRequest() async throws {
        let router = AgentToolRouter.shared
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                router.composePresentationDidBegin()
                #expect(ChatNewEmailCover.composeOrPreviewIsUp, "control: a compose is up")
                try await Self.writeSuggestion(chat)
                try await Self.waitUntil { Self.ghost(in: chat.view) != nil }
                #expect(Self.ghost(in: chat.view) != nil, "control: the AI Suggestion shows, ready")
                router.composePresentationDidEnd()
                // The chat reads again with the compose gone: the request already ended.
                NotificationCenter.default.post(name: .messageDataDidChange, object: chat.email.id)
                let opened = try await Self.waitUntil(seconds: 2) { chat.presented != nil }
                #expect(!opened, "no card: a compose was up when the suggestion showed")
                #expect(ChatThreadView.openedSuggestionForTesting == nil, "nothing opened the card")
                #expect(chat.ended == 1, "the compose ends the request")
            }
        }
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @Test("The chat reads the request against its landing and its newest email")
    func requestInputWiring() throws {
        let chat = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(chat.contains("ChatReplyStart.Input( landed: didInitialScroll && isOnScreen, newestId: thread.newest?.id,"),
                "landed only once the first scroll settled and the chat is on screen; bound to the newest email")
    }
}
