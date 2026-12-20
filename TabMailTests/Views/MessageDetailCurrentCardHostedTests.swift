/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The inbox detail of a thread, hosted in a navigation stack and scrolled the way a finger would.
/// The current card, the one the chat talks about, is drawn opaque and carries VoiceOver's selected
/// trait. At each stop it must be the card with the most of its frame inside the list's visible band:
/// from the navigation bar's bottom to the window's bottom safe area. The oracle is built from the
/// list itself (each card's cell frame) and the bar's own frame, never from the view's code (#1793:
/// the band counted the bar twice, so a card just below the bar counted for nothing).
@Suite("The detail's current card, hosted", .serialized, .processGlobalState)
@MainActor
struct MessageDetailCurrentCardHostedTests {
    private static let account = "acc-current-card"
    private static let thread = "current-card-thread"
    /// The thread, oldest first: each email's sender names it on screen.
    private static let senders = ["Ann Example", "Bea Example", "Cy Example", "Dee Example", "Eve Example"]
    /// The email the detail opens.
    private static let opened = 0
    /// Lines in each email's body, so each expanded card is tall enough for a stop where one card
    /// fills the band's top while another fills the rest.
    private static let bodyLines = 14
    /// A stop is checked only when its winner leads the runner-up by this much: more than the 12
    /// points a card's row insets add to its cell's frame, which the oracle reads.
    private static let margin: CGFloat = 24
    /// The smaller of the two extra heights the band was pushed down by, measured hosted (64 and
    /// 116 points): the control counts a stop only if a band that much lower names another card by
    /// the margin. Such a stop exists only while the winner leads by between `margin` and this
    /// minus `margin`, so the sweep's step is kept below that window.
    private static let measuredDoubleCount: CGFloat = 64
    private static let sweepStep: CGFloat = 8

    private static func insertThread(pool: DatabasePool) throws -> [MessageHeader] {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        let now = Date()
        var headers: [MessageHeader] = []
        for index in senders.indices {
            var header = MessageHeader(
                messageId: "current\(index)", subject: "Trip notes", from: senders[index],
                fromAddress: "sender\(index)@example.com", to: "me@example.com",
                date: now.addingTimeInterval(TimeInterval(index - senders.count) * 600), snippet: "Notes \(index)",
                folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
                accountId: account, folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = "<current-\(index)@example.com>"
            header.inReplyTo = index == 0 ? nil : "<current-\(index - 1)@example.com>"
            header.computedThreadId = thread
            header.headerComplete = true
            header.bodyComplete = true
            header.isRead = true
            let row = header
            let html = (0..<bodyLines).map { "<p>Line \($0) of the notes from email \(index).</p>" }.joined()
            let body = MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: html)
            try pool.write { db in
                try row.insert(db)
                try body.insert(db)
            }
            headers.append(header)
        }
        return headers
    }

    @Test("The current card is the one that fills the visible list, not one hidden under the bar")
    func currentCardFollowsTheVisibleBand() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted detail")
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        var failure: Error?
        do {
            try await HostedAccessibility.withAutomation { try await body() }
        } catch {
            failure = error
        }
        await queue.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
        if let failure { throw failure }
    }

    private func body() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let headers = try Self.insertThread(pool: pool)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: NavigationStack {
            MessageDetailView(messageId: headers[Self.opened].id, asChatCard: false)
        }.environment(NavigationStore()))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let view = try #require(controller.view)

        let opened = Self.senders[Self.opened]
        let openedShown = try await Self.waitFor(within: .seconds(8)) {
            HostedAccessibility.labels(in: view).contains { $0.contains(opened) } ? true : nil
        }
        #expect(openedShown != nil, "control: the detail shows the opened email: \(HostedAccessibility.labels(in: view).prefix(30))")
        // Let the opening anchor and the thread's other emails settle.
        try await Task.sleep(for: .seconds(2))

        let list = try #require(Self.collectionView(in: view), "control: the detail has its list")
        let bar = try #require(Self.navigationBars(in: window).first { !$0.isHidden && $0.bounds.height > 0 },
                               "control: the detail shows its navigation bar")
        let start = -list.adjustedContentInset.top
        // Only expanded cards can be the current card, and the thread's other emails open
        // collapsed: expand each with its sender's tap target, as a reader would.
        var expanded: Set<String> = []
        var offset = start
        while true {
            list.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            try await Task.sleep(for: .milliseconds(300))
            for element in HostedAccessibility.elements(under: list) {
                guard let label = element.accessibilityLabel, label != opened, Self.senders.contains(label),
                      !expanded.contains(label) else { continue }
                if element.accessibilityActivate() {
                    expanded.insert(label)
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            let end = Self.maxOffset(list)
            if offset >= end { break }
            offset = min(offset + 200, end)
        }
        #expect(expanded.count == Self.senders.count - 1, "control: every other email was expanded: \(expanded.sorted())")
        // Let the expanded bodies take their heights.
        try await Task.sleep(for: .seconds(2))

        list.setContentOffset(CGPoint(x: 0, y: start), animated: false)
        try await Task.sleep(for: .milliseconds(500))
        let atRest = try await Self.waitFor(within: .seconds(2)) { Self.selected(in: list).count == 1 ? true : nil }
        #expect(atRest != nil, "control: exactly one card is selected at rest: \(Self.selected(in: list))")

        let scrollable = Self.maxOffset(list)
        #expect(scrollable > 1200, "control: the expanded thread scrolls: \(scrollable)")

        var checked = 0
        var oldBandDiffers = 0
        offset = start
        while offset <= scrollable {
            list.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            try await Task.sleep(for: .milliseconds(150))
            let band = (top: bar.convert(bar.bounds, to: nil).maxY, bottom: window.bounds.height - window.safeAreaInsets.bottom)
            let cards = Self.cardExtents(in: list)
            let visible = cards.mapValues { max(0, min($0.maxY, band.bottom) - max($0.minY, band.top)) }
            let lowered = cards.mapValues { max(0, min($0.maxY, band.bottom) - max($0.minY, band.top + Self.measuredDoubleCount)) }
            let ranked = visible.sorted { $0.value > $1.value }
            if ranked.count >= 2, ranked[0].value - ranked[1].value >= Self.margin {
                let want = ranked[0].key
                let shown = try await Self.waitFor(within: .seconds(1)) {
                    Self.selected(in: list) == [want] ? want : nil
                }
                #expect(shown == want, "at offset \(Int(offset)) the selected card is \(Self.selected(in: list)), expected \(want); visible \(visible.mapValues { Int($0) }); band \(Int(band.top))..\(Int(band.bottom))")
                checked += 1
                let old = lowered.sorted { $0.value > $1.value }
                if old.count >= 2, old[0].key != want, old[0].value - old[1].value >= Self.margin {
                    oldBandDiffers += 1
                }
            }
            offset += Self.sweepStep
        }
        #expect(checked >= 5, "control: enough stops were checked: \(checked)")
        #expect(oldBandDiffers >= 1, "control: some checked stop is one a band pushed down by the bar's height reads wrong: \(oldBandDiffers)")
    }

    /// The list's largest content offset.
    private static func maxOffset(_ list: UICollectionView) -> CGFloat {
        list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
    }

    /// Each card's cell frame in the window, by the sender it shows. Only cells on screen are read;
    /// a card off screen has no visible part.
    private static func cardExtents(in list: UICollectionView) -> [String: CGRect] {
        var extents: [String: CGRect] = [:]
        for cell in list.visibleCells {
            let labels = HostedAccessibility.elements(under: cell).compactMap(\.accessibilityLabel)
            let named = senders.filter { sender in labels.contains { $0.contains(sender) } }
            guard named.count == 1, let sender = named.first else { continue }
            let frame = cell.convert(cell.bounds, to: nil)
            extents[sender] = extents[sender].map { $0.union(frame) } ?? frame
        }
        return extents
    }

    /// The senders whose card carries the selected trait.
    private static func selected(in list: UICollectionView) -> Set<String> {
        var found: Set<String> = []
        for element in HostedAccessibility.elements(under: list) where element.accessibilityTraits.contains(.selected) {
            let label = element.accessibilityLabel ?? ""
            for sender in senders where label.contains(sender) { found.insert(sender) }
        }
        return found
    }

    private static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews {
            if let found = collectionView(in: child) { return found }
        }
        return nil
    }

    private static func navigationBars(in view: UIView) -> [UINavigationBar] {
        var found: [UINavigationBar] = []
        if let bar = view as? UINavigationBar { found.append(bar) }
        for child in view.subviews { found += navigationBars(in: child) }
        return found
    }

    /// The first non-nil value of `probe` within `limit`.
    private static func waitFor<T>(within limit: Duration, _ probe: @MainActor () async throws -> T?) async throws -> T? {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if let value = try await probe() { return value }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await probe()
    }
}
