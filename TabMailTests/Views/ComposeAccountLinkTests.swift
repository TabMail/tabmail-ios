/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// The orange line's way to TabMail Account from an open compose, in the app's own root view: its inbox, compose, chat,
/// account page, session store and sign-out. Only the stored session is made here: its token has run out and it has no
/// refresh token, which counts as ended without a request.
@Suite("Compose and the way to TabMail Account", .serialized, .processGlobalState)
@MainActor
struct ComposeAccountLinkTests {
    private nonisolated static let words = "The numbers are ready, I only need the last page."
    private static let line = "You've been signed out."

    /// A tap that opened the account page behind compose signed the user out there, which closed compose with its words.
    @Test("The tap asks about the unsaved email as Close does, and Cancel leaves everything as it was")
    func cancelKeepsTheEmail() async throws {
        try await withCompose { root, compose in
            try await Self.tapTheLine(in: compose)
            let question = try await Self.question(over: compose)
            #expect(question.actions.map(\.title) == ["Save", "Discard", "Cancel"])
            try await Self.answer(question, "Cancel", over: compose)
            try await Task.sleep(for: .seconds(1.5))
            #expect(root.presentedViewController === compose, "compose is still open")
            #expect(Self.textViews(compose.view).contains { $0.text == Self.words }, "with its words")
            #expect(!TabMailSessionStore.shared.isSignedOut, "the account page did not open")

            // The Close after it is an ordinary one again.
            #expect(HostedAccessibility.activate(labelled: "Close", in: compose.view))
            try await Self.answer(try await Self.question(over: compose), "Discard", over: compose)
            try await Self.wait { root.presentedViewController !== compose }
            try await Task.sleep(for: .seconds(1.5))
            #expect(root.presentedViewController == nil, "it only closes: \(Self.presented(from: root))")
            #expect(!TabMailSessionStore.shared.isSignedOut, "the account page did not open")
        }
    }

    @Test("TabMail Account opens once the unsaved email is saved or discarded", arguments: [true, false])
    func theAnswerOpensTheAccountPage(saves: Bool) async throws {
        try await withCompose { root, compose in
            try await Self.tapTheLine(in: compose)
            let question = try await Self.question(over: compose)
            #expect(!TabMailSessionStore.shared.isSignedOut, "nothing opens before the answer")
            try await Self.answer(question, saves ? "Save" : "Discard", over: compose)
            try await Self.wait { TabMailSessionStore.shared.isSignedOut }
            #expect(TabMailSessionStore.shared.isSignedOut, "the account page opened and found the ended sign-in: \(Self.presented(from: root))")
            try await Self.wait { root.presentedViewController !== compose }
            #expect(root.presentedViewController !== compose, "compose has closed")
            let drafts = try await Self.drafts()
            #expect(drafts.contains { $0.contains(Self.words) } == saves, "\(drafts)")
        }
    }

    @Test("An email without a word closes unasked, and TabMail Account opens")
    func nothingToAskAbout() async throws {
        try await withCompose(typing: nil) { root, compose in
            try await Self.tapTheLine(in: compose)
            try await Self.wait { TabMailSessionStore.shared.isSignedOut }
            #expect(TabMailSessionStore.shared.isSignedOut, "the account page opened: \(Self.presented(from: root))")
            try await Self.wait { root.presentedViewController !== compose }
            #expect(root.presentedViewController !== compose, "compose has closed")
            let drafts = try await Self.drafts()
            #expect(drafts.isEmpty, "\(drafts)")
        }
    }

    @Test("A saved draft that nobody changed closes unasked and stays as it was, and TabMail Account opens")
    func anUnchangedDraft() async throws {
        try await withCompose(typing: nil, savedDraft: true) { root, compose in
            #expect(Self.textViews(compose.view).contains { $0.text == Self.words }, "control: compose shows the saved draft")
            let before = try await Self.draftRows()
            #expect(before.count == 1, "control: the draft is saved")
            try await Self.tapTheLine(in: compose)
            try await Self.wait { TabMailSessionStore.shared.isSignedOut }
            #expect(TabMailSessionStore.shared.isSignedOut, "the account page opened: \(Self.presented(from: root))")
            try await Self.wait { root.presentedViewController !== compose }
            #expect(root.presentedViewController !== compose, "compose has closed")
            let after = try await Self.draftRows()
            #expect(after == before)
        }
    }

    // MARK: - The app around it

    /// Runs `body` with the app's root view showing the inbox and compose open over it, `typed` as its text, or with a
    /// draft that was saved before.
    private func withCompose(typing typed: String? = Self.words, savedDraft: Bool = false,
                             _ body: @MainActor (UIViewController, UIViewController) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can press the hosted screens")
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let used = UsedAppForTesting()
        ChatPillState.shared.removeAllSessions()
        defer {
            used.restore()
            saved.restore()
            ChatPillState.shared.removeAllSessions()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: false)
        let account = try FolderEpochTestFixture.makeAccount(id: "account-link", provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "Drafts", role: .drafts, pool: pool)
        let working = ActiveAgentTracker.composeSessionKey(draftId: "account-link-draft", epoch: "E1")
        defer { ActiveAgentTracker.shared.clearWorking(working) }
        if savedDraft {
            let accountId = account.id
            try await pool.write { db in
                let saved = Date().addingTimeInterval(-60).timeIntervalSince1970
                var draft = Draft(
                    id: "account-link-draft", accountId: accountId, toJSON: Draft.encodeStringArray(["alice@example.com"]),
                    ccJSON: "[]", bccJSON: "[]", subject: "Numbers", body: Self.words, replyToId: nil, isForward: false,
                    editHistoryJSON: nil, createdAt: saved, updatedAt: saved, serverDraftId: nil, serverPushStatus: nil,
                    rfc822MessageId: nil, attachmentsDirName: nil)
                draft.instanceEpoch = "E1"
                try draft.insert(db)
            }
            // The Compose button then opens this draft instead of a new email.
            ActiveAgentTracker.shared.setWorking(working)
        }

        let lastEnd = LastEnd()
        let observer = NotificationCenter.default.addObserver(forName: .tabMailSessionEnded, object: nil, queue: nil) { _ in
            lastEnd.time.withLock { $0 = Date() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await SignedInUserForTesting.withNobody {
            try Self.storeARunOutSignIn()
            let store = NavigationStore()
            store.loadInitialData()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: RootView().environment(store).environment(StoreKitManager()))
            window.makeKeyAndVisible()
            defer {
                window.rootViewController?.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }
            try await HostedAccessibility.withAutomation {
                let root = try #require(window.rootViewController)
                try await Self.wait { HostedAccessibility.activate(labelled: "Compose", in: root.view) }
                try await Self.wait { root.presentedViewController != nil }
                let compose = try #require(root.presentedViewController, "control: compose opens: \(HostedAccessibility.labels(in: root.view))")
                ActiveAgentTracker.shared.clearWorking(working)
                try await Self.wait { Self.textViews(compose.view).contains { $0.isEditable } }
                let text = try #require(Self.textViews(compose.view).last { $0.isEditable }, "control: compose has its text")
                // Compose has loaded by then: words typed before that count as what it opened with.
                try await Task.sleep(for: .seconds(1))
                if let typed {
                    text.text = typed
                    text.delegate?.textViewDidChange?(text)
                }
                try await Task.sleep(for: .milliseconds(500))
                try await body(root, compose)
                try await Self.accountPageHasAsked(lastEnd)
            }
        }
    }

    /// The app counts as signed in until its first request to the backend.
    static func storeARunOutSignIn() throws {
        _ = try TabMailSessionStore.shared.installNewSession(JSONSerialization.data(withJSONObject: [
            "access_token": "run-out", "refresh_token": "", "expires_at": Int(Date().timeIntervalSince1970) - 3600,
            "user": ["id": "user-a", "email": "session@example.com"],
        ] as [String: Any]))
        try #require(TabMailAuthService.hasSession(), "control: the app counts as signed in")
    }

    /// When the app last found the sign-in ended.
    final class LastEnd: Sendable {
        let time = Mutex<Date?>(nil)
    }

    /// The account page asks more than once whether the sign-in has ended. An answer that comes after the case would sign
    /// the next one out, as its sign-in has ended too.
    static func accountPageHasAsked(_ lastEnd: LastEnd) async throws {
        try await wait { lastEnd.time.withLock { $0 }.map { Date().timeIntervalSince($0) > 2 } ?? true }
    }

    /// Asks the AI in compose, which has no sign-in any more, and taps the line that says so.
    private static func tapTheLine(in compose: UIViewController) async throws {
        try await askTheAI(in: compose)
        try await wait { shows(line, in: compose.view) }
        let link = try #require(HostedAccessibility.elements(under: compose.view).first {
            $0.accessibilityLabel?.contains(line) == true && $0.accessibilityTraits.contains(.button)
        }, "control: the line is there: \(HostedAccessibility.labels(in: compose.view))")
        #expect(link.accessibilityActivate())
    }

    /// Close's own question about unsaved changes.
    private static func question(over compose: UIViewController) async throws -> UIAlertController {
        func shown() -> UIAlertController? {
            var next = compose.presentedViewController
            while let controller = next {
                if let alert = controller as? UIAlertController, alert.title == "Save Draft?" { return alert }
                next = controller.presentedViewController
            }
            return nil
        }
        try await wait { shown() != nil }
        return try #require(shown(), "it asks as Close does: \(presented(from: compose)), signed out \(TabMailSessionStore.shared.isSignedOut)")
    }

    private static func answer(_ question: UIAlertController, _ button: String, over compose: UIViewController) async throws {
        try SameAccountSignInTests.press(button, on: question)
        try await wait { question.presentingViewController == nil }
    }

    private static func drafts() async throws -> [String] {
        try await AppDatabase.dbPool.read { try Row.fetchAll($0, sql: "SELECT body FROM draft").map { $0["body"] as String? ?? "" } }
    }

    /// Every stored draft with all its columns.
    private static func draftRows() async throws -> [String] {
        try await AppDatabase.dbPool.read { try Row.fetchAll($0, sql: "SELECT * FROM draft ORDER BY id").map(\.description) }
    }

    /// Opens the chat over compose and sends an edit.
    static func askTheAI(in compose: UIViewController) async throws {
        let before = Set(textViews(compose.view).map(ObjectIdentifier.init))
        #expect(HostedAccessibility.activate("chatPill", in: compose.view),
                "control: compose has its chat: \(HostedAccessibility.identifiers(in: compose.view))")
        var field: UITextView?
        try await wait {
            field = textViews(compose.view).first { $0.isEditable && !before.contains(ObjectIdentifier($0)) }
            return field != nil
        }
        let input = try #require(field, "control: the chat takes words, signed out \(TabMailSessionStore.shared.isSignedOut)")
        input.text = "Make it friendlier"
        input.delegate?.textViewDidChange?(input)
        try await Task.sleep(for: .milliseconds(500))
        #expect(HostedAccessibility.activate("chatSend", in: compose.view), "control: Send takes a tap")
    }

    /// The titles or types of everything presented over `root`, from below to above.
    private static func presented(from root: UIViewController) -> [String] {
        var all: [String] = [], next = root.presentedViewController
        while let controller = next {
            all.append((controller as? UIAlertController)?.title ?? String(describing: type(of: controller)).prefix(40).description)
            next = controller.presentedViewController
        }
        return all
    }

    private static func shows(_ words: String, in view: UIView) -> Bool {
        HostedAccessibility.labels(in: view).contains { $0.contains(words) }
    }

    private static func textViews(_ view: UIView?) -> [UITextView] {
        guard let view else { return [] }
        return ((view as? UITextView).map { [$0] } ?? []) + view.subviews.flatMap { textViews($0) }
    }

    private static func wait(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(100)) }
    }
}
