import PhotosUI
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The assistant's card over a new email's chat that came up over the app: it is the same card for as long as it is open.
@MainActor
@Suite("The assistant's card over a new email stays as it is while something opens over it", .serialized, .processGlobalState)
struct CardOverNewEmailStaysTests {
    private typealias Screen = SignalNotLostTests.Screen
    enum From: CaseIterable { case inbox, openEmail }
    enum Over: CaseIterable { case dark, photos }

    @Test("It is not made anew, and the assistant isn't told that it was closed", arguments: From.allCases, Over.allCases)
    func staysAsItIs(from: From, over: Over) async throws {
        let used = UsedAppForTesting()
        let router = AgentToolRouter.shared
        router.resetComposeQueueForTesting()
        defer { router.resetComposeQueueForTesting(); used.restore() }
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()).environment(\.scenePhase, .active) } body: { screen in
            _ = try await LinkedEmailBackTests.twoRows(screen)
            if from == .openEmail { try await LinkedEmailBackTests.openRow("Ann Example", screen) }
            let (_, model) = try await newEmail(screen)
            var told: [String] = []
            let card = try await card(over: model, screen) { told.append($0) }

            try await open(over, over: card, screen)
            #expect(told.isEmpty, "the assistant is told nothing: \(told)")
            #expect(front(screen) === card, "the card is in front")
            #expect(HostedAccessibility.activate(labelled: "Close", in: card.view), "control: Close takes a tap")
            try await screen.wait { front(screen) !== card }
            if let question = front(screen) as? UIAlertController { try SameAccountSignInTests.press("Discard", on: question) }
            try await screen.wait { told.count == 1 }
            #expect(told.count == 1, "told once, as it is closed: \(told)")
        }
    }

    /// The same place in the sent email's chat: made anew, the forward is a fresh compose, without the words.
    @Test("Once the new email is the sent email's chat, its Forward stays as it is too", arguments: Over.allCases)
    func forwardStaysAsItIs(over: Over) async throws {
        let used = UsedAppForTesting()
        let router = AgentToolRouter.shared
        let sends = PendingSendService.shared
        func forgetSends() {
            router.resetComposeQueueForTesting()
            sends.dismiss()
            sends.resetUndoOwnersForTesting()
        }
        forgetSends()
        defer { forgetSends(); used.restore() }
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()).environment(\.scenePhase, .active) } body: { screen in
            _ = try await LinkedEmailBackTests.twoRows(screen)
            let (chat, model) = try await newEmail(screen)
            let account = try #require(model.account?.id, "control: the new email has its account")
            let hasSent = try await screen.pool.read { db in try Folder.fetchAll(db).contains { $0.accountId == account && $0.role == .sent } }
            if !hasSent { try FolderEpochTestFixture.insertFolder(accountId: account, path: "Sent", role: .sent, pool: screen.pool) }
            let sent = try await send(try await card(over: model, screen) { _ in }, screen)
            try await screen.wait { front(screen) === chat }

            // The Sent copy makes the new email the sent email's chat.
            var copy = MessageHeader(
                messageId: "card-stays-sent", subject: "Plans", from: "me@example.com", fromAddress: "me@example.com", to: "john@example.com",
                date: Date(), snippet: "Written by the assistant.", folderId: MessageIdentity.folderId(accountId: account, folderPath: "Sent"),
                accountId: account, folderPath: "Sent", isInInbox: false)
            copy.rfc822MessageId = EmailFilter.normalizeMessageId(try #require(sent.sentMessageId, "control: the send names its Message-ID"))
            copy.headerComplete = true
            copy.bodyComplete = true
            let header = copy
            let text = MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: "<p>Written by the assistant.</p>")
            try await screen.pool.write { db in
                try header.insert(db)
                try text.save(db)
            }
            try await screen.wait { HostedAccessibility.identifiers(in: chat.view).contains(ChatThreadView.forwardId) }
            try await ThreadChatTests.settle()
            #expect(HostedAccessibility.activate(ChatThreadView.forwardId, in: chat.view), "control: the sent email's Forward takes a tap")
            try await screen.wait { front(screen) !== chat && written(in: front(screen).view) != nil }
            try await Task.sleep(for: .seconds(1))
            let forward = front(screen)
            let body = try #require(written(in: forward.view), "control: the forward has its text")
            body.insertText("Kept words. ")
            try await ThreadChatTests.settle()
            #expect(body.text.contains("Kept words."), "control: it takes words")

            try await open(over, over: forward, screen)
            #expect(front(screen) === forward, "the forward is in front")
            let now = written(in: forward.view)
            #expect(now === body && now?.text.contains("Kept words.") == true, "with the same text: \(now?.text ?? "none")")
            #expect(HostedAccessibility.activate(labelled: "Close", in: forward.view), "control: Close takes a tap")
            try await screen.wait { front(screen) !== forward }
            if let question = front(screen) as? UIAlertController { try SameAccountSignInTests.press("Discard", on: question) }
            try await screen.wait { front(screen) === chat }
            #expect(front(screen) === chat, "control: the forward closed")
        }
    }

    // MARK: - Steps

    /// A new email from a tapped address, up over the app.
    private func newEmail(_ screen: Screen) async throws -> (UIViewController, ChatNewThreadModel) {
        let app = front(screen)
        NotificationCenter.default.post(name: .contactPillComposeTapped, object: nil, userInfo: ["email": "john@example.com", "name": "John"])
        try await screen.wait { front(screen) !== app && HostedAccessibility.identifiers(in: front(screen).view).contains(ChatNewThreadView.backId) }
        try await ThreadChatTests.settle()
        let chat = front(screen)
        try #require(HostedAccessibility.identifiers(in: chat.view).contains(ChatNewThreadView.backId), "the new email is up, with its Back: \(screen.labels)")
        let models = NSMutableArray()
        NotificationCenter.default.post(name: .chatNewEmailModelForTesting, object: models)
        return (chat, try #require(models.lastObject as? ChatNewThreadModel, "control: the chat's email: \(screen.labels)"))
    }

    /// The assistant's card, asked for by the new email and up over it.
    private func card(over model: ChatNewThreadModel, _ screen: Screen, told: @escaping @MainActor (String) -> Void) async throws -> UIViewController {
        let chat = front(screen)
        AgentToolRouter.shared.enqueueCompose(AgentToolRouter.ComposeRequest(
            mode: .compose, replyTo: nil, to: ["john@example.com"], cc: [], bcc: [], subject: "Plans", body: "Written by the assistant.",
            origin: ComposeOrigin(sessionKey: model.sessionKey, screen: .chat, fromAccountId: model.account?.id),
            onOutcome: { told($0.describeForLLM) }))
        try await screen.wait { front(screen) !== chat && HostedAccessibility.element(labelled: "Close", in: front(screen).view) != nil }
        let card = front(screen)
        try #require(card !== chat, "control: the card is up")
        try await Task.sleep(for: .seconds(1))
        return card
    }

    /// The card's own Send. Its Undo time is moved an hour on, so nothing leaves the phone.
    private func send(_ card: UIViewController, _ screen: Screen) async throws -> OutboxMessage {
        for poll in 0..<100 {
            if let row = try await screen.pool.read({ db in try OutboxMessage.fetchOne(db) }) {
                let hold = Date().addingTimeInterval(3600)
                try await screen.pool.write { db in try db.execute(sql: "UPDATE outboxMessage SET holdUntil = ? WHERE id = ?", arguments: [hold, row.id]) }
                return row
            }
            if poll.isMultiple(of: 20) { _ = HostedAccessibility.activate(ComposeView.sendButtonId, in: card.view) }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try #require(nil as OutboxMessage?, "the card's Send queued the email")
    }

    private func open(_ over: Over, over card: UIViewController, _ screen: Screen) async throws {
        switch over {
        case .dark:
            screen.window.overrideUserInterfaceStyle = .dark
            try await Task.sleep(for: .seconds(1))
            screen.window.overrideUserInterfaceStyle = .light
            try await Task.sleep(for: .seconds(1))
        case .photos:
            card.present(PHPickerViewController(configuration: PHPickerConfiguration()), animated: true)
            try await Task.sleep(for: .seconds(3))
            #expect(card.presentedViewController is PHPickerViewController, "the picker stays")
            card.dismiss(animated: true)
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// Compose's text, its largest text view.
    private func written(in view: UIView) -> UITextView? {
        let own = (view as? UITextView).flatMap { $0.isEditable ? $0 : nil }
        return ([own] + view.subviews.map { written(in: $0) }).compactMap(\.self).max { $0.bounds.height < $1.bounds.height }
    }

    private func front(_ screen: Screen) -> UIViewController {
        var top = screen.window.rootViewController!
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
