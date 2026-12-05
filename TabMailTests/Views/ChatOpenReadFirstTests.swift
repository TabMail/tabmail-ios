/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114: a chat opened from a list slides in only once it is read (ios#1757).
///
/// THE SYSTEM PROPERTIES pinned here:
/// - The thread's other emails are local rows: their read never waits for the opened email's body,
///   which may come from the server (`threadReadDoesNotWaitForTheBody`).
/// - The read before the slide (`ChatThreadOpened.read`) ends with the email, the thread's other
///   emails and their context, while the body is still on its way (`readBeforeTheSlideHasTheThread`),
///   and a thread read that ends without its emails still ends it, so a tap never stays without a
///   chat (`aThreadReadThatEndsEmptyStillOpens`).
/// - The last tap wins: an earlier tap's open, and the Reply tag's request with it, never happens;
///   the read is held while its open is the selection and let go once it is not
///   (`theLastTapWins`, `theListGoingAwayDropsTheOpen`).
/// - Every frame of the push already has the subject line, the bubbles and the field, never the
///   spinner (`everyFrameOfThePushHasTheChat`).
///
/// The phone showed the push with only the header and an empty chat, the rest dissolving in after
/// the slide.
@Suite("A chat read before it slides in", .serialized, .processGlobalState)
@MainActor
struct ChatOpenReadFirstTests {
    private static let account = "acc-read-first"
    private static var ownAddress: String { "\(account)@example.com" }

    /// Holds a step at its point until `open()`; only the first arrival holds.
    @MainActor
    final class Gate {
        private(set) var reached = false
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func hold() async {
            reached = true
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// What the opens' callbacks set, as the inbox's selection and Reply tag request.
    @MainActor
    final class Opens {
        var selected: String?
        var replyStart: String?
        var read: ChatThreadOpened?
    }

    /// Bounded: a condition that never holds fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// A thread of two emails from Alex to the user, in the Inbox: an earlier one and the one the
    /// chat opens, a reply to it. The opened one's body is on the device only when `openedHasBody`.
    private static func insertThread(
        openedHasBody: Bool, pool: DatabasePool
    ) throws -> (opened: MessageHeader, earlier: MessageHeader) {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        func email(_ uid: String, minutesAgo: Double, snippet: String) -> MessageHeader {
            var header = MessageHeader(
                messageId: uid, subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
                to: ownAddress, date: Date().addingTimeInterval(-minutesAgo * 60), snippet: snippet,
                folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
                accountId: account, folderPath: "INBOX", isInInbox: true)
            header.headerComplete = true
            header.bodyComplete = true
            header.isRead = true
            return header
        }
        var earlier = email("read1", minutesAgo: 30, snippet: "Free today?")
        earlier.rfc822MessageId = "<read-first-1@example.com>"
        var opened = email("read2", minutesAgo: 10, snippet: "Noon?")
        opened.rfc822MessageId = "<read-first-2@example.com>"
        opened.inReplyTo = "<read-first-1@example.com>"
        opened.referencesJSON = MessageHeader.encodeReferences(["<read-first-1@example.com>"])
        opened.bodyComplete = openedHasBody
        let rows = (earlier, opened)
        try pool.write { db in
            try rows.0.insert(db)
            try rows.1.insert(db)
            try MessageBody(contentKey: ContentKey(rawValue: rows.0.id), htmlContent: "<p>Free today?</p>").insert(db)
            if openedHasBody {
                try MessageBody(contentKey: ContentKey(rawValue: rows.1.id), htmlContent: "<p>Noon?</p>").insert(db)
            }
        }
        return (opened, earlier)
    }

    @Test("The thread's other emails are read while the opened email's body still comes from the server")
    func threadReadDoesNotWaitForTheBody() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let gate = Gate()
        defer {
            gate.open()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in await gate.hold() })
        let load = Task { await viewModel.loadBody() }
        defer { load.cancel() }

        let fetching = await Self.waitUntil { gate.reached }
        try #require(fetching, "control: the open asks the server for the body, and that fetch is held")
        let read = await Self.waitUntil { viewModel.hasLoadedThread }
        #expect(read, "the thread's emails are read while the body is still on its way")
        let members = viewModel.threadMessages.map(\.id)
        #expect(members == [earlier.id], "the thread's other email is read: \(members)")
        #expect(viewModel.messageBody == nil, "control: the body is still held")
    }

    @Test("The read before the slide ends with the email, the thread's other emails and their context, before the body")
    func readBeforeTheSlideHasTheThread() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let gate = Gate()
        defer {
            gate.open()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in await gate.hold() })
        let opens = Opens()
        let reading = Task { opens.read = await ChatThreadOpened.read(viewModel: viewModel) }
        defer { reading.cancel() }

        let ended = await Self.waitUntil { opens.read != nil }
        #expect(ended, "the read ends without the body (the body fetch was reached: \(gate.reached))")
        guard let read = opens.read else { return }
        let members = Set(ChatThreadView.members(of: read.viewModel).map(\.id))
        #expect(members == [opened.id, earlier.id], "the read has the whole thread: \(members)")
        #expect(read.context.isLoaded, "the read has the thread's context")
        let ownAccountRead = read.context.accounts.contains { $0.id == opened.accountId }
        #expect(ownAccountRead, "the context tells the user's own emails apart")
        #expect(read.viewModel.messageBody == nil, "control: the body is still on its way")
    }

    @Test("A thread read that ends without its emails still ends the read before the slide")
    func aThreadReadThatEndsEmptyStillOpens() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            PreviewFreezeGate.shared.end()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, _) = try Self.insertThread(openedHasBody: true, pool: pool)
        let viewModel = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        // A preview opens while the thread is read: its result is held back, never applied.
        viewModel._displayReadHook = { point in
            if point == .threadScan { PreviewFreezeGate.shared.begin() }
        }
        let opens = Opens()
        let reading = Task { opens.read = await ChatThreadOpened.read(viewModel: viewModel) }
        defer { reading.cancel() }

        let ended = await Self.waitUntil { opens.read != nil }
        #expect(ended, "the read ends, so the tap opens its chat")
        #expect(!viewModel.hasLoadedThread, "control: the thread's read was not applied")
        #expect(viewModel.threadReadEnded, "control: the thread's read ended")
    }

    @Test("The last tap wins: an earlier tap's open, and its Reply request, never happen")
    func theLastTapWins() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, earlier) = try Self.insertThread(openedHasBody: true, pool: pool)
        let preparation = ChatOpenPreparation()
        let opens = Opens()

        // The Reply tag on one row, then a plain tap on another during its read.
        preparation.open(opened.id) {
            opens.replyStart = opened.id
            opens.selected = opened.id
        }
        #expect(preparation.pendingId == opened.id, "the tapped row shows as selected while it reads")
        preparation.open(earlier.id) { opens.selected = earlier.id }
        #expect(preparation.pendingId == earlier.id, "the later tap's row shows as selected")

        let landed = await Self.waitUntil { opens.selected != nil }
        try #require(landed, "control: the later open happens")
        try await Task.sleep(for: .milliseconds(300))
        #expect(opens.selected == earlier.id, "the later tap opens: \(String(describing: opens.selected))")
        #expect(opens.replyStart == nil, "the earlier Reply tag leaves no request behind")
        #expect(preparation.pendingId == nil, "no row shows as selected for a read once it ended")
        #expect(preparation.read(for: earlier.id) != nil, "the later open's chat gets its read")
        #expect(preparation.read(for: opened.id) == nil, "the earlier open's read is gone")

        // The read stays while its open is the selection, so a chat built again for the same open
        // (the collapsed split view, ADR-IOS-054) takes the same read; the open ending lets it go.
        let first = preparation.read(for: earlier.id)?.viewModel
        preparation.selectionChanged(to: earlier.id)
        let kept = preparation.read(for: earlier.id)?.viewModel
        #expect(kept != nil && kept === first, "the read stays while its open is the selection")
        preparation.selectionChanged(to: nil)
        #expect(preparation.read(for: earlier.id) == nil, "going back lets the read go")
    }

    @Test("The list going away during the read drops the open")
    func theListGoingAwayDropsTheOpen() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, _) = try Self.insertThread(openedHasBody: true, pool: pool)
        let preparation = ChatOpenPreparation()
        let opens = Opens()
        preparation.open(opened.id) { opens.selected = opened.id }
        preparation.cancel()
        try await Task.sleep(for: .milliseconds(600))
        #expect(opens.selected == nil, "a dropped open never happens")
        #expect(preparation.pendingId == nil, "no row shows as selected")
        #expect(preparation.read(for: opened.id) == nil, "nothing is held for it")
    }

    /// The stack an inbox row pushes onto: a list screen, then the open.
    @MainActor @Observable
    final class Path {
        var ids: [String] = []
    }

    struct Host: View {
        @Bindable var path: Path

        var body: some View {
            NavigationStack(path: $path.ids) {
                Text("List")
                    .navigationTitle("List")
                    .navigationDestination(for: String.self) { MessageOpenView(messageId: $0) }
            }
        }
    }

    /// The navigation controller SwiftUI's stack runs on, found from the window's views.
    private static func navigationController(in view: UIView) -> UINavigationController? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let nav = next as? UINavigationController { return nav }
            if next is UIWindow { break }
            responder = next
        }
        for subview in view.subviews {
            if let nav = navigationController(in: subview) { return nav }
        }
        return nil
    }

    /// SwiftUI backs an indeterminate `ProgressView` with a `UIActivityIndicatorView`.
    private static func showsSpinner(_ view: UIView) -> Bool {
        if view is UIActivityIndicatorView, !view.isHidden { return true }
        return view.subviews.contains(where: showsSpinner)
    }

    @Test("Every frame of the push already has the subject line, the bubbles and the field, never the spinner")
    func everyFrameOfThePushHasTheChat() async throws {
        try await HostedAccessibility.withAutomation { try await everyFrameOfThePushHasTheChatBody() }
    }

    private func everyFrameOfThePushHasTheChatBody() async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            ChatOpenPreparation.shared.cancel()
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        let (opened, _) = try Self.insertThread(openedHasBody: true, pool: pool)
        let accounts = try await pool.read { db in try Account.fetchAll(db) }

        let store = NavigationStore()
        store.accounts = accounts
        let path = Path()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: Host(path: path).environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var found: UINavigationController?
        for _ in 0..<40 where found == nil {
            try await Task.sleep(for: .milliseconds(50))
            found = Self.navigationController(in: window)
        }
        let nav = try #require(found, "control: the stack's navigation controller is up")
        try await Task.sleep(for: .milliseconds(300))
        #expect(nav.viewControllers.count == 1, "control: the list screen is up")

        struct Frame {
            let bubbles: Int
            let subject: Bool
            let field: Bool
            let spinner: Bool
        }
        func frame() -> Frame {
            let elements = HostedAccessibility.elements(under: window)
            let ids = elements.compactMap { HostedAccessibility.identifier(of: $0) }
            return Frame(
                bubbles: ids.filter { $0 == ChatBubbleView.bubbleId }.count,
                subject: elements.contains { $0.accessibilityLabel?.contains("Lunch") == true },
                field: ids.contains(ChatThreadView.replyPillId),
                spinner: Self.showsSpinner(window))
        }

        // The row's tap, as the inbox makes it: read first, then the push.
        ChatOpenPreparation.shared.open(opened.id) { path.ids = [opened.id] }
        var started = false
        for _ in 0..<400 {
            if nav.transitionCoordinator != nil { started = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started, "control: the push runs as an animated transition")

        var frames: [Frame] = []
        while nav.transitionCoordinator != nil, frames.count < 400 {
            frames.append(frame())
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(frames.count >= 3, "control: the push was sampled while it ran (\(frames.count) samples)")
        let spinner = frames.filter(\.spinner).count
        #expect(spinner == 0, "no frame of the push shows the spinner: \(spinner) of \(frames.count)")
        let withoutBubbles = frames.filter { $0.bubbles < 2 }.count
        #expect(withoutBubbles == 0, "every frame has both emails' bubbles: short on \(withoutBubbles) of \(frames.count)")
        let withoutSubject = frames.filter { !$0.subject }.count
        #expect(withoutSubject == 0, "every frame has the subject line: missing on \(withoutSubject) of \(frames.count)")
        let withoutField = frames.filter { !$0.field }.count
        #expect(withoutField == 0, "every frame has the field: missing on \(withoutField) of \(frames.count)")
        let shown = ChatOpenPreparation.shared.read(for: opened.id)
        #expect(shown != nil, "control: the open's read is held while it is the selection")
        ChatOpenPreparation.shared.selectionChanged(to: nil)
    }
}
