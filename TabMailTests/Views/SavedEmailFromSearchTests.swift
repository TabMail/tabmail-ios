/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A saved email tapped in Search opens in compose as a page of Search, and stays until the person closes it (#2491). The app's own
/// navigation, mounted.
@Suite("A saved email opened from Search stays open in compose", .serialized, .processGlobalState)
@MainActor
struct SavedEmailFromSearchTests {

    private typealias Front = NamedEmailInFrontTests
    private typealias Screen = SignalNotLostTests.Screen

    /// What opens in compose: a new email with Chat View off, and a forward (as a reply) also with it on. With it on a new email opens as a chat.
    enum Saved {
        case newEmailWithoutChatView, forward, newEmailsChat
        static let inCompose: [Saved] = [.newEmailWithoutChatView, .forward]
    }
    enum Leaving: CaseIterable { case unchanged, save, discard, cancel, send }

    @Test("A saved email tapped in Search stays open, under compose's own bar alone", arguments: Saved.inCompose)
    func staysOpen(_ saved: Saved) async throws {
        try await Self.opened(saved) { screen, search, _ in
            let stays = try await screen.keeps { Self.isOpen(in: search) }
            #expect(stays, "compose stays: \(Front.labelsOnTop(screen))")
            let bar = try #require(Self.navigation(search), "control: Search has its navigation")
            #expect(bar.viewControllers.count == 2 && bar.isNavigationBarHidden, "one page over the results, without Search's bar")
        }
    }

    @Test("Close on it asks as in any compose; Close and Send lead back to Search's results", arguments: Saved.inCompose, Leaving.allCases)
    func closes(_ saved: Saved, leaving: Leaving) async throws {
        try await Self.opened(saved) { screen, search, draft in
            let words = "Kept earlier, and more."
            if leaving != .unchanged {
                let body = try #require(Self.body(in: search.view), "the body is there: \(Front.labelsOnTop(screen))")
                body.text = words
                body.delegate?.textViewDidChange?(body)
                try await ThreadChatTests.settle()
            }
            defer { if leaving == .send { PendingSendService.shared.dismiss() } }
            let button = leaving == .send ? "Send" : "Close"
            #expect(HostedAccessibility.activate(labelled: button, in: search.view), "\(button) takes a tap: \(Front.labelsOnTop(screen))")
            if leaving != .unchanged && leaving != .send {
                try await screen.wait { Front.top(screen) is UIAlertController }
                let question = try #require(Front.top(screen) as? UIAlertController, "Close asks: \(Front.labelsOnTop(screen))")
                #expect(question.title == "Save Draft?")
                try SameAccountSignInTests.press(leaving == .save ? "Save" : leaving == .discard ? "Discard" : "Cancel", on: question)
                try await screen.wait { question.presentingViewController == nil }
            }
            if leaving == .cancel {
                let stays = try await screen.keeps { Self.body(in: search.view)?.text == words }
                #expect(stays, "Cancel: still being written: \(Front.labelsOnTop(screen))")
                return
            }
            try await screen.wait { Self.navigation(search)?.viewControllers.count == 1 && !AgentToolRouter.shared.isComposeUp }
            try await ThreadChatTests.settle()
            #expect(Front.top(screen) === search && !Self.isOpen(in: search), "Search is in front: \(Front.labelsOnTop(screen))")
            #expect(Self.navigation(search)?.viewControllers.count == 1, "the page is gone")
            if leaving != .discard { #expect(Self.row(in: search) != nil, "its results are still there: \(Front.labelsOnTop(screen))") }
            let sent = try await screen.pool.read { try OutboxMessage.fetchCount($0) }
            #expect(sent == (leaving == .send ? 1 : 0), "sent once by Send, else not at all")
            let kept = try await screen.pool.read { try Draft.fetchOne($0, key: draft.id)?.body }
            switch leaving {
            case .unchanged, .cancel: #expect(kept == "Kept earlier.")
            // Its row stays until the email has gone out.
            case .save, .send: #expect(kept?.contains(words) == true, "saved: \(kept ?? "nothing")")
            // It never reached the server: Discard deletes it, as in any compose.
            case .discard: #expect(kept == nil, "deleted: \(kept ?? "nothing")")
            }
        }
    }

    @Test("Opened from a link in an answer it is a cover, which still brings its own navigation", arguments: Saved.inCompose)
    func aCoverBringsItsOwn(_ saved: Saved) async throws {
        try await Self.opened(saved, byALink: true) { screen, cover, _ in
            let stays = try await screen.keeps { Self.isOpen(in: cover) }
            #expect(stays, "compose stays: \(Front.labelsOnTop(screen))")
            let own = try #require(Self.navigation(cover), "a cover has its own navigation")
            #expect(own.viewControllers.count == 1 && own.isNavigationBarHidden, "compose is the whole of it")
            #expect(HostedAccessibility.activate(labelled: "Close", in: cover.view), "Close takes a tap: \(Front.labelsOnTop(screen))")
            try await screen.wait { Front.top(screen) !== cover }
            #expect(Front.top(screen) !== cover && screen.showsRow, "the inbox again: \(screen.labels)")
        }
    }

    @Test("While the saved email is read, the spinner's own bar with Close is the only one; then compose has its own alone, a new email's chat Search's",
          arguments: [Saved.forward, .newEmailsChat], [false, true])
    func oneBarWhileOpening(_ saved: Saved, closed: Bool) async throws {
        let gate = Gate()
        try await Self.opened(saved, opening: { await gate.passed($0) }, shows: { ThreadChatTests.shows("Opening draft", in: $0.view) }) { screen, search, _ in
            defer { gate.open() }
            let bar = try #require(Self.navigation(search), "control: Search has its navigation")
            let alone = try await screen.keeps { bar.viewControllers.count == 2 && bar.isNavigationBarHidden }
            #expect(alone, "one bar: \(Front.labelsOnTop(screen))")
            guard closed else {
                gate.open()
                try await screen.wait { Self.isOpen(in: search) }
                let stays = try await screen.keeps { Self.isOpen(in: search) && bar.viewControllers.count == 2 }
                #expect(stays, "the email is open: \(Front.labelsOnTop(screen))")
                #expect(bar.isNavigationBarHidden == (saved != .newEmailsChat), "one bar: \(Front.labelsOnTop(screen))")
                return
            }
            #expect(HostedAccessibility.activate(labelled: "Close", in: search.view), "Close takes a tap: \(Front.labelsOnTop(screen))")
            try await screen.wait { bar.viewControllers.count == 1 }
            try await ThreadChatTests.settle()
            #expect(bar.viewControllers.count == 1 && !bar.isNavigationBarHidden && Self.row(in: search) != nil, "Search again: \(Front.labelsOnTop(screen))")
        }
    }

    // MARK: - The finger's part

    /// Holds the read of a draft until the test lets it go on.
    @MainActor private final class Gate {
        private var isOpen = false
        func open() { isOpen = true }
        func passed(_ authority: LocallyAuthoredDraftOpenAuthority) async -> LocallyAuthoredDraftOpenAuthority? {
            while !isOpen { try? await Task.sleep(for: .milliseconds(50)) }
            return authority
        }
    }

    private struct App: View {
        let opening: @MainActor @Sendable () async throws -> LocallyAuthoredDraftOpenAuthority?
        var body: some View {
            MailNavigationView().environment(StoreKitManager()).environment(\.scenePhase, .active).environment(\.draftOpenResolverForTesting, opening)
        }
    }

    /// A draft saved on this phone, found in Search and tapped there.
    private static func opened(
        _ saved: Saved, byALink: Bool = false, opening: @escaping @MainActor @Sendable (LocallyAuthoredDraftOpenAuthority) async -> LocallyAuthoredDraftOpenAuthority? = { $0 },
        shows: @escaping @MainActor (UIViewController) -> Bool = isOpen, _ body: @escaping @MainActor (Screen, UIViewController, Draft) async throws -> Void) async throws {
        let used = UsedAppForTesting()
        let chatView = ChatSummaryQueueTests.SavedChatViewState()
        AgentToolRouter.shared.resetComposeQueueForTesting()
        defer {
            AgentToolRouter.shared.resetComposeQueueForTesting()
            chatView.restore()
            used.restore()
        }
        let account = ThreadChatTests.accountA
        let draft = draft(saved, account: account)
        let authority = LocallyAuthoredDraftOpenAuthority(
            draftId: draft.id, accountId: account, instanceEpoch: "saved-from-search", serverPushStatus: nil, runtimeKind: .imap,
            address: .placeholder(messageId: PendingOperation.draftPlaceholderMessageId(draftId: draft.id, instanceEpoch: "saved-from-search")))
        // Without its account's provider a saved draft closes again at once.
        let provider = IMAPProvider(
            host: "127.0.0.1", port: 1, username: "nobody", password: "unused", smtpHost: "127.0.0.1", smtpPort: 1, useTLS: false)
        await AccountManager.shared.registerProviderForTesting(accountId: account, provider: provider)
        let shown = await Task { @MainActor in
            try await SignalNotLostTests().shown { _ in App(opening: { await opening(authority) }) } body: { screen in
                // Here: the app's own start in a test turns it on.
                if saved == .newEmailWithoutChatView { chatView.setChatView(on: false) }
                try FolderEpochTestFixture.insertFolder(accountId: account, path: "Drafts", role: .drafts, pool: screen.pool)
                let row = header(of: draft)
                try await screen.pool.write { db in
                    try draft.insert(db)
                    try row.insert(db)
                }
                try await screen.wait { screen.showsRow }
                let search = byALink ? try await linked(to: row, screen) : try await tapped(screen)
                try await screen.wait { shows(search) }
                try #require(shows(search), "the page shows what is looked for: \(Front.labelsOnTop(screen))")
                try await ThreadChatTests.settle()
                try await body(screen, search, draft)
            }
        }.result
        await AccountManager.shared.unregisterProviderForTesting(accountId: account)
        try shown.get()
    }

    private static func draft(_ saved: Saved, account: String) -> Draft {
        let now = Date().timeIntervalSince1970
        let none = Draft.encodeStringArray([])
        var made = Draft(
            id: saved == .forward ? "saved-from-search-\(UUID().uuidString)" : Draft.newEmailKey(), accountId: account,
            toJSON: Draft.encodeStringArray(["john@example.com"]), ccJSON: none, bccJSON: none, subject: "Plans",
            body: "Kept earlier.", replyToId: nil, isForward: saved == .forward, editHistoryJSON: nil, createdAt: now, updatedAt: now,
            serverDraftId: nil, serverPushStatus: nil, rfc822MessageId: nil, attachmentsDirName: nil)
        made.instanceEpoch = "saved-from-search"
        return made
    }

    private static func header(of draft: Draft) -> MessageHeader {
        var made = MessageHeader(
            messageId: "78", subject: draft.subject, from: "Me", fromAddress: "me@example.com", to: "john@example.com",
            date: Date(), snippet: "", folderId: MessageIdentity.folderId(accountId: draft.accountId, folderPath: "Drafts"),
            accountId: draft.accountId, folderPath: "Drafts", isInInbox: false)
        made.headerComplete = true
        made.bodyComplete = true
        return made
    }

    /// Opens Search, looks for the draft in all folders and taps its row.
    private static func tapped(_ screen: Screen) async throws -> UIViewController {
        #expect(HostedAccessibility.activate(labelled: "Search", in: screen.view), "control: Search takes a tap: \(screen.labels)")
        let app = Front.top(screen)
        try await screen.wait { Front.top(screen) !== app }
        try await ThreadChatTests.settle()
        let search = Front.top(screen)
        try #require(search !== app, "control: Search is up")
        let all = try #require(button(in: search) { $0.hasSuffix("All") }, "control: All is there: \(Front.labelsOnTop(screen))")
        #expect(all.accessibilityActivate(), "control: All takes a tap")
        #expect(ThreadChatTests.type("Plans", in: search.view), "control: Search takes words")
        try await screen.wait { row(in: search) != nil }
        let found = try #require(row(in: search), "control: Search finds the draft: \(Front.labelsOnTop(screen))")
        #expect(found.accessibilityActivate(), "control: the result takes a tap")
        return search
    }

    /// As a tap on "Open Email" in the assistant's answer over the inbox.
    private static func linked(to row: MessageHeader, _ screen: Screen) async throws -> UIViewController {
        let app = Front.top(screen)
        NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": row.id])
        try await screen.wait { Front.top(screen) !== app }
        try #require(Front.top(screen) !== app, "control: the link opens something: \(screen.labels)")
        return Front.top(screen)
    }

    private static func row(in search: UIViewController) -> NSObject? { button(in: search) { $0.contains("Plans") } }

    private static func button(in search: UIViewController, _ has: (String) -> Bool) -> NSObject? {
        HostedAccessibility.elements(under: search.view).first { $0.accessibilityLabel.map(has) == true && $0.accessibilityTraits.contains(.button) }
    }

    private static func isOpen(in search: UIViewController) -> Bool { body(in: search.view)?.text.contains("Kept earlier") == true }

    private static func body(in view: UIView) -> UITextView? {
        if let text = view as? UITextView, text.isEditable { return text }
        return view.subviews.lazy.compactMap { body(in: $0) }.first
    }

    /// Search's own navigation.
    private static func navigation(_ controller: UIViewController) -> UINavigationController? {
        (controller as? UINavigationController) ?? controller.children.lazy.compactMap { navigation($0) }.first
    }
}
