/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114: the chat's header is ready before the chat slides in (ios#1741).
///
/// THE SYSTEM PROPERTY pinned here: a chat opened from a list (`MessageOpenView`, pushed onto a
/// navigation stack as an inbox row's tap pushes it) has its header, who the chat is with, in the
/// navigation bar on every frame of the push, never only once the push ends, and that header never
/// names the user. One-to-one and group. And a tap on the names before the chat knows who a reply
/// goes to opens Reply to at once, on a spinner, so it never lists nobody or the user, and it never
/// opens by itself later (`replyToWaitsForTheThread`).
///
/// The phone showed the header appearing at the end of the push, about half a second after the
/// open, while its bubbles were there from the start.
@Suite("Chat header during the open's push", .serialized, .processGlobalState)
@MainActor
struct ChatHeaderPushTests {
    private static let account = "acc-chat-head"
    private static var ownAddress: String { "\(account)@example.com" }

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

    /// The email the chat opens: from Alex to the user, and in a group also to Blair (Cc).
    private static func insertEmail(group: Bool, pool: DatabasePool) throws -> MessageHeader {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Drafts", role: .drafts, pool: pool)
        var header = MessageHeader(
            messageId: "head1", subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
            to: ownAddress, date: Date().addingTimeInterval(-600), snippet: "Noon?",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        if group { header.cc = "Blair Example <blair@example.com>" }
        header.rfc822MessageId = "<head-1@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = true
        let toInsert = header
        try pool.write { db in try toInsert.insert(db) }
        return header
    }

    /// The user's unsent reply to Alex alone, newer than `header`, in Drafts of their second account.
    private static func insertOtherAccountsDraft(answering header: MessageHeader, pool: DatabasePool) throws {
        let other = "acc-chat-head-2"
        _ = try FolderEpochTestFixture.makeAccount(id: other, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: other, path: "Drafts", role: .drafts, pool: pool)
        var draft = MessageHeader(
            messageId: "draft1", subject: "Re: Lunch", from: "Robin Lee", fromAddress: "\(other)@example.com",
            to: "alex@example.com", date: Date().addingTimeInterval(-60), snippet: "Yes",
            folderId: MessageIdentity.folderId(accountId: other, folderPath: "Drafts"),
            accountId: other, folderPath: "Drafts", isInInbox: false)
        draft.rfc822MessageId = "<draft-1@example.com>"
        draft.inReplyTo = header.rfc822MessageId
        draft.headerComplete = true
        draft.bodyComplete = true
        draft.isRead = true
        let toInsert = draft
        try pool.write { db in try toInsert.insert(db) }
    }

    /// The navigation controller SwiftUI's stack runs on, found from the window's views (the stack
    /// adds it once it first lays out).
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

    @Test("The opened chat's header is in the bar on every frame of the push, never naming the user",
          arguments: [false, true])
    func headerDuringPush(group: Bool) async throws {
        try await HostedAccessibility.withAutomation { try await headerDuringPushBody(group: group) }
    }

    private func headerDuringPushBody(group: Bool) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        let header = try Self.insertEmail(group: group, pool: pool)
        let accounts = try await pool.read { db in try Account.fetchAll(db) }

        let store = NavigationStore()
        store.accounts = accounts
        let path = Path()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: Host(path: path).environment(store))
        window.rootViewController = controller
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

        func names() -> [String] {
            HostedAccessibility.labelsAndValues(of: ChatHeaderView.namesId, in: window).compactMap { $0.label }
        }
        func showsBubble() -> Bool {
            HostedAccessibility.identifiers(in: window).contains(ChatBubbleView.bubbleId)
        }

        // The row's tap: the open is pushed, animated, as the inbox pushes it.
        path.ids = [header.id]
        var started = false
        for _ in 0..<200 {
            if nav.transitionCoordinator != nil { started = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started, "control: the push runs as an animated transition")

        // A sample counts from the push's first frame: once the bar holds the opened screen's item.
        // The coordinator is up a moment before UIKit pushes that item; a loaded run sampled there
        // (1 ms in, 0% complete, the bar still holding only the list's item and title), when no frame
        // of the push had been drawn and the screen still showed the list (ios#1812).
        func barHoldsTheOpen() -> Bool { nav.navigationBar.topItem === nav.topViewController?.navigationItem }
        var duringPush: [[String]] = []
        var beforeTheBar = 0
        var bubbleDuringPush = false
        while nav.transitionCoordinator != nil, duringPush.count + beforeTheBar < 400 {
            if barHoldsTheOpen() {
                duringPush.append(names())
                bubbleDuringPush = bubbleDuringPush || showsBubble()
            } else {
                beforeTheBar += 1
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(duringPush.count >= 3, "control: the push was sampled while it ran, with the opened screen's item in the bar (\(duringPush.count) samples, \(beforeTheBar) before the bar held it)")

        let missing = duringPush.filter { $0.isEmpty }.count
        #expect(missing == 0, "the header is in the bar on every frame of the push: missing on \(missing) of \(duringPush.count) (a bubble showed during the push: \(bubbleDuringPush))")
        let shown = duringPush.flatMap { $0 }
        let namesAlex = shown.allSatisfy { $0.contains("Alex") }
        #expect(namesAlex, "the header names who the chat is with: \(Set(shown))")
        if group {
            let namesBlair = shown.allSatisfy { $0.contains("Blair") }
            #expect(namesBlair, "a group's header names everyone the reply goes to: \(Set(shown))")
        }
        let namesUser = shown.contains { $0.contains(Self.account) }
        #expect(!namesUser, "the header never names the user: \(Set(shown))")

        // Settled: the chat's own reads are in, and the header still names the same people.
        try await Task.sleep(for: .milliseconds(800))
        let settled = names()
        #expect(settled.count == 1, "the settled chat shows one header: \(settled)")
        let settledNamesAlex = settled.allSatisfy { $0.contains("Alex") }
        #expect(settledNamesAlex, "the settled header names who the chat is with: \(settled)")
    }

    /// A tapped notification opens the chat on the notification's own id, so the open's read finds no
    /// email and the header starts with nobody. Its people come with the chat's own read, and the
    /// bar has to show them then. On iOS 26.0 a title that was first laid out with no size never came
    /// into the bar (ios#2308); later systems show it either way.
    @Test("A chat opened from a notification shows who it is with once its email is read")
    func headerAfterNotification() async throws {
        try await HostedAccessibility.withAutomation { try await headerAfterNotificationBody() }
    }

    private func headerAfterNotificationBody() async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        let header = try Self.insertEmail(group: false, pool: pool)
        let accounts = try await pool.read { db in try Account.fetchAll(db) }
        let tapped = MessageDetailViewModel.notificationOpenId(
            messageId: header.messageId, accountId: Self.account, stagedRows: [])
        let opened = MessageOpenView.resolve(messageId: tapped, opensInChat: true, pool: AppDatabase.dbPool).opened
        #expect(opened == nil, "control: the open's own read finds no email, so the header starts with nobody")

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
        try await Task.sleep(for: .milliseconds(300))

        path.ids = [tapped]
        let showsEmail = await Self.waitUntil {
            HostedAccessibility.identifiers(in: window).contains(ChatBubbleView.bubbleId)
        }
        try #require(showsEmail, "control: the chat has read its email")
        func names() -> [String] {
            HostedAccessibility.labelsAndValues(of: ChatHeaderView.namesId, in: window).compactMap { $0.label }
        }
        _ = await Self.waitUntil { !names().isEmpty }
        let shown = names()
        #expect(shown.count == 1, "the bar shows who the chat is with: \(shown)")
        let namesAlex = shown.allSatisfy { $0.contains("Alex") }
        #expect(namesAlex, "and names the sender: \(shown)")
    }

    /// Holds a read at its point until `open()`; only the first arrival holds.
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

    /// Bounded: a condition that never holds fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The topmost screen presented over the window's root, if any.
    private static func topPresented(_ window: UIWindow) -> UIViewController? {
        var top = window.rootViewController?.presentedViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    private static func replyToPeople(_ window: UIWindow) -> [String] {
        guard let sheet = topPresented(window) else { return [] }
        return HostedAccessibility.elements(under: sheet.view)
            .filter { HostedAccessibility.identifier(of: $0) == ChatReplyToSheet.personId }
            .map { $0.accessibilityLabel ?? "" }
    }

    /// Keeps every read of `pool` waiting until `release()`, at most `seconds`, so a failed test never hangs.
    private final class ReadBlock: @unchecked Sendable {
        private let entered = DispatchSemaphore(value: 0)
        private let released = DispatchSemaphore(value: 0)

        func hold(_ pool: DatabasePool, seconds: TimeInterval = 5) async {
            DispatchQueue.global().async { [self] in
                try? pool.barrierWriteWithoutTransaction { _ in
                    entered.signal()
                    _ = released.wait(timeout: .now() + seconds)
                }
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { [self] in
                    _ = entered.wait(timeout: .now() + seconds)
                    continuation.resume()
                }
            }
        }

        func release() { released.signal() }
    }

    /// Which read comes last, and whether the user closes Reply to while it waits.
    enum Wait: CaseIterable {
        case threadLast
        /// The thread's emails come last, the newest a draft to Alex alone in the user's second
        /// account, whose folders the chat has not read yet.
        case threadLastWithOtherAccountsDraft
        case contextLast
        case cancelled
    }

    @Test("A tap on the names before the chat knows who the reply goes to opens Reply to on a spinner, then the same sheet lists them, never the user; closed meanwhile, it does not come back by itself", arguments: Wait.allCases)
    func replyToWaitsForTheThread(wait: Wait) async throws {
        try await HostedAccessibility.withAutomation { try await replyToWaitsForTheThreadBody(wait) }
    }

    private func replyToWaitsForTheThreadBody(_ wait: Wait) async throws {
        let contextLast = wait == .contextLast
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let gate = Gate()
        let reads = ReadBlock()
        // The landed chat may show its one-time AI summaries notice over Reply to: tips off.
        let savedTips = OnboardingTipGate.onboardingComplete
        OnboardingTipGate.onboardingComplete = false
        defer {
            gate.open()
            reads.release()
            OnboardingTipGate.onboardingComplete = savedTips
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        let otherAccountsDraft = wait == .threadLastWithOtherAccountsDraft
        let header = try Self.insertEmail(group: otherAccountsDraft, pool: pool)
        if otherAccountsDraft { try Self.insertOtherAccountsDraft(answering: header, pool: pool) }
        // The body is on the device, so the open goes on to the thread's read with no server.
        try await pool.write { db in
            try MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: "<p>Noon?</p>").insert(db)
        }
        let accounts = try await pool.read { db in try Account.fetchAll(db) }

        // The thread read before it shows (`ChatThreadOpened`), its thread scan held unless the context comes last.
        let viewModel = MessageDetailViewModel(messageId: header.id)
        viewModel._displayReadHook = { point in
            if point == .threadScan, !contextLast, !gate.reached { await gate.hold() }
        }
        let load = Task { await viewModel.loadBody() }
        defer { load.cancel() }
        let held = await Self.waitUntil { viewModel.message != nil && (contextLast ? viewModel.hasLoadedThread : gate.reached) }
        try #require(held, "control: the email is resolved, and the thread's emails are read or their read is held")
        let opened = try #require(viewModel.message)
        let context = await ChatThreadContext.load(members: [opened], pool: AppDatabase.dbPool)
        #expect(context.isLoaded, "control: the thread's context is read")
        let openedAccountRead = context.accounts.contains { $0.id == opened.accountId }
        #expect(openedAccountRead, "control: the email's account is read")
        let thread = ChatThreadView.thread(
            members: ChatThreadView.members(of: viewModel), context: context, unreadAtOpen: [], preferredId: opened.id)
        let chatHeader = ChatThreadHeader(people: thread.replyPeople)

        let store = NavigationStore()
        store.accounts = accounts
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let root = NavigationStack {
            ChatThreadView(opened: ChatThreadOpened(viewModel: viewModel, context: contextLast ? ChatThreadContext() : context, header: chatHeader))
        }.environment(store)
        if contextLast { await reads.hold(pool) }
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer {
            Self.topPresented(window)?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(viewModel.hasLoadedThread == contextLast, "control: the thread's emails are not read yet, unless the context comes last")

        // The names' tap while the thread's emails, or its context, are still being read: a spinner.
        chatHeader.asksReplyTo = true
        let taken = await Self.waitUntil { !chatHeader.asksReplyTo }
        #expect(taken, "control: the chat took the tap")
        try await Task.sleep(for: .milliseconds(600))
        let early = try #require(Self.topPresented(window), "the names open Reply to at the tap")
        #expect(HostedAccessibility.identifiers(in: early.view).contains(ChatReplyToSheet.loadingId), "it shows a spinner until the chat knows who the reply goes to")
        let earlyPeople = Self.replyToPeople(window)
        #expect(earlyPeople.isEmpty, "and lists nobody yet: \(earlyPeople)")
        if wait == .cancelled {
            let cancel = try #require(HostedAccessibility.elements(under: early.view).first { $0.accessibilityLabel == "Cancel" }, "the spinner has Cancel")
            #expect(cancel.accessibilityActivate(), "control: Cancel takes a tap")
            let closed = await Self.waitUntil { Self.topPresented(window) == nil }
            try #require(closed, "Cancel closes it")
        }

        // The last of what the chat needs comes in, and the open sheet lists the people.
        gate.open()
        reads.release()
        let loaded = await Self.waitUntil { viewModel.hasLoadedThread }
        try #require(loaded, "control: the thread's emails are read")
        if otherAccountsDraft {
            let members = ChatThreadView.members(of: viewModel)
            #expect(members.count == 2, "control: the second account's draft is in the thread: \(members.map(\.id))")
        }
        if wait == .cancelled {
            try await Task.sleep(for: .milliseconds(1_000))
            let late = Self.topPresented(window)
            #expect(late == nil, "closed, Reply to never comes back by itself: \(String(describing: late))")
            chatHeader.asksReplyTo = true
        }
        let listed = await Self.waitUntil { !Self.replyToPeople(window).isEmpty }
        let people = Self.replyToPeople(window)
        #expect(listed, "once the chat knows who the reply goes to, Reply to lists them: \(people)")
        if wait != .cancelled { #expect(Self.topPresented(window) === early, "in the sheet the tap opened") }
        let listsAlex = people.contains { $0.contains("Alex") }
        #expect(listsAlex, "Reply to lists who the reply goes to: \(people)")
        if otherAccountsDraft {
            let listsBlair = people.contains { $0.contains("Blair") }
            #expect(listsBlair, "everyone on the newest email, never only the draft's people: \(people)")
        }
        let listsUser = people.contains { $0.contains(Self.account) }
        #expect(!listsUser, "Reply to never lists the user: \(people)")
    }

    /// Whether the chat knows who a reply goes to, as a later read can also take it back.
    @MainActor @Observable
    final class Known {
        var isReady = false
    }

    struct LoaderHost: View {
        let known: Known

        var body: some View {
            ChatReplyToLoader(isReady: known.isReady) {
                ChatReplyToSheet(
                    replyPeople: [ChatThread.Person(address: "alex@example.com", name: "Alex Example"),
                                  ChatThread.Person(address: "blair@example.com", name: "Blair Example")],
                    target: .replyAll, searchContacts: { _ in [] }) { _, _ in }
            }
        }
    }

    @Test("Once Reply to shows its people it keeps them, with what the user picked, when a later read of the chat fails")
    func replyToKeepsItsPeople() async throws {
        try await HostedAccessibility.withAutomation {
            let known = Known()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            let controller = UIHostingController(rootView: LoaderHost(known: known))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let ids = { HostedAccessibility.identifiers(in: controller.view) }
            let waits = await Self.waitUntil { ids().contains(ChatReplyToSheet.loadingId) }
            #expect(waits, "control: a spinner until the people are known: \(ids())")
            known.isReady = true
            let blair = {
                HostedAccessibility.elements(under: controller.view).first {
                    HostedAccessibility.identifier(of: $0) == ChatReplyToSheet.personId && ($0.accessibilityLabel ?? "").contains("Blair")
                }
            }
            let shows = await Self.waitUntil { blair() != nil }
            #expect(shows, "control: then the people: \(ids())")
            #expect(blair()?.accessibilityTraits.contains(.selected) == true, "control: everyone is ticked at first")
            #expect(blair()?.accessibilityActivate() == true, "control: Blair takes a tap")
            let unticked = await Self.waitUntil { blair()?.accessibilityTraits.contains(.selected) == false }
            #expect(unticked, "control: the tap unticks Blair")
            known.isReady = false
            try await Task.sleep(for: .milliseconds(400))
            #expect(!ids().contains(ChatReplyToSheet.loadingId), "the people stay: \(ids())")
            #expect(blair()?.accessibilityTraits.contains(.selected) == false, "with what the user picked: Blair stays unticked")
        }
    }
}

/// ADR-IOS-114 decision 15 (ios#1741): who the chat's header shows before the chat's own reads.
///
/// THE SYSTEM PROPERTY pinned here: from the first frame, with only the email the open's read found
/// and the accounts the app already holds, the header shows who the reply goes to, never the user's
/// own address; the thread's context, once read, never changes who that is; a message not found
/// shows nobody. The open's read hands that email over (`MessageOpenView.resolve`).
@Suite("Chat header people before the chat's reads", .serialized, .processGlobalState)
@MainActor
struct ChatHeaderFirstFramePeopleTests {
    private static let me = Account(emailAddress: "me@example.com", displayName: "Robin Lee", provider: .gmail)

    private static func email(cc: String = "") -> MessageHeader {
        MessageHeader(
            messageId: "first1", subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
            to: "me@example.com", date: Date().addingTimeInterval(-600), snippet: "Noon?",
            folderId: MessageIdentity.folderId(accountId: "acc1", folderPath: "INBOX"),
            accountId: "acc1", folderPath: "INBOX", isInInbox: true
        ).withCc(cc)
    }

    private static func firstFrame(_ opened: MessageHeader?, accounts: [Account]) -> [ChatThread.Person] {
        let empty = ChatThreadContext()
        let thread = ChatThreadView.thread(members: [], context: empty, unreadAtOpen: [], preferredId: nil)
        return ChatThreadView.headerPeople(thread, members: [], opened: opened, context: empty, knownAccounts: accounts)
    }

    private static func settled(_ opened: MessageHeader, accounts: [Account]) -> [ChatThread.Person] {
        var context = ChatThreadContext(accounts: accounts)
        context.isLoaded = true
        let thread = ChatThreadView.thread(members: [opened], context: context, unreadAtOpen: [], preferredId: opened.id)
        return ChatThreadView.headerPeople(thread, members: [opened], opened: opened, context: context, knownAccounts: accounts)
    }

    @Test("One-to-one and group: the first frame shows who the reply goes to, never the user, and the context keeps it")
    func firstFramePeople() {
        for group in [false, true] {
            let opened = Self.email(cc: group ? "Blair Example <blair@example.com>" : "")
            let first = Self.firstFrame(opened, accounts: [Self.me]).map(\.address)
            let expected = group ? ["alex@example.com", "blair@example.com"] : ["alex@example.com"]
            #expect(first.sorted() == expected, "group \(group): the first frame's people: \(first)")
            let namesMe = first.contains("me@example.com")
            #expect(!namesMe, "group \(group): the first frame never shows the user: \(first)")
            let after = Self.settled(opened, accounts: [Self.me]).map(\.address)
            #expect(after.sorted() == first.sorted(), "group \(group): the context changes nobody: \(first) then \(after)")
        }
    }

    @Test("Before the chat's reads, the header's people come from the email the open found; none found shows nobody")
    func nothingFoundShowsNobody() {
        let none = Self.firstFrame(nil, accounts: [Self.me])
        #expect(none.isEmpty, "no email found: nobody in the header")
        let found = Self.firstFrame(Self.email(), accounts: [Self.me])
        #expect(!found.isEmpty, "control: an email found fills the header on the first frame")
    }

    @Test("Reply to lists its people only once the thread's emails, its context and every email's account are in")
    func replyToWaitsForTheAudience() {
        for thread in [false, true] {
            for context in [false, true] {
                for account in [false, true] where !(thread && context && account) {
                    let opens = ChatThreadView.knowsReplyAudience(
                        hasLoadedThread: thread, contextLoaded: context, accountsRead: account)
                    #expect(!opens, "before the audience is known nobody is listed (emails \(thread), context \(context), account \(account))")
                }
            }
        }
        let known = ChatThreadView.knowsReplyAudience(hasLoadedThread: true, contextLoaded: true, accountsRead: true)
        #expect(known, "control: with all three in, Reply to lists them")
    }

    @Test("The open's route read hands the chat the email it found")
    func routeHandsOverTheEmail() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
        var email = Self.email()
        email.rfc822MessageId = "<first-1@example.com>"
        let stored = email
        try await pool.write { db in try stored.insert(db) }
        let database = PrioritizedDatabase(pool: pool)
        let resolved = MessageOpenView.resolve(messageId: stored.id, opensInChat: true, pool: database)
        let routed = resolved.route
        #expect(routed == .chat, "control: the email opens as a chat")
        let openedId = resolved.opened?.id
        #expect(openedId == stored.id, "the chat gets the email the route read found")
        let missing = MessageOpenView.resolve(messageId: "acc1:INBOX:missing", opensInChat: true, pool: database)
        let missingOpened = missing.opened
        #expect(missingOpened == nil, "no email found: nothing handed over")
        let replaced = MessageOpenView.resolve(
            messageId: stored.id, expectedRfc822MessageId: "<replaced@example.com>", opensInChat: true, pool: database)
        let replacedOpened = replaced.opened
        #expect(replacedOpened == nil, "a row that is no longer the email searched for is not handed over")
    }
}

private extension MessageHeader {
    func withCc(_ cc: String) -> MessageHeader {
        var header = self
        header.cc = cc
        return header
    }
}
