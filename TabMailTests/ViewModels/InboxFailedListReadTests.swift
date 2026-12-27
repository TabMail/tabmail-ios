/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// A list read that failed or was cancelled says nothing about the emails: it takes no row off the screen, and it is
/// never taken for the end of the list. A read that finds no email still empties the list.
///
/// A row whose date can't be read as one makes the list's own statement run and then fail; `"0…"` sorts below every
/// date, `"9…"` above. The app writes no such date. The one failed read seen in the app is the cancelled one.
@Suite("A failed read of the inbox list keeps what is on screen", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
@MainActor
struct InboxFailedListReadTests {

    private struct World {
        let pool: DatabasePool
        let accountId: String
        let inbox: Folder
        let newest = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 3_600).rounded(.down))

        /// `age`: minutes before `newest`.
        func add(_ id: String, age: Double, tag: ActionTag? = nil) throws {
            let date = newest.addingTimeInterval(-60 * age)
            try pool.write { db in
                var header = MessageHeader(
                    messageId: id, subject: "Subject \(id)", from: "Sender", fromAddress: "sender@example.com",
                    to: "recipient@example.com", date: date, snippet: "fixture", folderId: inbox.id,
                    accountId: accountId, folderPath: "INBOX", isInInbox: true, providerDate: date)
                header.rfc822MessageId = "\(id)-failedread@example.com"
                header.headerComplete = true
                header.setActionTag(tag)
                try header.insert(db)
            }
        }

        func spoil(_ id: String, _ date: String) throws {
            try pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET date = ? WHERE messageId = ?", arguments: [date, id])
                #expect(db.changesCount == 1, "control: the row is there")
            }
        }

        func repair(_ id: String, age: Double) throws {
            let date = newest.addingTimeInterval(-60 * age)
            try pool.write { try $0.execute(sql: "UPDATE messageHeader SET date = ? WHERE messageId = ?", arguments: [date, id]) }
        }
    }

    private func withWorld(trace: (@Sendable (String) -> Void)? = nil, _ body: (World) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB(trace: trace)
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let accountId = "failedread-\(UUID().uuidString.prefix(8).lowercased())"
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        let inbox = try #require(try FolderEpochTestFixture.readFolder(accountId: accountId, path: "INBOX", pool: pool))
        try await body(World(pool: pool, accountId: accountId, inbox: inbox))
    }

    private static func shown(_ list: InboxViewModel) -> [String] { list.loadedMessages.map(\.messageId) }

    nonisolated enum Failure: CaseIterable { case cancelled, unreadable }

    @Test("a reload whose read failed or was cancelled keeps the rows of the list now shown", arguments: Failure.allCases)
    func reloadKeepsTheRows(failure: Failure) async throws {
        try await withWorld { world in
            try world.add("plain", age: 0)
            try world.add("answer", age: 1, tag: .reply)
            let list = InboxViewModel(folders: [world.inbox])
            #expect(Self.shown(list) == ["plain", "answer"], "control: the list, newest first")
            list.mode = .triage
            list.resetMessages()
            #expect(Self.shown(list) == ["answer", "plain"], "control: triage, to answer first")

            if failure == .unreadable { try world.spoil("plain", "9 no date") }
            let reload = Task { await list.reloadMessages() }
            if failure == .cancelled { reload.cancel() }
            await reload.value
            #expect(Self.shown(list) == ["answer", "plain"])
            #expect(list.displayGroups.count == 2)
        }
    }

    @Test("a cancelled reload still gets the rows on screen their missing preview text")
    func previewTextComesAfterACancelledReload() async throws {
        try await withWorld { world in
            try world.add("plain", age: 0)
            try await world.pool.write { try $0.execute(sql: "UPDATE messageHeader SET snippet = ''") }
            let list = InboxViewModel(folders: [world.inbox])
            #expect(list.loadedMessages.first?.snippet == "", "control: the row waits for its preview text")
            try await world.pool.write { try $0.execute(sql: "UPDATE messageHeader SET snippet = 'the first words'") }
            // At once: the list's own load of the text starts a moment later, and every reload takes it back.
            let reload = Task { await list.reloadMessages() }
            reload.cancel()
            await reload.value
            for _ in 0..<300 where list.loadedMessages.first?.snippet == "" { try await Task.sleep(for: .milliseconds(10)) }
            #expect(list.loadedMessages.first?.snippet == "the first words")
        }
    }

    @Test("a reload that finds no email empties the list")
    func nothingFoundEmptiesTheList() async throws {
        try await withWorld { world in
            try world.add("plain", age: 0)
            let list = InboxViewModel(folders: [world.inbox])
            #expect(Self.shown(list) == ["plain"], "control: the row is shown")
            try await world.pool.write { _ = try MessageHeader.deleteAll($0) }
            await list.reloadMessages()
            #expect(list.loadedMessages.isEmpty && list.displayGroups.isEmpty)
        }
    }

    @Test("both list reads tell a failed read from an empty folder")
    func readsAnswerNilOnlyWhenTheyFailed() async throws {
        try await withWorld { world in
            let query = InboxListQuery(displayedFolderIds: [world.inbox.id], filterUnread: false, filterLabelIds: [],
                                       mode: .normal, targetCount: 50, before: nil)
            #expect(InboxListReader.fetchSync(folders: [world.inbox], query: query) == [])
            let empty = await InboxListReader.fetch(folders: [world.inbox], query: query)
            #expect(empty == [])
            try world.add("plain", age: 0)
            try world.spoil("plain", "9 no date")
            #expect(InboxListReader.fetchSync(folders: [world.inbox], query: query) == nil)
            let failed = await InboxListReader.fetch(folders: [world.inbox], query: query)
            #expect(failed == nil)
        }
    }

    // MARK: - Older rows

    private func fillFirstPage(_ world: World) throws {
        for index in 0..<SyncConfig.inboxPageSize { try world.add("row-\(index)", age: Double(index)) }
    }

    private func withServer(_ world: World, _ body: (StatefulGmailActionServer) async throws -> Void) async throws {
        let server = StatefulGmailActionServer(messages: [StatefulGmailActionServer.Seed(
            rfc822MessageId: "older-failedread@example.com", providerMessageId: "older", labels: ["INBOX"],
            internalDate: world.newest.addingTimeInterval(-10 * 86_400))])
        let provider = server.provider()
        let engine = await AccountManager.shared.syncEngine
        await engine.register(accountId: world.accountId, provider: provider,
                              workQueue: ProviderWorkQueue(provider: provider, maxConcurrency: 1))
        var thrown: Error?
        do { try await body(server) } catch { thrown = error }
        await engine.remove(accountId: world.accountId)
        server.close()
        if let thrown { throw thrown }
    }

    @Test("a failed page of stored older rows asks the server for nothing, and the next scroll shows them")
    func failedOlderPageAsksNoServer() async throws {
        try await withWorld { world in
            try fillFirstPage(world)
            try world.add("stored-older", age: 1_000)
            try world.spoil("stored-older", "0 no date")
            try await withServer(world) { server in
                let list = InboxViewModel(folders: [world.inbox])
                #expect(list.loadedMessages.count == SyncConfig.inboxPageSize && list.hasMoreMessages, "control: a full page")
                list.loadMoreMessages()
                #expect(!list.isLoadingOlder)
                try await Task.sleep(for: .milliseconds(300))
                #expect(server.listRequests().isEmpty)
                #expect(list.loadedMessages.count == SyncConfig.inboxPageSize && list.hasMoreMessages)

                try world.repair("stored-older", age: 1_000)
                list.loadMoreMessages()
                #expect(list.loadedMessages.last?.messageId == "stored-older")
            }
        }
    }

    @Test("a failed read of what the server just delivered isn't the end of the list")
    func failedReadAfterTheServersPage() async throws {
        try await withWorld { world in
            try fillFirstPage(world)
            try await world.pool.write {
                try $0.execute(sql: """
                    CREATE TRIGGER spoilDelivered AFTER INSERT ON messageHeader WHEN NEW.messageId = 'older'
                    BEGIN UPDATE messageHeader SET date = '0 no date', headerComplete = 1 WHERE id = NEW.id; END
                    """)
            }
            try await withServer(world) { server in
                let list = InboxViewModel(folders: [world.inbox])
                list.loadMoreMessages()
                for _ in 0..<1000 where list.isLoadingOlder { try await Task.sleep(for: .milliseconds(10)) }
                #expect(!server.listRequests().isEmpty, "control: the server was asked")
                let stored = try await world.pool.read { try MessageHeader.filter(Column("messageId") == "older").fetchCount($0) }
                #expect(stored == 1, "control: its email is stored")
                #expect(list.error == nil, "control: the server's page went well")
                #expect(list.loadedMessages.count == SyncConfig.inboxPageSize, "control: the email could not be read")
                #expect(list.hasMoreMessages)

                try await world.pool.write { try $0.execute(sql: "DROP TRIGGER spoilDelivered") }
                try world.repair("older", age: 14_400)
                list.loadMoreMessages()
                #expect(list.loadedMessages.last?.messageId == "older")
            }
        }
    }

    private static func rows(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews { if let list = rows(in: child) { return list } }
        return nil
    }

    private static func scroll(_ screen: UIView, toEnd: Bool) async throws {
        let found = rows(in: screen)
        let list = try #require(found, "control: the list")
        for _ in 0..<12 {
            let end = max(0, list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height)
            list.setContentOffset(CGPoint(x: 0, y: toEnd ? end : -list.adjustedContentInset.top), animated: false)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("with the end of the list on screen, a failed older page isn't read again until the next scroll")
    func failedOlderPageWaitsForAScroll() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted inbox")
        let olderReads = Mutex(0)
        try await withWorld(trace: { sql in
            if sql.hasPrefix("SELECT * FROM messageHeader"), sql.contains("headerComplete = 1"), sql.contains("date <") {
                olderReads.withLock { $0 += 1 }
            }
        }) { world in
            try fillFirstPage(world)
            try world.add("stored-older", age: 1_000)
            try world.spoil("stored-older", "0 no date")
            // The screen's own sync stays in its first request: nothing but the scroll reads the list.
            let mock = MockEmailProvider()
            let held = Mutex(true)
            await mock.setFetchMessagesHook { _ in
                while held.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(20)) }
            }
            let manager = AccountManager.shared
            await manager.registerProviderForTesting(accountId: world.accountId, provider: mock)
            await manager.syncEngine.register(accountId: world.accountId, provider: mock,
                                              workQueue: ProviderWorkQueue(provider: mock, maxConcurrency: 1))
            let root = NavigationStack {
                InboxView(title: "Inbox", folders: [world.inbox], selection: .unified(.inbox),
                          selectedMessageId: .constant(nil), pushedMessageId: .constant(nil), replyStartId: .constant(nil))
            }
            .environment(NavigationStore())
            .environment(\.hasTabMailSession, true)
            let controller = UIHostingController(rootView: root)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            var thrown: Error?
            do {
                try await HostedAccessibility.withAutomation {
                    try await Task.sleep(for: .seconds(2))
                    let before = olderReads.withLock { $0 }
                    #expect(before == 0, "control: the end of the list isn't on screen yet")
                    try await Self.scroll(controller.view, toEnd: true)
                    let atTheEnd = olderReads.withLock { $0 }
                    #expect(atTheEnd == 1, "control: the end of the list reads the older rows")
                    try await Task.sleep(for: .seconds(2))
                    let later = olderReads.withLock { $0 }
                    #expect(later == atTheEnd, "read again by itself")

                    try world.repair("stored-older", age: 1_000)
                    try await Self.scroll(controller.view, toEnd: false)
                    try await Self.scroll(controller.view, toEnd: true)
                    let afterTheScroll = olderReads.withLock { $0 }
                    #expect(afterTheScroll > later, "the next scroll reads them")
                    let isShown = HostedAccessibility.labels(in: window).contains { $0.contains("Subject stored-older") }
                    #expect(isShown, "the older email is on screen")
                }
            } catch { thrown = error }
            held.withLock { $0 = false }
            window.isHidden = true
            window.rootViewController = nil
            await manager.syncEngine.remove(accountId: world.accountId)
            await manager.unregisterProviderForTesting(accountId: world.accountId)
            if let thrown { throw thrown }
        }
    }
}
