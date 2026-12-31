/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A screen opened over an email (a linked email, the account page) goes back to that email, and the
/// inbox behind it still opens every row (#2341). The app's own navigation, mounted; a row is picked
/// through the list's delegate and Back pops the navigation, as the finger's do.
@Suite("Back from what an email opened leads to that email, and the inbox still opens its rows", .serialized, .processGlobalState)
@MainActor
struct LinkedEmailBackTests {

    typealias Screen = SignalNotLostTests.Screen

    enum Opened: CaseIterable { case linkedEmail, accountPage }

    @Test("Back leads to the email it was opened from, and every row opens after that", arguments: Opened.allCases)
    func backLeadsToTheEmail(opened: Opened) async throws {
        try await Self.withLinkOpen(opened) { screen, _, _ in
            try await Self.back(screen)
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "Back shows the email it was opened from: \(screen.labels)")
            try await Self.backToTheInbox(screen)
            try await Self.everyRowOpens(["Ann Example", "Ben Example", "Ann Example"], screen)
        }
    }

    /// Opened by its notification, the email is the selection already when that notification is tapped again.
    @Test("The notification of the email underneath shows that email, with nothing left over it", arguments: [false, true])
    func itsOwnNotificationShowsTheEmail(openedByIt: Bool) async throws {
        try await Self.withRows { screen, other in
            @MainActor func tapNotification() async throws {
                NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
                try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
                try await ThreadChatTests.settle()
            }
            if openedByIt { try await tapNotification() } else { try await Self.openRow("Ann Example", screen) }
            try #require(Self.openEmail(screen)?.contains("Ann") == true, "control: the email is open: \(screen.labels)")
            try await Self.open(.linkedEmail, other, screen)
            try await tapNotification()
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "the notification's email is on top: \(screen.labels)")
            try await Self.back(screen)
            #expect(Self.openEmail(screen) == nil && screen.showsRow, "one Back leads to the inbox: \(screen.labels)")
            try await Self.everyRowOpens(["Ben Example", "Ann Example"], screen)
        }
    }

    enum Change: CaseIterable { case leaves, getsANewId, getsTwoNewIds }

    @Test("A linked email stays open when the email underneath leaves the inbox or gets a new id", arguments: Change.allCases)
    func theLinkedEmailStays(change: Change) async throws {
        try await Self.withLinkOpen(.linkedEmail) { screen, _, _ in
            let id = screen.email.id
            switch change {
            case .leaves:
                _ = try await screen.pool.write { db in try MessageHeader.deleteOne(db, key: id) }
            case .getsANewId:
                _ = try await Self.move(id, to: "977", screen)
            case .getsTwoNewIds:
                let first = try await Self.move(id, to: "977", screen)
                try await ThreadChatTests.settle()
                _ = try await Self.move(first, to: "978", screen)
            }
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let stays = try await screen.keeps { Self.openEmail(screen)?.contains("Ben") == true }
            #expect(stays, "the linked email is still on top: \(screen.labels)")
            try await Self.back(screen)
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "Back shows the email it was opened from: \(screen.labels)")
            try await Self.backToTheInbox(screen)
            try await Self.everyRowOpens(change == .leaves ? ["Ben Example"] : ["Ann Example", "Ben Example"], screen)
        }
    }

    @Test("An email that got a new id before a link was opened over it, and another one after, is still there after Back")
    func aNewIdBeforeTheLinkAndOneAfter() async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView() } body: { screen in
            let other = try await Self.twoRows(screen)
            try await Self.openRow("Ann Example", screen)
            // Nothing is over the email yet: the selection follows this one.
            let first = try await Self.move(screen.email.id, to: "977", screen)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            try await ThreadChatTests.settle()
            try #require(Self.openEmail(screen)?.contains("Ann") == true, "control: the email stays open: \(screen.labels)")
            try await Self.open(.linkedEmail, other, screen)
            _ = try await Self.move(first, to: "978", screen)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let stays = try await screen.keeps { Self.openEmail(screen)?.contains("Ben") == true }
            #expect(stays, "the linked email is still on top: \(screen.labels)")
            try await Self.back(screen)
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "Back shows the email it was opened from: \(screen.labels)")
            try await Self.backToTheInbox(screen)
            try await Self.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    /// As a sync that finds the open email under another number: the row goes, the same email comes under a new id.
    private static func move(_ id: String, to uid: String, _ screen: Screen) async throws -> String {
        var moved = ThreadChatTests.header(uid, from: "Ann Example", rfc: "signal-1@example.com", thread: "signal-thread", minutesAgo: 5)
        moved.headerComplete = true
        moved.bodyComplete = true
        let row = moved
        try await screen.pool.write { db in
            _ = try MessageHeader.deleteOne(db, key: id)
            try row.insert(db)
        }
        MailPointerMoves.publish(MailPointerMoves([.row(HeaderRekeyRecord(
            oldHeaderId: id, newHeaderId: row.id, newProviderMessageId: row.messageId,
            newObservedUidValidity: nil, carriesProviderAuthority: true, sendsFollow: true, stableIds: nil))]))
        return row.id
    }

    @Test("The email underneath is the same screen after Back: its typed words stay, and it is not opened again")
    func theEmailUnderneathIsNotOpenedAgain() async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView() } body: { screen in
            let other = try await Self.twoRows(screen)
            try await Self.openRow("Ann Example", screen)
            let list = try #require(screen.chatList, "control: the chat's list")
            #expect(ThreadChatTests.type("Half a sentence", in: Self.page(screen)), "control: the reply field takes words")
            try await Self.open(.linkedEmail, other, screen)
            // What its opening did once and may not do again: it marked the email read.
            let id = screen.email.id
            var marked = false
            for _ in 0..<100 where !marked {
                marked = try await Self.isRead(id, screen)
                if !marked { try await Task.sleep(for: .milliseconds(100)) }
            }
            try #require(marked, "control: opening it marked it read")
            try await screen.pool.write { db in try db.execute(sql: "UPDATE messageHeader SET isRead = 0 WHERE id = ?", arguments: [id]) }
            try await Self.back(screen)
            #expect(screen.chatList === list, "the same chat, not one built anew")
            #expect(Self.fieldWords(Self.page(screen)).contains("Half a sentence"), "the typed words are still in the field")
            #expect(screen.openPanels == 0, "the assistant did not open by itself")
            try await Task.sleep(for: .seconds(1))
            let isRead = try await Self.isRead(id, screen)
            #expect(!isRead, "going back does not mark the email read a second time")
        }
    }

    @Test("Each page opened over the last one goes back one step at a time")
    func backGoesOneStepAtATime() async throws {
        try await Self.withLinkOpen(.linkedEmail) { screen, _, _ in
            let third = try await Self.third(screen)
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": third.id])
            try await screen.wait { Self.openEmail(screen)?.contains("Cam") == true }
            try await ThreadChatTests.settle()
            // Tapped twice, the page on top stays one page.
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": third.id])
            try await ThreadChatTests.settle()
            NotificationCenter.default.post(name: .navigateToAccount, object: nil)
            try await screen.wait { Self.openEmail(screen) == nil }
            try await ThreadChatTests.settle()
            for from in ["Cam", "Ben", "Ann"] {
                try await Self.back(screen)
                #expect(Self.openEmail(screen)?.contains(from) == true, "one Back, one step, to \(from): \(screen.labels)")
            }
            try await Self.back(screen)
            #expect(Self.openEmail(screen) == nil && screen.showsRow, "then the inbox: \(screen.labels)")
            try await Self.everyRowOpens(["Ben Example", "Ann Example"], screen)
        }
    }

    @Test("A reply card the email underneath asked for waits while the linked email is open, and opens after Back")
    func theCardOfTheEmailUnderneathWaits() async throws {
        try await Self.withLinkOpen(.linkedEmail) { screen, _, _ in
            let router = AgentToolRouter.shared
            let request = try await Self.askForACard(screen)
            defer { request.cancel() }
            try await screen.wait { router.composeQueueDepth == 1 }
            let waits = try await screen.keeps { router.composeQueueDepth == 1 && router.composePresentationCount == 0 }
            #expect(waits, "the card waits for its own email: queued \(router.composeQueueDepth)")
            try await Self.back(screen)
            try await screen.wait { router.composePresentationCount == 1 }
            let up = router.composePresentationCount
            #expect(up == 1 && router.composeQueueDepth == 0, "back on its email the card opens: \(up) up, \(router.composeQueueDepth) queued")
        }
    }

    @Test("Another page of the app takes the email and what it opened away; the next email opens with nothing over it")
    func anotherPageTakesBothAway() async throws {
        try await Self.withLinkOpen(.linkedEmail) { screen, _, _ in
            NotificationCenter.default.post(name: .navigateToSettings, object: nil)
            try await screen.wait { Self.openEmail(screen) == nil }
            #expect(Self.openEmail(screen) == nil, "neither email is left on the page: \(screen.labels)")
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "the email asked for is on top: \(screen.labels)")
        }
    }

    @Test("Side by side with the list, a row shows its email also when a linked email covers it, and Back stays beside the list")
    func sideBySide() async throws {
        try await Self.withRows(beside: true) { screen, other in
            try await Self.openRow("Ann Example", screen)
            try #require(Self.openEmail(screen)?.contains("Ann") == true && screen.shows("Ben Example"), "control: Ann's email beside the list: \(screen.labels)")
            try await Self.open(.linkedEmail, other, screen)
            try await Self.back(screen)
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "Back shows the email it was opened from: \(screen.labels)")
            try await Self.open(.linkedEmail, other, screen)
            try await Self.openRow("Ann Example", screen)
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "the row of the selected email shows it again: \(screen.labels)")
            // Its row names the email by a new id, which the selection does not follow while a page is over it.
            try await Self.open(.linkedEmail, other, screen)
            _ = try await Self.move(screen.email.id, to: "977", screen)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            try await ThreadChatTests.settle()
            try await screen.wait { screen.showsRow }
            try await Self.openRow("Ann Example", screen)
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "the row under its new id shows it: \(screen.labels)")
            try await Self.openRow("Ben Example", screen)
            #expect(Self.openEmail(screen)?.contains("Ben") == true, "another row opens: \(screen.labels)")
        }
    }

    @Test("What the inbox's own chat opens leads Back to the inbox", arguments: Opened.allCases)
    func aPageOfTheInbox(opened: Opened) async throws {
        try await Self.withRows { screen, other in
            try await Self.open(opened, other, screen)
            try await Self.back(screen)
            #expect(Self.openEmail(screen) == nil && screen.showsRow, "one Back leads to the inbox: \(screen.labels)")
            try await Self.everyRowOpens(["Ann Example", "Ben Example"], screen)
        }
    }

    @Test("Beside the list, a row shows its email also when the inbox's own chat opened a page there", arguments: Opened.allCases)
    func aRowOverAPageOfTheInbox(opened: Opened) async throws {
        try await Self.withRows(beside: true) { screen, other in
            try await Self.open(opened, other, screen)
            for name in ["Ann Example", "Ben Example", "Ann Example"] {
                try await Self.openRow(name, screen)
                #expect(Self.openEmail(screen)?.contains(name.prefix(3)) == true && !Self.showsAccountPage(screen), "\(name)'s row shows it: \(screen.labels)")
            }
        }
    }

    @Test("A notification shows its email also when the inbox's own chat opened a page", arguments: Opened.allCases, [false, true])
    func aNotificationOverAPageOfTheInbox(opened: Opened, beside: Bool) async throws {
        try await Self.withRows(beside: beside) { screen, other in
            try await Self.open(opened, other, screen)
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
            try await ThreadChatTests.settle()
            #expect(Self.openEmail(screen)?.contains("Ann") == true && !Self.showsAccountPage(screen), "the notification's email is on top: \(screen.labels)")
            guard !beside else {
                try await Self.openRow("Ben Example", screen)
                #expect(Self.openEmail(screen)?.contains("Ben") == true, "another row opens: \(screen.labels)")
                return
            }
            try await Self.back(screen)
            #expect(Self.openEmail(screen) == nil && screen.showsRow, "one Back leads to the inbox: \(screen.labels)")
            try await Self.everyRowOpens(["Ben Example", "Ann Example"], screen)
        }
    }

    @Test("The email a notification shows over a page of the inbox takes its own reply card", arguments: Opened.allCases)
    func theNotificationsEmailIsOnScreen(opened: Opened) async throws {
        try await Self.withRows { screen, other in
            try await Self.open(opened, other, screen)
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
            try await ThreadChatTests.settle()
            let request = try await Self.askForACard(screen)
            defer { request.cancel() }
            try await screen.wait { AgentToolRouter.shared.composePresentationCount == 1 }
            let up = AgentToolRouter.shared.composePresentationCount
            #expect(up == 1, "its card opens: \(up) up, \(AgentToolRouter.shared.composeQueueDepth) queued")
        }
    }

    @Test("The assistant's notice for the covered email shows that email")
    func theNoticeOfTheEmailUnderneath() async throws {
        try await Self.withRows(beside: true) { screen, other in
            try await Self.openRow("Ann Example", screen)
            try await Self.open(.linkedEmail, other, screen)
            let key = ChatThreadKey.key(for: screen.email)
            ActiveAgentTracker.shared.setPendingResponse(key, text: "The table is booked.")
            NotificationCenter.default.post(name: .agentSessionDidFinish, object: nil, userInfo: ["sessionKey": key])
            try await screen.wait { screen.button("The table is booked.") != nil }
            let notice = try #require(screen.button("The table is booked."), "control: the inbox shows the notice: \(screen.labels)")
            #expect(notice.accessibilityActivate(), "control: the notice took the tap")
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
            #expect(Self.openEmail(screen)?.contains("Ann") == true, "the notice's email is on top: \(screen.labels)")
        }
    }

    @Test("Archiving the open email from its own screen leads to the inbox, and every row opens", arguments: [false, true])
    func archiveClosesTheEmail(afterALink: Bool) async throws {
        try await Self.withRows { screen, other in
            try await Self.openRow("Ann Example", screen)
            if afterALink {
                try await Self.open(.linkedEmail, other, screen)
                try await Self.back(screen)
            }
            try #require(Self.openEmail(screen)?.contains("Ann") == true, "control: the email is open: \(screen.labels)")
            #expect(HostedAccessibility.perform("Archive", in: Self.page(screen)), "control: the chat took the archive")
            try await screen.wait { Self.openEmail(screen) == nil }
            #expect(Self.openEmail(screen) == nil && screen.shows("Ben Example"), "the archived email's screen closes: \(screen.labels)")
            try await ThreadChatTests.settle()
            try await Self.everyRowOpens(["Ben Example", "Ben Example"], screen)
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    /// An earlier email of Ann's conversation, already read.
    static func earlierInTheConversation(_ screen: Screen) async throws -> MessageHeader {
        var made = ThreadChatTests.header(
            "903", from: "Ann Example", rfc: "signal-903@example.com", inReplyTo: "signal-1@example.com", thread: "signal-thread", minutesAgo: 30)
        made.headerComplete = true
        made.bodyComplete = true
        made.observedUidValidity = 7
        made.isRead = true
        let email = made
        try await screen.pool.write { db in try email.insert(db) }
        NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        try await ThreadChatTests.settle()
        return email
    }

    /// An email of a third conversation, already read.
    private static func third(_ screen: Screen) async throws -> MessageHeader {
        var made = ThreadChatTests.header("904", from: "Cam Example", rfc: "linked-4@example.com", thread: "third-thread", minutesAgo: 40)
        made.headerComplete = true
        made.bodyComplete = true
        made.observedUidValidity = 7
        made.isRead = true
        let email = made
        try await screen.pool.write { db in try email.insert(db) }
        return email
    }

    @Test("A link to an email of a conversation further down leads back to it: the same screen, its typed words kept, and Archive leads to the inbox")
    func aLinkToAConversationFurtherDown() async throws {
        try await Self.withRows { screen, other in
            let earlier = try await Self.earlierInTheConversation(screen)
            let third = try await Self.third(screen)
            try await Self.openRow("Ann Example", screen)
            let list = try #require(screen.chatList, "control: the chat's list")
            #expect(ThreadChatTests.type("Half a sentence", in: Self.page(screen)), "control: the reply field takes words")
            let before = screen.pages.count
            for (email, name) in [(other, "Ben"), (third, "Cam")] {
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": email.id])
                try await screen.wait { Self.openEmail(screen)?.contains(name) == true }
                try await ThreadChatTests.settle()
            }
            try #require(Self.openEmail(screen)?.contains("Cam") == true && screen.pages.count == before + 2, "control: two emails over it: \(screen.labels)")
            // The one in between comes back first: only the page over it closes.
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { Self.openEmail(screen)?.contains("Ben") == true && screen.pages.count == before + 1 }
            #expect(Self.openEmail(screen)?.contains("Ben") == true && screen.pages.count == before + 1, "one page closed: \(screen.labels)")
            try await ThreadChatTests.settle()
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true && screen.pages.count == before }
            try await ThreadChatTests.settle()
            #expect(Self.openEmail(screen)?.contains("Ann") == true && screen.pages.count == before, "its conversation is on top, nothing over it: \(screen.labels)")
            #expect(screen.chatList === list, "the same chat, not one built anew")
            #expect(Self.fieldWords(Self.page(screen)).contains("Half a sentence"), "the typed words are still in the field")
            #expect(HostedAccessibility.perform("Archive", in: Self.page(screen)), "control: the chat took the archive")
            try await screen.wait { Self.openEmail(screen) == nil }
            #expect(Self.openEmail(screen) == nil && screen.shows("Ben Example"), "the archived conversation closes: \(screen.labels)")
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    @Test("Side by side with the list, a link to another email of the open conversation shows it in place, and the rows still open")
    func aLinkWithinTheConversationBesideTheList() async throws {
        try await Self.withRows(beside: true) { screen, other in
            let earlier = try await Self.earlierInTheConversation(screen)
            try await Self.openRow("Ann Example", screen)
            let list = try #require(screen.chatList, "control: the chat's list")
            let before = screen.pages.count
            try await Self.open(.linkedEmail, other, screen)
            try #require(screen.pages.count == before + 1, "control: the linked email is a page over it")
            for _ in 0..<2 {
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
                try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true && screen.pages.count == before }
                try await ThreadChatTests.settle()
                #expect(Self.openEmail(screen)?.contains("Ann") == true && screen.pages.count == before, "no page over its conversation: \(screen.labels)")
                #expect(screen.chatList === list, "the same chat, not one built anew")
            }
            for name in ["Ben", "Ann"] {
                try await Self.openRow("\(name) Example", screen)
                #expect(Self.openEmail(screen)?.contains(name) == true, "\(name)'s row opens beside the list: \(screen.labels)")
            }
        }
    }

    @Test("From the account page over an email an answer opened, a named email of its conversation comes to the front",
          arguments: [true, false])
    func aLinkFromTheAccountPageOverAnAnswersEmail(sameConversation: Bool) async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            let other = try await Self.twoRows(screen)
            let earlier = try await Self.earlierInTheConversation(screen)
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": screen.email.id])
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
            try await ThreadChatTests.settle()
            try await Self.open(.accountPage, screen.email, screen)
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": sameConversation ? earlier.id : other.id])
            let sender = sameConversation ? "Ann" : "Ben"
            try await screen.wait { Self.openEmail(screen)?.contains(sender) == true }
            try await ThreadChatTests.settle()
            #expect(Self.openEmail(screen)?.contains(sender) == true && !Self.showsAccountPage(screen), "the named email's conversation is on top: \(screen.labels)")
            try await Self.back(screen)
            #expect(Self.openEmail(screen) == nil && screen.showsRow, "one Back, then the inbox: \(screen.labels)")
        }
    }

    @Test("With Chat View off too, a link to another email of the open conversation opens no second page")
    func aLinkWithinTheConversationWithoutChatView() async throws {
        try await Self.withRows { screen, _ in
            let earlier = try await Self.earlierInTheConversation(screen)
            let saved = ChatSummaryQueueTests.SavedChatViewState()
            defer { saved.restore() }
            saved.setChatView(on: false)
            let list = screen.pages.count
            try await Self.openRow("Ann Example", screen, shown: { screen.pages.count > list })
            try await ThreadChatTests.settle()
            let before = screen.pages.count
            try #require(before > list && Self.openEmail(screen) == nil, "control: the email is open, and not as a chat: \(screen.labels)")
            @MainActor func cards() -> Int { HostedAccessibility.labels(in: Self.page(screen)).filter { $0.contains("Ann Example") }.count }
            try await screen.wait { cards() > 1 }
            #expect(cards() > 1, "control: the conversation lists both emails: \(HostedAccessibility.labels(in: Self.page(screen)))")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
            try await ThreadChatTests.settle()
            try await Task.sleep(for: .seconds(1))
            #expect(screen.pages.count == before, "the open conversation shows its own email: no second page: \(before) before, \(screen.pages.count) now: \(HostedAccessibility.labels(in: Self.page(screen)))")
        }
    }

    @Test("Open Email tapped in the answer of a conversation, for one of its own emails, opens no second page: Archive leads to the inbox")
    func tappedInTheAnswerOfItsConversation() async throws {
        try await Self.withRows { screen, _ in
            let earlier = try await Self.earlierInTheConversation(screen)
            try await Self.openRow("Ann Example", screen)
            let before = screen.pages.count
            try await Self.answer(naming: earlier, in: screen.email)
            try await ThreadChatTests.openPanel(in: Self.page(screen))
            try await Self.tapOpenEmail(in: Self.page(screen), screen)
            #expect(screen.pages.count == before, "the open conversation shows its own email: no second page")
            #expect(HostedAccessibility.perform("Archive", in: Self.page(screen)), "control: the chat took the archive")
            try await Task.sleep(for: .seconds(2))
            #expect(Self.openEmail(screen) == nil && screen.shows("Ben Example"), "the archived conversation closes: \(screen.labels)")
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    @Test("Open Email tapped in the answer of a conversation opened over another, for an email of that other one, leads back to it")
    func tappedForAConversationFurtherDown() async throws {
        try await Self.withRows { screen, other in
            let earlier = try await Self.earlierInTheConversation(screen)
            try await Self.openRow("Ann Example", screen)
            let list = try #require(screen.chatList, "control: the chat's list")
            let before = screen.pages.count
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { Self.openEmail(screen)?.contains("Ben") == true }
            try await ThreadChatTests.settle()
            try #require(screen.pages.count == before + 1, "control: another conversation is open over it: \(screen.labels)")
            try await Self.answer(naming: earlier, in: other)
            try await ThreadChatTests.openPanel(in: Self.page(screen))
            try await Self.tapOpenEmail(in: Self.page(screen), screen)
            try await screen.wait { screen.pages.count == before }
            #expect(Self.openEmail(screen)?.contains("Ann") == true && screen.pages.count == before, "its conversation is on top, nothing over it: \(screen.labels)")
            #expect(screen.chatList === list, "the same chat, not one built anew")
        }
    }

    @Test("An email the assistant opens itself while a popover is up closes no page under that popover")
    func openedByTheAssistantUnderAPopover() async throws {
        try await Self.withRows { screen, other in
            let earlier = try await Self.earlierInTheConversation(screen)
            try await Self.openRow("Ann Example", screen)
            let before = screen.pages.count
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { Self.openEmail(screen)?.contains("Ben") == true }
            try await ThreadChatTests.settle()
            let page = Self.topPage(screen)
            try await Self.answer(naming: earlier, in: other)
            try await ThreadChatTests.openPanel(in: page.view)
            _ = try await Self.openPopover(in: page.view, screen)
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
            try await ThreadChatTests.settle()
            try await Task.sleep(for: .seconds(1))
            #expect(screen.pages.contains(ObjectIdentifier(page)) && screen.pages.count > before, "the page under the popover is still open: \(screen.pages.count), \(before)")
        }
    }

    /// An answer in the chat of `conversation` that names `email`, as the assistant writes it.
    static func answer(naming email: MessageHeader, in conversation: MessageHeader) async throws {
        let number = await ChatIdTranslator.shared.toNumericId(email.id)
        let session = ChatPillState.shared.session(for: ChatThreadKey.key(for: conversation))
        session.chatMessages = [
            ChatMessage(role: .agent, content: "It is [\u{1F4E7} The named one](tabmail://email/\(number)).", timestamp: Date()),
        ]
        // As after a real answer: opening a chat drops the chats without any activity.
        session.lastChatActivity = Date()
    }

    private static func popover(_ screen: Screen) -> UIView? {
        var top = screen.window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top?.modalPresentationStyle == .popover ? top?.view : nil
    }

    /// The answer's pill tapped: the popover it shows.
    private static func openPopover(in view: UIView, _ screen: Screen) async throws -> UIView {
        try await screen.wait { HostedAccessibility.labels(in: view).contains { $0.contains("The named one") } }
        let pill = try #require(HostedAccessibility.elements(under: view).last {
            $0.accessibilityLabel?.contains("The named one") == true && $0.accessibilityTraits.contains(.button)
        }, "control: the answer has its pill: \(HostedAccessibility.labels(in: view))")
        #expect(pill.accessibilityActivate(), "control: the pill takes a tap")
        try await screen.wait { popover(screen).map { HostedAccessibility.labels(in: $0).contains("Open Email") } == true }
        try await ThreadChatTests.settle()
        return try #require(popover(screen), "control: the pill's popover is open")
    }

    /// The answer's pill tapped, then Open Email in the popover it shows.
    static func tapOpenEmail(in view: UIView, _ screen: Screen) async throws {
        let shown = try await openPopover(in: view, screen)
        #expect(HostedAccessibility.activate(labelled: "Open Email", in: shown), "control: Open Email takes a tap: \(HostedAccessibility.labels(in: shown))")
        try await screen.wait { popover(screen) == nil }
        try await ThreadChatTests.settle()
        try await Task.sleep(for: .seconds(1))
    }

    enum Named: CaseIterable { case inTheOpenPage, underAnotherConversation, byItsOtherCopy }

    @Test("In a long conversation the named email comes into view, with Chat View on and off, also when another conversation is open over it or a copy of it is named",
          arguments: [true, false], Named.allCases)
    func theNamedEmailComesIntoView(chatView: Bool, named: Named) async throws {
        try await Self.withRows { screen, other in
            let saved = ChatSummaryQueueTests.SavedChatViewState()
            defer { saved.restore() }
            saved.setChatView(on: chatView)
            let emails = (0...20).map { index in
                var made = ThreadChatTests.header(
                    "\(910 + index)", from: index == 20 ? "Zoe Example" : "Ann Example", rfc: "long-\(index)@example.com",
                    inReplyTo: "signal-1@example.com", thread: "signal-thread", minutesAgo: 30 + index)
                // The chat names people by their address.
                if index == 20 { made.fromAddress = "zoe@example.com" }
                made.headerComplete = true
                made.bodyComplete = true
                made.observedUidValidity = 7
                made.isRead = true
                return made
            }
            // The conversation shows each email once: this copy has no row of its own.
            var copy = ThreadChatTests.header(
                "920", folder: "Archive", from: "Zoe Example", rfc: "long-20@example.com", inReplyTo: "signal-1@example.com",
                thread: "signal-thread", minutesAgo: 50)
            copy.fromAddress = "zoe@example.com"
            copy.isRead = true
            let copies = named == .byItsOtherCopy ? [copy] : []
            try await screen.pool.write { db in for email in emails + copies { try email.insert(db) } }
            NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            try await ThreadChatTests.settle()
            let list = screen.pages.count
            try await Self.openRow("Ann Example", screen, shown: { screen.pages.count > list })
            try await ThreadChatTests.settle()
            let before = screen.pages.count
            // Not the header, which names everybody.
            @MainActor func isInView() -> Bool {
                let page = Self.page(screen)
                let shown = page.convert(page.bounds, to: nil)
                return HostedAccessibility.elements(under: page).contains {
                    HostedAccessibility.identifier(of: $0) != ChatHeaderView.namesId && $0.accessibilityLabel?.contains("Zoe Example") == true
                        && shown.contains(CGPoint(x: $0.accessibilityFrame.midX, y: $0.accessibilityFrame.midY))
                }
            }
            try #require(before > list && !isInView(), "control: the conversation is open, its oldest email out of view: \(HostedAccessibility.labels(in: Self.page(screen)))")
            let oldest = try #require(emails.last)
            if named == .underAnotherConversation {
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
                try await screen.wait { screen.pages.count == before + 1 }
                try await ThreadChatTests.settle()
                try #require(screen.pages.count == before + 1, "control: another conversation is open over it: \(screen.labels)")
            }
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": copies.first?.id ?? oldest.id])
            try await screen.wait { screen.pages.count == before && isInView() }
            #expect(isInView(), "it is in view: \(HostedAccessibility.labels(in: Self.page(screen)))")
            #expect(screen.pages.count == before, "in the open page, not a second one")
        }
    }

    @Test("Archiving a conversation after a link to one of its own emails leads to the inbox", arguments: [false, true])
    func archiveAfterALinkToTheSameConversation(linked: Bool) async throws {
        try await Self.withRows { screen, _ in
            let earlier = try await Self.earlierInTheConversation(screen)
            try await Self.openRow("Ann Example", screen)
            let before = screen.pages.count
            if linked {
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": earlier.id])
                try await ThreadChatTests.settle()
                try await Task.sleep(for: .seconds(1))
                #expect(screen.pages.count == before, "the open conversation shows its own email: no second page")
            }
            #expect(HostedAccessibility.perform("Archive", in: Self.page(screen)), "control: the chat took the archive")
            try await Task.sleep(for: .seconds(2))
            #expect(Self.openEmail(screen) == nil && screen.shows("Ben Example"), "the archived conversation closes: \(screen.labels)")
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    @Test("The Reply tag's card opens over its email, and not after a link was opened before the suggestion came", arguments: [false, true])
    func theReplyIsNotStartedAgain(linkFirst: Bool) async throws {
        try await Self.withRows { screen, other in
            let id = screen.email.id
            try await screen.pool.write { db in try db.execute(sql: "UPDATE messageHeader SET actionTag = ? WHERE id = ?", arguments: [ActionTag.reply.rawValue, id]) }
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            @MainActor func tag() -> NSObject? {
                HostedAccessibility.elements(under: screen.view).first { $0.accessibilityLabel == ActionTag.reply.displayName }
            }
            try await screen.wait { tag() != nil }
            let replyTag = try #require(tag(), "control: the row shows its Reply tag: \(screen.labels)")
            #expect(replyTag.accessibilityActivate(), "control: the tag took the tap")
            try await screen.wait { Self.openEmail(screen)?.contains("Ann") == true }
            try #require(Self.openEmail(screen)?.contains("Ann") == true, "control: the tag opens the email: \(screen.labels)")
            try await ThreadChatTests.settle()
            if linkFirst { try await Self.open(.linkedEmail, other, screen) }
            try await screen.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET cachedReply = 'Hello Ann, noon works.', replyTextMessage = 'Noon works.' WHERE id = ?", arguments: [id])
            }
            NotificationCenter.default.post(name: .messageDataDidChange, object: id)
            @MainActor func cardIsUp() -> Bool { screen.window.rootViewController?.presentedViewController != nil }
            guard linkFirst else {
                try await screen.wait { cardIsUp() }
                #expect(cardIsUp(), "control: the card opens once the suggestion is there: \(screen.labels)")
                return
            }
            try await Self.back(screen)
            try await screen.wait { screen.shows("Noon works.") }
            #expect(screen.shows("Noon works."), "control: back on the email the suggestion shows: \(screen.labels)")
            let stays = try await screen.keeps { !cardIsUp() }
            #expect(stays, "the reply isn't started again")
        }
    }

    @Test("control: without anything opened over it, an email closes and every row opens")
    func rowsOpenWithoutALink() async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView() } body: { screen in
            _ = try await Self.twoRows(screen)
            try await Self.everyRowOpens(["Ann Example", "Ben Example", "Ann Example"], screen)
        }
    }

    // MARK: - The finger's part

    /// The inbox with its two rows, upright or beside the email's column.
    private static func withRows(beside: Bool = false, _ body: @MainActor (Screen, MessageHeader) async throws -> Void) async throws {
        try await SignalNotLostTests().shown(sideBySide: beside) { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            if beside { try await putBeside(screen) }
            try await body(screen, try await twoRows(screen))
        }
    }

    /// The list beside the email's column, as on a large iPhone in landscape.
    static func putBeside(_ screen: Screen) async throws {
        try await screen.wait { split(in: screen.window) != nil }
        let split = try #require(split(in: screen.window), "control: the split view")
        split.preferredSplitBehavior = .tile
        split.preferredDisplayMode = .oneBesideSecondary
        try await ThreadChatTests.settle()
    }

    private static func isRead(_ id: String, _ screen: Screen) async throws -> Bool {
        try await screen.pool.read { db in try MessageHeader.fetchOne(db, key: id)?.isRead == true }
    }

    static func showsAccountPage(_ screen: Screen) -> Bool {
        stacks(screen.window.rootViewController!).contains { $0.viewIfLoaded?.window != nil && $0.topViewController?.navigationItem.title == "TabMail Account" }
    }

    /// Ann's chat asks for a reply card, as its assistant does.
    static func askForACard(_ screen: Screen, on kind: ComposeOrigin.Screen = .chat) async throws -> Task<Void, Never> {
        let id = screen.email.id
        let stored = try await screen.pool.read { db in try MessageHeader.fetchOne(db, key: id) }
        let email = try #require(stored)
        return Task { @MainActor in
            _ = await AgentToolRouter.shared.enqueueComposeAndAwaitOutcome { onOutcome, state in
                AgentToolRouter.ComposeRequest(
                    mode: .reply, replyTo: email, to: ["sender@example.com"], cc: [], bcc: [], subject: nil, body: "Noon works.",
                    origin: ComposeOrigin(sessionKey: ChatThreadKey.key(for: email), screen: kind),
                    onOutcome: onOutcome, outcomeState: state)
            }
        }
    }

    /// Ann's email opened by its row, and `opened` over it.
    private static func withLinkOpen(_ opened: Opened, _ body: @MainActor (Screen, MessageHeader, Opened) async throws -> Void) async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            let other = try await twoRows(screen)
            try await openRow("Ann Example", screen)
            try #require(openEmail(screen)?.contains("Ann") == true, "control: a row opens its email: \(screen.labels)")
            try await open(opened, other, screen)
            try await body(screen, other, opened)
        }
    }

    private static func open(_ opened: Opened, _ other: MessageHeader, _ screen: Screen) async throws {
        switch opened {
        case .linkedEmail:
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { openEmail(screen)?.contains("Ben") == true }
            try #require(openEmail(screen)?.contains("Ben") == true, "control: the linked email is open: \(screen.labels)")
        case .accountPage:
            NotificationCenter.default.post(name: .navigateToAccount, object: nil)
            try await screen.wait { openEmail(screen) == nil && showsAccountPage(screen) }
            try #require(openEmail(screen) == nil && showsAccountPage(screen), "control: the account page is open: \(screen.labels)")
        }
        try await ThreadChatTests.settle()
    }

    private static func backToTheInbox(_ screen: Screen) async throws {
        if openEmail(screen) != nil { try await back(screen) }
        #expect(openEmail(screen) == nil && screen.shows("Ben Example"), "control: the inbox: \(screen.labels)")
    }

    static func everyRowOpens(_ names: [String], _ screen: Screen) async throws {
        for name in names {
            try await openRow(name, screen)
            #expect(openEmail(screen)?.contains(name.prefix(3)) == true, "\(name)'s row opens it: \(screen.labels)")
            if openEmail(screen) != nil { try await back(screen) }
        }
    }

    /// The page on top: the last page of the navigation stack that shows the open email.
    static func page(_ screen: Screen) -> UIView { topPage(screen).view }

    static func topPage(_ screen: Screen) -> UIViewController {
        let root = screen.window.rootViewController!
        return stacks(root).last { $0.viewIfLoaded?.window != nil }?.topViewController ?? root
    }

    private static func fieldWords(_ view: UIView) -> String {
        if let text = view as? UITextView, text.isEditable { return text.text }
        if let text = view as? UITextField { return text.text ?? "" }
        return view.subviews.map(fieldWords).joined()
    }

    private static func stacks(_ controller: UIViewController) -> [UINavigationController] {
        ((controller as? UINavigationController).map { [$0] } ?? []) + controller.children.flatMap(stacks)
    }

    /// The inbox with a second email in it.
    static func twoRows(_ screen: Screen) async throws -> MessageHeader {
        var other = ThreadChatTests.header("902", from: "Ben Example", rfc: "linked-2@example.com", thread: "other-thread", minutesAgo: 3)
        other.headerComplete = true
        other.bodyComplete = true
        try await screen.wait { screen.showsRow }
        try ThreadChatTests.insert(other, pool: screen.pool)
        // Proven addresses, as after a sync: only then is a read mark or an archive stored.
        try await screen.pool.write { db in
            try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 7")
            try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = 7")
        }
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        try await screen.wait { screen.shows("Ben Example") }
        try #require(screen.showsRow && screen.shows("Ben Example"), "control: both rows: \(screen.labels)")
        return other
    }

    private static func split(in view: UIView) -> UISplitViewController? {
        (view.next as? UISplitViewController) ?? view.subviews.lazy.compactMap { split(in: $0) }.first
    }

    /// Whom the open email's header names; nil while no email is on top.
    static func openEmail(_ screen: Screen) -> String? {
        HostedAccessibility.elements(under: screen.view)
            .first { HostedAccessibility.identifier(of: $0) == ChatHeaderView.namesId }
            .map { ($0.accessibilityLabel ?? "") + ($0.accessibilityValue ?? "") }
    }

    /// `shown`: when the email counts as open; without it, when the chat view's header names `name`.
    static func openRow(_ name: String, _ screen: Screen, shown: (() -> Bool)? = nil) async throws {
        func lists(_ view: UIView) -> [UICollectionView] { ((view as? UICollectionView).map { [$0] } ?? []) + view.subviews.flatMap(lists) }
        let found = lists(screen.view).lazy.compactMap { list in
            list.visibleCells.first { ThreadChatTests.shows(name, in: $0) }.flatMap { list.indexPath(for: $0) }.map { (list, $0) }
        }.first
        let (list, index) = try #require(found, "control: \(name)'s row is there: \(screen.labels)")
        list.selectItem(at: index, animated: false, scrollPosition: [])
        list.delegate?.collectionView?(list, didSelectItemAt: index)
        list.delegate?.collectionView?(list, performPrimaryActionForItemAt: index)
        for _ in 0..<40 where !(shown?() ?? (openEmail(screen)?.contains(name.prefix(3)) == true)) { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(700))
    }

    static func back(_ screen: Screen) async throws {
        let root = try #require(screen.window.rootViewController)
        let shown = stacks(root).filter { $0.viewIfLoaded?.window != nil && $0.viewControllers.count > 1 }
        let top = try #require(shown.last, "control: a page to go back from: \(screen.labels)")
        top.popViewController(animated: true)
        try await Task.sleep(for: .milliseconds(1200))
    }
}
