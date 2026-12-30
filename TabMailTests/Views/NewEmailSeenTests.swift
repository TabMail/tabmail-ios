/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SafariServices
import SwiftUI
import Testing
import TipKit
import UIKit
@testable import TabMail

/// A new email of an open conversation is marked read once the conversation is on screen, with nothing over it and
/// the app in front, and not before (ios#2410). The app's own navigation, mounted; the email is stored and announced
/// as a merge of new mail does it.
@Suite("A new email of an open conversation is read only once the conversation is on screen", .serialized, .processGlobalState)
@MainActor
struct NewEmailSeenTests {

    typealias Screen = SignalNotLostTests.Screen
    private typealias Mail = LinkedEmailBackTests

    /// What hides the open conversation.
    enum Hidden: CaseIterable {
        case appInBackground, appInactive
        case assistantPanel, replyBeingWritten, newEmailBeingWritten, emailsCard
        case shareSheet, filePreview, alert, signInPage
        case linkedEmail, accountPage
    }

    @Test("A new email arriving while the conversation is hidden stays unread, and is read once it is back", arguments: Hidden.allCases)
    func hidden(by hidden: Hidden) async throws {
        try await Self.withOpenConversation { screen, app, other in
            #expect(Self.unreadLines(screen) == 0, "control: no Unread line yet")
            try await Self.hide(hidden, screen, app, other)
            #expect(!Self.isWatched(screen), "no email waits: nothing watches")
            let new = try await Self.arrives("904", screen)
            let early = try await Self.isRead(new.id, within: 25, screen)
            #expect(!early, "nobody has seen it: \(screen.labels)")
            // While a file's preview is up the conversation reads nothing, so there no email waits yet.
            if Self.isPresented(hidden), hidden != .filePreview {
                #expect(Self.isWatched(screen), "control: the watch is found while an email waits")
            }
            try await Self.show(hidden, screen, app)
            let seen = try await Self.isRead(new.id, within: 80, screen)
            #expect(seen, "the conversation is back: \(screen.labels)")
            try await screen.wait { Self.unreadLines(screen) == 1 }
            #expect(Self.unreadLines(screen) == 1, "the Unread line stands before it: \(HostedAccessibility.labels(in: Mail.page(screen)))")
        }
    }

    @Test("A new email arriving while the conversation is on screen is read at once")
    func onScreen() async throws {
        try await Self.withOpenConversation { screen, _, _ in
            let new = try await Self.arrives("904", screen)
            let seen = try await Self.isRead(new.id, within: 50, screen)
            #expect(seen, "it came in front of the user: \(screen.labels)")
        }
    }

    private struct SomeTip: Tip { var title: Text { Text("Some tip") } }

    @Test("A tip leaves the conversation in sight: a new email is read at once")
    func underATip() async throws {
        try await Self.withOpenConversation { screen, _, _ in
            let page = Mail.topPage(screen)
            let tip = TipUIPopoverViewController(SomeTip(), sourceItem: page.view)
            page.present(tip, animated: false)
            try await screen.wait { Self.top(screen) === tip }
            try #require(Self.top(screen) === tip, "control: the tip is up")
            let new = try await Self.arrives("904", screen)
            let seen = try await Self.isRead(new.id, within: 50, screen)
            #expect(seen, "it came in front of the user")
            #expect(Self.top(screen) === tip, "the tip stays")
        }
    }

    @Test("The calendar's import page stays up unseen: a new email is read at once, the page isn't closed for it, and what is over the page counts")
    func underTheImportPage() async throws {
        let port = ICSCalendarImporter.port
        ICSCalendarImporter.port = .any
        defer {
            ICSCalendarImporter.dismiss()
            ICSCalendarImporter.port = port
        }
        try await Self.withOpenConversation { screen, _, _ in
            ICSCalendarImporter.presentCalendarImport(icsText: "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nEND:VCALENDAR\r\n")
            try await screen.wait { Self.top(screen) is SFSafariViewController }
            let page = try #require(Self.top(screen) as? SFSafariViewController, "control: the import page is up")
            try await Task.sleep(for: .seconds(1))
            let first = try await Self.arrives("904", screen)
            let read = try await Self.isRead(first.id, within: 50, screen)
            #expect(read, "it came in front of the user")
            #expect(Self.top(screen) === page && !page.isBeingDismissed, "the page is still up")

            page.present(UIAlertController(title: "Title", message: nil, preferredStyle: .alert), animated: false)
            try await screen.wait { Self.top(screen) is UIAlertController }
            try #require(Self.top(screen) is UIAlertController, "control: an alert is over the page")
            let second = try await Self.arrives("905", screen)
            let early = try await Self.isRead(second.id, within: 25, screen)
            #expect(!early, "nobody has seen it")
            page.dismiss(animated: false)
            let seen = try await Self.isRead(second.id, within: 80, screen)
            #expect(seen, "the alert has gone")
            #expect(Self.top(screen) === page && !page.isBeingDismissed, "the page is still up")
        }
    }

    @Test("While the conversation is hidden, a new email is shown in it as always, with its summary")
    func shownWhileItWaits() async throws {
        try await Self.withOpenConversation { screen, app, _ in
            app.phase = .background
            try await ThreadChatTests.settle()
            let new = try await Self.arrives("904", words: "Dinner instead?", screen)
            try await screen.wait { screen.shows("Dinner instead?") }
            #expect(screen.shows("Dinner instead?"), "its bubble is there: \(screen.labels)")
            let early = try await Self.isRead(new.id, within: 10, screen)
            #expect(!early, "still unread")
        }
    }

    @Test("Two new emails wait: both are read as the conversation is back, under one Unread line")
    func twoWait() async throws {
        try await Self.withOpenConversation { screen, app, _ in
            app.phase = .background
            try await ThreadChatTests.settle()
            let first = try await Self.arrives("904", screen)
            let second = try await Self.arrives("905", screen)
            app.phase = .active
            for email in [first, second] {
                let seen = try await Self.isRead(email.id, within: 80, screen)
                #expect(seen, "\(email.messageId) is read")
            }
            try await screen.wait { Self.unreadLines(screen) == 1 }
            #expect(Self.unreadLines(screen) == 1, "one line: \(HostedAccessibility.labels(in: Mail.page(screen)))")
        }
    }

    @Test("Read on another device meanwhile, a waiting email stays read and gets no Unread line")
    func readElsewhereMeanwhile() async throws {
        try await Self.withOpenConversation { screen, app, _ in
            app.phase = .background
            try await ThreadChatTests.settle()
            let new = try await Self.arrives("904", words: "Dinner instead?", screen)
            try await screen.wait { screen.shows("Dinner instead?") }
            try await screen.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET isRead = 1 WHERE id = ?", arguments: [new.id])
            }
            Self.announce()
            try await ThreadChatTests.settle()
            app.phase = .active
            try await Task.sleep(for: .seconds(1))
            let read = try await Self.isRead(new.id, within: 1, screen)
            #expect(read, "it stays read")
            #expect(Self.unreadLines(screen) == 0, "nothing unread was there: \(HostedAccessibility.labels(in: Mail.page(screen)))")
        }
    }

    @Test("Set to Unread by the user while it waits, an email stays unread")
    func setToUnreadMeanwhile() async throws {
        try await Self.withOpenConversation { screen, app, _ in
            app.phase = .background
            try await ThreadChatTests.settle()
            let new = try await Self.arrives("904", words: "Dinner instead?", screen)
            try await screen.wait { screen.shows("Dinner instead?") }
            try #require(screen.shows("Dinner instead?"), "control: the conversation has it")
            UserUnread.note(new.id)
            defer { UserUnread.forget(new.id) }
            app.phase = .active
            let read = try await Self.isRead(new.id, within: 25, screen)
            #expect(!read, "the user's word stands")
        }
    }

    @Test("Closed before it is seen again, the conversation leaves the new email unread")
    func closedWhileItWaits() async throws {
        try await Self.withOpenConversation { screen, app, _ in
            app.phase = .background
            try await ThreadChatTests.settle()
            let new = try await Self.arrives("904", words: "Dinner instead?", screen)
            try await screen.wait { screen.shows("Dinner instead?") }
            try #require(screen.shows("Dinner instead?"), "control: the conversation has it")
            try await ThreadChatTests.settle()
            try await Mail.back(screen)
            app.phase = .active
            let read = try await Self.isRead(new.id, within: 25, screen)
            #expect(!read, "nobody has seen it")
        }
    }

    @Test("A conversation opened by a notification while the app is only just becoming active marks its emails read, as always")
    func openedWhileBecomingActive() async throws {
        let app = Phase(.inactive)
        try await SignalNotLostTests().shown { _ in App(app: app) } body: { screen in
            _ = try await Mail.twoRows(screen)
            // The same email in the user's other mailbox: there at the opening too.
            let copy = try await Self.arrives("951", account: ThreadChatTests.accountB, rfc: "signal-1@example.com", screen)
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await screen.wait { screen.openChats == 1 }
            try #require(screen.openChats == 1, "control: the notification opened it: \(screen.labels)")
            let read = try await Self.isRead(screen.email.id, within: 50, screen)
            #expect(read, "opening it is seeing it: \(screen.labels)")
            let copyRead = try await Self.isRead(copy.id, within: 50, screen)
            #expect(copyRead, "its other copy too")
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    @Test("The other copy of an email, arriving while the app is in the background, stays unread until the conversation is back")
    func aCopyInAnotherAccount() async throws {
        try await Self.withOpenConversation { screen, app, _ in
            app.phase = .background
            try await ThreadChatTests.settle()
            // The open email again, delivered to the user's other address.
            let copy = try await Self.arrives("951", account: ThreadChatTests.accountB, rfc: "signal-1@example.com", screen)
            let early = try await Self.isRead(copy.id, within: 25, screen)
            #expect(!early, "nobody has seen it")
            app.phase = .active
            let seen = try await Self.isRead(copy.id, within: 80, screen)
            #expect(seen, "the conversation is back")
        }
    }

    /// The app's other places a conversation opens in, each reached as the user reaches it.
    enum Place: CaseIterable { case search, reminders }

    @Test("In a conversation opened from Search or from Reminders a new email is read at once too, and stays unread while the app is in the background",
          arguments: Place.allCases)
    func openedElsewhere(in place: Place) async throws {
        defer { ReminderBuilder.invalidateCache() }
        try await Self.withOpenConversation(open: { try await Self.open(in: place, $0) }) { screen, app, _ in
            let first = try await Self.arrives("904", screen)
            let read = try await Self.isRead(first.id, within: 50, screen)
            #expect(read, "it came in front of the user")
            app.phase = .background
            try await ThreadChatTests.settle()
            let second = try await Self.arrives("905", screen)
            let early = try await Self.isRead(second.id, within: 25, screen)
            #expect(!early, "nobody has seen it")
            app.phase = .active
            let seen = try await Self.isRead(second.id, within: 80, screen)
            #expect(seen, "the conversation is back")
        }
    }

    private static func open(in place: Place, _ screen: Screen) async throws {
        switch place {
        case .search: _ = try await AccountLineClosesItsScreenTests.emailInSearch(screen)
        case .reminders:
            let id = screen.email.id
            try await screen.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET reminderContent = 'Bring the salad' WHERE id = ?", arguments: [id])
            }
            try await Mail.back(screen)
            try await ThreadChatTests.settle()
            // The page finds the list built, as after any change in the app.
            ReminderBuilder.invalidateCache()
            _ = await ReminderBuilder.buildReminderList(includeDisabled: true)
            func reminder() -> NSObject? {
                HostedAccessibility.elements(under: Mail.page(screen)).first {
                    $0.accessibilityLabel?.contains("Lunch plans") == true && $0.accessibilityTraits.contains(.button)
                }
            }
            try await Mail.openRow("Reminders", screen, shown: { HostedAccessibility.labels(in: Mail.page(screen)).contains { $0.contains("Bring the salad") } })
            let link = try #require(reminder(), "control: the reminder names its email: \(HostedAccessibility.labels(in: Mail.page(screen)))")
            #expect(link.accessibilityActivate(), "control: its email takes a tap")
            try await screen.wait { Mail.openEmail(screen)?.contains("Ann") == true }
            try #require(Mail.openEmail(screen)?.contains("Ann") == true, "control: the conversation is open: \(screen.labels)")
        }
    }

    @Test("On the mail server a new email stays unread while the app is in the background, and is marked read once when the conversation is back")
    func onTheMailServer() async throws {
        func email(_ uid: Int, _ rfc: String) -> FakeIMAPServer.Message {
            FakeIMAPServer.makeMessage(uid: uid, rfc822Text:
                "From: Ann Example <sender@example.com>\r\nTo: me@example.com\r\nSubject: Lunch plans\r\nMessage-ID: <\(rfc)>\r\n\r\nHello\r\n")
        }
        let before = [email(901, "signal-1@example.com"), email(902, "linked-2@example.com")]
        let server = FakeIMAPServer(mailboxes: ["INBOX": before])
        server.setUidValidity(7, for: "INBOX")
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(host: "127.0.0.1", port: server.port, username: "testuser", password: "testpass",
                                    smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: ThreadChatTests.accountA, provider: provider)
        func cleanUp() async {
            await AccountManager.shared.unregisterProviderForTesting(accountId: ThreadChatTests.accountA)
            try? await provider.disconnect()
        }
        func marks() -> Int { server.recordedCommands().map { $0.uppercased() }.filter { $0.contains("STORE 904") && $0.contains("\\SEEN") }.count }

        do {
            try await Self.withOpenConversation { screen, app, _ in
                app.phase = .background
                try await ThreadChatTests.settle()
                _ = try await Self.arrives("904", screen)
                // Only now, so that no read of the Inbox stores it first.
                server.setMessages(before + [email(904, "signal-904@example.com")], in: "INBOX")
                try await Task.sleep(for: .seconds(3))
                #expect(marks() == 0 && !server.flags(in: "INBOX", uid: 904).contains("\\Seen"), "nobody has seen it")
                app.phase = .active
                try await screen.wait { marks() > 0 }
                #expect(server.flags(in: "INBOX", uid: 904).contains("\\Seen"), "the server has the mark: \(server.recordedCommands().suffix(6))")
                try await ThreadChatTests.settle()
                #expect(marks() == 1, "once")
            }
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    @Test("A file's preview covers the screen from the tap that opens it, and the screen is told when it has gone")
    func aFilePreviewCoversFromItsTap() async throws {
        try await Self.withOpenConversation { screen, _, _ in
            let asked = PresentedOverScreen()
            let anchor = UIHostingController(rootView: PresentedOverScreenAnchor(presentedOver: asked))
            let page = Mail.topPage(screen)
            page.addChild(anchor)
            page.view.addSubview(anchor.view)
            anchor.didMove(toParent: page)
            page.view.layoutIfNeeded()
            defer {
                anchor.willMove(toParent: nil)
                anchor.view.removeFromSuperview()
                anchor.removeFromParent()
            }
            try await ThreadChatTests.settle()
            try #require(asked.isInSight(), "control: nothing is over the screen")

            AttachmentQuickLook.present(url: try Self.file(screen))
            #expect(!asked.isInSight(), "covered at once, before UIKit shows it")
            try await screen.wait { Self.top(screen) != nil }
            try await Task.sleep(for: .seconds(1))
            #expect(!asked.isInSight() && asked.goneCount == 0, "covered while it is up")
            screen.window.rootViewController?.dismiss(animated: true)
            try await screen.wait { asked.goneCount > 0 }
            #expect(asked.goneCount > 0, "told that it has gone")
            // UIKit may still name it at that moment: whoever asks then is told once more.
            try await screen.wait { asked.isInSight() }
            #expect(asked.isInSight(), "in sight again, told \(asked.goneCount) times")
            NextFrameOffer.request()
            try await ThreadChatTests.settle()
            let told = asked.goneCount
            NextFrameOffer.request()
            try await ThreadChatTests.settle()
            #expect(asked.goneCount == told, "not told again without having asked: \(told), \(asked.goneCount)")
        }
    }

    // MARK: - The app and the finger

    @MainActor @Observable final class Phase {
        var phase: ScenePhase
        init(_ phase: ScenePhase = .active) { self.phase = phase }
    }

    private struct App: View {
        let app: Phase
        var body: some View { MailNavigationView().environment(StoreKitManager()).environment(\.scenePhase, app.phase) }
    }

    private static func openFromTheInbox(_ screen: Screen) async throws {
        try await Mail.openRow("Ann Example", screen)
        try #require(Mail.openEmail(screen)?.contains("Ann") == true, "control: the conversation is open: \(screen.labels)")
    }

    private static func withOpenConversation(
        open: @MainActor (Screen) async throws -> Void = openFromTheInbox,
        _ body: @MainActor (Screen, Phase, MessageHeader) async throws -> Void
    ) async throws {
        AgentToolRouter.shared.resetComposeQueueForTesting()
        AttachmentQuickLook.cancelReservedPresentation()
        defer {
            AgentToolRouter.shared.resetComposeQueueForTesting()
            AttachmentQuickLook.cancelReservedPresentation()
        }
        let app = Phase()
        try await SignalNotLostTests().shown { _ in App(app: app) } body: { screen in
            let other = try await Mail.twoRows(screen)
            // Read before, so that an Unread line can only be a new email's.
            let opened = screen.email.id
            try await screen.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET isRead = 1 WHERE id = ?", arguments: [opened])
            }
            announce()
            try await ThreadChatTests.settle()
            try await open(screen)
            // The open has landed: what comes now joins it.
            try await Task.sleep(for: .seconds(1))
            try await body(screen, app, other)
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    private static func top(_ screen: Screen) -> UIViewController? {
        var top = screen.window.rootViewController?.presentedViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    /// Whether something over the conversation is watched for its end (`PresentedOverScreen`).
    private static func isWatched(_ screen: Screen) -> Bool {
        func holds(_ view: UIView) -> Bool {
            String(describing: type(of: view)) == "ClosingProbe" || view.subviews.contains(where: holds)
        }
        return holds(screen.window)
    }

    private static func isPresented(_ hidden: Hidden) -> Bool {
        switch hidden {
        case .replyBeingWritten, .newEmailBeingWritten, .emailsCard, .shareSheet, .filePreview, .alert, .signInPage: true
        case .appInBackground, .appInactive, .assistantPanel, .linkedEmail, .accountPage: false
        }
    }

    /// The conversation's Unread lines, by their exact words: "Mark Unread" and the like hold the word too.
    private static func unreadLines(_ screen: Screen) -> Int {
        HostedAccessibility.labels(in: Mail.page(screen)).filter { $0 == "Unread" }.count
    }

    private static func file(_ screen: Screen) throws -> URL {
        let file = screen.directory.appendingPathComponent("note.txt")
        try Data("A note.".utf8).write(to: file)
        return file
    }

    private static func hide(_ hidden: Hidden, _ screen: Screen, _ app: Phase, _ other: MessageHeader) async throws {
        switch hidden {
        case .appInBackground: app.phase = .background
        case .appInactive: app.phase = .inactive
        case .assistantPanel:
            NotificationCenter.default.post(name: .openMessageWithChat, object: nil, userInfo: ["messageId": screen.email.id])
            try await screen.wait { screen.openPanels == 1 }
            try #require(screen.openPanels == 1, "control: the panel is open: \(screen.labels)")
        case .replyBeingWritten:
            #expect(HostedAccessibility.activate(labelled: "Forward", in: screen.view), "control: Forward takes a tap")
            try await screen.wait { top(screen) != nil }
        case .newEmailBeingWritten:
            NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: ["email": "john@example.com", "name": "John"])
            try await screen.wait { top(screen) != nil }
        case .emailsCard:
            #expect(HostedAccessibility.activate(ChatBubbleView.bubbleId, in: Mail.page(screen)), "control: the bubble takes a tap: \(screen.labels)")
            try await screen.wait { top(screen) != nil }
        // The next four are UIKit's own: no view of the conversation says that they are up, or that they end.
        case .shareSheet:
            let share = UIActivityViewController(activityItems: [try file(screen)], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = screen.window
            Mail.topPage(screen).present(share, animated: true)
            try await screen.wait { top(screen) === share }
        case .filePreview:
            AttachmentQuickLook.present(url: try file(screen))
            try await screen.wait { top(screen) != nil }
        case .alert:
            let alert = UIAlertController(title: "Some question", message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            Mail.topPage(screen).present(alert, animated: true)
            try await screen.wait { top(screen) === alert }
        // The kind of page the calendar's import page is, which alone doesn't count (`underTheImportPage`).
        case .signInPage:
            let page = SFSafariViewController(url: try #require(URL(string: "http://127.0.0.1:9/")))
            Mail.topPage(screen).present(page, animated: true)
            try await screen.wait { top(screen) === page }
        case .linkedEmail:
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": other.id])
            try await screen.wait { Mail.openEmail(screen)?.contains("Ben") == true }
            try #require(Mail.openEmail(screen)?.contains("Ben") == true, "control: the linked email is open: \(screen.labels)")
        case .accountPage:
            NotificationCenter.default.post(name: .navigateToAccount, object: nil)
            try await screen.wait { Mail.showsAccountPage(screen) }
            try #require(Mail.showsAccountPage(screen), "control: the account page is open: \(screen.labels)")
        }
        if isPresented(hidden) {
            try #require(top(screen) != nil, "control: something is over the conversation: \(screen.labels)")
        }
        try await ThreadChatTests.settle()
    }

    private static func show(_ hidden: Hidden, _ screen: Screen, _ app: Phase) async throws {
        switch hidden {
        case .appInBackground, .appInactive: app.phase = .active
        case .assistantPanel: #expect(HostedAccessibility.activate("chatClose", in: Mail.page(screen)), "control: the panel closes: \(screen.labels)")
        case .replyBeingWritten, .newEmailBeingWritten, .emailsCard, .shareSheet, .filePreview, .alert, .signInPage:
            screen.window.rootViewController?.dismiss(animated: true)
            try await screen.wait { top(screen) == nil }
            try #require(top(screen) == nil, "control: nothing is over the conversation")
        case .linkedEmail, .accountPage: try await Mail.back(screen)
        }
    }

    /// A new email of Ann's conversation, stored and announced as a merge of new mail does it.
    private static func arrives(
        _ uid: String, account: String = ThreadChatTests.accountA, rfc: String? = nil, words: String? = nil, _ screen: Screen
    ) async throws -> MessageHeader {
        var made = ThreadChatTests.header(
            uid, account: account, from: "Ann Example", rfc: rfc ?? "signal-\(uid)@example.com",
            inReplyTo: rfc == nil ? "signal-1@example.com" : nil, thread: "signal-thread", minutesAgo: 0)
        made.headerComplete = true
        made.bodyComplete = true
        made.observedUidValidity = 7
        made.summaryBlurb = words
        made.summaryTextMessage = words
        let email = made
        try await screen.pool.write { db in try email.insert(db) }
        announce()
        return email
    }

    private static func announce() {
        NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
    }

    /// Whether the email is stored as read at some moment within `tenths` tenths of a second.
    private static func isRead(_ id: String, within tenths: Int, _ screen: Screen) async throws -> Bool {
        for _ in 0..<tenths {
            if try await screen.pool.read({ db in try MessageHeader.fetchOne(db, key: id)?.isRead == true }) { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}
