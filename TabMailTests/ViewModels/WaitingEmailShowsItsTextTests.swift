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

/// An email opened while its text is still on the download list (`ActiveBodyQueue`): the email screen shows
/// the text as soon as the list has stored it, not at its own next look 2 seconds after the open (ios#2105).
///
/// Isolation: `.processGlobalState`; the tests use the shared download list, held (`setDispatchSuppressedForTesting`)
/// except in the one with a server, and leave it empty.
@Suite("An email opened while its text downloads shows the text when it arrives", .serialized, .processGlobalState)
@MainActor
struct WaitingEmailShowsItsTextTests {
    typealias Base = ForegroundStartEffectTests

    private static func ms(since start: ContinuousClock.Instant) -> Int {
        let parts = (ContinuousClock.now - start).components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    @MainActor private final class Download {
        var startedAfter: Int?
    }

    /// Holds one look for an email's text after it has read the database and before the caller gets its answer.
    private final class HeldLook: Sendable {
        private let isArmed = Mutex(true)
        private let didRead = Mutex(false)
        private let gate = DispatchSemaphore(value: 0)
        var isHolding: Bool { didRead.withLock { $0 } }
        func release() { gate.signal() }

        func note(_ event: Database.TraceEvent) {
            guard case .profile(let statement, _) = event, statement.sql.hasPrefix("SELECT"),
                  statement.sql.contains("\"messageBody\"") else { return }
            guard isArmed.withLock({ armed in defer { armed = false }; return armed }) else { return }
            didRead.withLock { $0 = true }
            _ = gate.wait(timeout: .now() + 5)
        }
    }

    /// The email screen's view model on an email that waits on the held download list; `body` gets it with the
    /// moment its open began. `cancelledOpen`: the open was cancelled before it read anything, so the screen has
    /// only its wait (`deferAfterCancel`). Another email of the same conversation is on the phone.
    private func withWaitingEmail(
        cancelledOpen: Bool = false, holding look: HeldLook? = nil,
        _ body: (MessageDetailViewModel, MessageHeader, DatabasePool, Download, ContinuousClock.Instant) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        if let look { config.prepareDatabase { db in db.trace(options: .profile) { look.note($0) } } }
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        try AppDatabase.runMigrations(on: pool)
        TestDatabaseTeardown.registerForProcessExit(pool: pool, directory: dir)
        let accountId = "waiting-\(UUID().uuidString)"
        let header = try await pool.write { db in
            var account = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            account.id = accountId
            try account.insert(db)
            let folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: accountId)
            try folder.insert(db)
            var header = MessageHeader(
                messageId: "waiting", subject: "Launch plan", from: "sam@example.com", fromAddress: "sam@example.com",
                to: "to@example.com", date: Date(), snippet: "", folderId: folder.id, accountId: accountId,
                folderPath: "INBOX", isInInbox: true)
            header.isRead = true
            header.headerComplete = true
            header.threadId = "plan"
            try header.insert(db)
            var earlier = MessageHeader(
                messageId: "earlier", subject: "Launch plan", from: "sam@example.com", fromAddress: "sam@example.com",
                to: "to@example.com", date: Date(timeIntervalSinceNow: -3_600), snippet: "", folderId: folder.id,
                accountId: accountId, folderPath: "INBOX", isInInbox: true)
            earlier.isRead = true
            earlier.headerComplete = true
            earlier.threadId = "plan"
            try earlier.insert(db)
            return header
        }
        let queue = ActiveBodyQueue.shared
        await queue.emptyForTesting()
        await queue.setDispatchSuppressedForTesting(true)
        await queue.enqueue(header: header)
        let start = ContinuousClock.now
        let download = Download()
        let viewModel = MessageDetailViewModel(messageId: header.id, dbPool: pool, fetchBodyOverride: { _ in
            await MainActor.run { if download.startedAfter == nil { download.startedAfter = Self.ms(since: start) } }
        })
        let result: Result<Void, any Error>
        do {
            if cancelledOpen { viewModel.startBodyPoll() } else { await viewModel.loadBody() }
            let waits = await queue.isQueuedOrInFlight(headerId: header.id)
            try #require(waits, "control: the email is on the list")
            #expect(viewModel.messageBody == nil, "control: its text is not on the phone")
            try await body(viewModel, header, pool, download, start)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        viewModel.cancelBodyPollForTesting()
        await queue.emptyForTesting()
        await queue.setDispatchSuppressedForTesting(false)
        try result.get()
    }

    private static func store(_ header: MessageHeader, in pool: DatabasePool) async throws {
        try await pool.write { db in
            try MessageBody(contentKey: ContentKey(rawValue: header.id), htmlContent: "<p>The plan</p>").insert(db)
        }
    }

    @Test("The text shows once the list has stored it, without a download of the screen's own")
    func textShowsWhenItLeavesTheList() async throws {
        try await withWaitingEmail { viewModel, header, pool, download, _ in
            try await Task.sleep(for: .milliseconds(300))
            try await Self.store(header, in: pool)
            await ActiveBodyQueue.shared.emptyForTesting()
            let stored = ContinuousClock.now
            _ = await Base().eventually(seconds: 5) { viewModel.messageBody != nil }
            let after = Self.ms(since: stored)
            #expect(viewModel.messageBody?.htmlContent == "<p>The plan</p>")
            #expect(after < 1_000, "the text showed \(after) ms after it was stored")
            #expect(viewModel.isLoading == false)
            #expect(download.startedAfter == nil, "the screen downloaded nothing itself")
        }
    }

    /// The text is stored, and the email off the list, while the screen's first look is under way and has missed it.
    @Test("A text stored during the screen's first look shows at once too")
    func textStoredDuringTheFirstLook() async throws {
        let look = HeldLook()
        defer { look.release() }
        try await withWaitingEmail(cancelledOpen: true, holding: look) { viewModel, header, pool, download, _ in
            let holds = await Base().eventually(seconds: 3) { look.isHolding }
            try #require(holds, "control: the first look has read the database")
            try await Self.store(header, in: pool)
            await ActiveBodyQueue.shared.emptyForTesting()
            look.release()
            let stored = ContinuousClock.now
            _ = await Base().eventually(seconds: 5) { viewModel.messageBody != nil }
            let after = Self.ms(since: stored)
            #expect(viewModel.messageBody != nil)
            #expect(after < 1_000, "the text showed \(after) ms after it was stored")
            #expect(after >= SyncConfig.openedBodyListCheckMs / 2, "control: not by the first look")
            #expect(download.startedAfter == nil)
        }
    }

    @Test("After a cancelled open the text brings the conversation's other email with it")
    func conversationShowsWithTheText() async throws {
        try await withWaitingEmail(cancelledOpen: true) { viewModel, header, pool, _, _ in
            let hasHeader = await Base().eventually(seconds: 3) { viewModel.message != nil }
            try #require(hasHeader, "control: the wait found the email")
            try await Task.sleep(for: .milliseconds(300))
            #expect(viewModel.threadMessages.isEmpty, "control: the conversation is not read yet")
            try await Self.store(header, in: pool)
            await ActiveBodyQueue.shared.emptyForTesting()
            _ = await Base().eventually(seconds: 5) { viewModel.messageBody != nil }
            _ = await Base().eventually(seconds: 3) { !viewModel.threadMessages.isEmpty }
            #expect(viewModel.messageBody != nil)
            #expect(viewModel.threadMessages.map(\.messageId) == ["earlier"])
        }
    }

    /// The list gave the email up: one look on the phone, then the screen waits for its own turn as before. A text
    /// that lands in between (here 400 ms after that look) shows at that turn, not earlier.
    @Test("An email that leaves the list without its text is looked at once; the next look is after 2 seconds")
    func noSecondLookBeforeTheScreensOwn() async throws {
        try await withWaitingEmail { viewModel, header, pool, download, start in
            try await Task.sleep(for: .milliseconds(300))
            await ActiveBodyQueue.shared.emptyForTesting()
            try await Task.sleep(for: .milliseconds(700))
            try await Self.store(header, in: pool)
            _ = await Base().eventually(seconds: 5) { viewModel.messageBody != nil }
            let after = Self.ms(since: start)
            #expect(viewModel.messageBody != nil)
            #expect(after >= 1_900, "it showed \(after) ms after the open")
            #expect(download.startedAfter == nil, "the text was on the phone by then")
        }
    }

    @Test("The screen's own download starts after 2 seconds, on the list or not", arguments: [true, false])
    func ownDownloadStartsAfterTwoSeconds(staysOnTheList: Bool) async throws {
        try await withWaitingEmail { viewModel, _, _, download, _ in
            if !staysOnTheList {
                try await Task.sleep(for: .milliseconds(300))
                await ActiveBodyQueue.shared.emptyForTesting()
            }
            _ = await Base().eventually(seconds: 6) { download.startedAfter != nil }
            let after = try #require(download.startedAfter, "the screen downloads the text itself")
            #expect(after >= 1_900 && after < 4_000, "it started \(after) ms after the open")
            #expect(viewModel.messageBody == nil)
        }
    }

    /// The whole way with the app's own account, sync, download list and email screen; only the mail server is the
    /// mock one. A new email's text is being downloaded when the user opens it.
    @Test("A new email opened while its text is being downloaded shows the text when the download ends")
    func openedWhileItDownloads() async throws {
        let wasConnected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        defer { NetworkMonitor.setConnectedForTesting(wasConnected) }
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
        await ActiveBodyQueue.shared.emptyForTesting()
        let result: Result<Void, any Error>
        do {
            try await Base().withWorld(realIdle: true) { world in
                let server = world.server
                world.scheduler.stageTwoHook = nil
                server.setMessages([Base.message(uid: 1)], in: "INBOX")
                let account = try await world.addThroughSetup()
                let synced = await Base().eventually(seconds: 20) { world.inboxUIDs(account) == ["1"] }
                try #require(synced, "control: the add's own sync read the inbox")
                await AccountManager.shared.syncEngine.oneSyncAtATime(accountId: account.id) { @Sendable in }
                await AccountManager.shared.syncEngine.stopBackfillWorkerForTesting(accountId: account.id)
                await ActiveBodyQueue.shared.awaitDrain()
                world.scheduler.startForegroundPolling()
                let live = await Base().eventually(seconds: 10) { server.idlingSessionCount() >= 1 }
                try #require(live, "control: IDLE is live")

                let command = "BODY.PEEK[1]"
                server.holdNextCommand(containing: command)
                server.setMessages(server.messages(in: "INBOX") + [Base.message(uid: 2)], in: "INBOX")
                server.notifyIdleSessions("* 2 EXISTS")
                let downloads = await Base().eventually(seconds: 10) { server.isHoldingCommand(containing: command) }
                try #require(downloads, "control: the list downloads the new email's text")
                let accountId = account.id
                let found = try await world.pool.read { db in
                    try MessageHeader.filter(Column("accountId") == accountId && Column("messageId") == "2").fetchOne(db)
                }
                let email = try #require(found, "control: the new email is in the inbox")

                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
                let screen = MessageDetailView(messageId: email.id)
                window.rootViewController = UIHostingController(
                    rootView: NavigationStack { screen }.environment(NavigationStore()))
                window.makeKeyAndVisible()
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                }
                let waits = await Base().eventually(seconds: 3) { screen.viewModel.hasStartedBodyPollForTesting }
                try #require(waits, "control: the open waits for the list's download")
                server.releaseHeldCommand(containing: command)
                let released = ContinuousClock.now
                _ = await Base().eventually(seconds: 5) { screen.viewModel.messageBody != nil }
                let after = Self.ms(since: released)
                #expect(screen.viewModel.messageBody != nil)
                #expect(after < 1_200, "the text showed \(after) ms after the server sent it")
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await ActiveBodyQueue.shared.emptyForTesting()
        await ActiveAIQueue.shared.clearForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
        try result.get()
    }
}
