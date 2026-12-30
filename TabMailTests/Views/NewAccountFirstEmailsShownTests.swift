/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The first emails of an account the user has just added, in the inbox they come back to.
///
/// THE SYSTEM PROPERTY pinned here: once the new account's first sync has stored its emails, the open inbox shows them
/// without another gesture and without waiting for the next poll.
///
/// Real: the app's own add (`addIMAPAccount`), its first sync, IDLE, the inbox screen with its own sync. Made up: the
/// mail servers, which hold their folder list and their first emails back as a slow server would.
/// The 300 s poll and the start's own reads are taken out, so what shows the emails is the add or the screen.
@Suite("A new account's first emails in the open inbox", .serialized, .processGlobalState)
@MainActor
struct NewAccountFirstEmailsShownTests {
    struct Case: Sendable, CustomTestStringConvertible {
        /// The new account is the second one; otherwise it is the only one.
        let second: Bool
        /// Seconds from the return to the inbox until the server names its folders.
        let foldersAfter: Double
        /// Emails in the new account's inbox. The newest ten are unread, all older ones read.
        let emails: Int
        var testDescription: String { "\(second ? "second" : "only") account, folders after \(foldersAfter) s, \(emails) emails" }
    }

    @Test("The open inbox shows a new account's first emails when its first sync has stored them", arguments: [
        Case(second: true, foldersAfter: 0.2, emails: 6),
        Case(second: true, foldersAfter: 3, emails: 6),
        Case(second: true, foldersAfter: 3, emails: 160),
        Case(second: false, foldersAfter: 0.2, emails: 6),
        Case(second: false, foldersAfter: 3, emails: 6),
    ])
    func firstEmailsAreShown(_ example: Case) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted inbox")
        try await HostedAccessibility.withAutomation {
            try await ForegroundStartEffectTests().withWorld(realIdle: true) { world in
                try await body(example, world)
            }
        }
    }

    private func body(_ example: Case, _ world: ForegroundStartEffectTests.World) async throws {
        // Every IDLE is real, also one that starts while the add still runs. Stage 1 and the poll stay out.
        world.scheduler.foregroundWorkHook = { !$0.hasPrefix("IDLE") }
        world.scheduler.startForegroundPolling()
        let log = Log()
        func eventually(_ seconds: Double, _ condition: () async -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if await condition() { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return await condition()
        }

        if example.second {
            world.server.setMessages((1...3).map { Self.message(uid: $0, of: 3, name: "First") }, in: "INBOX")
            let first = try await world.addThroughSetup()
            let stored = await eventually(20) { world.inboxUIDs(first).count == 3 }
            try #require(stored, "control: the first account's emails are stored")
            await AccountManager.shared.syncEngine.oneSyncAtATime(accountId: first.id) { @Sendable in }
        }

        // The user adds the account and is back in the inbox before the server has named its folders.
        let server = FakeIMAPServer(mailboxes: [
            "INBOX": (1...example.emails).map { Self.message(uid: $0, of: example.emails, name: "New") }])
        try server.start()
        defer {
            server.releaseHeldCommand(containing: "LIST")
            server.releaseHeldCommand(containing: "ENVELOPE")
            server.stop()
        }
        if example.emails > 10 {
            for uid in 1...(example.emails - 10) { server.setFlags(["\\Seen"], in: "INBOX", uid: uid) }
        }
        server.holdNextCommand(containing: "LIST")
        server.holdNextCommand(containing: "ENVELOPE")
        let added = try await AccountManager.shared.addIMAPAccount(
            displayName: "New account fixture", email: "new-\(UUID().uuidString.prefix(8))@example.com",
            username: server.username, password: server.password, imapHost: "127.0.0.1", imapPort: server.port,
            smtpHost: "127.0.0.1", smtpPort: server.port)
        world.accounts.append(added)
        log.note("the add returned")

        let folders = try await world.pool.read { db in
            try Folder.filter(Column("role") == FolderRole.inbox.rawValue).fetchAll(db)
        }
        try #require(!folders.contains { $0.accountId == added.id }, "control: the new account has no inbox yet")
        let store = NavigationStore()
        store.folders = folders
        let root = NavigationStack {
            InboxView(title: "Inbox", folders: folders, selection: .unified(.inbox),
                      selectedMessageId: .constant(nil), pushedMessageId: .constant(nil), replyStartId: .constant(nil))
        }
        .environment(store)
        .environment(\.hasTabMailSession, true)
        let controller = UIHostingController(rootView: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        log.note("the inbox is open")
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                log.note("inbox signal")
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func shown() -> String { HostedAccessibility.labels(in: controller.view).joined(separator: "\n") }
        let newest = "New subject \(example.emails) end"

        try await Task.sleep(for: .seconds(example.foldersAfter))
        server.releaseHeldCommand(containing: "LIST")
        log.note("the server names its folders")
        let hasInbox = await eventually(20) {
            let count = try? await world.pool.read { db in
                try Folder.filter(Column("accountId") == added.id && Column("role") == FolderRole.inbox.rawValue).fetchCount(db)
            }
            return count == 1
        }
        try #require(hasInbox, "control: the new account's inbox is stored: \(log.lines)")
        log.note("the new inbox is stored")
        let reads = await eventually(20) { server.isHoldingCommand(containing: "ENVELOPE") }
        try #require(reads, "control: the first sync asks for the emails: \(log.lines)")
        // Longer than the list waits after a signal: one that came before the emails can't show them.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(world.inboxUIDs(added).isEmpty, "control: no email is stored before the server sends them")
        server.releaseHeldCommand(containing: "ENVELOPE")
        log.note("the server sends the emails")
        let stored = await eventually(20) { world.inboxUIDs(added).contains(String(example.emails)) }
        try #require(stored, "control: the newest email is stored: \(log.lines)")
        log.note("the newest email is stored, shown \(shown().contains(newest))")

        let isShown = await eventually(20) { shown().contains(newest) }
        log.note(isShown ? "SHOWN" : "NOT shown after 20 s")
        if !isShown {
            // Control: the emails are there, only the reload is missing.
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let afterSignal = await eventually(5) { shown().contains(newest) }
            #expect(afterSignal, "control: a signal shows them: \(shown().prefix(600))")
            log.note("after a signal shown \(afterSignal)")
        }
        #expect(isShown, "the new account's stored emails stay off the open inbox: \(log.lines)")
        await AccountManager.shared.awaitWriteQueueDrain()
    }

    /// What happened, with the seconds since the start.
    @MainActor private final class Log {
        private let start = ContinuousClock.now
        private(set) var lines: [String] = []

        func note(_ text: String) {
            let passed = (ContinuousClock.now - start).components
            let seconds = Double(passed.seconds) + Double(passed.attoseconds) / 1e18
            lines.append(String(format: "%.2f s ", seconds) + text)
        }
    }

    private static func message(uid: Int, of count: Int, name: String) -> FakeIMAPServer.Message {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let date = formatter.string(from: Date().addingTimeInterval(-Double(count - uid + 1) * 60))
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
            From: \(name) Sender <\(name.lowercased())@example.com>\r
            To: Recipient <recipient@example.com>\r
            Subject: \(name) subject \(uid) end\r
            Date: \(date)\r
            Message-ID: <\(name.lowercased())-\(uid)@example.com>\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            Fixture body \(uid).\r

            """)
    }
}
