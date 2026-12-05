/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114 decision 9, amended 2026-12-05 (ios#1742): the chat's card of one email is that
/// email alone, drawn by today's detail rendering (`MessageDetailView` with `asChatCard`).
///
/// THE SYSTEM PROPERTIES pinned here, each against the inbox detail of the same email as the
/// control (its default, unchanged):
///  1. The card shows its email and no other email of the thread; the inbox detail lists the
///     thread's emails around it.
///  2. The card offers none of the detail's row swipe actions (Archive, Delete, Read/Unread, Move);
///     the inbox detail offers them.
///  3. The card carries the chat's sideways pan (`ChatHorizontalPan`), which closes it on a swipe
///     either way (`ChatCardSwipe.closes`); the inbox detail carries none. The real drags are
///     `ChatSwipeUITests.testSidewaysSwipeOnTheCardClosesIt` and its siblings.
///  4. The close decision: a finished swipe either way past `cardSwipeCloseDistance`, or faster
///     than `swipeFlickVelocity`, closes; anything shorter and slower, or a cancelled one, does not.
@Suite("The chat's card of one email", .serialized, .processGlobalState)
@MainActor
struct ChatCardSingleMessageTests {
    private static let account = "acc-chat-card"
    private static let thread = "chat-card-thread"
    /// The thread, oldest first: each email's sender names it on screen.
    private static let senders = ["Ann Example", "Bea Example", "Cy Example"]
    /// The email the card and the detail open: the middle one, so the thread has emails both before
    /// and after it.
    private static let opened = 1
    private static let rowSwipeActions: Set<String> = ["Archive", "Delete", "Read", "Unread", "Move"]

    private static func insertThread(pool: DatabasePool) throws -> [MessageHeader] {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        let now = Date()
        var headers: [MessageHeader] = []
        for index in senders.indices {
            var header = MessageHeader(
                messageId: "card\(index)", subject: "Lunch plans", from: senders[index],
                fromAddress: "sender\(index)@example.com", to: "me@example.com",
                date: now.addingTimeInterval(TimeInterval(index - senders.count) * 600), snippet: "Body \(index)",
                folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
                accountId: account, folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = "<card-\(index)@example.com>"
            header.inReplyTo = index == 0 ? nil : "<card-\(index - 1)@example.com>"
            header.computedThreadId = thread
            header.headerComplete = true
            header.bodyComplete = true
            header.isRead = true
            let row = header
            let body = MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Body \(index)</p>")
            try pool.write { db in
                try row.insert(db)
                try body.insert(db)
            }
            headers.append(header)
        }
        return headers
    }

    /// What a hosted detail showed: the labels, the VoiceOver action names and the sideways pans.
    struct Shown {
        var labels: [String]
        var actions: [String]
        var sidewaysPans: Int
        /// How long the other emails took to show, for the inbox detail.
        var waited: Duration
    }

    /// Hosts the detail of the thread's middle email, the chat's card (`asChatCard`) or the inbox's,
    /// in a window, and reads it once it shows that email: for the inbox detail once the thread's
    /// other emails show too (or `settle` is over), for the card after `settle`, so emails that would
    /// arrive late have had the inbox detail's time to arrive.
    private func shown(asChatCard: Bool, settle: Duration) async throws -> Shown {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let headers = try Self.insertThread(pool: pool)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: NavigationStack {
            MessageDetailView(messageId: headers[Self.opened].id, asChatCard: asChatCard)
        }.environment(NavigationStore()))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let view = controller.view!
        let own = try await Self.waitUntil(within: .seconds(5)) {
            HostedAccessibility.labels(in: view).contains { $0.contains(Self.senders[Self.opened]) }
        }
        #expect(own, "control: the detail shows its own email: \(HostedAccessibility.labels(in: view).prefix(30))")
        let clock = ContinuousClock()
        let start = clock.now
        if asChatCard {
            try await Task.sleep(for: settle)
        } else {
            try await Self.waitUntil(within: settle) { Self.othersShown(in: HostedAccessibility.labels(in: view)) }
        }
        let waited = clock.now - start
        let shown = Shown(labels: HostedAccessibility.labels(in: view), actions: HostedAccessibility.actionNames(in: view),
                          sidewaysPans: Self.sidewaysPans(in: window), waited: waited)
        await queue.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
        return shown
    }

    /// Whether any email of the thread other than the opened one shows, by its sender.
    private static func othersShown(in labels: [String]) -> Bool {
        senders.indices.contains { index in index != opened && labels.contains { $0.contains(senders[index]) } }
    }

    /// The chat's sideways pans (`ChatHorizontalPan.Recognizer`) on any view under `view`.
    static func sidewaysPans(in view: UIView) -> Int {
        (view.gestureRecognizers ?? []).filter { $0 is ChatHorizontalPan.Recognizer }.count
            + view.subviews.reduce(0) { $0 + sidewaysPans(in: $1) }
    }

    /// Whether `condition` came true within `limit`.
    @discardableResult
    private static func waitUntil(within limit: Duration, _ condition: @MainActor () async throws -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await condition()
    }

    @Test("The card shows its email alone, with no row swipe actions and the sideways close; the inbox detail is unchanged")
    func cardIsTheEmailAloneAndTheInboxDetailIsUnchanged() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted detail")
        try await HostedAccessibility.withAutomation {
            // The control: the inbox detail of the same email lists the thread around it, each email
            // with its swipe actions, and has no sideways close.
            let inbox = try await shown(asChatCard: false, settle: .seconds(8))
            #expect(Self.othersShown(in: inbox.labels), "control: the inbox detail lists the thread's other emails: \(inbox.labels.prefix(40))")
            let inboxSwipes = Self.rowSwipeActions.intersection(inbox.actions)
            let inboxOffersThem = inboxSwipes.isSuperset(of: ["Archive", "Delete", "Move"])
            #expect(inboxOffersThem,
                    "control: the inbox detail offers its row swipe actions: \(inbox.actions)")
            #expect(inbox.sidewaysPans == 0, "the inbox detail has no sideways close")

            // The card, read after the time the inbox detail took for its thread, and a second more.
            let card = try await shown(asChatCard: true, settle: inbox.waited + .seconds(1))
            #expect(!Self.othersShown(in: card.labels), "the card is its email alone: \(card.labels.prefix(40))")
            let cardSwipes = Self.rowSwipeActions.intersection(card.actions)
            #expect(cardSwipes.isEmpty, "the card offers no row swipe actions: \(card.actions)")
            #expect(card.sidewaysPans == 1, "the card has the one sideways close")
        }
    }

    @Test("A finished sideways swipe either way past the distance, or a flick, closes the card; nothing shorter, slower or cancelled does")
    func closeDecision() {
        let distance = ChatViewLayout.cardSwipeCloseDistance
        let flick = ChatViewLayout.swipeFlickVelocity
        #expect(distance > 0 && flick > 0, "control: both thresholds are set")
        for sign in [CGFloat(1), -1] {
            #expect(ChatCardSwipe.closes(travel: sign * distance, velocity: 0, finished: true), "far enough, either way")
            #expect(!ChatCardSwipe.closes(travel: sign * (distance - 1), velocity: 0, finished: true), "short and slow")
            #expect(ChatCardSwipe.closes(travel: sign, velocity: sign * flick, finished: true), "a flick, either way")
            #expect(ChatCardSwipe.closes(travel: 0, velocity: -sign * flick, finished: true), "a flick back toward the start")
            #expect(!ChatCardSwipe.closes(travel: 0, velocity: sign * (flick - 1), finished: true), "short and under a flick")
            #expect(!ChatCardSwipe.closes(travel: sign * distance * 3, velocity: sign * flick * 2, finished: false),
                    "a swipe the system cancelled never closes")
        }
        #expect(ChatCardSwipe.holdId("x") != "x", "the card's swipe holds the freeze apart from a bubble's")
    }
}
