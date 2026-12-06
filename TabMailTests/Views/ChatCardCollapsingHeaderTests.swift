/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114 decision 9: the chat's card of one email (`MessageDetailView` with `asChatCard`, in
/// the sheet's own `NavigationStack`, as `ChatThreadView` presents it).
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. The card has no bar of its own: no navigation bar with the subject above the email.
///  2. At rest the card shows the email's full header (sender, To, tag, subject) and no collapsed
///     header.
///  3. Once the email's subject has scrolled up out of the list, the header collapses to one line
///     of sender and time (`ChatCardCollapsedHeader`), pinned at the list's top, above the scrolling
///     body: not while the subject's bottom is still in the list, and no longer once the list is
///     scrolled back to its top.
/// The detail opened with the chat view off (no `asChatCard`) is the control: it keeps its subject
/// in its navigation bar and never shows the collapsed header.
@Suite("The chat's card: no subject bar, a header that collapses on scroll", .serialized, .processGlobalState)
@MainActor
struct ChatCardCollapsingHeaderTests {
    private static let account = "acc-card-header"
    private static let subject = "Quarterly garden plan"
    private static let sender = "Ann Example"
    private static let collapsed = ChatCardCollapsedHeader.accessibilityIdentifier
    /// What the detail shows while its body loads (the skeleton and the body's placeholder).
    private static let loading = "Loading message"

    private static func insertEmail(pool: DatabasePool) throws -> MessageHeader {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        var header = MessageHeader(
            messageId: "card-header", subject: subject, from: sender,
            fromAddress: "ann@example.com", to: "me@example.com",
            date: Date().addingTimeInterval(-600), snippet: "See you there",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<card-header@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = true
        let row = header
        // Long enough to scroll the subject well out of the card.
        let paragraphs = (1...40).map { "<p>Paragraph \($0) of the plan for the garden.</p>" }.joined()
        let body = MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: paragraphs)
        try pool.write { db in
            try row.insert(db)
            try body.insert(db)
        }
        return header
    }

    /// What a hosted detail showed at rest, and after its list scrolled down.
    struct Shown {
        var restLabels: [String]
        var restBar: Bool
        var restCollapsed: Bool
        var scrolledCollapsed: [String]
        var scrolledBy: CGFloat
        /// After the scroll, the subject's bottom was above the list's visible top (the scroll
        /// really moved the header out).
        var subjectAwayAfterScroll: Bool
        /// The collapsed header's top, less the list's visible top, while it shows.
        var collapsedTopOffset: CGFloat?
        /// The subject's bottom just inside the list's top: whether the collapsed header shows.
        var collapsedJustInside: Bool
        /// The subject's bottom just above the list's top: whether the collapsed header shows.
        var collapsedJustAbove: Bool
        /// Scrolled back to the list's top: whether the collapsed header shows.
        var collapsedBackAtTop: Bool
        /// The email's date.
        var date: Date
        /// The subject's bottom at rest, and the list's visible top (both in the window).
        var restSubjectBottom: CGFloat
        var visibleTop: CGFloat
        /// Scrolling down in finger-sized steps, the subject's bottom less the list's top at the
        /// first step that showed the collapsed header (`nil`: none did).
        var collapseStartsAt: CGFloat?
    }

    private func shown(asChatCard: Bool) async throws -> Shown {
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        do {
            let shown = try await hostedShown(asChatCard: asChatCard)
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            return shown
        } catch {
            await queue.clearForTesting()
            await queue.setDispatchSuppressedForTesting(false)
            throw error
        }
    }

    private func hostedShown(asChatCard: Bool) async throws -> Shown {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let email = try Self.insertEmail(pool: pool)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let detail = NavigationStack {
            MessageDetailView(messageId: email.id, expectedRfc822MessageId: email.rfc822MessageId,
                              asChatCard: asChatCard)
        }.environment(NavigationStore())
        defer {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        let view: UIView
        if asChatCard {
            // The card as the chat shows it: a real sheet at the chat's one card detent, its top well
            // below the status bar (presentation, detent and floating inset included).
            let host = UIHostingController(rootView: CardSheetHost(detail: detail))
            window.rootViewController = host
            window.makeKeyAndVisible()
            let presented = try await Self.waitUntil(within: .seconds(5)) { host.presentedViewController != nil }
            #expect(presented, "control: the card is presented as a sheet")
            view = try #require(host.presentedViewController?.view, "control: the sheet has its view")
        } else {
            // The chat-off detail, as a control, below the window's top with no top safe area.
            let controller = UIHostingController(rootView: detail)
            let container = UIViewController()
            window.rootViewController = container
            container.addChild(controller)
            controller.view.frame = CGRect(x: 0, y: Self.sheetTop, width: 393, height: 852 - Self.sheetTop)
            container.view.addSubview(controller.view)
            controller.didMove(toParent: container)
            window.makeKeyAndVisible()
            view = controller.view
        }
        let own = try await Self.waitUntil(within: .seconds(5)) {
            HostedAccessibility.labels(in: view).contains { $0.contains(Self.sender) }
        }
        #expect(own, "control: the detail shows its email: \(HostedAccessibility.labels(in: view).prefix(30))")
        // The bar's title is a toolbar item, and the body's height lands a moment after the header.
        try await Task.sleep(for: .seconds(1))
        let restLabels = HostedAccessibility.labels(in: view)
        let restBar = Self.barShows(in: window)
        let restCollapsed = HostedAccessibility.identifiers(in: view).contains(Self.collapsed)

        // Scroll the email's list down, as a finger would, well past its header. The body loads
        // first (a cold web view takes a while), so the list is tall enough to scroll that far.
        let list = try #require(Self.firstScrollView(in: view), "control: the detail has its list")
        let tall = try await Self.waitUntil(within: .seconds(15)) {
            list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom >= list.bounds.height * 0.6
        }
        #expect(tall, "control: the detail's list can scroll its header out: content \(list.contentSize.height), list \(list.bounds.height)")
        // Until the body has loaded, its layout re-pins the email to the list's top (the open
        // anchor: a scroll set from code is not the user taking control), which would undo the
        // scroll below. So the scroll waits for the body, as a finger would.
        let loaded = try await Self.waitUntil(within: .seconds(15)) {
            !HostedAccessibility.labels(in: view).contains { $0.contains(Self.loading) }
        }
        #expect(loaded, "control: the detail's body has loaded: \(HostedAccessibility.labels(in: view).prefix(30))")
        try await Task.sleep(for: .milliseconds(500))
        // The subject's bottom at rest, read once while the list has not moved: every later place
        // follows from the list's offset (accessibility frames read right after a jump can be stale).
        let subjectNow = try #require(Self.subjectBottom(in: view), "control: the header shows its subject")
        let restSubjectBottom = subjectNow + list.contentOffset.y + list.adjustedContentInset.top
        let target = min(list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom,
                         list.bounds.height * 0.6)
        list.setContentOffset(CGPoint(x: 0, y: target - list.adjustedContentInset.top), animated: false)
        try await Self.waitUntil(within: .seconds(2)) {
            HostedAccessibility.identifiers(in: view).contains(Self.collapsed)
        }
        let scrolledCollapsed = HostedAccessibility.labelsAndValues(of: Self.collapsed, in: view).compactMap(\.label)
        let visibleTop = Self.visibleTop(of: list)
        let subjectAwayAfterScroll = restSubjectBottom - (list.contentOffset.y + list.adjustedContentInset.top) < visibleTop
        let collapsedTopOffset = Self.collapsedFrame(in: view).map { $0.minY - visibleTop }

        // Where the header collapses: back at the top, then down in finger-sized steps, the
        // subject's bottom (less the list's top) at the first step that shows the collapsed header.
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
        try await Task.sleep(for: .milliseconds(300))
        var collapseStartsAt: CGFloat?
        var offset: CGFloat = 0
        while collapseStartsAt == nil, restSubjectBottom - offset > visibleTop - Self.sweepDepth {
            offset += Self.fingerStep
            list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top + offset), animated: false)
            try await Task.sleep(for: .milliseconds(30))
            if HostedAccessibility.identifiers(in: view).contains(Self.collapsed) {
                collapseStartsAt = restSubjectBottom - offset - visibleTop
            }
        }

        // The subject's bottom just inside the list's top, then just above it.
        let edge = ChatCardCollapsingHeaderTests.boundaryMargin
        try await Self.placeSubjectBottom(at: visibleTop + edge, restBottom: restSubjectBottom, list: list)
        let collapsedJustInside = HostedAccessibility.identifiers(in: view).contains(Self.collapsed)
        try await Self.placeSubjectBottom(at: visibleTop - edge, restBottom: restSubjectBottom, list: list)
        let collapsedJustAbove = HostedAccessibility.identifiers(in: view).contains(Self.collapsed)

        // Back to the list's top.
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
        try await Task.sleep(for: .milliseconds(500))
        let collapsedBackAtTop = HostedAccessibility.identifiers(in: view).contains(Self.collapsed)
        return Shown(restLabels: restLabels, restBar: restBar, restCollapsed: restCollapsed,
                     scrolledCollapsed: scrolledCollapsed, scrolledBy: target,
                     subjectAwayAfterScroll: subjectAwayAfterScroll, collapsedTopOffset: collapsedTopOffset,
                     collapsedJustInside: collapsedJustInside, collapsedJustAbove: collapsedJustAbove,
                     collapsedBackAtTop: collapsedBackAtTop, date: email.date,
                     restSubjectBottom: restSubjectBottom, visibleTop: visibleTop, collapseStartsAt: collapseStartsAt)
    }

    /// Where the chat-off control's detail starts in the window: below the status bar.
    private static let sheetTop: CGFloat = 120
    /// A screen that presents `detail` as the chat presents its card: a sheet with its one detent.
    private struct CardSheetHost<Detail: View>: View {
        let detail: Detail

        var body: some View {
            Color.clear.sheet(isPresented: .constant(true)) {
                detail.presentationDetents([.fraction(ChatViewLayout.cardHeightFraction)])
            }
        }
    }

    /// How far inside or above the list's top the boundary cases put the subject's bottom.
    private static let boundaryMargin: CGFloat = 20
    /// How far the collapsed header's top may sit from the list's visible top.
    private static let pinTolerance: CGFloat = 2

    /// The list's visible top, in the window: its top edge below its top inset.
    private static func visibleTop(of list: UIScrollView) -> CGFloat {
        list.convert(CGPoint(x: 0, y: list.contentOffset.y + list.adjustedContentInset.top), to: nil).y
    }

    /// The bottom of the header's subject, in the window: the lowest element showing it (the
    /// chat-off detail also shows it in its bar, above).
    private static func subjectBottom(in view: UIView) -> CGFloat? {
        HostedAccessibility.elements(under: view)
            .filter { ($0.accessibilityLabel ?? "").contains(subject) }
            .map(\.accessibilityFrame)
            .max { $0.minY < $1.minY }?.maxY
    }

    private static func collapsedFrame(in view: UIView) -> CGRect? {
        HostedAccessibility.elements(under: view)
            .first { HostedAccessibility.identifier(of: $0) == collapsed }?.accessibilityFrame
    }

    /// Scrolls `list` from its top, in finger-sized steps, so the header's subject, whose bottom is
    /// at `restBottom` (in the window) with the list at its top, ends at `bottom`, and lets the
    /// header settle.
    private static func placeSubjectBottom(at bottom: CGFloat, restBottom: CGFloat, list: UIScrollView) async throws {
        let top = -list.adjustedContentInset.top
        list.setContentOffset(CGPoint(x: 0, y: top), animated: false)
        try await Task.sleep(for: .milliseconds(300))
        let distance = restBottom - bottom
        var moved: CGFloat = 0
        while moved < distance {
            moved = min(distance, moved + fingerStep)
            list.setContentOffset(CGPoint(x: 0, y: top + moved), animated: false)
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(500))
    }

    /// One step of a scroll as a finger moves it.
    private static let fingerStep: CGFloat = 5
    /// How far above the list's top the sweep looks for the collapse.
    private static let sweepDepth: CGFloat = 200

    private static func barShows(in view: UIView) -> Bool {
        navigationBars(in: view).contains { !$0.isHidden && $0.alpha > 0 && $0.bounds.height > 0 }
    }

    private static func navigationBars(in view: UIView) -> [UINavigationBar] {
        var found: [UINavigationBar] = []
        if let bar = view as? UINavigationBar { found.append(bar) }
        for child in view.subviews { found += navigationBars(in: child) }
        return found
    }

    /// The email list's scroll view: the first one tall enough to be the list, not a body's web view.
    private static func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UICollectionView { return scroll }
        for child in view.subviews {
            if let found = firstScrollView(in: child) { return found }
        }
        return nil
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

    @Test("The card has no subject bar, its full header at rest, and one line of sender and time once scrolled; the chat-off detail keeps its bar")
    func cardHeaderCollapses() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted detail")
        try await HostedAccessibility.withAutomation {
            // The control: the detail with the chat view off.
            let detail = try await shown(asChatCard: false)
            #expect(detail.restBar, "control: the chat-off detail shows its navigation bar")
            let detailSubjects = detail.restLabels.filter { $0.contains(Self.subject) }.count
            #expect(detailSubjects >= 2, "control: the chat-off detail shows the subject in its bar and its header: \(detail.restLabels.prefix(30))")
            #expect(detail.subjectAwayAfterScroll, "control: the scroll took the chat-off detail's subject out of the list (subject at rest \(detail.restSubjectBottom), list top \(detail.visibleTop), scrolled by \(detail.scrolledBy))")
            let detailEverCollapsed = detail.restCollapsed || !detail.scrolledCollapsed.isEmpty
                || detail.collapsedJustAbove || detail.collapsedJustInside || detail.collapsedBackAtTop
                || detail.collapseStartsAt != nil
            #expect(!detailEverCollapsed, "the chat-off detail never shows the collapsed header (scrolled by \(detail.scrolledBy))")

            let card = try await shown(asChatCard: true)
            #expect(!card.restBar, "the card shows no navigation bar")
            let cardSubjects = card.restLabels.filter { $0.contains(Self.subject) }.count
            #expect(cardSubjects == 1, "at rest the card shows the subject once, in its header: \(card.restLabels.prefix(30))")
            #expect(card.restLabels.contains { $0.contains(Self.sender) }, "at rest the card shows the sender")
            #expect(!card.restCollapsed, "at rest the card shows no collapsed header")
            #expect(card.scrolledCollapsed.count == 1, "scrolled, the card shows its collapsed header (scrolled by \(card.scrolledBy))")
            guard card.scrolledCollapsed.count == 1 else { return }
            #expect(card.scrolledCollapsed[0].contains(Self.sender), "the collapsed header names the sender: \(card.scrolledCollapsed)")
            #expect(!card.scrolledCollapsed[0].contains(Self.subject), "the collapsed header is sender and time, not the subject")
            let time = MessageViewHelpers.formatShortDate(card.date)
            #expect(card.scrolledCollapsed[0].contains(time), "the collapsed header shows the time \(time): \(card.scrolledCollapsed)")
            #expect(card.subjectAwayAfterScroll, "control: the scroll took the card's subject out of the list")
            let pinned = card.collapsedTopOffset.map { abs($0) <= Self.pinTolerance } ?? false
            #expect(pinned, "the collapsed header is pinned at the list's top: offset \(String(describing: card.collapsedTopOffset))")
            let startsAtTheTop = card.collapseStartsAt.map { abs($0) <= Self.boundaryMargin } ?? false
            #expect(startsAtTheTop, "scrolled down, the header collapses as the subject's bottom passes the list's top: at \(String(describing: card.collapseStartsAt))")
            #expect(!card.collapsedJustInside, "with the subject's bottom still in the list, the header stays full")
            #expect(card.collapsedJustAbove, "with the subject's bottom just above the list's top, the header collapses (subject at rest \(card.restSubjectBottom), list top \(card.visibleTop), collapse starts at \(String(describing: card.collapseStartsAt)))")
            #expect(!card.collapsedBackAtTop, "scrolled back to the top, the full header returns")
        }
    }
}
