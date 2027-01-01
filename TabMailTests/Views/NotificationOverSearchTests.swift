/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
import UserNotifications
@testable import TabMail

/// A tapped notification's email opens over an open Search, and a reminder's chat closes it (#2458). The app's own navigation, mounted,
/// and its own handler of the tap.
@Suite("A tapped notification is seen while Search is open", .serialized, .processGlobalState)
@MainActor
struct NotificationOverSearchTests {

    private typealias Front = NamedEmailInFrontTests
    private typealias Screen = SignalNotLostTests.Screen

    enum Tap { case newEmail, reminder, reminderAlone }
    /// The list Search was opened from. A reminder leads to All Inboxes, which puts a new list in the place of any other.
    enum List: CaseIterable { case allInboxes, oneInbox }
    /// The list Search was opened from, and whether an email is open in it.
    enum Place: CaseIterable {
        case search, emailInSearch, searchFromAnotherList, emailInSearchFromAnotherList
        var list: List { self == .search || self == .emailInSearch ? .allInboxes : .oneInbox }
        var emailOpen: Bool { self == .emailInSearch || self == .emailInSearchFromAnotherList }
    }

    @Test("A tapped notification's email opens over Search, over an email opened there too; Back shows it again, and closing Search leads to the list it was opened from",
          arguments: [Tap.newEmail, .reminder], Place.allCases)
    func aTappedNotificationOverSearch(tap: Tap, place: Place) async throws {
        try await Self.overSearch(from: place.list, emailOpen: place.emailOpen) { screen, other, below in
            await Self.tap(tap, other)
            try await screen.wait { Front.top(screen) !== below && !Front.namesOnTop(screen).isEmpty }
            try await ThreadChatTests.settle()
            #expect(Front.namesOnTop(screen).contains("Ben"), "its email is in front: \(Front.labelsOnTop(screen))")
            #expect(PendingDeepLinkStore.consume() == nil, "the link kept for a cold start is used up")
            try #require(Front.top(screen) !== below, "something opened over Search")
            Front.back(screen)
            try await screen.wait { Front.top(screen) === below }
            try #require(Front.top(screen) === below, "Back shows Search again: \(Front.labelsOnTop(screen))")
            try await ThreadChatTests.settle()
            if place.emailOpen {
                #expect(Front.namesOnTop(screen).contains("Ann"), "the email opened there is still open: \(Front.labelsOnTop(screen))")
                return
            }
            #expect(HostedAccessibility.activate(labelled: "Done", in: below.view), "control: Done took the tap: \(Front.labelsOnTop(screen))")
            try await screen.wait { below.viewIfLoaded?.window == nil }
            try await ThreadChatTests.settle()
            #expect(LinkedEmailBackTests.openEmail(screen) == nil && screen.showsRow, "the list, with no email opened behind: \(screen.labels)")
            #expect((Self.title(screen) == "All Inboxes") == (place.list == .allInboxes), "the same list: \(Self.title(screen))")
        }
    }

    @Test("Two notifications tapped one after the other: the second one's email is in front, and Back leads through the first one's to Search")
    func twoTappedOneAfterTheOther() async throws {
        try await Front.withFront(.search) { screen, other, below in
            let first = try await Self.firstTapped(other, screen, below)
            await Self.tap(.newEmail, screen.email)
            try await screen.wait { Front.top(screen) !== first && Front.namesOnTop(screen).contains("Ann") }
            try await ThreadChatTests.settle()
            try #require(Front.top(screen) !== first && Front.namesOnTop(screen).contains("Ann"), "the second one's is in front: \(Front.labelsOnTop(screen))")
            Front.back(screen)
            try await screen.wait { Front.top(screen) === first }
            try await ThreadChatTests.settle()
            #expect(Front.top(screen) === first && Front.namesOnTop(screen).contains("Ben"), "Back shows the first one's: \(Front.labelsOnTop(screen))")
            Front.back(screen)
            try await screen.wait { Front.top(screen) === below }
            #expect(Front.top(screen) === below, "then Search: \(Front.labelsOnTop(screen))")
        }
    }

    @Test("With a tapped email over Search, a reminder without an email closes both")
    func aReminderOverATappedEmail() async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await Front.withFront(.search) { screen, other, below in
            _ = try await Self.firstTapped(other, screen, below)
            await Self.tap(.reminderAlone, other)
            try await Self.allInboxesIsInFront(screen, below)
            try await screen.wait { screen.openPanels == 1 }
            #expect(screen.openPanels == 1, "its chat is open: \(screen.labels)")
        }
    }

    @Test("Tapped while a question is up over Search, it opens once the question is answered")
    func tappedDuringAQuestion() async throws {
        try await Front.withFront(.search) { screen, other, below in
            let question = UIAlertController(title: "A question", message: nil, preferredStyle: .alert)
            below.present(question, animated: true)
            try await screen.wait { Front.isUp(question) }
            try await ThreadChatTests.settle()
            await Self.tap(.newEmail, other)
            let stays = try await screen.keeps { Front.top(screen) === question }
            #expect(stays, "the question stays: \(Front.labelsOnTop(screen))")
            question.dismiss(animated: true)
            try await screen.wait { Front.namesOnTop(screen).contains("Ben") }
            #expect(Front.namesOnTop(screen).contains("Ben"), "its email is in front: \(Front.labelsOnTop(screen))")
            guard Front.top(screen) !== below else { return }
            Front.back(screen)
            try await screen.wait { Front.top(screen) === below }
            let stays2 = try await screen.keeps { Front.top(screen) === below }
            #expect(stays2, "Back shows Search, and it opens once only: \(Front.labelsOnTop(screen))")
        }
    }

    @Test("A tapped email that is not on this phone yet leads to the inbox, as without Search", arguments: [false, true], List.allCases)
    func aTappedEmailThatIsNotHere(anotherHasItsNumber: Bool, from list: List) async throws {
        try await Self.overSearch(from: list, emailOpen: false) { screen, other, below in
            var missing = other
            missing.rfc822MessageId = "never-seen@example.com"
            if !anotherHasItsNumber { missing.messageId = "987" }
            await Self.tap(.newEmail, missing)
            try await screen.wait { Front.top(screen) !== below }
            #expect(Front.top(screen) !== below, "it opens, still looking: \(Front.labelsOnTop(screen))")
            var showedAnother = false
            for _ in 0..<300 where Front.top(screen) !== screen.window.rootViewController {
                showedAnother = showedAnother || Front.namesOnTop(screen).contains("Ben")
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(!showedAnother, "never another email under the same number")
            try await Self.allInboxesIsInFront(screen, below)
            #expect(LinkedEmailBackTests.openEmail(screen) == nil, "nothing opened behind: \(screen.labels)")
        }
    }

    /// On an iPad an email can still be looked for beside a Search opened since.
    @Test("An email looked for elsewhere that isn't found closes no Search")
    func anotherLookupEnds() async throws {
        try await Front.withFront(.search) { screen, other, below in
            await Self.tap(.newEmail, other)
            try await screen.wait { Front.namesOnTop(screen).contains("Ben") }
            try #require(Front.top(screen) !== below, "control: its email is over Search")
            Front.back(screen)
            try await screen.wait { Front.top(screen) === below }
            try await ThreadChatTests.settle()
            NotificationCenter.default.post(name: .notificationTapUnresolved, object: nil, userInfo: ["messageId": "another-email"])
            let stays = try await screen.keeps { Front.top(screen) === below && below.viewIfLoaded?.window != nil }
            #expect(stays, "Search stays: \(Front.labelsOnTop(screen))")
        }
    }

    @Test("Over an email's card without Search the navigation opens it, and the card closes with its conversation")
    func aTappedNotificationOverACard() async throws {
        try await Front.withFront(.card) { screen, other, below in
            await Self.tap(.newEmail, other)
            try await screen.wait { below.viewIfLoaded?.window == nil && LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true }
            try await ThreadChatTests.settle()
            #expect(Front.top(screen) === screen.window.rootViewController, "nothing is over the app: \(Front.labelsOnTop(screen))")
            #expect(LinkedEmailBackTests.openEmail(screen)?.contains("Ben") == true, "its email is open: \(screen.labels)")
        }
    }

    @Test("Over an email linked from an answer's email, without Search, the tapped email is in front too")
    func aTappedNotificationOverALinkedEmail() async throws {
        try await Front.withFront(.answer) { screen, other, below in
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { Front.top(screen) !== below && Front.namesOnTop(screen).contains("Ben") }
            try await ThreadChatTests.settle()
            try #require(Front.top(screen) !== below, "control: the linked email is over the answer's: \(Front.labelsOnTop(screen))")
            await Self.tap(.newEmail, screen.email)
            try await screen.wait { Front.namesOnTop(screen).contains("Ann") }
            try await ThreadChatTests.settle()
            #expect(Front.namesOnTop(screen).contains("Ann"), "its email is in front: \(Front.labelsOnTop(screen))")
        }
    }

    // MARK: - A reminder without an email

    @Test("A reminder without an email closes Search, with an email open there too, and its chat is in front; words typed to that email are still there",
          arguments: [false, true])
    func aReminderWithoutAnEmail(emailOpen: Bool) async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await Self.overSearch(emailOpen: emailOpen) { screen, _, below in
            if emailOpen {
                #expect(ThreadChatTests.type(AccountLineClosesItsScreenTests.words, in: below.view), "control: the email's field takes words")
                try await ThreadChatTests.settle()
            }
            await Self.tap(.reminderAlone, screen.email)
            try await screen.wait { below.viewIfLoaded?.window == nil && screen.openPanels == 1 }
            try await ThreadChatTests.settle()
            #expect(below.viewIfLoaded?.window == nil && Front.top(screen) === screen.window.rootViewController, "Search has closed: \(Front.labelsOnTop(screen))")
            #expect(screen.openPanels == 1, "the inbox's chat is open: \(screen.labels)")
            guard emailOpen else { return }
            #expect(HostedAccessibility.activate("chatClose", in: screen.view), "control: the chat closes")
            try await ThreadChatTests.settle()
            try await LinkedEmailBackTests.openRow("Ann Example", screen)
            #expect(Self.words(in: LinkedEmailBackTests.page(screen)).contains(AccountLineClosesItsScreenTests.words), "the email's field still has the words: \(screen.labels)")
        }
    }

    /// The chat of a list that takes another's place doesn't open, without Search neither.
    @Test("A reminder without an email closes a Search opened from another list too, and All Inboxes is the list", arguments: [false, true])
    func aReminderFromAnotherList(emailOpen: Bool) async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await Self.overSearch(from: .oneInbox, emailOpen: emailOpen) { screen, _, below in
            await Self.tap(.reminderAlone, screen.email)
            try await Self.allInboxesIsInFront(screen, below)
        }
    }

    @Test("While an email is being written over Search, a reminder without an email, or a tapped email, closes nothing, and the words stay",
          arguments: [(Tap.reminderAlone, List.allInboxes), (.reminderAlone, .oneInbox), (.newEmail, .allInboxes)])
    func tappedWhileWriting(tap: Tap, from list: List) async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await Self.overSearch(from: list, emailOpen: true) { screen, other, below in
            #expect(HostedAccessibility.activate(labelled: "Forward", in: below.view), "control: Forward takes a tap")
            try await screen.wait { Front.top(screen) !== below && AgentToolRouter.shared.isComposeUp }
            let compose = Front.top(screen)
            try #require(compose !== below && AgentToolRouter.shared.isComposeUp, "control: the forward is up: \(Front.labelsOnTop(screen))")
            // Compose has loaded by then: what it opens with is its email, not a change.
            try await Task.sleep(for: .seconds(1))
            let text = try #require(Self.textView(in: compose.view), "control: the forward has its text")
            #expect(ThreadChatTests.type(AccountLineClosesItsScreenTests.words, in: text), "control: it takes words")
            try await ThreadChatTests.settle()
            await Self.tap(tap, other)
            let stays = try await screen.keeps { Front.top(screen) === compose && Self.words(in: compose.view).contains { $0.contains(AccountLineClosesItsScreenTests.words) } }
            #expect(stays, "the forward is in front with its words: \(Front.labelsOnTop(screen))")
            #expect(below.viewIfLoaded?.window != nil || below.presentedViewController != nil, "Search is still under it")
            try await Front.discard(screen)
            try await screen.wait { Front.top(screen) === below }
            let isSearch = try await screen.keeps { Front.top(screen) === below }
            #expect(isSearch, "closing it by hand shows Search again, and nothing opens over it then: \(Front.labelsOnTop(screen))")
        }
    }

    @Test("A sheet with typed words over Search stays when a reminder without an email is tapped; once the sheet is closed, Search closes and the inbox is in front",
          arguments: List.allCases)
    func aReminderOverASheet(from list: List) async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        let store = PromptStore.shared
        let saved = store.templates
        let id = "tmpl-reminder-\(UUID().uuidString)"
        store.applySyncedTemplates([ReplyTemplate(id: id, name: "Weekly report", instructions: ["Be brief"])])
        defer { store.applySyncedTemplates(saved) }
        try await Self.overSearch(from: list, emailOpen: false) { screen, _, below in
            NotificationCenter.default.post(name: .templatePillOpenTapped, object: nil, userInfo: ["templateId": id])
            try await screen.wait { Front.top(screen) !== below && Self.instruction(in: Front.top(screen).view) != nil }
            try await ThreadChatTests.settle()
            let sheet = Front.top(screen)
            try #require(sheet !== below, "control: the template is over Search: \(Front.labelsOnTop(screen))")
            let field = try #require(Self.instruction(in: sheet.view), "control: it takes a new instruction")
            field.becomeFirstResponder()
            field.insertText("Sign with my first name")
            try await ThreadChatTests.settle()
            await Self.tap(.reminderAlone, screen.email)
            let stays = try await screen.keeps {
                Front.top(screen) === sheet && Self.words(in: sheet.view).contains("Sign with my first name")
            }
            #expect(stays, "the sheet is in front with its words: \(Front.labelsOnTop(screen))")
            try #require(Front.top(screen) === sheet, "the sheet is still up")
            #expect(HostedAccessibility.activate(labelled: "Done", in: sheet.view), "control: Done took the tap")
            try await Self.allInboxesIsInFront(screen, below)
            guard list == .allInboxes else { return }
            try await screen.wait { screen.openPanels == 1 }
            let inFront = try await screen.keeps { Front.top(screen) === screen.window.rootViewController && screen.openPanels == 1 }
            #expect(inFront, "Search has closed and the inbox's chat is in front: \(Front.labelsOnTop(screen))")
        }
    }

    // MARK: - The finger's part

    private static func instruction(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.placeholder == "Add instruction..." { return field }
        return view.subviews.lazy.compactMap(instruction).first
    }

    /// Search open over the list with two emails, and Ann's email open in it when `emailOpen`.
    private static func overSearch(from list: List = .allInboxes, emailOpen: Bool, _ body: @MainActor (Screen, MessageHeader, UIViewController) async throws -> Void) async throws {
        if list == .allInboxes, !emailOpen { return try await Front.withFront(.search, body) }
        try await SignalNotLostTests().shown { inbox in
            MailNavigationView(initialSelection: list == .oneInbox ? .folder(inbox[0]) : .unified(.inbox)).environment(StoreKitManager())
        } body: { screen in
            let other = try await LinkedEmailBackTests.twoRows(screen)
            try #require((title(screen) == "All Inboxes") == (list == .allInboxes), "control: the list: \(title(screen))")
            if emailOpen {
                try await body(screen, other, try await AccountLineClosesItsScreenTests.emailInSearch(screen))
            } else {
                let app = Front.top(screen)
                #expect(HostedAccessibility.activate(labelled: "Search", in: screen.view), "control: Search takes the tap")
                try await screen.wait { Front.top(screen) !== app }
                try await ThreadChatTests.settle()
                try #require(Front.top(screen) !== app, "control: Search is up")
                try await body(screen, other, Front.top(screen))
            }
        }
    }

    /// A tapped email open over Search.
    private static func firstTapped(_ email: MessageHeader, _ screen: Screen, _ search: UIViewController) async throws -> UIViewController {
        await tap(.newEmail, email)
        try await screen.wait { Front.top(screen) !== search && Front.namesOnTop(screen).contains("Ben") }
        try await ThreadChatTests.settle()
        try #require(Front.top(screen) !== search, "control: its email is over Search: \(Front.labelsOnTop(screen))")
        return Front.top(screen)
    }

    private static func title(_ screen: Screen) -> String { LinkedEmailBackTests.topPage(screen).navigationItem.title ?? "" }

    private static func allInboxesIsInFront(_ screen: Screen, _ search: UIViewController) async throws {
        try await screen.wait { search.viewIfLoaded?.window == nil && title(screen) == "All Inboxes" }
        try await ThreadChatTests.settle()
        #expect(search.viewIfLoaded?.window == nil && Front.top(screen) === screen.window.rootViewController, "Search has closed: \(Front.labelsOnTop(screen))")
        #expect(title(screen) == "All Inboxes" && screen.showsRow, "the inbox is the list: \(title(screen))")
    }

    private static func textView(in view: UIView) -> UITextView? {
        if let text = view as? UITextView, text.isEditable { return text }
        return view.subviews.lazy.compactMap(textView).first
    }

    private static func words(in view: UIView) -> [String] {
        [(view as? UITextView)?.text, (view as? UITextField)?.text].compactMap { $0 } + view.subviews.flatMap(words)
    }

    /// The app's own handler of a tapped notification, with what the notification of `email` carries. Ends once it has told the app.
    private static func tap(_ tap: Tap, _ email: MessageHeader) async {
        var info: [AnyHashable: Any] = tap == .reminderAlone ? [:] : ["messageId": email.messageId, "accountId": email.accountId]
        if tap != .reminderAlone { info[EmailNotificationBuilder.rfc822MessageIdUserInfoKey] = email.rfc822MessageId }
        switch tap {
        case .newEmail: info["provider"] = "imap"
        case .reminder: info["hash"] = "a-reminder"; info["source"] = "message"
        case .reminderAlone: info["hash"] = "a-reminder"
        }
        let delegate = NotificationDelegate(readiness: { true }, action: { _, _, _, _ in })
        await withCheckedContinuation { done in
            delegate.handleNotificationResponse(actionId: UNNotificationDefaultActionIdentifier, userInfo: info) { done.resume() }
        }
    }
}
