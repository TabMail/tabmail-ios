/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import TabMail

/// The chat's line that names TabMail Account, tapped in a screen that is over the mail screens: that screen
/// closes as its own Back or Close does, and then the page is on the screen (#2340). Before, the page opened
/// behind it. The app's own navigation, mounted; the stored sign-in has run out, so the assistant answers with the line itself.
@Suite("TabMail Account opens in front: what the line was tapped in closes first", .serialized, .processGlobalState)
@MainActor
struct AccountLineClosesItsScreenTests {
    typealias Screen = SignalNotLostTests.Screen
    typealias Mail = LinkedEmailBackTests

    nonisolated static let words = "Shall we meet on Friday?"
    private nonisolated static let line = "You've been signed out."

    enum Under: CaseIterable { case inbox, openEmail }

    // MARK: - A new email's chat

    @Test("From a new email's chat the page opens in front, typed words are in Drafts, and Back leads to where it was opened",
          arguments: Under.allCases, [nil, words])
    func aNewEmailsChatClosesFirst(under: Under, typed: String?) async throws {
        try await Self.mailApp { screen in
            if under == .openEmail { try await Mail.openRow("Ann Example", screen) }
            let chat = try await Self.newEmail(screen)
            try await Self.tapTheLine(in: chat, typed: typed)
            try await Self.pageIsInFront(screen)
            let drafts = try await Self.drafts(screen)
            #expect(drafts == (typed.map { [$0] } ?? []))
            try await Mail.back(screen)
            if under == .openEmail {
                #expect(Mail.openEmail(screen)?.contains("Ann") == true, "Back shows the email: \(screen.labels)")
                try await Mail.back(screen)
            }
            #expect(Mail.openEmail(screen) == nil && screen.showsRow, "then the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    @Test("The new email the inbox's Compose button opens closes too: its words are in Drafts and one Back leads to the inbox")
    func aPushedNewEmailClosesFirst() async throws {
        try await Self.mailApp { screen in
            try await Self.tapTheLine(in: try await Self.pushedNewEmail(screen), typed: Self.words)
            try await Self.pageIsInFront(screen)
            let drafts = try await Self.drafts(screen)
            #expect(drafts == [Self.words])
            try await Mail.back(screen)
            #expect(!Mail.showsAccountPage(screen) && screen.showsRow, "one Back leads to the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    @Test("Beside the list, a new email started over an open email closes too: the page is in front, and Back shows that email")
    func aNewEmailBesideTheListClosesFirst() async throws {
        try await Self.mailApp(beside: true) { screen in
            try await Mail.openRow("Ann Example", screen)
            try #require(Mail.openEmail(screen)?.contains("Ann") == true && screen.shows("Ben Example"), "control: Ann's email beside the list: \(screen.labels)")
            try await Self.tapTheLine(in: try await Self.pushedNewEmail(screen), typed: Self.words)
            try await Self.pageIsInFront(screen)
            let drafts = try await Self.drafts(screen)
            #expect(drafts == [Self.words])
            try await Mail.back(screen)
            #expect(!Mail.showsAccountPage(screen) && Mail.openEmail(screen)?.contains("Ann") == true, "Back shows the email: \(screen.labels)")
            for name in ["Ben Example", "Ann Example"] {
                try await Mail.openRow(name, screen)
                #expect(Mail.openEmail(screen)?.contains(name.prefix(3)) == true, "\(name)'s row opens it: \(screen.labels)")
            }
        }
    }

    @Test("Two quick taps open one page")
    func twoTapsOnePage() async throws {
        try await Self.mailApp { screen in
            let chat = try await Self.newEmail(screen)
            try await Self.tapTheLine(in: chat, times: 2)
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(!Mail.showsAccountPage(screen) && screen.showsRow, "one Back leads to the inbox: \(screen.labels)")
        }
    }

    enum Question: CaseIterable { case photoStillLoading, saveRefused }

    @Test("Staying at Back's question forgets the tap: the page does not open, nor when the email is closed by hand later", arguments: Question.allCases)
    func stayingForgetsTheTap(question: Question) async throws {
        try await Self.withQuestion(question) { screen, chat in
            try await Self.tapTheLine(in: chat, typed: Self.words)
            try await Self.answer(question, "Stay", screen)
            let stays = try await screen.keeps { Self.top(screen) === chat && !Mail.showsAccountPage(screen) }
            #expect(stays, "the email stays and nothing opens behind it")
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: chat.view), "Back takes a tap")
            try await Self.answer(question, question.leaves, screen)
            try await screen.wait { Self.top(screen) == nil }
            #expect(Self.top(screen) == nil, "the email closes")
            let closed = try await screen.keeps { !Mail.showsAccountPage(screen) }
            #expect(closed, "Back alone opens no page: \(screen.labels)")
        }
    }

    @Test("Leaving at Back's question opens the page", arguments: Question.allCases)
    func leavingOpensThePage(question: Question) async throws {
        try await Self.withQuestion(question) { screen, chat in
            try await Self.tapTheLine(in: chat, typed: Self.words)
            try await screen.wait { Self.alert(screen) != nil }
            #expect(!Mail.showsAccountPage(screen), "nothing opens before the answer")
            try await Self.answer(question, question.leaves, screen)
            try await Self.pageIsInFront(screen)
        }
    }

    @Test("A tap while Back's question is up changes nothing: the question is answered as before and no page opens", arguments: Question.allCases)
    func aTapUnderTheQuestion(question: Question) async throws {
        try await Self.withQuestion(question) { screen, chat in
            let link = try await Self.theLine(in: chat)
            try await Self.write(Self.words, in: chat)
            // The panel's scrim covers nothing of the header: Back is there while the panel is open.
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: chat.view), "Back takes a tap")
            try await screen.wait { Self.alert(screen) != nil }
            _ = link.accessibilityActivate()
            try await ThreadChatTests.settle()
            try await Self.answer(question, question.leaves, screen)
            try await screen.wait { Self.top(screen) == nil }
            #expect(Self.top(screen) == nil, "the email closes")
            let closed = try await screen.keeps { !Mail.showsAccountPage(screen) }
            #expect(closed, "no page: \(screen.labels)")
        }
    }

    @Test("After staying, the edge swipe that leaves the emptied email opens no page")
    func theBackSwipeAfterStaying() async throws {
        try await Self.mailApp { screen in
            let chat = try await Self.pushedNewEmail(screen)
            let (model, photoLands) = try Self.holdAPhoto()
            defer { photoLands.finish() }
            try await Self.tapTheLine(in: chat)
            try await Self.answer(.photoStillLoading, "Stay", screen)
            photoLands.finish()
            try await screen.wait { model.attachments.count == 1 }
            model.removeAttachment(at: 0)
            try await screen.wait { !model.savesBeforeLeaving }
            try #require(!model.savesBeforeLeaving, "control: with nothing left to save the system's swipe may leave (`ChatBackSwipeGate`)")
            try await Mail.back(screen)
            let shows = try await screen.keeps { Self.top(screen) == nil && screen.showsRow && !Mail.showsAccountPage(screen) }
            #expect(shows, "the inbox, and no page over it: \(screen.labels)")
        }
    }

    @Test("After staying, a save refused as the app is left asks anew: leaving then opens no page")
    func theAppLeftAfterStaying() async throws {
        let app = Phase()
        try await Self.withQuestion(.saveRefused, app) { screen, chat in
            try await Self.tapTheLine(in: chat, typed: Self.words)
            try await Self.answer(.saveRefused, "Stay", screen)
            app.phase = .background
            try await Self.answer(.saveRefused, Question.saveRefused.leaves, screen)
            app.phase = .active
            try await screen.wait { Self.top(screen) == nil }
            #expect(Self.top(screen) == nil, "the email closes")
            let closed = try await screen.keeps { !Mail.showsAccountPage(screen) }
            #expect(closed, "no page: \(screen.labels)")
        }
    }

    @Test("From a saved draft opened again the page opens in front too")
    func aReopenedDraftClosesFirst() async throws {
        try await Self.mailApp { screen in
            let now = Date().timeIntervalSince1970, none = Draft.encodeStringArray([])
            var saved = Draft(
                id: Draft.newEmailKey(), accountId: ThreadChatTests.accountA, toJSON: none, ccJSON: none, bccJSON: none, subject: "", body: Self.words,
                replyToId: nil, isForward: false, editHistoryJSON: nil, createdAt: now, updatedAt: now, serverDraftId: nil, serverPushStatus: nil,
                rfc822MessageId: nil, attachmentsDirName: nil)
            saved.instanceEpoch = "account-line"
            let draft = saved
            try await screen.pool.write { try draft.insert($0) }
            // Compose opens the draft the assistant is working on.
            let key = ActiveAgentTracker.composeSessionKey(draftId: draft.id, epoch: "account-line")
            ActiveAgentTracker.shared.setWorking(key)
            defer { ActiveAgentTracker.shared.clearWorking(key) }
            #expect(HostedAccessibility.activate(labelled: "Compose", in: screen.view), "control: Compose takes a tap: \(screen.labels)")
            try await screen.wait { Self.top(screen).map { HostedAccessibility.identifiers(in: $0.view).contains(ChatNewThreadView.backId) } == true }
            try await ThreadChatTests.settle()
            let chat = try #require(Self.top(screen), "control: the draft is up")
            #expect(Self.fields(in: chat.view).contains(Self.words), "control: with its words")
            ActiveAgentTracker.shared.clearWorking(key)
            try await Self.tapTheLine(in: chat)
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(screen.showsRow, "Back leads to the inbox: \(screen.labels)")
        }
    }

    @Test("A notification tapped as the email closes: nothing is left over the app, and Back leads through its email to the inbox")
    func aNotificationInBetween() async throws {
        try await Self.mailApp { screen in
            let chat = try await Self.newEmail(screen)
            try await Self.tapTheLine(in: chat)
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(Mail.openEmail(screen)?.contains("Ann") == true, "the notification's email: \(screen.labels)")
            try await Mail.back(screen)
            #expect(Mail.openEmail(screen) == nil && screen.showsRow, "then the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ben Example", "Ann Example"], screen)
        }
    }

    // MARK: - The assistant's compose over the chat

    @Test("From the assistant's compose over a new email's chat, its question answered, both close and the page opens; Drafts has what was saved, and the words typed in the chat",
          arguments: ["Discard", "Save"])
    func aComposeOverTheChatClosesBoth(answer: String) async throws {
        try await Self.mailApp { screen in
            let chat = try await Self.newEmail(screen)
            try await Self.write(Self.words, in: chat)
            let compose = try await Self.assistantsCompose(over: chat, screen)
            try await Self.tapTheLine(in: compose)
            try await Self.answerSaveDraft(answer, screen)
            try await Self.pageIsInFront(screen)
            // The chat's own closing saves its words after the compose has gone.
            let expected = (answer == "Save" ? ["Written by the assistant."] : []) + [Self.words]
            try await ThreadChatTests.settle()
            let drafts = try await Self.drafts(screen)
            #expect(drafts.sorted() == expected.sorted(), "each once")
            try await Mail.back(screen)
            #expect(screen.showsRow, "Back leads to the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    @Test("Cancel in that compose forgets the tap: closed by hand later, the chat is in front and no page opens")
    func cancelInTheComposeForgetsTheTap() async throws {
        try await Self.mailApp { screen in
            let chat = try await Self.newEmail(screen)
            let compose = try await Self.assistantsCompose(over: chat, screen)
            try await Self.tapTheLine(in: compose)
            try await Self.answerSaveDraft("Cancel", screen)
            let stays = try await screen.keeps { Self.top(screen) === compose && !Mail.showsAccountPage(screen) }
            #expect(stays, "the compose stays")
            if HostedAccessibility.identifiers(in: compose.view).contains("chatClose") {
                #expect(HostedAccessibility.activate("chatClose", in: compose.view))
                try await ThreadChatTests.settle()
            }
            #expect(HostedAccessibility.activate(labelled: "Close", in: compose.view), "Close takes a tap")
            try await Self.answerSaveDraft("Discard", screen)
            try await screen.wait { Self.top(screen) === chat }
            let back = try await screen.keeps { Self.top(screen) === chat && !Mail.showsAccountPage(screen) }
            #expect(back, "the chat is in front, and stays")
        }
    }

    @Test("After staying in the chat, a second compose closed by hand leaves the chat in front")
    func aSecondComposeAfterStaying() async throws {
        try await Self.withQuestion(.saveRefused) { screen, chat in
            try await Self.write(Self.words, in: chat)
            try await Self.tapTheLine(in: try await Self.assistantsCompose(over: chat, screen))
            try await Self.answerSaveDraft("Discard", screen)
            try await Self.answer(.saveRefused, "Stay", screen)
            let second = try await Self.assistantsCompose(over: chat, screen)
            #expect(HostedAccessibility.activate(labelled: "Close", in: second.view), "Close takes a tap")
            try await Self.answerSaveDraft("Discard", screen)
            try await screen.wait { Self.top(screen) === chat }
            let stays = try await screen.keeps { Self.top(screen) === chat && !Mail.showsAccountPage(screen) }
            #expect(stays, "the chat is in front, asks nothing, and stays")
        }
    }

    @Test("From the compose an Undo opens again over a new email's chat both close and the page opens")
    func anUndosComposeClosesBoth() async throws {
        try await Self.mailApp { screen in
            let chat = try await Self.newEmail(screen)
            let compose = try await Self.assistantsCompose(over: chat, screen)
            #expect(HostedAccessibility.activate(ComposeView.sendButtonId, in: compose.view), "control: Send takes a tap")
            try await screen.wait { Self.top(screen) === chat && HostedAccessibility.identifiers(in: chat.view).contains(ChatUndoSendStatus.undoId) }
            #expect(HostedAccessibility.activate(ChatUndoSendStatus.undoId, in: chat.view), "control: the bubble's Undo takes a tap")
            try await screen.wait { Self.top(screen).map { $0 !== chat && HostedAccessibility.identifiers(in: $0.view).contains("chatPill") } == true }
            let again = try #require(Self.top(screen), "control: the compose is up again")
            try #require(again !== chat, "control: over the chat")
            try await Task.sleep(for: .seconds(1))
            try await Self.tapTheLine(in: again)
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(screen.showsRow, "Back leads to the inbox: \(screen.labels)")
        }
    }

    // MARK: - Search

    /// An email opened in the inbox's own Search. A sheet the inbox doesn't know of won't do: the inbox would take
    /// a tapped address under it.
    static func emailInSearch(_ screen: Screen) async throws -> UIViewController {
        #expect(HostedAccessibility.activate(labelled: "Search", in: screen.view), "control: Search takes a tap: \(screen.labels)")
        try await screen.wait { top(screen) != nil }
        try await ThreadChatTests.settle()
        let search = try #require(screen.window.rootViewController?.presentedViewController, "control: Search is up")
        #expect(ThreadChatTests.type("Lunch", in: search.view), "control: Search takes words")
        func hit() -> NSObject? {
            HostedAccessibility.elements(under: search.view).first {
                $0.accessibilityLabel?.contains("Ann Example") == true && $0.accessibilityTraits.contains(.button)
            }
        }
        try await screen.wait { hit() != nil }
        let row = try #require(hit(), "control: Search finds the email: \(HostedAccessibility.labels(in: search.view).prefix(20))")
        #expect(row.accessibilityActivate(), "control: the result takes a tap")
        try await screen.wait { HostedAccessibility.identifiers(in: search.view).contains("chatReplyPill") }
        try await ThreadChatTests.settle()
        return search
    }

    enum Over: CaseIterable { case nothing, newEmail, forward, emailCard, namedEmail }

    /// The chat the line is tapped in: the shown one, or what is opened over it.
    private static func over(_ over: Over, _ shown: UIViewController, _ screen: Screen) async throws -> UIViewController {
        switch over {
        case .nothing: return shown
        case .newEmail: return try await newEmail(screen)
        case .emailCard: return try await emailCard(in: shown.view, over: shown, screen)
        case .namedEmail:
            let stored = try await screen.pool.read { db in try MessageHeader.fetchAll(db) }
            let other = try #require(stored.first { $0.from == "Ben Example" }, "control: the second email")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { top(screen).map { $0 !== shown && HostedAccessibility.identifiers(in: $0.view).contains(NamedEmailInFront.backId) } == true }
            try await ThreadChatTests.settle()
            let named = try #require(top(screen), "control: the named email is up")
            try #require(named !== shown, "control: the named email is over Search")
            return named
        case .forward:
            #expect(HostedAccessibility.activate(labelled: "Forward", in: shown.view), "control: Forward takes a tap")
            try await screen.wait { top(screen).map { $0 !== shown && HostedAccessibility.identifiers(in: $0.view).contains("chatPill") } == true }
            let compose = try #require(top(screen), "control: the forward is up")
            try #require(compose !== shown, "control: the forward is over the email")
            // Compose has loaded by then: what it opens with is its email, not a change.
            try await Task.sleep(for: .seconds(1))
            return compose
        }
    }

    @Test("From an email opened in Search, and from what is open over it, Search closes and the page opens in front", arguments: Over.allCases)
    func searchClosesFirst(over: Over) async throws {
        try await Self.mailApp { screen in
            let search = try await Self.emailInSearch(screen)
            let chat = try await Self.over(over, search, screen)
            try await Self.tapTheLine(in: chat)
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(screen.showsRow, "Back leads to the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    // MARK: - The card of one email over its chat

    @Test("From the card of one email over its chat the card closes and the page opens in front; Back leads to that email, and words typed in the card's chat are still there")
    func theEmailCardClosesFirst() async throws {
        try await Self.mailApp { screen in
            try await Mail.openRow("Ann Example", screen)
            let card = try await Self.emailCard(in: Mail.page(screen), over: nil, screen)
            let link = try await Self.theLine(in: card)
            #expect(ThreadChatTests.type(Self.words, in: card.view), "control: the panel takes words")
            try await ThreadChatTests.settle()
            #expect(link.accessibilityActivate(), "the line takes a tap")
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(Mail.openEmail(screen)?.contains("Ann") == true, "Back shows the email: \(screen.labels)")
            #expect(Self.fields(in: Mail.page(screen)).contains(Self.words), "its chat still has the words")
            try await Mail.back(screen)
            #expect(Mail.openEmail(screen) == nil && screen.showsRow, "then the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ben Example", "Ann Example"], screen)
        }
    }

    @Test("From an email named over that card both close and the page opens in front; Back leads to the card's email")
    func theNamedEmailOverTheCardClosesToo() async throws {
        try await Self.mailApp { screen in
            try await Mail.openRow("Ann Example", screen)
            let card = try await Self.emailCard(in: Mail.page(screen), over: nil, screen)
            let named = try await Self.over(.namedEmail, card, screen)
            try await Self.tapTheLine(in: named)
            try await Self.pageIsInFront(screen)
            try await Mail.back(screen)
            #expect(Mail.openEmail(screen)?.contains("Ann") == true, "Back shows the email: \(screen.labels)")
            try await Mail.back(screen)
            #expect(Mail.openEmail(screen) == nil && screen.showsRow, "then the inbox: \(screen.labels)")
            try await Mail.everyRowOpens(["Ben Example", "Ann Example"], screen)
        }
    }

    private static func emailCard(in chat: UIView, over shown: UIViewController?, _ screen: Screen) async throws -> UIViewController {
        // The email Search opened glows, under another identifier.
        #expect(HostedAccessibility.activate(ChatBubbleView.bubbleId, in: chat) || HostedAccessibility.activate(ChatBubbleView.highlightedBubbleId, in: chat),
                "control: the bubble takes a tap: \(HostedAccessibility.labels(in: chat).prefix(12))")
        try await screen.wait { top(screen).map { $0 !== shown && HostedAccessibility.identifiers(in: $0.view).contains("chatPill") } == true }
        try await ThreadChatTests.settle()
        let card = try #require(top(screen), "control: the card is up")
        try #require(card !== shown, "control: the card is over the chat")
        return card
    }

    private static func fields(in view: UIView) -> [String] {
        [(view as? UITextView)?.text, (view as? UITextField)?.text].compactMap { $0 } + view.subviews.flatMap(fields)
    }

    // MARK: - The app and the finger

    /// The app in front, or left.
    @MainActor @Observable final class Phase { var phase = ScenePhase.active }

    private struct App: View {
        let app: Phase
        var body: some View { MailNavigationView().environment(StoreKitManager()).environment(\.scenePhase, app.phase) }
    }

    /// The app's mail screens with two rows, a sign-in that has run out, and Drafts folders unless a save must be refused.
    private static func mailApp(
        draftsFolder: Bool = true, beside: Bool = false, _ app: Phase = Phase(), _ body: @MainActor (Screen) async throws -> Void
    ) async throws {
        let used = UsedAppForTesting()
        AgentToolRouter.shared.resetComposeQueueForTesting()
        defer {
            AgentToolRouter.shared.resetComposeQueueForTesting()
            used.restore()
        }
        let lastEnd = ComposeAccountLinkTests.LastEnd()
        let observer = NotificationCenter.default.addObserver(forName: .tabMailSessionEnded, object: nil, queue: nil) { _ in
            lastEnd.time.withLock { $0 = Date() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await SignedInUserForTesting.withNobody {
            try ComposeAccountLinkTests.storeARunOutSignIn()
            try await SignalNotLostTests().shown(sideBySide: beside) { _ in App(app: app) } body: { screen in
                if beside { try await Mail.putBeside(screen) }
                if draftsFolder {
                    for account in [ThreadChatTests.accountA, ThreadChatTests.accountB] {
                        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Drafts", role: .drafts, pool: screen.pool)
                    }
                }
                _ = try await Mail.twoRows(screen)
                try await body(screen)
                try await ComposeAccountLinkTests.accountPageHasAsked(lastEnd)
            }
        }
    }

    private static func top(_ screen: Screen) -> UIViewController? {
        var top = screen.window.rootViewController?.presentedViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    private static func alert(_ screen: Screen) -> UIAlertController? { top(screen) as? UIAlertController }

    private static func pageIsInFront(_ screen: Screen) async throws {
        try await screen.wait { top(screen) == nil && Mail.showsAccountPage(screen) }
        #expect(top(screen) == nil, "nothing is left over the app: \(top(screen).map { HostedAccessibility.labels(in: $0.view).prefix(8).joined(separator: " | ") } ?? "")")
        #expect(Mail.showsAccountPage(screen), "TabMail Account is open: \(screen.labels)")
        try await ThreadChatTests.settle()
    }

    /// A new email's chat over what is shown, from a tapped address.
    private static func newEmail(_ screen: Screen) async throws -> UIViewController {
        let before = top(screen)
        NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: ["email": "john@example.com", "name": "John"])
        try await screen.wait { top(screen).map { $0 !== before && HostedAccessibility.identifiers(in: $0.view).contains(ChatNewThreadView.backId) } == true }
        try await ThreadChatTests.settle()
        let chat = try #require(top(screen), "control: the new email is up: \(screen.labels)")
        try #require(chat !== before && !(chat is UIAlertController), "control: the new email is on top")
        return chat
    }

    /// The new email the inbox's Compose button opens: a page, not over the app.
    private static func pushedNewEmail(_ screen: Screen) async throws -> UIViewController {
        #expect(HostedAccessibility.activate(labelled: "Compose", in: screen.view), "control: Compose takes a tap: \(screen.labels)")
        try await screen.wait { HostedAccessibility.identifiers(in: screen.view).contains(ChatNewThreadView.backId) }
        try await ThreadChatTests.settle()
        try #require(top(screen) == nil && HostedAccessibility.identifiers(in: screen.view).contains(ChatNewThreadView.backId), "control: the new email is a page: \(screen.labels)")
        return Mail.topPage(screen)
    }

    private static func write(_ words: String, in chat: UIViewController) async throws {
        #expect(ThreadChatTests.type(words, in: chat.view), "control: the field takes words")
        try await ThreadChatTests.settle()
    }

    /// Asks the assistant, whose sign-in has run out, and returns the line it answers with.
    private static func theLine(in controller: UIViewController) async throws -> NSObject {
        let view: UIView = controller.view
        if HostedAccessibility.identifiers(in: view).contains("chatPill") {
            try await ComposeAccountLinkTests.askTheAI(in: controller)
        } else {
            try await ThreadChatTests.openPanel(in: view)
            #expect(ThreadChatTests.type("Make it friendlier", in: view), "control: the panel takes words")
            try await ThreadChatTests.settle()
            #expect(HostedAccessibility.activate("chatSend", in: view), "control: Send takes a tap")
        }
        func link() -> NSObject? {
            HostedAccessibility.elements(under: view).first {
                $0.accessibilityLabel?.contains(line) == true && $0.accessibilityTraits.contains(.button)
            }
        }
        try await ThreadChatTests.wait { link() != nil }
        return try #require(link(), "control: the line is there: \(HostedAccessibility.labels(in: view).suffix(12))")
    }

    /// `typed` is left in the box after the answer: the panel and the closed field share it, and a question clears it.
    private static func tapTheLine(in controller: UIViewController, typed: String? = nil, times: Int = 1) async throws {
        let link = try await theLine(in: controller)
        if let typed { try await write(typed, in: controller) }
        for _ in 0..<times { #expect(link.accessibilityActivate(), "the line takes a tap") }
    }

    private static func drafts(_ screen: Screen) async throws -> [String] {
        try await screen.pool.read { try Row.fetchAll($0, sql: "SELECT body FROM draft").map { $0["body"] as String? ?? "" } }
    }

    /// A new email that Back asks about once words are typed: a photo that never lands, or no place to save them.
    private static func withQuestion(_ question: Question, _ app: Phase = Phase(), _ body: @MainActor (Screen, UIViewController) async throws -> Void) async throws {
        try await mailApp(draftsFolder: question != .saveRefused, app) { screen in
            let chat = try await newEmail(screen)
            let photoLands = question == .photoStillLoading ? try holdAPhoto().lands : nil
            defer { photoLands?.finish() }
            try await body(screen, chat)
        }
    }

    /// The new email shown.
    private static func shownEmail() throws -> ChatNewThreadModel {
        let models = NSMutableArray()
        NotificationCenter.default.post(name: .chatNewEmailModelForTesting, object: models)
        return try #require(models.lastObject as? ChatNewThreadModel, "control: the chat's email")
    }

    /// A photo picked for the new email shown, still loading until `lands` finishes.
    private static func holdAPhoto() throws -> (email: ChatNewThreadModel, lands: AsyncStream<Void>.Continuation) {
        let model = try shownEmail()
        let (held, lands) = AsyncStream<Void>.makeStream()
        _ = model.addPicked(["photo"]) { _ in
            for await _ in held { break }
            return (data: Data([7]) as Data?, type: UTType.png as UTType?)
        }
        return (model, lands)
    }

    private static func answer(_ question: Question, _ button: String, _ screen: Screen) async throws {
        try await screen.wait { alert(screen)?.title == question.title }
        let asked = try #require(alert(screen), "Back asks: \(top(screen).map { HostedAccessibility.labels(in: $0.view).prefix(8).joined(separator: " | ") } ?? "nothing up")")
        #expect(asked.title == question.title)
        try SameAccountSignInTests.press(button, on: asked)
        try await screen.wait { asked.presentingViewController == nil }
    }

    private static func answerSaveDraft(_ button: String, _ screen: Screen) async throws {
        try await screen.wait { alert(screen)?.title == "Save Draft?" }
        let asked = try #require(alert(screen), "Close asks")
        try SameAccountSignInTests.press(button, on: asked)
        try await screen.wait { asked.presentingViewController == nil }
    }

    /// The compose the assistant opens over the new email's chat it was asked in.
    private static func assistantsCompose(over chat: UIViewController, _ screen: Screen) async throws -> UIViewController {
        let model = try shownEmail()
        AgentToolRouter.shared.enqueueCompose(AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: ["john@example.com"], cc: [], bcc: [], subject: "Plans", body: "Written by the assistant.",
            origin: ComposeOrigin(sessionKey: model.sessionKey, screen: .chat, fromAccountId: model.account?.id)))
        try await screen.wait { top(screen).map { $0 !== chat && HostedAccessibility.identifiers(in: $0.view).contains("chatPill") } == true }
        let compose = try #require(top(screen), "control: the compose is up")
        try #require(compose !== chat, "control: the compose is over the chat")
        // Compose has loaded by then: what it opens with is its email, not a change.
        try await Task.sleep(for: .seconds(1))
        return compose
    }
}

private extension AccountLineClosesItsScreenTests.Question {
    var title: String { self == .photoStillLoading ? "A photo is still loading" : "This draft couldn't be saved" }
    var leaves: String { self == .photoStillLoading ? "Leave without it" : "Leave without saving" }
}
