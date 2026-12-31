/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A shake offers to undo the inbox's last action only while the inbox is in front (ios#2435): over another screen it
/// closes nothing and asks nothing, then or later, and once the inbox is in front again the next shake asks.
///
/// The real inbox in a window, with an action to undo. The shake is the app's own signal; where iOS's question counts, it
/// is the window's own `motionEnded`, with a stand-in for UIKit.
@Suite("A shake asks to undo only while the inbox is in front", .serialized, .processGlobalState)
@MainActor
struct ShakeUndoInFrontTests {
    @MainActor @Observable
    final class Model {
        var selected: String?
        var pushed: String?
        var account = false
        var beside = false
        /// Presented from above the inbox, out of its own sight.
        var cover = false
    }

    private struct Root: View {
        @Bindable var model: Model
        let folders: [Folder]
        var body: some View {
            NavigationStack {
                InboxView(title: "Inbox", folders: folders, selection: .unified(.inbox),
                          selectedMessageId: $model.selected, pushedMessageId: $model.pushed,
                          emailsOpenBeside: model.beside, accountPushed: model.account)
            }
            .fullScreenCover(isPresented: $model.cover) { Text("Another screen") }
        }
    }

    /// A window whose shake meets iOS's own question, asked as UIKit does at the end of the responder chain.
    private final class ShakenWindow: UIWindow {
        var end: UIResponder?
        override var next: UIResponder? { end ?? super.next }
    }

    private final class AsksToUndoTyping: UIResponder {
        weak var screen: UIViewController?
        override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
            screen?.present(UIAlertController(title: "Undo Typing", message: nil, preferredStyle: .alert), animated: false)
        }
    }

    @MainActor
    private struct Stage {
        let model: Model
        let window: ShakenWindow
        let controller: UIViewController
        /// The one email in the list.
        let email: String
        var view: UIView { controller.view }
        var over: UIViewController? { controller.presentedViewController }
        var question: UIAlertController? { over as? UIAlertController }

        func shake() { NotificationCenter.default.post(name: UIDevice.deviceDidShakeNotification, object: nil) }

        /// The shake asks, and Cancel's way out leaves the inbox free again.
        func shakeAsks() async throws {
            shake()
            try await ThreadChatTests.wait { question?.viewIfLoaded?.window != nil }
            #expect(question?.title == "Undo", "the shake asks")
            question?.dismiss(animated: false)
            try await ThreadChatTests.wait { over == nil }
            try await ThreadChatTests.settle()
        }

        /// The shake leaves `shown` as the only thing over the inbox.
        func shakeAsksNothing(over shown: UIViewController?) async throws {
            shake()
            for _ in 0..<15 {
                try await Task.sleep(for: .milliseconds(100))
                guard over === shown, shown?.presentedViewController == nil else { break }
            }
            #expect(over === shown, "what was in front still is, and nothing else")
            #expect(shown?.presentedViewController == nil, "nothing over it")
        }

        /// Back in the inbox: no question by itself, and the next shake asks.
        func inboxAgain() async throws {
            try await ThreadChatTests.wait { over == nil }
            for _ in 0..<15 where over == nil { try await Task.sleep(for: .milliseconds(100)) }
            #expect(over == nil, "the shake was dropped: nothing comes up by itself")
            try await shakeAsks()
        }
    }

    private func withInbox(_ body: @MainActor (Stage) async throws -> Void) async throws {
        let used = UsedAppForTesting()
        let (pool, directory, previous) = try ThreadChatTests.install()
        defer {
            UndoService.shared.dismissAll()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
            used.restore()
        }
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        AgentToolRouter.shared.resetComposeQueueForTesting()
        let email = ThreadChatTests.header("701", from: "Ann Example", rfc: "shake-1@example.com", thread: "shake-thread", minutesAgo: 5)
        try ThreadChatTests.insert(email, pool: pool)
        let accountId = ThreadChatTests.accountA
        let (accounts, folders) = try await pool.read { db in
            (try Account.fetchAll(db),
             try Folder.filter(Column("accountId") == accountId && Column("role") == FolderRole.inbox.rawValue).fetchAll(db))
        }
        let store = NavigationStore()
        store.accounts = accounts
        UndoService.shared.dismissAll()
        UndoService.shared.push(UndoableAction(
            type: .move(fromPath: "INBOX", toPath: "Archive"), messages: [email], originalFolderId: email.folderId,
            originalFolderPath: "INBOX", accountId: accountId, timestamp: Date()))

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = ShakenWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let model = Model()
        let controller = UIHostingController(rootView: Root(model: model, folders: folders)
            .environment(store).environment(\.hasTabMailSession, true))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        func cleanUp() async {
            controller.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            try? await ThreadChatTests.settle()
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
        }
        do {
            try await HostedAccessibility.withAutomation {
                try await ThreadChatTests.wait { Self.search(in: controller.view) != nil }
                try await ThreadChatTests.settle()
                try await body(Stage(model: model, window: window, controller: controller, email: email.id))
            }
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    private static func search(in view: UIView) -> NSObject? {
        HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Search" }
    }

    @Test("In front, the inbox asks at every shake")
    func inFront() async throws {
        try await withInbox { stage in
            try await stage.shakeAsks()
            try await stage.shakeAsks()
        }
    }

    @Test("Search stays open, and no question waits behind it")
    func overSearch() async throws {
        try await withInbox { stage in
            let button = try #require(Self.search(in: stage.view), "control: the inbox's Search button")
            #expect(button.accessibilityActivate(), "control: it takes a tap")
            try await ThreadChatTests.wait { stage.over?.viewIfLoaded?.window != nil }
            let shown = try #require(stage.over, "control: Search is up")
            try await ThreadChatTests.settle()
            try await stage.shakeAsksNothing(over: shown)
            shown.dismiss(animated: false)
            try await stage.inboxAgain()
        }
    }

    @Test("A screen presented from above the inbox stays open")
    func overAnotherScreen() async throws {
        try await withInbox { stage in
            stage.model.cover = true
            try await ThreadChatTests.wait { stage.over?.viewIfLoaded?.window != nil }
            let shown = try #require(stage.over, "control: the screen is up")
            try await ThreadChatTests.settle()
            try await stage.shakeAsksNothing(over: shown)
            stage.model.cover = false
            try await stage.inboxAgain()
        }
    }

    enum Pushed: CaseIterable { case email, emailOfAPill, account }

    @Test("A page pushed over the inbox gets no question, nor does the inbox on the way back", arguments: Pushed.allCases)
    func underAPushedPage(_ pushed: Pushed) async throws {
        try await withInbox { stage in
            @MainActor func set(_ on: Bool) {
                switch pushed {
                case .email: stage.model.selected = on ? stage.email : nil
                case .emailOfAPill: stage.model.pushed = on ? stage.email : nil
                case .account: stage.model.account = on
                }
            }
            set(true)
            try await ThreadChatTests.settle()
            try await stage.shakeAsksNothing(over: nil)
            set(false)
            try await ThreadChatTests.settle()
            try await stage.inboxAgain()
        }
    }

    @Test("With the email open beside the inbox, the inbox is in front too")
    func emailBeside() async throws {
        try await withInbox { stage in
            stage.model.beside = true
            stage.model.selected = stage.email
            try await ThreadChatTests.settle()
            try await stage.shakeAsks()
            #expect(stage.model.selected == stage.email, "control: the email is still open beside the list")
        }
    }

    @Test("iOS's own Undo Typing comes alone, and once it is answered the next shake asks")
    func undoTypingComesAlone() async throws {
        try await withInbox { stage in
            let ios = AsksToUndoTyping()
            ios.screen = stage.controller
            stage.window.end = ios
            stage.window.motionEnded(.motionShake, with: nil)
            stage.window.end = nil
            let typing = try #require(stage.question, "control: iOS's question is up")
            #expect(typing.title == "Undo Typing", "control: it is iOS's own")
            for _ in 0..<15 { try await Task.sleep(for: .milliseconds(100)) }
            #expect(stage.over === typing, "it stays up")
            #expect(typing.presentedViewController == nil, "nothing over it")
            typing.dismiss(animated: false)
            try await stage.inboxAgain()
        }
    }
}
