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
/// names the user. One-to-one and group.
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

        var duringPush: [[String]] = []
        var bubbleDuringPush = false
        while nav.transitionCoordinator != nil, duringPush.count < 400 {
            duringPush.append(names())
            bubbleDuringPush = bubbleDuringPush || showsBubble()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(duringPush.count >= 3, "control: the push was sampled while it ran (\(duringPush.count) samples)")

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
}
