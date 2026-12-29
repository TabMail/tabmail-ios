/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The current email of a conversation, the one drawn opaque that the bottom bar's buttons act on
/// (Chat View off), after a screen opened over it has gone: it is the email in view, as before. The
/// app's own navigation, mounted; Back pops the navigation and a button's menu item is chosen, as the
/// finger does.
@Suite("After Back the bottom bar's buttons act on the email in view", .serialized, .processGlobalState)
@MainActor
struct CurrentEmailAfterBackTests {

    typealias Screen = SignalNotLostTests.Screen
    typealias Opened = LinkedEmailBackTests.Opened

    /// The conversation, newest first: the inbox's row opens Ann's.
    private static let senders = ["Ann", "Ben", "Cy"]
    private static let uids = ["Ann": "901", "Ben": "902", "Cy": "903", "Zoe": "909"]
    nonisolated private static let lines = 40

    enum Action: String, CaseIterable { case archive = "Archive", delete = "Delete", reply = "Reply" }

    @Test("Back from what was opened over a conversation: the button acts on the email in view",
          arguments: Opened.allCases, Action.allCases)
    func theButtonActsOnTheEmailInView(opened: Opened, action: Action) async throws {
        try await Self.readingBen { screen in
            try await Self.open(opened, screen)
            try await LinkedEmailBackTests.back(screen)
            #expect(Self.current(screen) == ["Ben"], "the email in view is the current one: \(Self.current(screen))")
            try await Self.act(action, on: "Ben", screen)
        }
    }

    @Test("control: without leaving the conversation the button acts on the email in view", arguments: Action.allCases)
    func withoutLeaving(action: Action) async throws {
        try await Self.readingBen { screen in try await Self.act(action, on: "Ben", screen) }
    }

    enum Change: CaseIterable { case leaves, movesToAnotherFolder, getsANewId }

    @Test("The email in view leaves the conversation or gets a new id: the button acts on an email on the screen",
          arguments: Change.allCases, [false, true])
    func theEmailInViewChanges(change: Change, covered: Bool) async throws {
        try await Self.readingBen { screen in
            if covered { try await Self.open(.linkedEmail, screen) }
            try await Self.apply(change, screen)
            if covered { try await LinkedEmailBackTests.back(screen) }
            let shown = Self.current(screen)
            #expect(shown.count == 1, "one email is the current one: \(shown), \(screen.labels)")
            let name = try #require(shown.first)
            if change == .leaves { #expect(name != "Ben", "the email that left is not the current one") }
            try await Self.act(.archive, on: name, screen)
        }
    }

    @Test("A notification shows its email: that one is the current email", arguments: ["Ann", "Cy", "Zoe"], [false, true])
    func aNotificationsEmailIsTheCurrentOne(name: String, covered: Bool) async throws {
        try await Self.readingBen { screen in
            if covered { try await Self.open(.linkedEmail, screen) }
            let uid = try #require(Self.uids[name])
            NotificationCenter.default.post(name: .proactiveNotificationTapped, object: nil,
                                            userInfo: ["messageId": uid, "accountId": screen.email.accountId])
            try await ThreadChatTests.wait { Self.current(screen) == [name] }
            try await Task.sleep(for: .seconds(1))
            #expect(Self.current(screen) == [name], "\(name)'s email is the current one: \(Self.current(screen)), \(screen.labels)")
        }
    }

    // MARK: - The finger's part

    /// Ann's email opened from the inbox, Ben's under it opened and scrolled into view.
    private static func readingBen(_ body: @MainActor (Screen) async throws -> Void) async throws {
        try await SignalNotLostTests().shown { _ in MailNavigationView().environment(StoreKitManager()) } body: { screen in
            UserDefaults.standard.set(false, forKey: ChatViewConfig.enabledKey)
            try await conversation(screen)
            try await LinkedEmailBackTests.openRow("Ann Example", screen) { current(screen) == ["Ann"] }
            try #require(current(screen) == ["Ann"], "control: the conversation is open at Ann's: \(screen.labels)")
            try await ThreadChatTests.settle()
            try await expand("Ben", screen)
            let shownList = try #require(list(screen), "control: the conversation's list")
            var offset = shownList.contentOffset.y
            for _ in 0..<40 where current(screen) != ["Ben"] {
                offset = min(offset + 120, shownList.contentSize.height + shownList.adjustedContentInset.bottom - shownList.bounds.height)
                shownList.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try await Task.sleep(for: .milliseconds(150))
            }
            try #require(current(screen) == ["Ben"], "control: Ben's email is in view: \(current(screen)), \(screen.labels)")
            try await ThreadChatTests.settle()
            try await body(screen)
            await AccountManager.shared.awaitWriteQueueDrain()
        }
    }

    /// Opens the collapsed card of `name`, bringing it into view first.
    private static func expand(_ name: String, _ screen: Screen) async throws {
        let shownList = try #require(list(screen), "control: the conversation's list")
        for _ in 0..<40 {
            let card = HostedAccessibility.elements(under: shownList).first { $0.accessibilityLabel == "\(name) Example" }
            if let card, card.accessibilityActivate() {
                // The opened card takes its height.
                try await Task.sleep(for: .seconds(2))
                return
            }
            let end = shownList.contentSize.height + shownList.adjustedContentInset.bottom - shownList.bounds.height
            shownList.setContentOffset(CGPoint(x: 0, y: min(shownList.contentOffset.y + 200, end)), animated: false)
            try await Task.sleep(for: .milliseconds(200))
        }
        Issue.record("control: \(name)'s card opens: \(screen.labels)")
    }

    private static func open(_ opened: Opened, _ screen: Screen) async throws {
        switch opened {
        case .linkedEmail:
            let zoe = MessageIdentity.headerId(accountId: screen.email.accountId, folderPath: "INBOX", messageId: "909")
            NotificationCenter.default.post(name: .emailPillTapped, object: nil, userInfo: ["realId": zoe])
            try await ThreadChatTests.wait { current(screen) == ["Zoe"] }
            try #require(current(screen) == ["Zoe"], "control: the linked email is open: \(screen.labels)")
        case .accountPage:
            NotificationCenter.default.post(name: .navigateToAccount, object: nil)
            try await ThreadChatTests.wait { LinkedEmailBackTests.showsAccountPage(screen) }
            try #require(LinkedEmailBackTests.showsAccountPage(screen), "control: the account page is open: \(screen.labels)")
        }
        try await Task.sleep(for: .seconds(1))
    }

    /// Chooses the bottom bar's `action` and checks which email it took.
    private static func act(_ action: Action, on name: String, _ screen: Screen) async throws {
        try await choose(action.rawValue, screen)
        if action == .reply {
            try await ThreadChatTests.wait { presentedLabels(screen).contains { label in senders.contains { label.contains("\($0.lowercased())@example.com") } } }
            let labels = presentedLabels(screen)
            #expect(labels.contains { $0.contains("\(name.lowercased())@example.com") }, "the reply goes to \(name): \(labels.prefix(20))")
            for other in senders where other != name {
                #expect(!labels.contains { $0.contains("\(other.lowercased())@example.com") }, "and not to \(other): \(labels.prefix(20))")
            }
            return
        }
        var moved: [String] = []
        for _ in 0..<50 where moved.isEmpty {
            await AccountManager.shared.awaitWriteQueueDrain()
            moved = try await movedUids(screen)
            if moved.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }
        let uid = try await currentUid(of: name, screen)
        #expect(moved.count == 1 && moved.first?.contains("\"\(uid)\"") == true, "\(action.rawValue) took \(moved), \(name)'s is \(uid)")
    }

    private static func movedUids(_ screen: Screen) async throws -> [String] {
        try await screen.pool.read { db in try String.fetchAll(db, sql: "SELECT messageIdsJSON FROM pendingOperation WHERE type = 'move'") }
    }

    /// The number the server knows `name`'s email by now.
    private static func currentUid(of name: String, _ screen: Screen) async throws -> String {
        name == "Ben" ? (benUid ?? "902") : try #require(uids[name])
    }
    /// Ben's number after `apply`; nil while it is the first one.
    private static var benUid: String?

    /// Opens the bottom bar's menu that offers `title` and chooses it. A menu has no items before it opens.
    private static func choose(_ title: String, _ screen: Screen) async throws {
        func buttons(_ view: UIView) -> [UIButton] { ((view as? UIButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        func actions(_ menu: UIMenu) -> [UIAction] {
            menu.children.flatMap { child in (child as? UIAction).map { [$0] } ?? (child as? UIMenu).map(actions) ?? [] }
        }
        var offered: [String] = []
        for button in buttons(LinkedEmailBackTests.page(screen)) where button.bounds.size == barButton {
            button.performPrimaryAction()
            try await ThreadChatTests.wait { button.menu.map { !actions($0).isEmpty } == true }
            let items = button.menu.map(actions) ?? []
            offered += items.map(\.title)
            let item = items.first { $0.title == title }
            button.contextMenuInteraction?.dismissMenu()
            try await Task.sleep(for: .seconds(1))
            if let item {
                item.performWithSender(button, target: nil)
                try await ThreadChatTests.settle()
                return
            }
        }
        Issue.record("control: the bottom bar offers \(title): \(offered)")
    }
    /// The bottom bar's round buttons, by their size.
    private static let barButton = CGSize(width: 56, height: 56)

    private static func presentedLabels(_ screen: Screen) -> [String] {
        guard let shown = screen.window.rootViewController?.presentedViewController?.view else { return [] }
        return HostedAccessibility.elements(under: shown).map { ($0.accessibilityLabel ?? "") + " " + ($0.accessibilityValue ?? "") }
    }

    /// The senders whose card is the current one, as VoiceOver tells it.
    private static func current(_ screen: Screen) -> Set<String> {
        guard let shownList = list(screen) else { return [] }
        var found: Set<String> = []
        // The cells on screen: a card that left keeps its elements for a while.
        for element in shownList.visibleCells.flatMap({ HostedAccessibility.elements(under: $0) }) where element.accessibilityTraits.contains(.selected) {
            for name in uids.keys where (element.accessibilityLabel ?? "").contains("\(name) Example") { found.insert(name) }
        }
        return found
    }

    /// The list of the page on top.
    private static func list(_ screen: Screen) -> UICollectionView? {
        func find(_ view: UIView) -> UICollectionView? { (view as? UICollectionView) ?? view.subviews.lazy.compactMap(find).first }
        return find(LinkedEmailBackTests.page(screen))
    }

    // MARK: - The emails

    private static func email(_ name: String, uid: String, folder: String = "INBOX", minutesAgo: Int) -> MessageHeader {
        let older = senders.firstIndex(of: name).flatMap { $0 + 1 < senders.count ? senders[$0 + 1] : nil }
        var header = ThreadChatTests.header(
            uid, folder: folder, from: "\(name) Example", rfc: rfc(name), inReplyTo: older.map(rfc),
            thread: name == "Zoe" ? "other-thread" : "signal-thread", minutesAgo: minutesAgo)
        header.fromAddress = "\(name.lowercased())@example.com"
        header.headerComplete = true
        header.bodyComplete = true
        header.isRead = true
        header.observedUidValidity = 7
        return header
    }

    private static func rfc(_ name: String) -> String { name == "Ann" ? "signal-1@example.com" : "\(name.lowercased())-1@example.com" }

    nonisolated private static func save(_ header: MessageHeader, _ db: Database) throws {
        let name = header.from.prefix { $0 != " " }
        try header.save(db)
        let html = (0..<lines).map { "<p>Line \($0) from \(name)</p>" }.joined()
        try MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: html).save(db)
    }

    private static func conversation(_ screen: Screen) async throws {
        benUid = nil
        try await screen.wait { screen.showsRow }
        try FolderEpochTestFixture.insertFolder(accountId: screen.email.accountId, path: "Trash", role: .trash, pool: screen.pool)
        let rows = [email("Ann", uid: "901", minutesAgo: 5), email("Ben", uid: "902", minutesAgo: 60),
                    email("Cy", uid: "903", minutesAgo: 120), email("Zoe", uid: "909", minutesAgo: 3)]
        try await screen.pool.write { db in
            for row in rows { try save(row, db) }
            try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = 7")
        }
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        try await screen.wait { screen.shows("Zoe Example") }
        try await ThreadChatTests.settle()
    }

    /// What a sync, another device or the assistant does to Ben's email meanwhile.
    private static func apply(_ change: Change, _ screen: Screen) async throws {
        let old = email("Ben", uid: "902", minutesAgo: 60)
        let next: MessageHeader? = switch change {
        case .leaves: nil
        case .movesToAnotherFolder: email("Ben", uid: "55", folder: "Archive", minutesAgo: 60)
        case .getsANewId: email("Ben", uid: "977", minutesAgo: 60)
        }
        benUid = next?.messageId
        try await screen.pool.write { db in
            _ = try MessageHeader.deleteOne(db, key: old.id)
            if let next { try save(next, db) }
        }
        if let next {
            MailPointerMoves.publish(MailPointerMoves([.row(HeaderRekeyRecord(
                oldHeaderId: old.id, newHeaderId: next.id, newProviderMessageId: next.messageId,
                newObservedUidValidity: 7, carriesProviderAuthority: true, sendsFollow: true, stableIds: nil))]))
        }
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        // As a merge does after it wrote: the open conversation reads its emails again.
        NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
        try await Task.sleep(for: .seconds(2))
    }
}
