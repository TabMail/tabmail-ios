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
///     leaves: the same compose card is open (the same email, suggestion, envelope and draft), and
///     nothing is sent. It opens once: closing the card does not open it again.
///  1a. The Reply tag on the chat's email card does the same: the email card closes, then the
///     same compose card opens, and nothing is sent.
///  2. A suggestion that is not ready yet: the card opens once it shows, while the chat stays.
///  3. A chat that left the screen before the suggestion was ready never opens the card, when the
///     suggestion shows on its return.
///  4. The request is taken at most once; it ends unfired when the chat's newest email changes, or
///     something comes up over the chat, before the suggestion is ready; a plain open asks nothing.
///  5. The request stays only while its own open is the selection.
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
        #expect(!start.take(Self.input(landed: false, ready: true)), "not before the open lands")
        #expect(start.isPending, "still waiting")
        #expect(!start.take(Self.input()), "not before the suggestion is ready")
        #expect(start.isPending, "still waiting")
        #expect(start.take(Self.input(ready: true)), "taken once the suggestion is ready")
        #expect(!start.isPending, "taking it ends it")
        #expect(!start.take(Self.input(ready: true)), "never a second time")
    }

    @Test("A plain open asks nothing")
    func plainOpenAsksNothing() {
        var start = ChatReplyStart(requested: false)
        #expect(!start.take(Self.input(ready: true)))
        #expect(!start.isPending)
    }

    @Test("Ended unfired: the chat left, its newest email changed, or something came up over it")
    func endedUnfired() {
        var left = ChatReplyStart(requested: true)
        #expect(!left.take(Self.input()))
        left.drop()
        #expect(!left.take(Self.input(ready: true)), "the chat left before the suggestion was ready")

        var newer = ChatReplyStart(requested: true)
        #expect(!newer.take(Self.input(newest: "e1")))
        #expect(!newer.take(Self.input(newest: "e2", ready: true)), "a newer email's suggestion is not the one asked for")
        #expect(!newer.isPending)

        var covered = ChatReplyStart(requested: true)
        #expect(!covered.take(Self.input(presenting: true)))
        #expect(!covered.isPending, "a card or sheet the user opened ends it")
        #expect(!covered.take(Self.input(ready: true)))

        var notLanded = ChatReplyStart(requested: true)
        #expect(!notLanded.take(Self.input(landed: false, newest: "e0")))
        #expect(notLanded.take(Self.input(newest: "e1", ready: true)),
                "control: the newest before the landing is not the one the request binds")
    }

    @Test("The request stays only while its own open is the selection")
    func requestFollowsTheSelection() {
        let id = "acc1:INBOX:m1"
        #expect(ChatReplyStart.requestedId(afterSelecting: id, requested: id) == id, "its own open")
        #expect(ChatReplyStart.requestedId(afterSelecting: nil, requested: id) == nil, "closed")
        #expect(ChatReplyStart.requestedId(afterSelecting: "acc1:INBOX:m2", requested: id) == nil, "another email")
        #expect(ChatReplyStart.requestedId(afterSelecting: id, requested: nil) == nil, "nothing asked")
    }

    // MARK: - The chat, opened for real

    @Observable
    final class Cover {
        var pushed = false
    }

    /// The open as the inbox's selection makes it, inside a stack a test can push over.
    private struct Host: View {
        @Bindable var cover: Cover
        let messageId: String
        let startsReply: Bool
        let ended: () -> Void

        var body: some View {
            NavigationStack {
                MessageOpenView(messageId: messageId, startsReply: startsReply, replyStartEnded: ended)
                    .navigationDestination(isPresented: $cover.pushed) {
                        Text(ChatReplyStartTests.otherScreen)
                    }
            }
        }
    }

    nonisolated static let otherScreen = "Another screen"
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
    private func withChat<T>(ready: Bool, startsReply: Bool,
                             _ body: @MainActor (Chat) async throws -> T) async throws -> T {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        ChatPillState.shared.removeAllSessions()
        ChatThreadView.openedSuggestionForTesting = nil
        defer {
            ChatThreadView.openedSuggestionForTesting = nil
            ChatPillState.shared.removeAllSessions()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        do {
            let result = try await runChat(pool: pool, saved: saved, ready: ready, startsReply: startsReply, body)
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
        _ body: @MainActor (Chat) async throws -> T
    ) async throws -> T {
        saved.setChatView(on: true)
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "INBOX", role: .inbox, pool: pool)
        let email = Self.header(ready: ready)
        // An attached email, whose chip opens the email's card.
        var body = MessageBody(contentKey: ContentKey(rawValue: email.id), htmlContent: "<p>Lunch on Tuesday?</p>")
        let attached = [AttachmentInfo(filename: Self.attachedName, contentType: "message/rfc822", section: "2",
                                       size: 10, encoding: nil)]
        body.attachmentsJSON = String(decoding: try JSONEncoder().encode(attached), as: UTF8.self)
        let bodyRow = body
        try await pool.write { db in
            try email.insert(db)
            try bodyRow.insert(db)
        }
        // The compose card reads the app's accounts from the navigation store, as in the app.
        let navigationStore = NavigationStore()
        navigationStore.accounts = try await pool.read { try Account.fetchAll($0) }

        let cover = Cover()
        var chatRef: Chat?
        let host = Host(cover: cover, messageId: email.id, startsReply: startsReply) { chatRef?.ended += 1 }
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
            window.isHidden = true
            window.rootViewController = nil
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
        try await chat.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET cachedReply = ?, replyTextMessage = ? WHERE id = ?",
                           arguments: [fullReply, ready, id])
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
            let chip = try #require(HostedAccessibility.elements(under: chat.view).first {
                $0.accessibilityLabel == "Attachment \(Self.attachedName)"
            }, "control: the attached email's chip shows: \(Self.labels(chat.view))")
            #expect(chip.accessibilityActivate(), "control: the chip takes a press")
            try await Self.waitUntil { chat.presented != nil }
            let emailCard = try #require(chat.presented, "control: the email's card opened")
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
            #expect(chat.ended == 0, "the card's request is the chat's own: the open is told nothing")
            return ChatThreadView.openedSuggestionForTesting
        }
        #expect(tapped != nil, "control: the tap opened a card")
        #expect(fromCard == tapped, "the card's Reply tag opens the tap's card: \(String(describing: fromCard)) vs \(String(describing: tapped))")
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

    // MARK: - 3. Left before ready

    @Test("A chat that left before the suggestion was ready never opens the card on its return")
    func leftBeforeReadyOpensNothing() async throws {
        try await HostedAccessibility.withAutomation {
            try await withChat(ready: false, startsReply: true) { chat in
                #expect(Self.ghost(in: chat.view) == nil, "control: no AI Suggestion yet")
                chat.cover.pushed = true
                try await Self.waitUntil { Self.labels(chat.view).contains(Self.otherScreen) }
                #expect(Self.labels(chat.view).contains(Self.otherScreen), "control: another screen is over the chat")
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
}
