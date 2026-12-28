/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Combine
import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// A tap, an Undo or new mail told to a screen just before that screen is drawn again is still
/// heard (#2294, `View.onSignal`). The screens are the app's own, mounted; the redraw is the one
/// the sync status makes, forced right after the signal.
@Suite("A signal is heard although the screen is drawn again right after it", .serialized, .processGlobalState)
@MainActor
struct SignalNotLostTests {

    @Test("Undo brings the email back into the list although the list is drawn again right after it")
    func undoIsHeard() async throws {
        try await shown { InboxView.over($0) } body: { screen in
            try await screen.wait { screen.showsRow }
            try #require(screen.showsRow, "control: the list shows the email: \(screen.labels)")
            NotificationCenter.default.post(name: .messageDismissedFromDetail, object: screen.email.id)
            try await screen.wait { !screen.showsRow }
            try #require(!screen.showsRow, "control: the email left the list")

            NotificationCenter.default.post(name: .messagesUndone, object: [screen.email.id])
            screen.drawAgain()
            // No wait: the list has taken the signal before this redraw, which can drop it only while it waits.
            #expect(screen.showsRow, "the redraw right after Undo shows the email: \(screen.labels)")
            try await screen.wait { screen.showsRow }
            #expect(screen.showsRow, "Undo brings the email back: \(screen.labels)")
        }
    }

    @Test("An archived, deleted or moved email's row leaves the list one step after its screen starts to close, and stays away")
    func rowLeavesBehindTheClosingScreen() async throws {
        try await shown { InboxView.over($0) } body: { screen in
            try await screen.wait { screen.showsRow }
            try #require(screen.showsRow, "control: the list shows the email: \(screen.labels)")
            MessageDetailView.hideRowBehind(screen.email.id, destinationFolderId: nil)
            screen.drawAgain()
            #expect(screen.showsRow, "the row is still there while the caller starts the close")
            try await screen.wait { !screen.showsRow }
            #expect(!screen.showsRow, "the row is gone: \(screen.labels)")
            let stayed = try await screen.keeps { !screen.showsRow }
            #expect(stayed, "it stays away")
        }
    }

    @Test("The list is told which email left its screen and the folder it went to, one step later", arguments: ["folder-2", nil])
    func hiddenRowIsNamedWithItsFolder(folder: String?) async throws {
        var told: [Notification] = []
        let observer = NotificationCenter.default.publisher(for: .messageDismissedFromDetail).sink { told.append($0) }
        defer { observer.cancel() }
        MessageDetailView.hideRowBehind("email-1", destinationFolderId: folder)
        #expect(told.isEmpty, "not while the caller starts the close")
        try await ThreadChatTests.wait { !told.isEmpty }
        #expect(told.map { $0.object as? String } == ["email-1"])
        #expect(told.first?.userInfo?[MessageDetailView.dismissDestinationFolderIdKey] as? String == folder)
    }

    @Test("A tapped notification opens its email although the app is drawn again right after the tap")
    func tapIsHeard() async throws {
        try await shown { _ in MailNavigationView() } body: { screen in
            try await screen.wait { screen.showsRow }
            try #require(screen.showsRow, "control: the inbox is up: \(screen.labels)")
            PendingDeepLinkStore.store(.message(id: screen.email.messageId, accountId: screen.email.accountId))
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            // No wait: the root has taken the tap, and the link kept for a cold start with it.
            #expect(PendingDeepLinkStore.consume() == nil, "the tap is taken before the app is drawn again")
            screen.drawAgain()
            try await screen.wait { screen.openChats == 1 }
            #expect(screen.openChats == 1, "the tapped email is open: \(screen.labels)")
        }
    }

    @Test("A tapped notification opens its email at once over an open forward, whose words are then in Drafts")
    func tapKeepsTheForward() async throws {
        let used = UsedAppForTesting()
        defer { used.restore() }
        try await shown { _ in MailNavigationView() } body: { screen in
            try FolderEpochTestFixture.insertFolder(
                accountId: screen.email.accountId, path: "Drafts", role: .drafts, pool: screen.pool)
            var header = ThreadChatTests.header(
                "902", from: "Ben Example", rfc: "signal-2@example.com", thread: "other-thread", minutesAgo: 3)
            header.headerComplete = true
            header.bodyComplete = true
            let other = header
            try ThreadChatTests.insert(other, pool: screen.pool)
            try await screen.wait { screen.showsRow }
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            try await screen.wait { screen.openChats == 1 && screen.button("Forward") != nil }
            // Pressed until the button takes it: while the email slides in it doesn't yet.
            var isPressed = false
            try await screen.wait {
                if !isPressed { isPressed = screen.button("Forward")?.accessibilityActivate() ?? false }
                return isPressed
            }
            #expect(isPressed, "control: Forward is pressed: \(screen.labels)")
            try await screen.wait { screen.composeField != nil }
            // Words typed before compose has recorded what it opened with count as its opening words.
            try await Task.sleep(for: .milliseconds(1000))
            let field = try #require(screen.composeField, "control: the forward is open")
            field.becomeFirstResponder()
            field.insertText("Look at this")
            try await Task.sleep(for: .milliseconds(300))
            func drafts() async throws -> [Draft] { try await screen.pool.read { try Draft.fetchAll($0) } }
            #expect(try await drafts().isEmpty, "control: nothing is saved while it is open")

            NotificationCenter.default.post(
                name: .proactiveNotificationTapped, object: nil,
                userInfo: ["messageId": other.messageId, "accountId": other.accountId])
            try await screen.wait { screen.composeField == nil && screen.shows("Ben Example") }
            #expect(screen.composeField == nil && screen.shows("Ben Example"), "the tapped email is open: \(screen.labels)")
            for _ in 0..<100 where try await drafts().isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            let saved = try await drafts()
            #expect(saved.count == 1 && saved.first?.isForward == true, "one draft, the forward")
            #expect(saved.first?.body.contains("Look at this") == true)
            for dir in saved.compactMap(\.attachmentsDirName) { DraftAttachmentStorage.deleteAttachments(dirName: dir) }
        }
    }

    /// The app's root and the inbox both hear these signals, and which of them hears first is not
    /// fixed: an inbox opened anew listens after the root, the one the app starts on before it.
    @Test("An email or the assistant's chat opened by a tap or a pill opens once, whichever of the root and the inbox hears first",
          arguments: Opening.allCases, [false, true])
    func opensOnce(opening: Opening, inboxOpenedAnew: Bool) async throws {
        try await shown { _ in MailNavigationView() } body: { screen in
            try await screen.wait { screen.showsRow }
            try #require(screen.showsRow, "control: the inbox is up: \(screen.labels)")
            if inboxOpenedAnew {
                NotificationCenter.default.post(name: .navigateToSettings, object: nil)
                try await screen.wait { !screen.showsRow }
                try #require(!screen.showsRow, "control: another page took the inbox's place: \(screen.labels)")
                NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil)
                try await screen.wait { screen.showsRow }
                try #require(screen.showsRow, "control: the inbox is back: \(screen.labels)")
                try await ThreadChatTests.settle()
            }
            let before = screen.pages
            switch opening {
            case .tappedEmail:
                NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
            case .emailPill:
                NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": screen.email.id])
            case .tappedTaskResult:
                NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: ["expandChat": true])
            }
            guard opening != .tappedTaskResult else {
                try await screen.wait { screen.openPanels == 1 }
                #expect(screen.openPanels == 1, "the inbox chat is open: \(screen.labels)")
                let stayed = try await screen.keeps { screen.openPanels == 1 && screen.pages == before }
                #expect(stayed, "it stays open, and nothing is pushed over it")
                return
            }
            try await screen.wait { screen.openChats == 1 }
            #expect(screen.openChats == 1, "the email is open: \(screen.labels)")
            // The phone has one place for an opened email: opened again, it comes up in the same page,
            // as a chat built anew. So the chat's own list has to stay the same one, for
            // the second and a half `keeps` watches. One case can't fail
            // that way: over an inbox opened anew, a tapped email that is also set as the pushed one
            // changes nothing on the screen.
            try await screen.wait { screen.chatList != nil }
            let list = try #require(screen.chatList, "control: the chat has its list")
            let opened = screen.pages
            #expect(opened.count > before.count, "control: it is pushed over the inbox")
            let stayed = try await screen.keeps { screen.openChats == 1 && screen.pages == opened && screen.chatList === list }
            #expect(stayed, "the same page and the same chat stay: the email is not opened a second time")
        }
    }

    enum Opening: CaseIterable { case tappedEmail, emailPill, tappedTaskResult }

    /// A tip is a popover, which counts as something presented: a sheet or cover is refused while one
    /// is up. What a tapped notification opens is neither, so it does not wait for the tip to go.
    @Test("A tapped notification opens its email, or the assistant's chat, while a tip is up over the inbox",
          arguments: [Opening.tappedEmail, .tappedTaskResult])
    func opensUnderATip(opening: Opening) async throws {
        try await shown { _ in MailNavigationView() } body: { screen in
            try await screen.wait { screen.showsRow }
            try #require(screen.showsRow, "control: the inbox is up: \(screen.labels)")
            let root = try #require(screen.window.rootViewController)
            let tip = UIViewController()
            let place = FloatingPlace()
            tip.modalPresentationStyle = .popover
            tip.preferredContentSize = CGSize(width: 200, height: 80)
            tip.popoverPresentationController?.delegate = place
            tip.popoverPresentationController?.sourceView = root.view
            tip.popoverPresentationController?.sourceRect = CGRect(x: 180, y: 700, width: 20, height: 20)
            root.present(tip, animated: false)
            try await screen.wait { root.presentedViewController === tip && tip.view.window != nil }
            try #require(root.presentedViewController === tip, "control: the tip is up")
            #expect(tip.presentationController is UIPopoverPresentationController, "control: it floats, as a tip does")

            switch opening {
            case .tappedTaskResult:
                NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: ["expandChat": true])
                try await screen.wait { screen.openPanels == 1 }
                #expect(screen.openPanels == 1, "the inbox chat is open: \(screen.labels)")
            default:
                NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil, userInfo: screen.tap)
                try await screen.wait { screen.openChats == 1 }
                #expect(screen.openChats == 1, "the email is open: \(screen.labels)")
            }
        }
    }

    /// Keeps a popover a popover on the iPhone, as TipKit does.
    private final class FloatingPlace: NSObject, UIPopoverPresentationControllerDelegate {
        func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }
    }

    /// ADR-IOS-049: an email the notification extension staged is in the list before the merge has
    /// written it to the database. The test holds the database's one writer meanwhile.
    @Test("New mail staged by the notification extension is in the list before its write to the database ends")
    func stagedRowIsShownBeforeItsWrite() async throws {
        try await shown { InboxView.over($0) } body: { screen in
            try await screen.wait { screen.showsRow }
            try #require(screen.showsRow, "control: the list is up: \(screen.labels)")
            await AccountManager.shared.awaitWriteQueueDrain()
            let path = screen.directory.appendingPathComponent("nse_staging.sqlite").path
            AppDatabase.createNSEStagingDB(atPath: path)
            let staging = try DatabaseQueue(path: path)
            defer { try? staging.close() }
            let account = ThreadChatTests.accountA
            try await staging.write { db in
                try db.execute(sql: """
                    INSERT INTO nse_processed_message
                        (id, accountId, accountEmail, provider, messageId, rfc822MessageId,
                         folderPath, subject, senderName, senderEmail, snippet, date,
                         processedAt, aiCompleted, notified, populated)
                    VALUES ('staged', ?, 'me@example.com', 'imap', '902', 'staged-902@example.com', 'INBOX',
                            'Picnic', 'Staged Sender', 'staged@example.com', 'Shall we?', ?, ?, 0, 0, 1)
                    """, arguments: [account, Date().timeIntervalSince1970, Date().timeIntervalSince1970])
            }
            let stagedId = MessageIdentity.headerId(accountId: ThreadChatTests.accountA, folderPath: "INBOX", messageId: "902")
            func stored() async throws -> Bool {
                try await screen.pool.read { db in try MessageHeader.fetchOne(db, key: stagedId) != nil }
            }

            let writer = WriterHold(screen.pool)
            try #require(await writer.held(), "control: the test holds the writer")
            let merge = Task { await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: path) }
            try await screen.wait { screen.shows("Staged Sender") }
            let shownBeforeItsWrite = screen.shows("Staged Sender")
            let storedMeanwhile = try await stored()
            writer.release()
            await merge.value
            #expect(!writer.timedOut, "control: the test released the writer, not its time limit")
            #expect(!storedMeanwhile, "control: the email was not in the database yet")
            #expect(shownBeforeItsWrite, "the list shows the staged email while its write waits: \(screen.labels)")
            #expect(try await stored(), "control: the merge then stored it")
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    // MARK: - The listener itself

    nonisolated private static let signal = Notification.Name("SignalNotLostTests.signal")

    @MainActor @Observable final class Heard {
        var redraws = 0
        @ObservationIgnored var inside: [Bool] = []
        @ObservationIgnored var posting = false
    }

    private struct Listener: View {
        let heard: Heard
        var body: some View {
            Text("Drawn \(heard.redraws)")
                .onSignal(SignalNotLostTests.signal) { _ in heard.inside.append(heard.posting) }
        }
    }

    private func listening(_ body: @MainActor (Heard, UIView) async throws -> Void) async throws {
        let heard = Heard()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: Listener(heard: heard))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await ThreadChatTests.settle()
        try await body(heard, controller.view)
    }

    @Test("Posted on the main thread, a signal is handled inside the post, once")
    func handledInsideThePost() async throws {
        try await listening { heard, _ in
            heard.posting = true
            NotificationCenter.default.post(name: Self.signal, object: nil)
            heard.posting = false
            #expect(heard.inside == [true], "handled before the post returned")
            try await ThreadChatTests.settle()
            #expect(heard.inside == [true], "and not again later")
        }
    }

    @Test("Posted on another thread, a signal is handled on the main one, once, although the view is drawn again before that")
    func handledOnTheMainThread() async throws {
        try await listening { heard, view in
            #expect(Self.postFromAnotherThread(), "control: posted, and not handled there")
            #expect(heard.inside.isEmpty, "control: not handled on the posting thread")
            heard.redraws += 1
            view.setNeedsLayout()
            view.layoutIfNeeded()
            try await ThreadChatTests.settle()
            #expect(heard.inside == [false], "handled once, after the post")
        }
    }

    /// The main thread waits here for the post, so its handling is still to come when this returns. A
    /// thread of its own: a queue's `sync` runs its block on the waiting thread.
    private static func postFromAnotherThread() -> Bool {
        let posted = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            NotificationCenter.default.post(name: signal, object: nil)
            posted.signal()
        }
        return posted.wait(timeout: .now() + 10) == .success
    }

    // MARK: - The screens

    /// What makes the screens draw again: the sync status's clock, which the root and the inbox both show.
    @MainActor @Observable final class Clock { var now = Date() }

    private struct Clocked<Content: View>: View {
        let clock: Clock
        let content: Content
        var body: some View { content.environment(\.syncNow, clock.now) }
    }

    @MainActor
    struct Screen {
        let window: UIWindow
        let clock: Clock
        let pool: DatabasePool
        let directory: URL
        let email: MessageHeader

        /// What a tapped new-mail notification carries.
        var tap: [AnyHashable: Any] { ["messageId": email.messageId, "accountId": email.accountId] }
        var view: UIView { window.rootViewController!.view }
        var labels: String { HostedAccessibility.labels(in: view).prefix(24).joined(separator: " | ") }
        func shows(_ words: String) -> Bool { ThreadChatTests.shows(words, in: view) }
        var showsRow: Bool { shows("Ann Example") }
        private func count(_ identifier: String) -> Int {
            HostedAccessibility.elements(under: view).filter { HostedAccessibility.identifier(of: $0) == identifier }.count
        }
        var openChats: Int { count(ChatHeaderView.namesId) }
        var openPanels: Int { count("chatClose") }
        /// The pages of every navigation stack, by identity.
        var pages: [ObjectIdentifier] {
            var pending: [UIViewController] = [window.rootViewController!]
            var found: [ObjectIdentifier] = []
            while !pending.isEmpty {
                let controller = pending.removeFirst()
                if let navigation = controller as? UINavigationController { found += navigation.viewControllers.map { ObjectIdentifier($0) } }
                pending += controller.children
            }
            return found
        }

        func button(_ label: String) -> NSObject? {
            HostedAccessibility.elements(under: view).first { $0.isAccessibilityElement && $0.accessibilityLabel == label }
        }

        /// The text field of the compose card over the app.
        var composeField: UITextView? {
            func find(_ view: UIView) -> UITextView? {
                (view as? UITextView).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first
            }
            var top = window.rootViewController?.presentedViewController
            while let next = top?.presentedViewController { top = next }
            return top.flatMap { find($0.view) }
        }

        /// The scrolling list of the page on top: a chat built anew has another one.
        var chatList: UIView? {
            var controllers: [UIViewController] = [window.rootViewController!]
            var top: UIViewController?
            while !controllers.isEmpty {
                let controller = controllers.removeFirst()
                if let last = (controller as? UINavigationController)?.viewControllers.last { top = last }
                controllers += controller.children
            }
            var views: [UIView] = top.map { [$0.view] } ?? []
            while !views.isEmpty {
                let view = views.removeFirst()
                if view is UIScrollView, !(view is UITextView) { return view }
                views += view.subviews
            }
            return nil
        }

        func drawAgain() {
            clock.now.addTimeInterval(60)
            draw()
        }
        private func draw() {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
        func wait(_ done: () -> Bool) async throws { try await ThreadChatTests.wait(done) }
        func keeps(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<15 {
                guard condition() else { return false }
                try await Task.sleep(for: .milliseconds(100))
            }
            return true
        }
    }

    /// `sideBySide`: as on a large iPhone in landscape, the list beside the email.
    func shown<Root: View>(sideBySide: Bool = false, _ root: ([Folder]) -> Root, body: @MainActor (Screen) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await mounted(sideBySide: sideBySide, root, body: body) }
    }

    private func mounted<Root: View>(sideBySide: Bool, _ root: ([Folder]) -> Root, body: @MainActor (Screen) async throws -> Void) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try ThreadChatTests.install()
        defer {
            ChatPillState.shared.removeAllSessions()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        saved.setChatView(on: true)
        _ = PendingDeepLinkStore.consume()
        var window: UIWindow?
        func cleanUp() async {
            _ = PendingDeepLinkStore.consume()
            window?.rootViewController?.dismiss(animated: false)
            window?.isHidden = true
            window?.rootViewController = nil
            try? await ThreadChatTests.settle()
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
        }
        do {
            var header = ThreadChatTests.header("901", from: "Ann Example", rfc: "signal-1@example.com", thread: "signal-thread", minutesAgo: 5)
            header.headerComplete = true
            header.bodyComplete = true
            let email = header
            try ThreadChatTests.insert(email, pool: pool)
            let (accounts, folders) = try await pool.read { db in (try Account.fetchAll(db), try Folder.fetchAll(db)) }
            let store = NavigationStore()
            store.accounts = accounts
            store.folders = folders
            let inbox = folders.filter { $0.accountId == ThreadChatTests.accountA && $0.role == .inbox }
            let clock = Clock()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let shown = UIWindow(windowScene: scene)
            window = shown
            shown.frame = CGRect(x: 0, y: 0, width: sideBySide ? 956 : 393, height: sideBySide ? 440 : 852)
            if sideBySide { shown.traitOverrides.horizontalSizeClass = .regular }
            shown.rootViewController = UIHostingController(rootView: Clocked(clock: clock, content: root(inbox))
                .environment(store)
                .environment(\.hasTabMailSession, true))
            shown.makeKeyAndVisible()
            try await body(Screen(window: shown, clock: clock, pool: pool, directory: directory, email: email))
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }
}

private extension InboxView {
    @MainActor static func over(_ folders: [Folder]) -> some View {
        NavigationStack {
            InboxView(title: "Inbox", folders: folders, selection: .unified(.inbox),
                      selectedMessageId: .constant(nil), pushedMessageId: .constant(nil))
        }
    }
}

/// Holds a database pool's writer until `release()`, at most 30 seconds.
private final class WriterHold: Sendable {
    private let state = Mutex((held: false, timedOut: false))
    private let gate = DispatchSemaphore(value: 0)

    init(_ pool: DatabasePool) {
        DispatchQueue.global().async { [self] in
            try? pool.write { _ in
                state.withLock { $0.held = true }
                let timedOut = gate.wait(timeout: .now() + 30) == .timedOut
                state.withLock { $0.timedOut = timedOut }
            }
        }
    }

    func held() async -> Bool {
        for _ in 0..<1000 where !state.withLock({ $0.held }) { try? await Task.sleep(for: .milliseconds(10)) }
        return state.withLock { $0.held }
    }
    var timedOut: Bool { state.withLock { $0.timedOut } }
    func release() { gate.signal() }
}
