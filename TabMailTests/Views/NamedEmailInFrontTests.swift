/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// An email the assistant names opens over Search and over an email's card, and Back leads there again
/// (#2406). The app's own navigation, mounted.
@Suite("An email the assistant names opens over the screen in front", .serialized, .processGlobalState)
@MainActor
struct NamedEmailInFrontTests {

    typealias Screen = SignalNotLostTests.Screen

    /// `answer`: an email the inbox's own chat opened, as from an answer; `answerBesideTheList`: the same in landscape
    /// on a large iPhone (ios#2432).
    enum Front: CaseIterable {
        case search, card, answer, answerBesideTheList
        static let answers: [Front] = [.answer, .answerBesideTheList]
    }

    @Test("It opens over the screen in front, and Back shows that same screen again", arguments: Front.allCases)
    func opensInFront(front: Front) async throws {
        try await Self.withFront(front) { screen, other, below in
            let modals = PendingSendService.shared.openChatModals
            try await Self.name(other, screen)
            #expect(Self.namesOnTop(screen).contains("Ben"), "the named email is in front: \(Self.labelsOnTop(screen))")
            #expect(PendingSendService.shared.openChatModals == modals + 1, "an Undo in its chat reports here, and the screen under it stays")
            #expect(below.presentedViewController != nil && Self.isUp(below), "the screen under it is still there")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "Back shows the screen it was named on: \(Self.labelsOnTop(screen))")
            // The cover counts as gone once its closing begins; it leaves the count when the closing ends.
            try await screen.wait { PendingSendService.shared.openChatModals == modals }
            #expect(PendingSendService.shared.openChatModals == modals, "and Undo reports there again")
        }
    }

    @Test("The assistant's panel it was named in is still open after Back", arguments: Front.allCases)
    func theAnswerStays(front: Front) async throws {
        try await Self.withPanelOpen(front) { screen, other, below in
            try await Self.name(other, screen)
            try #require(Self.namesOnTop(screen).contains("Ben"), "control: the named email is in front: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) === below && HostedAccessibility.identifiers(in: below.view).contains("chatClose"),
                    "the panel is open: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("A new email asked for in the named email opens once, over it, and the screen under it keeps its open panel",
          arguments: Front.allCases, [false, true])
    func aNewEmailAskedForInIt(front: Front, inASecondOne: Bool) async throws {
        try await Self.withPanelOpen(front) { screen, other, first in
            var below = first
            if inASecondOne {
                try await Self.name(other, screen)
                below = Self.top(screen)
                try #require(below !== first, "control: the first named email is in front: \(Self.labelsOnTop(screen))")
                try await ThreadChatTests.openPanel(in: below.view)
            }
            try await Self.name(inASecondOne ? screen.email : other, screen)
            let named = Self.top(screen)
            try #require(named !== below, "control: the named email is in front: \(Self.labelsOnTop(screen))")
            // As a tap on an address in its assistant's answer.
            NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: ["email": "john@example.com", "name": "John"])
            try await screen.wait { HostedAccessibility.identifiers(in: Self.top(screen).view).contains(ChatNewThreadView.backId) }
            try await ThreadChatTests.settle()
            let new = Self.top(screen)
            try #require(new !== named, "control: the new email is in front: \(Self.labelsOnTop(screen))")
            #expect(new.presentingViewController === named, "over the named email")
            #expect(HostedAccessibility.activate(ChatNewThreadView.backId, in: Self.top(screen).view), "control: Back took the tap: \(Self.labelsOnTop(screen))")
            try await screen.wait { Self.top(screen) === named }
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) !== new, "control: Back closed it")
            try #require(Self.top(screen) === named, "Back shows the named email: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            let stays = try await screen.keeps { Self.top(screen) === below }
            #expect(stays, "no second new email comes up: \(Self.labelsOnTop(screen))")
            #expect(HostedAccessibility.identifiers(in: below.view).contains("chatClose"), "its panel is still open: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Named in a reply card's own chat it opens behind that card, as before: closing the card shows the email under it, and nothing opens then")
    func namedOverAReplyCard() async throws {
        try await Self.withFront(.card) { screen, other, below in
            let router = AgentToolRouter.shared
            let request = try await LinkedEmailBackTests.askForACard(screen, on: .email)
            defer { request.cancel() }
            try await screen.wait { router.composePresentationCount == 1 && Self.top(screen) !== below }
            try await ThreadChatTests.settle()
            let card = Self.top(screen)
            try #require(router.composePresentationCount == 1 && card !== below, "control: the reply card is up: \(Self.labelsOnTop(screen))")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            let stays = try await screen.keeps { Self.top(screen) === card }
            #expect(stays, "the reply card stays in front: \(Self.labelsOnTop(screen))")
            try await Self.discard(screen)
            try await screen.wait { router.composePresentationCount == 0 && Self.top(screen) !== card }
            let quiet = try await screen.keeps { Self.top(screen).view.window != nil && !HostedAccessibility.identifiers(in: Self.top(screen).view).contains(NamedEmailInFront.backId) }
            #expect(quiet, "nothing opens over it afterwards: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Archived or deleted there, it closes and the screen it was named on is in front", arguments: Front.allCases, ["Archive", "Trash"])
    func movedThere(front: Front, action: String) async throws {
        try await Self.withFront(front) { screen, other, below in
            try FolderEpochTestFixture.insertFolder(accountId: other.accountId, path: "Trash", role: .trash, pool: screen.pool)
            try await Self.name(other, screen)
            try #require(Self.namesOnTop(screen).contains("Ben"), "control: the named email is in front: \(Self.labelsOnTop(screen))")
            #expect(HostedAccessibility.perform(action, in: Self.top(screen).view), "control: the email took \(action)")
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "the screen it was named on is in front: \(Self.labelsOnTop(screen))")
            await AccountManager.shared.awaitWriteQueueDrain()
            let id = other.id
            let isInInbox = try await screen.pool.read { db in try MessageHeader.fetchOne(db, key: id)?.isInInbox == true }
            #expect(!isInInbox, "it left the inbox")
        }
    }

    @Test("A reply card opens over it, and closing the card shows it again", arguments: Front.allCases)
    func aReplyCardOverIt(front: Front) async throws {
        try await Self.withFront(front) { screen, _, below in
            let router = AgentToolRouter.shared
            try await Self.name(screen.email, screen)
            let opened = Self.top(screen)
            try #require(opened !== below && Self.namesOnTop(screen).contains("Ann"), "control: the named email is in front: \(Self.labelsOnTop(screen))")
            let request = try await LinkedEmailBackTests.askForACard(screen)
            defer { request.cancel() }
            try await screen.wait { router.composePresentationCount == 1 && Self.top(screen) !== opened }
            try await ThreadChatTests.settle()
            try #require(router.composePresentationCount == 1 && Self.top(screen) !== opened, "the card opens over the email: \(Self.labelsOnTop(screen))")
            try await Self.discard(screen)
            try await screen.wait { Self.top(screen) === opened && router.composePresentationCount == 0 }
            #expect(Self.top(screen) === opened, "the email is in front again: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "and Back leads to the screen it was named on: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Another email of its conversation named there opens nothing more: it is shown in the open one", arguments: Front.allCases)
    func anEmailOfTheSameConversation(front: Front) async throws {
        try await Self.withFront(front) { screen, _, below in
            let earlier = try await LinkedEmailBackTests.earlierInTheConversation(screen)
            try await Self.name(screen.email, screen)
            let opened = Self.top(screen)
            try #require(opened !== below && Self.namesOnTop(screen).contains("Ann"), "control: the named email is in front: \(Self.labelsOnTop(screen))")
            // From the top of the chat down: the earlier email's bubble is the first.
            @MainActor func glows() -> [Bool] {
                HostedAccessibility.elements(under: opened.view).sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }.compactMap {
                    switch HostedAccessibility.identifier(of: $0) {
                    case ChatBubbleView.highlightedBubbleId: true
                    case ChatBubbleView.bubbleId: false
                    default: nil
                    }
                }
            }
            // The email just opened glows too, at first.
            try await screen.wait { glows() == [false, false] }
            try #require(glows() == [false, false], "control: both emails, neither glows: \(Self.labelsOnTop(screen))")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
            var glowed = false
            try await screen.wait { glowed = glowed || glows() == [true, false]; return glowed }
            #expect(glowed, "the named email glows, and only that one: \(Self.labelsOnTop(screen))")
            let stays = try await screen.keeps { Self.top(screen) === opened }
            #expect(stays, "nothing opens over it: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "one Back leads to the screen it was named on: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Another email of its conversation named in its open panel closes the panel, so the conversation is seen", arguments: [true, false])
    func thePanelClosesForItsOwnConversation(chatView: Bool) async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await Self.withFront(.search) { screen, _, below in
            let earlier = try await LinkedEmailBackTests.earlierInTheConversation(screen)
            let saved = ChatSummaryQueueTests.SavedChatViewState()
            defer { saved.restore() }
            saved.setChatView(on: chatView)
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": screen.email.id])
            try await screen.wait { Self.top(screen) !== below && HostedAccessibility.identifiers(in: Self.top(screen).view).contains(NamedEmailInFront.backId) }
            try await ThreadChatTests.settle()
            let opened = Self.top(screen)
            @MainActor func emails() -> Int {
                chatView
                    ? HostedAccessibility.identifiers(in: opened.view).filter { [ChatBubbleView.bubbleId, ChatBubbleView.highlightedBubbleId].contains($0) }.count
                    : HostedAccessibility.labels(in: opened.view).filter { $0.contains("Ann Example") }.count
            }
            @MainActor func panelIsOpen() -> Bool { HostedAccessibility.identifiers(in: opened.view).contains("chatClose") }
            try await screen.wait { emails() > 1 }
            try #require(opened !== below && emails() > 1, "control: the named email's conversation is in front, with both emails: \(Self.labelsOnTop(screen))")
            if chatView {
                try await ThreadChatTests.openPanel(in: opened.view)
            } else {
                #expect(HostedAccessibility.activate("chatPill", in: opened.view), "control: the assistant takes a tap: \(Self.labelsOnTop(screen))")
                try await screen.wait { panelIsOpen() }
                try await ThreadChatTests.settle()
            }
            try #require(panelIsOpen(), "control: its panel is open: \(Self.labelsOnTop(screen))")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
            try await screen.wait { !panelIsOpen() }
            let stays = try await screen.keeps { !panelIsOpen() && Self.top(screen) === opened }
            #expect(stays, "the panel is closed and nothing opens over the conversation: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "Back leads to the screen it was named on: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("After Back the next email opens there too, the same one or another, and once Search is closed the inbox's navigation opens it")
    func theNextOneAfterBack() async throws {
        try await Self.withFront(.search) { screen, other, below in
            let modals = PendingSendService.shared.openChatModals
            for (email, sender) in [(other, "Ben"), (other, "Ben"), (screen.email, "Ann")] {
                try await Self.name(email, screen)
                try #require(Self.top(screen) !== below && Self.namesOnTop(screen).contains(sender), "\(sender)'s email opens over Search: \(Self.labelsOnTop(screen))")
                Self.back(screen)
                try await screen.wait { Self.top(screen) === below && PendingSendService.shared.openChatModals == modals }
                try #require(Self.top(screen) === below, "Back shows Search: \(Self.labelsOnTop(screen))")
                try await ThreadChatTests.settle()
            }
            #expect(HostedAccessibility.activate(labelled: "Done", in: below.view), "control: Done took the tap: \(Self.labelsOnTop(screen))")
            // Until its closing has ended, nobody can tap in the inbox yet.
            try await screen.wait { below.viewIfLoaded?.window == nil }
            try #require(below.viewIfLoaded?.window == nil, "control: Search has left the screen: \(Self.labelsOnTop(screen))")
            try await ThreadChatTests.settle()
            let app = Self.top(screen)
            try #require(app === screen.window.rootViewController, "control: Search is closed: \(Self.labelsOnTop(screen))")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true }
            #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true && Self.top(screen) === app, "the email opens in the navigation: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("The card shows one email: another of its conversation, named there, opens over it, tapped or not, and Back shows the card", arguments: [false, true])
    func anotherEmailOfTheCardsConversation(tapped: Bool) async throws {
        try await Self.withFront(.card) { screen, _, below in
            let earlier = try await LinkedEmailBackTests.earlierInTheConversation(screen)
            try await Self.name(earlier, screen, tapped: tapped)
            #expect(Self.top(screen) !== below && HostedAccessibility.identifiers(in: Self.top(screen).view).contains(NamedEmailInFront.backId),
                    "the named email is in front: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "Back shows the card: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Five emails, each named in the one before, go back one at a time")
    func fiveDeep() async throws {
        try await Self.withFront(.search) { screen, other, below in
            var open = [below]
            for step in 0..<5 {
                try await Self.name(step.isMultiple(of: 2) ? other : screen.email, screen)
                try #require(Self.top(screen) !== open[step], "email \(step + 1) opens: \(Self.labelsOnTop(screen))")
                open.append(Self.top(screen))
            }
            for step in (0..<5).reversed() {
                Self.back(screen)
                try await screen.wait { Self.top(screen) === open[step] }
                try #require(Self.top(screen) === open[step], "Back leads to page \(step): \(Self.labelsOnTop(screen))")
                try await ThreadChatTests.settle()
            }
        }
    }

    @Test("A second email named in the first opens over it, and Back goes one step at a time", arguments: Front.allCases)
    func oneStepAtATime(front: Front) async throws {
        try await Self.withFront(front) { screen, other, below in
            try await Self.name(other, screen)
            let first = Self.top(screen)
            try #require(first !== below, "control: the named email is in front: \(Self.labelsOnTop(screen))")
            try await Self.name(screen.email, screen)
            #expect(Self.top(screen) !== first && Self.namesOnTop(screen).contains("Ann"), "the second is in front: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === first }
            #expect(Self.top(screen) === first, "one Back, one step: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "then the screen it began on: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Named while a question is up over the screen in front, it opens once that is answered", arguments: Front.allCases)
    func waitsForAQuestion(front: Front) async throws {
        try await Self.withFront(front) { screen, other, below in
            let question = UIAlertController(title: "A question", message: nil, preferredStyle: .alert)
            below.present(question, animated: true)
            try await screen.wait { Self.isUp(question) }
            try await ThreadChatTests.settle()
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) === question, "the question stays: \(Self.labelsOnTop(screen))")
            question.dismiss(animated: true)
            try await screen.wait { Self.namesOnTop(screen).contains("Ben") }
            #expect(Self.namesOnTop(screen).contains("Ben"), "the named email is in front: \(Self.labelsOnTop(screen))")
            try await ThreadChatTests.settle()
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) === below, "Back leads to the screen, and it opens once only: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Of two emails named while a question is up, the last one opens, alone")
    func theLastOfTwoOpens() async throws {
        try await Self.withFront(.search) { screen, other, below in
            let question = UIAlertController(title: "A question", message: nil, preferredStyle: .alert)
            below.present(question, animated: true)
            try await screen.wait { Self.isUp(question) }
            try await ThreadChatTests.settle()
            for id in [screen.email.id, other.id] {
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": id])
                try await ThreadChatTests.settle()
            }
            question.dismiss(animated: true)
            try await screen.wait { !Self.namesOnTop(screen).isEmpty }
            try await ThreadChatTests.settle()
            #expect(Self.namesOnTop(screen).contains("Ben"), "the last one is in front: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) === below, "and the first one isn't under it: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Open Email tapped in the answer of an email open in Search shows the named email over it")
    func tappedInAnAnswerInSearch() async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            let other = try await LinkedEmailBackTests.twoRows(screen)
            let below = try await AccountLineClosesItsScreenTests.emailInSearch(screen)
            try await LinkedEmailBackTests.answer(naming: other, in: screen.email)
            try await ThreadChatTests.openPanel(in: below.view)
            try await LinkedEmailBackTests.tapOpenEmail(in: below.view, screen)
            try await screen.wait { Self.top(screen) !== below && Self.namesOnTop(screen).contains("Ben") }
            #expect(Self.namesOnTop(screen).contains("Ben"), "the named email is in front: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "Back shows the answer again: \(Self.labelsOnTop(screen))")
        }
    }

    /// A screen's marker, and beside it a view that counts how often SwiftUI updates what is given `asked`.
    private struct Marked: View {
        final class Updates { var count = 0 }
        struct Counter: UIViewRepresentable {
            let asked: PresentedOverScreen
            let updates: Updates
            func makeUIView(context: Context) -> UIView { UIView() }
            func updateUIView(_ view: UIView, context: Context) { updates.count += 1 }
        }
        let asked: PresentedOverScreen
        let updates: Updates
        var body: some View {
            HStack {
                PresentedOverScreenAnchor(presentedOver: asked)
                Counter(asked: asked, updates: updates)
            }
        }
    }

    /// SwiftUI can make a second view for the same place and then still updates the first one.
    @Test("A screen's place is the view that came last, also after SwiftUI updated the one before it")
    func theReplacedAnchor() async throws {
        let asked = PresentedOverScreen(), updates = Marked.Updates()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (first, second) = (UIWindow(windowScene: scene), UIWindow(windowScene: scene))
        defer { first.isHidden = true; second.isHidden = true }
        let host = UIHostingController(rootView: Marked(asked: asked, updates: updates))
        first.rootViewController = host
        first.isHidden = false
        try await ThreadChatTests.wait { asked.anchor?.window === first }
        try #require(asked.anchor?.window === first, "control: its place is known")
        second.rootViewController = UIHostingController(rootView: Marked(asked: asked, updates: Marked.Updates()))
        second.isHidden = false
        try await ThreadChatTests.wait { asked.anchor?.window === second }
        try #require(asked.anchor?.window === second, "control: the second view is its place")
        // Another place and its own again: SwiftUI leaves out an update that changes nothing.
        for next in [PresentedOverScreen(), asked] {
            let before = updates.count
            host.rootView = Marked(asked: next, updates: updates)
            try await ThreadChatTests.wait { updates.count > before }
            try #require(updates.count > before, "control: SwiftUI updated the first one")
        }
        try await ThreadChatTests.settle()
        #expect(asked.anchor?.window === second, "the second view is still its place")
        #expect(asked.isInSight(), "and says that the screen is in sight")
    }

    @Test("A reply card that waited for the same question opens, and the email named meanwhile does not get in its way")
    func aCardWaitedToo() async throws {
        try await Self.withFront(.card) { screen, other, below in
            let router = AgentToolRouter.shared
            let question = UIAlertController(title: "A question", message: nil, preferredStyle: .alert)
            below.present(question, animated: true)
            try await screen.wait { Self.isUp(question) }
            try await ThreadChatTests.settle()
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            let request = try await LinkedEmailBackTests.askForACard(screen, on: .email)
            defer { request.cancel() }
            try await screen.wait { router.composeQueueDepth == 1 }
            try await ThreadChatTests.settle()
            try #require(router.composeQueueDepth == 1 && Self.top(screen) === question, "control: both wait for the question: \(Self.labelsOnTop(screen))")
            question.dismiss(animated: true)
            try await screen.wait { router.composePresentationCount == 1 }
            #expect(router.composePresentationCount == 1 && router.composeQueueDepth == 0, "the card is up: \(Self.labelsOnTop(screen))")
            let stays = try await screen.keeps { router.composePresentationCount == 1 && !Self.namesOnTop(screen).contains("Ben") }
            #expect(stays, "the card stays in front: \(Self.labelsOnTop(screen))")
            #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true, "the email is open behind it: \(screen.labels)")
            let card = Self.top(screen)
            try await Self.discard(screen)
            try await screen.wait { router.composePresentationCount == 0 && Self.top(screen) !== card }
            let quiet = try await screen.keeps { Self.top(screen).view.window != nil && !HostedAccessibility.identifiers(in: Self.top(screen).view).contains(NamedEmailInFront.backId) }
            #expect(quiet, "nothing opens over it afterwards: \(Self.labelsOnTop(screen))")
        }
    }

    /// The card is taken here as its chat's screen takes one: that instant is over within one turn otherwise.
    @Test("Named in the instant a reply card is on its way up, it opens behind, and nothing opens over it afterwards")
    func namedAsACardComesUp() async throws {
        try await Self.withFront(.card) { screen, other, _ in
            let router = AgentToolRouter.shared
            defer { router.resetComposeQueueForTesting() }
            let origin = ComposeOrigin(sessionKey: "the-cards-chat", screen: .chat)
            router.enqueueCompose(AgentToolRouter.ComposeRequest(
                mode: .reply, replyTo: screen.email, to: ["sender@example.com"], cc: [], bcc: [], subject: nil, body: "Noon works.",
                origin: origin, onOutcome: { _ in }, outcomeState: .init()))
            let taken = router.takeCompose(for: .init(screen: origin.screen, sessionKeys: [origin.sessionKey]))
            try #require(taken != nil && router.composeAwaitingAppear && router.composePresentationCount == 0, "control: a card is taken and not up yet")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true }
            #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true, "the email is open behind: \(screen.labels)")
            @MainActor func inFront() -> Bool { HostedAccessibility.identifiers(in: Self.top(screen).view).contains(NamedEmailInFront.backId) }
            let stays = try await screen.keeps { !inFront() }
            #expect(stays, "it is not in front, where the card comes up: \(Self.labelsOnTop(screen))")
            router.composePresentationDidBegin()
            router.composePresentationDidEnd()
            let quiet = try await screen.keeps { !inFront() }
            #expect(quiet, "nothing opens over it once the card has gone: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("A saved draft named there opens over it too, also once a question has closed, and closing it shows that same screen again",
          arguments: Front.allCases, [false, true])
    func aSavedDraftOpensInFront(front: Front, afterAQuestion: Bool) async throws {
        try await Self.withFront(front) { screen, _, below in
            let draft = try await Self.addDraft(screen)
            let question = UIAlertController(title: "A question", message: nil, preferredStyle: .alert)
            if afterAQuestion {
                below.present(question, animated: true)
                try await screen.wait { Self.isUp(question) }
                try await ThreadChatTests.settle()
            }
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": draft.id])
            if afterAQuestion {
                try await ThreadChatTests.settle()
                try #require(Self.top(screen) === question, "the question stays: \(Self.labelsOnTop(screen))")
                question.dismiss(animated: true)
            }
            try await screen.wait { Self.top(screen) !== below && HostedAccessibility.element(labelled: "Close", in: Self.top(screen).view) != nil }
            try await ThreadChatTests.settle()
            // This phone holds no copy of it: its screen says so.
            let shown = Self.labelsOnTop(screen)
            #expect(Self.top(screen) !== below && shown.localizedCaseInsensitiveContains("draft"), "the draft is in front: \(shown)")
            try #require(Self.top(screen) !== below, "the draft is in front")
            #expect(HostedAccessibility.activate(labelled: "Close", in: Self.top(screen).view), "control: Close took the tap: \(shown)")
            try await screen.wait { Self.top(screen) === below }
            #expect(Self.top(screen) === below, "the screen it was named on is in front: \(Self.labelsOnTop(screen))")
        }
    }

    // MARK: - An email linked in an answer's email (ios#2432)

    @Test("Back from an email linked in an answer's email leads to that email, its typed words in the field, and rows open after it",
          arguments: Front.answers)
    func backToTheAnswersEmail(front: Front) async throws {
        try await Self.withFront(front) { screen, other, below in
            #expect(ThreadChatTests.type("Half a sentence", in: LinkedEmailBackTests.page(screen)), "control: the reply field takes words")
            try await Self.name(other, screen)
            try #require(Self.top(screen) !== below && Self.namesOnTop(screen).contains("Ben"), "control: the linked email is in front: \(Self.labelsOnTop(screen))")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === below }
            try await ThreadChatTests.settle()
            #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true, "Back shows the email it was linked in: \(screen.labels)")
            #expect(LinkedEmailBackTests.fieldWords(LinkedEmailBackTests.page(screen)).contains("Half a sentence"), "the typed words are in the field")
            if front == .answer {
                try await LinkedEmailBackTests.back(screen)
                #expect(LinkedEmailBackTests.openEmail(screen) == nil && screen.showsRow, "the next Back leads to the inbox: \(screen.labels)")
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
                try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true }
                try await ThreadChatTests.settle()
                #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true && Self.top(screen) === below, "the navigation opens the next one named there: \(Self.labelsOnTop(screen))")
                try await LinkedEmailBackTests.back(screen)
                try await LinkedEmailBackTests.everyRowOpens(["Ann Example", "Ben Example"], screen)
            } else {
                for name in ["Ben Example", "Ann Example"] {
                    try await LinkedEmailBackTests.openRow(name, screen)
                    #expect(LinkedEmailBackTests.openEmail(screen)?.contains(name.prefix(3)) == true, "\(name)'s row opens it: \(screen.labels)")
                }
                try await Self.theNavigationOpens(other, over: "Ann", screen, below)
            }
        }
    }

    /// The answer's email is gone, a row's or a notification's (`name`'s) shows: the next email named there opens on
    /// top of it, by the navigation, and Back leads to it.
    private static func theNavigationOpens(_ other: MessageHeader, over name: String, _ screen: Screen, _ below: UIViewController) async throws {
        NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
        try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true }
        try await ThreadChatTests.settle()
        #expect(top(screen) === below, "nothing is over the app: \(labelsOnTop(screen))")
        try #require(LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true, "the named email opens: \(screen.labels)")
        try await LinkedEmailBackTests.back(screen)
        #expect(LinkedEmailBackTests.openEmail(screen)?.contains(name) == true, "Back leads to \(name)'s email: \(screen.labels)")
    }

    @Test("A notification tapped over an email linked in an answer's email shows its own email, with nothing over it", arguments: Front.answers)
    func aNotificationOverTheLinkedEmail(front: Front) async throws {
        try await Self.withFront(front) { screen, other, below in
            try await Self.name(other, screen)
            try #require(Self.top(screen) !== below, "control: the linked email is in front: \(Self.labelsOnTop(screen))")
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await screen.wait { Self.top(screen) === below && LinkedEmailBackTests.openEmail(screen)?.contains("Ann") == true }
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) === below && LinkedEmailBackTests.openEmail(screen)?.contains("Ann") == true, "the notification's email shows: \(Self.labelsOnTop(screen))")
            try await Self.theNavigationOpens(other, over: "Ann", screen, below)
        }
    }

    /// Named while a reply card is up, an email opens in the navigation, behind Search. It is under Search, though it
    /// appeared after it. `replaced`: another email was opened there before it.
    @Test("With an email opened behind Search, the next one named in Search opens over Search, and none opens by itself afterwards", arguments: [false, true])
    func namedInSearchWithOneBehindIt(replaced: Bool) async throws {
        try await Self.withEmailBehindSearch(replacing: replaced) { screen, other, app, search in
            try await Self.name(other, screen)
            let opened = Self.top(screen)
            #expect(opened !== search && Self.namesOnTop(screen).contains("Ben"), "the named email is in front of Search: \(Self.labelsOnTop(screen))")
            if opened !== search {
                Self.back(screen)
                try await screen.wait { Self.top(screen) === search }
                #expect(Self.top(screen) === search, "Back shows Search: \(Self.labelsOnTop(screen))")
            }
            try await Self.closeSearch(search, screen)
            let quiet = try await screen.keeps { Self.top(screen) === app && LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true }
            #expect(quiet, "nothing opens by itself once Search is closed: \(Self.labelsOnTop(screen))")
        }
    }

    @Test("Once Search is closed, an email linked in the one opened behind it opens over that one, and Back leads there", arguments: [false, true])
    func linkedInTheOneBehindSearch(replaced: Bool) async throws {
        try await Self.withEmailBehindSearch(replacing: replaced) { screen, other, app, search in
            try await Self.closeSearch(search, screen)
            try await Self.name(other, screen)
            #expect(Self.top(screen) !== app && Self.namesOnTop(screen).contains("Ben"), "the linked email is in front: \(Self.labelsOnTop(screen))")
            try #require(Self.top(screen) !== app, "the linked email is in front")
            Self.back(screen)
            try await screen.wait { Self.top(screen) === app }
            #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true, "Back shows the email it was linked in: \(screen.labels)")
        }
    }

    /// The collapsed split view can tell a screen that it disappeared while it stays (ADR-IOS-054). Not seen for a
    /// pushed email; if it comes, the linked email opens as it did before: in that email's place.
    @Test("An answer's email told falsely that it disappeared still opens a linked email, by the navigation")
    func aFalseDisappear() async throws {
        try await Self.withFront(.answer) { screen, other, below in
            try #require(NamedEmailInFront.shared.takesEmail, "control: the answer's email takes a linked one: \(screen.labels)")
            NamedEmailInFront.shared.frontScreenDisappearedForTesting()
            try #require(!NamedEmailInFront.shared.takesEmail, "control: no screen takes it any more")
            try #require(LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true, "control: the email is still on screen: \(screen.labels)")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true }
            try await ThreadChatTests.settle()
            #expect(Self.top(screen) === below && LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true, "the linked email is open in the navigation: \(Self.labelsOnTop(screen))")
            try await LinkedEmailBackTests.back(screen)
            #expect(LinkedEmailBackTests.openEmail(screen) == nil && screen.showsRow, "Back leads to the inbox: \(screen.labels)")
            try await LinkedEmailBackTests.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    // MARK: - The finger's part

    /// The inbox with two emails, and Search, the card of Ann's email or an answer's email (Cy's) open over it.
    static func withFront(_ front: Front, _ body: @MainActor (Screen, MessageHeader, UIViewController) async throws -> Void) async throws {
        try await SignalNotLostTests().shown(sideBySide: front == .answerBesideTheList) { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            if front == .answerBesideTheList { try await LinkedEmailBackTests.putBeside(screen) }
            let other = try await LinkedEmailBackTests.twoRows(screen)
            let app = top(screen)
            switch front {
            case .answer, .answerBesideTheList:
                try await openAnswersEmail(screen)
                return try await body(screen, other, app)
            case .search:
                let search = try #require(screen.button("Search"), "control: the inbox's Search: \(screen.labels)")
                #expect(search.accessibilityActivate(), "control: Search took the tap")
            case .card:
                _ = try await openCard(screen)
            }
            try await screen.wait { top(screen) !== app && isUp(top(screen)) }
            try #require(top(screen) !== app, "control: \(front) is in front: \(screen.labels)")
            try await ThreadChatTests.settle()
            try await body(screen, other, top(screen))
        }
    }

    /// An email open in Search, or the card of Ann's email, with the assistant's panel open in it.
    static func withPanelOpen(_ front: Front, _ body: @MainActor (Screen, MessageHeader, UIViewController) async throws -> Void) async throws {
        // The card's assistant asks about dictation the first time it opens.
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await SignalNotLostTests().shown(sideBySide: front == .answerBesideTheList) { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            if front == .answerBesideTheList { try await LinkedEmailBackTests.putBeside(screen) }
            let other = try await LinkedEmailBackTests.twoRows(screen)
            let below: UIViewController
            switch front {
            case .answer, .answerBesideTheList:
                below = top(screen)
                try await openAnswersEmail(screen)
                try await ThreadChatTests.openPanel(in: below.view)
            case .search:
                below = try await AccountLineClosesItsScreenTests.emailInSearch(screen)
                try await ThreadChatTests.openPanel(in: below.view)
            case .card:
                below = try await openCard(screen)
                #expect(HostedAccessibility.activate("chatPill", in: below.view), "control: the card's assistant takes a tap: \(labelsOnTop(screen))")
                try await screen.wait { HostedAccessibility.identifiers(in: below.view).contains("chatClose") }
            }
            try #require(HostedAccessibility.identifiers(in: below.view).contains("chatClose"), "control: the panel is open: \(labelsOnTop(screen))")
            do { try await body(screen, other, below) } catch {
                try? await closeAll(over: below, screen)
                throw error
            }
            try await closeAll(over: below, screen)
        }
    }

    /// Ann's email open in Search, and Cy's opened behind Search: named while a reply card was up.
    private static func withEmailBehindSearch(
        replacing: Bool, _ body: @MainActor (Screen, _ other: MessageHeader, _ app: UIViewController, _ search: UIViewController) async throws -> Void
    ) async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            let other = try await LinkedEmailBackTests.twoRows(screen)
            let third = try await addAnswersEmail(screen)
            let app = top(screen)
            let router = AgentToolRouter.shared
            let search = try await AccountLineClosesItsScreenTests.emailInSearch(screen)
            let request = try await LinkedEmailBackTests.askForACard(screen)
            defer { request.cancel() }
            try await screen.wait { router.composePresentationCount == 1 && top(screen) !== search }
            try await ThreadChatTests.settle()
            let card = top(screen)
            try #require(router.composePresentationCount == 1 && card !== search, "control: the reply card is up: \(labelsOnTop(screen))")
            for (email, sender) in replacing ? [(other, "Ben"), (third, "Cy")] : [(third, "Cy")] {
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": email.id])
                try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains(sender) == true }
                try await ThreadChatTests.settle()
                try #require(LinkedEmailBackTests.openEmail(screen)?.contains(sender) == true && top(screen) === card,
                             "control: \(sender)'s email opened behind Search, and the card stays: \(labelsOnTop(screen))")
            }
            try await discard(screen)
            try await screen.wait { router.composePresentationCount == 0 && top(screen) === search }
            try await ThreadChatTests.settle()
            try #require(top(screen) === search, "control: Search is in front again: \(labelsOnTop(screen))")
            try await body(screen, other, app, search)
        }
    }

    private static func closeSearch(_ search: UIViewController, _ screen: Screen) async throws {
        search.dismiss(animated: true)
        try await screen.wait { search.viewIfLoaded?.window == nil }
        try #require(search.viewIfLoaded?.window == nil, "control: Search has left the screen: \(labelsOnTop(screen))")
        try await ThreadChatTests.settle()
    }

    /// Cy's email, opened by the navigation with no email selected, as from an answer in the inbox's own chat.
    private static func openAnswersEmail(_ screen: Screen) async throws {
        let email = try await addAnswersEmail(screen)
        NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": email.id])
        try await screen.wait { LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true }
        try #require(LinkedEmailBackTests.openEmail(screen)?.contains("Cy") == true && screen.window.rootViewController?.presentedViewController == nil,
                     "control: the answer's email is open in the navigation: \(screen.labels)")
        try await ThreadChatTests.settle()
    }

    /// A saved draft this phone holds no copy of.
    static func addDraft(_ screen: Screen) async throws -> MessageHeader {
        let account = ThreadChatTests.accountA
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Drafts", role: .drafts, pool: screen.pool)
        let draft = MessageHeader(
            messageId: "77", subject: "Lunch on Friday", from: "Me", fromAddress: "me@example.com", to: "ann@example.com",
            date: Date(), snippet: "", folderId: MessageIdentity.folderId(accountId: account, folderPath: "Drafts"),
            accountId: account, folderPath: "Drafts", isInInbox: false)
        try await screen.pool.write { db in try draft.insert(db) }
        return draft
    }

    static func answersEmail() -> MessageHeader {
        var made = ThreadChatTests.header("904", from: "Cy Example", rfc: "answer-4@example.com", thread: "answer-thread", minutesAgo: 9)
        made.headerComplete = true
        made.bodyComplete = true
        made.observedUidValidity = 7
        return made
    }

    private static func addAnswersEmail(_ screen: Screen) async throws -> MessageHeader {
        let email = answersEmail()
        try await screen.pool.write { db in try email.insert(db) }
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        try await ThreadChatTests.settle()
        return email
    }

    /// A failed case leaves screens open, and the next one would name its email there.
    private static func closeAll(over below: UIViewController, _ screen: Screen) async throws {
        for _ in 0..<6 where top(screen) !== below {
            let front = top(screen)
            guard HostedAccessibility.activate(ChatNewThreadView.backId, in: front.view) || HostedAccessibility.activate(NamedEmailInFront.backId, in: front.view)
                || HostedAccessibility.activate(labelled: "Done", in: front.view) else { return }
            try await screen.wait { top(screen) !== front }
            try await ThreadChatTests.settle()
        }
    }

    private static func openCard(_ screen: Screen) async throws -> UIViewController {
        let app = top(screen)
        try await LinkedEmailBackTests.openRow("Ann Example", screen)
        let bubble = HostedAccessibility.elements(under: screen.view).first {
            $0.isAccessibilityElement && $0.accessibilityLabel?.hasPrefix("Ann Example said") == true
        }
        #expect(try #require(bubble, "control: the email's bubble: \(screen.labels)").accessibilityActivate(), "control: the bubble took the tap")
        try await screen.wait { top(screen) !== app && isUp(top(screen)) }
        try await ThreadChatTests.settle()
        return top(screen)
    }

    /// Closes the reply card in front. The assistant's words aren't saved yet: the card asks.
    static func discard(_ screen: Screen) async throws {
        #expect(HostedAccessibility.activate(labelled: "Close", in: top(screen).view), "control: Close took the tap: \(labelsOnTop(screen))")
        try await screen.wait { top(screen) is UIAlertController }
        let question = try #require(top(screen) as? UIAlertController, "control: Close asks: \(labelsOnTop(screen))")
        try SameAccountSignInTests.press("Discard", on: question)
    }

    /// As a tap on "Open Email" in the assistant's answer.
    /// `tapped`: with what a tap on Open Email adds, without its popover (`tappedInAnAnswerInSearch` taps).
    static func name(_ email: MessageHeader, _ screen: Screen, tapped: Bool = false) async throws {
        let before = top(screen)
        var info: [String: Any] = ["realId": email.id]
        if tapped { info[NamedEmailInFront.inPopoverKey] = true }
        NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: info)
        try await screen.wait { top(screen) !== before && !namesOnTop(screen).isEmpty }
        try await ThreadChatTests.settle()
    }

    static func back(_ screen: Screen) {
        #expect(HostedAccessibility.activate(NamedEmailInFront.backId, in: top(screen).view), "control: Back took the tap: \(labelsOnTop(screen))")
    }

    static func top(_ screen: Screen) -> UIViewController {
        var top = screen.window.rootViewController!
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    static func isUp(_ controller: UIViewController) -> Bool { controller.viewIfLoaded?.window != nil && !controller.isBeingDismissed }

    static func labelsOnTop(_ screen: Screen) -> String {
        HostedAccessibility.labels(in: top(screen).view).prefix(24).joined(separator: " | ")
    }

    /// Whom the header of the email in front names; empty while none is.
    static func namesOnTop(_ screen: Screen) -> String {
        HostedAccessibility.elements(under: top(screen).view)
            .first { HostedAccessibility.identifier(of: $0) == ChatHeaderView.namesId }
            .map { ($0.accessibilityLabel ?? "") + ($0.accessibilityValue ?? "") } ?? ""
    }
}
