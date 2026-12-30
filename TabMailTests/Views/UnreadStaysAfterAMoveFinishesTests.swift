/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// INVARIANT: an email a person set to Unread stays unread while its screen is open, also when the
/// mail server confirms an earlier move meanwhile and the email's row gets its new number (#2042).
/// Brought about the way a person does it: the emails come from a sync against a mail server, the
/// move from the list's own Archive, and Unread from the chat's own action.
///
/// `.serialized` / `.processGlobalState`: swaps `AppDatabase.shared`, binds a listening socket and
/// uses the network state and the `AccountManager.shared` queue.
@Suite("Unread stays when a move finishes under the open screen", .serialized, .processGlobalState, .timeLimit(.minutes(3)))
@MainActor
struct UnreadStaysAfterAMoveFinishesTests {

    struct World {
        let pool: DatabasePool
        let accountId: String
        let server: FakeIMAPServer

        func folder(_ path: String) async throws -> Folder {
            try #require(try await pool.read { db in try Folder.fetchOne(db, key: "\(accountId):\(path)") })
        }

        func rows(_ rfc822MessageId: String) async throws -> [MessageHeader] {
            try await pool.read { db in
                try MessageHeader.filter(Column("rfc822MessageId") == rfc822MessageId).fetchAll(db)
            }
        }

        /// The read states these emails' rows are in, each once.
        func states(_ rfc822MessageIds: [String]) async throws -> Set<Bool> {
            var states: Set<Bool> = []
            for id in rfc822MessageIds { states.formUnion(try await rows(id).map(\.isRead)) }
            return states
        }

        func row(_ rfc822MessageId: String, in path: String) async throws -> MessageHeader {
            try #require(try await rows(rfc822MessageId).first { $0.folderPath == path }, "\(rfc822MessageId) in \(path)")
        }
    }

    private struct TimedOut: Error { let what: String }

    static func waitUntil(_ what: String, seconds: Double = 3, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !(try await condition()) {
            guard Date() < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Whether the chat's Unread line stands above this sender's email.
    private static func unreadLineIsAbove(_ sender: String, in view: UIView) -> Bool {
        let labels = HostedAccessibility.labels(in: view)
        guard let line = labels.firstIndex(of: "Unread"),
              let email = labels.firstIndex(where: { $0.hasPrefix("\(sender) said") }) else { return false }
        return line < email
    }

    /// Archive marks an email as read, so its read state doesn't tell when the screen has loaded it. A
    /// person acts later than that. Short of the 5 seconds after which the app repeats an unanswered move.
    private static func lookAtTheScreen() async throws { try await Task.sleep(for: .seconds(1)) }

    private nonisolated static let earlier = "earlier@example.com"
    private nonisolated static let newest = "newest@example.com"
    private nonisolated static let reply = "reply@example.com"

    static func message(uid: Int, id: String, from: String, answering: String?, hoursAgo: Double) -> FakeIMAPServer.Message {
        let date = FixedDateFormat.formatter("EEE, dd MMM yyyy HH:mm:ss Z", timeZone: .gmt)
            .string(from: Date().addingTimeInterval(-hoursAgo * 3_600))
        let answer = answering.map { "In-Reply-To: <\($0)>\r\nReferences: <\($0)>\r\n" } ?? ""
        return FakeIMAPServer.makeMessage(uid: uid, rfc822Text: "From: \(from) <\(from.lowercased())@example.com>\r\n"
            + "To: Recipient <recipient@example.com>\r\nSubject: Launch plan\r\nDate: \(date)\r\nMessage-ID: <\(id)>\r\n"
            + answer + "Content-Type: text/plain; charset=utf-8\r\n\r\nAt noon, says \(from).\r\n")
    }

    /// An account whose emails came from a full sync against a mail server.
    func withSyncedAccount(
        inbox: [FakeIMAPServer.Message], projects: [FakeIMAPServer.Message], _ body: (World) async throws -> Void
    ) async throws {
        let server = FakeIMAPServer(mailboxes: ["INBOX": inbox, "Projects": projects, "Archive": [], "Trash": []])
        for mailbox in ["INBOX", "Projects", "Archive", "Trash"] { server.setUidValidity(41, for: mailbox) }
        server.setSpecialUse("\\Archive", for: "Archive", onPlainList: true)
        server.setSpecialUse("\\Trash", for: "Trash", onPlainList: true)
        server.reportInReplyToInEnvelopes()
        try server.start()
        let wasConnected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        clearSharedState()
        defer {
            clearSharedState()
            NetworkMonitor.setConnectedForTesting(wasConnected)
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }
        let accountId = "stays-unread-\(UUID().uuidString.prefix(8))"
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: provider)
        let result: Result<Void, any Error>
        do {
            try await Self.fullSync(account, provider)
            let world = World(pool: pool, accountId: accountId, server: server)
            _ = await AccountManager.shared.syncFolders([try await world.folder("Projects")], connecting: [])
            result = .success(try await body(world))
        } catch {
            result = .failure(error)
        }
        server.releaseHeldCommand(containing: "UID MOVE")
        await AccountManager.shared.drainPendingQueue()
        try? await EscapedDrainTransport.awaitPendingQueueSettled(pool: pool)
        await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
        try? await provider.disconnect()
        server.stop()
        await queue.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
        try result.get()
    }

    private nonisolated static func fullSync(_ account: Account, _ provider: IMAPProvider) async throws {
        let engine = await AccountManager.shared.syncEngine
        _ = try await engine.oneSyncAtATime(accountId: account.id) {
            try await engine.fullSync(account: account, provider: provider)
        }
    }

    private func clearSharedState() {
        AccountManager.shared.removeOverlayEntries(ids: Array(AccountManager.shared.snapshotOverlay().keys))
        MessageHeaderRekey.clearAddressHandoffsForTesting()
        UndoService.shared.dismissAll()
        UndoService.shared.dismissUndoFailure()
    }

    /// Archives every email of the folder from its list, and leaves the first move waiting for the server's answer.
    func archiveAll(_ path: String, showing count: Int, in world: World) async throws {
        let folder = try await world.folder(path)
        let list = InboxViewModel(folders: [folder], selection: folder.role == .inbox ? .unified(.inbox) : .folder(folder))
        try await Self.waitUntil("\(path) to show its emails", seconds: 10) {
            await list.reloadMessages()
            return list.loadedMessages.count == count
        }
        world.server.holdNextCommand(containing: "UID MOVE")
        for id in list.loadedMessages.map(\.id) { #expect(list.archive(id, stamp: list.displayStamp)) }
        await AccountManager.shared.awaitWriteQueueDrain()
        try await Self.waitUntil("the server to get the move") { world.server.isHoldingCommand(containing: "UID MOVE") }
    }

    /// The server answers the waiting move; the queue then runs empty.
    func finishTheMoves(in world: World) async throws {
        world.server.releaseHeldCommand(containing: "UID MOVE")
        await AccountManager.shared.drainPendingQueue()
        try await EscapedDrainTransport.awaitPendingQueueSettled(pool: world.pool)
        try await letTheScreenFollow(in: world)
    }

    private func letTheScreenFollow(in world: World) async throws {
        // The screen follows on the main queue, then reads its thread again.
        try await Task.sleep(for: .milliseconds(800))
        await AccountManager.shared.awaitWriteQueueDrain()
        await AccountManager.shared.drainPendingQueue()
        try await EscapedDrainTransport.awaitPendingQueueSettled(pool: world.pool)
    }

    /// A new tap reads the email in this folder as usual, on the iPhone and on the server.
    private func expectRead(_ rfc822MessageId: String, in path: String, of world: World, by tap: () -> Bool) async throws {
        #expect(tap(), "the read action")
        try await Self.waitUntil("\(rfc822MessageId) to be read") { try await world.row(rfc822MessageId, in: path).isRead }
        await AccountManager.shared.awaitWriteQueueDrain()
        await AccountManager.shared.drainPendingQueue()
        try await EscapedDrainTransport.awaitPendingQueueSettled(pool: world.pool)
        let isRead = try await world.row(rfc822MessageId, in: path).isRead
        #expect(isRead)
        #expect(world.server.flags(in: path, rfc822MessageId: rfc822MessageId)?.contains("\\Seen") == true)
    }

    static func bubbles(in view: UIView) -> [String] {
        HostedAccessibility.elements(under: view).compactMap(\.accessibilityLabel).filter { $0.contains("said: ") || $0.contains("replied ") }
    }

    func perform(_ action: String, onBubbleOf sender: String, in view: UIView) -> Bool {
        for element in HostedAccessibility.elements(under: view)
        where element.accessibilityLabel?.hasPrefix("\(sender) ") == true {
            guard let custom = element.accessibilityCustomActions?.first(where: { $0.name == action }) else { continue }
            if let handler = custom.actionHandler { return handler(custom) }
            guard let target = custom.target as? NSObject, target.responds(to: custom.selector) else { return false }
            _ = target.perform(custom.selector, with: custom)
            return true
        }
        return false
    }

    /// Opens the email's screen in a window, as a tap in its folder does.
    func withScreen(_ screen: some View, _ body: (UIView) async throws -> Void) async throws {
        try await HostedAccessibility.withAutomation {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            let controller = UIHostingController(rootView: NavigationStack { screen }
                .environment(NavigationStore())
                // Outside the app's own scene it is `.background`, where a new email waits to be marked read.
                .environment(\.scenePhase, .active))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            try await body(controller.view)
        }
    }

    @Test("Chat: an email archived a moment ago, set to Unread, stays unread when the server confirms the move, also while a preview is open",
          arguments: [false, true])
    func chatEmailStaysUnread(previewIsOpen: Bool) async throws {
        try await withSyncedAccount(
            inbox: [Self.message(uid: 7, id: Self.earlier, from: "Sam", answering: nil, hoursAgo: 5),
                    Self.message(uid: 8, id: Self.newest, from: "Jordan", answering: Self.earlier, hoursAgo: 2)],
            projects: []
        ) { world in
            try await archiveAll("INBOX", showing: 2, in: world)
            let (before, opened) = (try await world.row(Self.earlier, in: "Archive"), try await world.row(Self.newest, in: "Archive"))
            try await withScreen(ChatThreadView(messageId: opened.id)) { view in
                try await Self.waitUntil("both emails to show, and to be read") {
                    guard Self.bubbles(in: view).count == 2 else { return false }
                    return try await world.states([Self.earlier, Self.newest]) == [true]
                }
                try await Self.lookAtTheScreen()
                #expect(perform("Unread from here", onBubbleOf: "Sam", in: view))
                try await Self.waitUntil("both emails to be unread") {
                    try await world.states([Self.earlier, Self.newest]) == [false]
                }
                await AccountManager.shared.awaitWriteQueueDrain()
                let stillUnread = try await !world.row(Self.earlier, in: "Archive").isRead
                #expect(stillUnread, "control: with the move waiting, the email stays unread")
                #expect(Self.unreadLineIsAbove("Sam", in: view), "control: the Unread line, \(HostedAccessibility.labels(in: view))")

                // A long press's preview: until it closes the chat shows the old ids.
                if previewIsOpen { PreviewFreezeGate.shared.begin() }
                defer { PreviewFreezeGate.shared.end() }
                try await finishTheMoves(in: world)
                if previewIsOpen {
                    #expect(Self.unreadLineIsAbove("Sam", in: view), "the Unread line stays under the preview")
                    PreviewFreezeGate.shared.end()
                    try await letTheScreenFollow(in: world)
                }

                let after = try await world.row(Self.earlier, in: "Archive")
                #expect(after.id != before.id, "control: the move gave the email's row a new number")
                #expect(!after.isRead, "the person's Unread is gone on the iPhone")
                #expect(world.server.flags(in: "Archive", rfc822MessageId: Self.earlier)?.contains("\\Seen") == false,
                        "and on the server")
                #expect(Self.unreadLineIsAbove("Sam", in: view), "the Unread line stays, \(HostedAccessibility.labels(in: view))")
                let openedIsRead = try await world.row(Self.newest, in: "Archive").isRead
                #expect(!openedIsRead, "the opened email's Unread stays")

                world.server.setMessages(
                    [Self.message(uid: 12, id: Self.reply, from: "Robin", answering: Self.newest, hoursAgo: 1)], in: "INBOX")
                _ = await AccountManager.shared.syncFolders([try await world.folder("INBOX")], connecting: [])
                // An open chat takes in new mail when a push of it is stored: the signal that merge sends.
                NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
                try await Self.waitUntil("the reply to show, and to be read as any email the open chat shows") {
                    guard Self.bubbles(in: view).count == 3 else { return false }
                    return try await world.states([Self.reply]) == [true]
                }
                let othersAreUnread = try await world.states([Self.earlier, Self.newest]) == [false]
                #expect(othersAreUnread, "the reply reads only itself")

                try await expectRead(Self.earlier, in: "Archive", of: world) {
                    perform("Read up to here", onBubbleOf: "Sam", in: view)
                }
            }
        }
    }

    @Test("Chat: the second copy of an email set to Unread stays unread when the server confirms the copy's move")
    func chatCopyStaysUnread() async throws {
        try await withSyncedAccount(
            inbox: [Self.message(uid: 7, id: Self.newest, from: "Sam", answering: nil, hoursAgo: 2)],
            projects: [Self.message(uid: 9, id: Self.newest, from: "Sam", answering: nil, hoursAgo: 2)]
        ) { world in
            try await archiveAll("Projects", showing: 1, in: world)
            let before = try await world.row(Self.newest, in: "Archive")
            let opened = try await world.row(Self.newest, in: "INBOX")
            try await withScreen(ChatThreadView(messageId: opened.id)) { view in
                try await Self.waitUntil("the email and its copy to be read") {
                    guard Self.bubbles(in: view).count == 1 else { return false }
                    return try await world.rows(Self.newest).allSatisfy(\.isRead)
                }
                try await Self.lookAtTheScreen()
                #expect(perform("Unread from here", onBubbleOf: "Sam", in: view))
                try await Self.waitUntil("the email and its copy to be unread") {
                    try await !world.rows(Self.newest).contains(where: \.isRead)
                }
                try await finishTheMoves(in: world)
                let after = try await world.row(Self.newest, in: "Archive")
                #expect(after.id != before.id, "control: the move gave the copy's row a new number")
                #expect(!after.isRead, "the copy's Unread is gone on the iPhone")
                #expect(world.server.flags(in: "Archive", rfc822MessageId: Self.newest)?.contains("\\Seen") == false, "and on the server")
                let openedIsRead = try await world.row(Self.newest, in: "INBOX").isRead
                #expect(!openedIsRead, "the opened email's Unread stays")
                try await expectRead(Self.newest, in: "Archive", of: world) {
                    perform("Read up to here", onBubbleOf: "Sam", in: view)
                }
            }
        }
    }

    @Test("Email screen: the second copy of an email set to Unread stays unread when the server confirms the copy's move")
    func emailScreenCopyStaysUnread() async throws {
        try await withSyncedAccount(
            inbox: [Self.message(uid: 7, id: Self.newest, from: "Sam", answering: nil, hoursAgo: 2)],
            projects: [Self.message(uid: 9, id: Self.newest, from: "Sam", answering: nil, hoursAgo: 2)]
        ) { world in
            try await archiveAll("Projects", showing: 1, in: world)
            let before = try await world.row(Self.newest, in: "Archive")
            let opened = try await world.row(Self.newest, in: "INBOX")
            try await withScreen(MessageDetailView(messageId: opened.id)) { view in
                try await Self.waitUntil("the email to show, and to be read") {
                    guard HostedAccessibility.actionNames(in: view).contains("Unread") else { return false }
                    return try await world.rows(Self.newest).allSatisfy(\.isRead)
                }
                try await Self.lookAtTheScreen()
                #expect(HostedAccessibility.perform("Unread", in: view), "\(HostedAccessibility.actionNames(in: view))")
                try await Self.waitUntil("the email and its copy to be unread") {
                    try await !world.rows(Self.newest).contains(where: \.isRead)
                }
                try await finishTheMoves(in: world)
                let after = try await world.row(Self.newest, in: "Archive")
                #expect(after.id != before.id, "control: the move gave the copy's row a new number")
                #expect(!after.isRead, "the copy's Unread is gone on the iPhone")
                #expect(world.server.flags(in: "Archive", rfc822MessageId: Self.newest)?.contains("\\Seen") == false, "and on the server")
                let openedIsRead = try await world.row(Self.newest, in: "INBOX").isRead
                #expect(!openedIsRead, "the opened email's Unread stays")
                try await expectRead(Self.newest, in: "Archive", of: world) {
                    HostedAccessibility.perform("Read", in: view)
                }
            }
        }
    }
}
