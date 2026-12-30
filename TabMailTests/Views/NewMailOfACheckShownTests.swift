/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// New mail that no push and no IDLE announced, in the open inbox.
///
/// THE SYSTEM PROPERTY pinned here: once a check of the app has stored a new email, the open inbox shows it without a
/// gesture. The check is the 5-minute one (`poll`) or a return to the app (`startForegroundPolling`).
///
/// Real: the check with its reads and signals, the providers, the inbox screen with its own first sync. Made up: the mail
/// servers and the moment of the check. IDLE and the push registration are taken out: nothing announces the email.
@Suite("New mail a check finds, in the open inbox", .serialized, .processGlobalState)
@MainActor
struct NewMailOfACheckShownTests {
    enum Check: String, Sendable { case fiveMinutes, comingBack }
    enum Trouble: String, Sendable {
        case nothing
        /// The first read of the check gets no answer about the inbox; the next one does, with the new email after 2 s.
        case failedFirstRead
        /// Gmail no longer knows the app's place in the mailbox, as after a long time away. Its lists take 2 s each.
        case oldPlace
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let check: Check
        var gmail = false
        var trouble = Trouble.nothing
        /// The new email gets its AI summary and tag while the test waits.
        var ai = false
        /// Instead of a new email: the newest shown one was archived on another device.
        var archivedElsewhere = false
        var testDescription: String { "\(gmail ? "Gmail" : "IMAP"), \(check.rawValue), \(trouble.rawValue), AI \(ai)\(archivedElsewhere ? ", archived elsewhere" : "")" }
    }

    @Test("The open inbox shows an email once a check has stored it", arguments: [
        Case(check: .fiveMinutes),
        Case(check: .fiveMinutes, ai: true),
        Case(check: .fiveMinutes, gmail: true),
        Case(check: .fiveMinutes, gmail: true, trouble: .oldPlace),
        Case(check: .fiveMinutes, archivedElsewhere: true),
        Case(check: .fiveMinutes, gmail: true, archivedElsewhere: true),
        Case(check: .comingBack, archivedElsewhere: true),
        Case(check: .comingBack),
        Case(check: .comingBack, ai: true),
        Case(check: .comingBack, trouble: .failedFirstRead),
        Case(check: .comingBack, gmail: true),
        Case(check: .comingBack, gmail: true, trouble: .oldPlace),
    ])
    func theEmailIsShown(_ example: Case) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted inbox")
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: !example.ai)
        try await HostedAccessibility.withAutomation {
            try await ForegroundStartEffectTests().withWorld { world in try await body(example, world) }
        }
    }

    private func body(_ example: Case, _ world: ForegroundStartEffectTests.World) async throws {
        let manager = AccountManager.shared
        // Everything a start begins is taken until the check itself.
        world.scheduler.foregroundWorkHook = { _ in true }
        world.scheduler.stageTwoHook = nil
        world.scheduler.startForegroundPolling()

        let gmail = StatefulGmailActionServer(
            messages: (1...3).map { Self.seed($0) }, systemLabels: ["INBOX", "SENT", "DRAFT", "TRASH"])
        gmail.serveProfile()
        defer { gmail.close() }
        let account: Account
        if example.gmail {
            account = Account(emailAddress: "check-\(UUID().uuidString.prefix(8))@example.com", displayName: "Check fixture", provider: .gmail)
            let stored = account
            try await world.pool.write { db in try stored.insert(db) }
            await manager.connectProviderForTesting(account: account, provider: gmail.provider())
            world.accounts.append(account)
            _ = try await manager.syncEngine.sync(account: account)
        } else {
            world.server.setMessages((1...3).map { Self.message($0) }, in: "INBOX")
            account = try await world.addThroughSetup()
        }
        let first = await eventually(20) { world.inboxUIDs(account).count == 3 }
        try #require(first, "control: the first emails are stored")
        await manager.syncEngine.oneSyncAtATime(accountId: account.id) { @Sendable in }

        // The open inbox.
        let folders = try await world.pool.read { db in
            try Folder.filter(Column("role") == FolderRole.inbox.rawValue).fetchAll(db)
        }
        let store = NavigationStore()
        store.folders = folders
        let controller = UIHostingController(rootView: NavigationStack {
            InboxView(title: "Inbox", folders: folders, selection: .unified(.inbox),
                      selectedMessageId: .constant(nil), pushedMessageId: .constant(nil), replyStartId: .constant(nil))
        }
        .environment(store)
        .environment(\.hasTabMailSession, true))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func shown(_ number: Int) -> Bool {
            HostedAccessibility.labels(in: controller.view).contains { $0.contains("Check subject \(number) end") }
        }
        let opened = await eventually(10) { shown(3) }
        try #require(opened, "control: the inbox shows the first emails")
        // The inbox's own sync, 1 s after it opens, is over.
        try await Task.sleep(for: .seconds(4))
        await manager.syncEngine.oneSyncAtATime(accountId: account.id) { @Sendable in }

        let log = Log()
        let observer = NotificationCenter.default.addObserver(forName: .inboxDataDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { log.note("inbox signal") }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // A new email, or one that went away, that nothing announces.
        let after = example.archivedElsewhere ? 2 : 4
        /// The list as it should be after the check.
        func isRight() -> Bool { example.archivedElsewhere ? !shown(3) && shown(2) : shown(4) }
        if example.archivedElsewhere {
            if example.gmail {
                gmail.applyLabelChange(providerMessageId: "check-3", remove: ["INBOX"])
            } else {
                world.server.setMessages((1...2).map { Self.message($0) }, in: "INBOX")
            }
        } else if example.gmail {
            gmail.addMessage(Self.seed(4))
            if example.trouble == .oldPlace { gmail.expireHistory() }
        } else {
            world.server.setMessages((1...4).map { Self.message($0) }, in: "INBOX")
        }
        try await Task.sleep(for: .seconds(2))
        try #require(world.inboxUIDs(account).count == 3 && !isRight(), "control: nothing has read the change yet")

        if example.trouble == .oldPlace { gmail.holdEveryList(forSeconds: 2) }
        if example.trouble == .failedFirstRead {
            for form in ["STATUS INBOX ", "STATUS \"INBOX\""] { world.server.failNextCommand(containing: form) }
            world.server.stallNextCommand(containing: "UID FETCH", seconds: 2)
        }
        let runs: Set<String> = ["staged merge", "stage 1", "poll"]
        world.scheduler.foregroundWorkHook = { !runs.contains($0) }
        log.note("the check starts")
        switch example.check {
        case .fiveMinutes: await world.scheduler.poll()
        case .comingBack: world.scheduler.startForegroundPolling()
        }
        let isStored = await eventually(40) { world.inboxUIDs(account).count == after }
        try #require(isStored, "control: the check stores the change: \(log.lines)")
        log.note("the change is stored")
        if example.trouble == .failedFirstRead {
            #expect(world.server.consumedInjectedFailureCount() == 1, "control: the first read got no answer about the inbox")
        }
        if example.ai { try await summarize(account, world, log) }

        let isShown = await eventually(20) { isRight() }
        let state = AccountManagerState.shared
        let line = SyncStatusFormatter.statusText(
            syncPhase: state.syncPhase, lastSyncCompletedAt: state.lastSyncCompletedAt, lastSyncFailed: state.lastSyncFailed, now: Date())
        log.note((isShown ? "SHOWN" : "NOT shown after 20 s") + ", title line: \(line)")
        if !isShown {
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            let afterSignal = await eventually(5) { isRight() }
            #expect(afterSignal, "control: a signal shows the change")
            log.note("after a signal by hand shown \(afterSignal)")
        }
        #expect(isShown, "the stored change stays off the open inbox: \(log.lines)")

        // The start's work ends before the world goes.
        _ = await eventually(30) { !world.scheduler.herdInFlightForTesting }
        world.scheduler.foregroundWorkHook = { _ in true }
        await manager.awaitWriteQueueDrain()
        if example.gmail { await manager.disconnectProviderForTesting(accountId: account.id) }
    }

    /// The new email's summary and tag through the queue's own jobs, against a made-up AI backend.
    private func summarize(_ account: Account, _ world: ForegroundStartEffectTests.World, _ log: Log) async throws {
        let stored = try await world.pool.read { db in
            try MessageHeader.filter(Column("accountId") == account.id && Column("messageId") == "4").fetchOne(db)
        }
        let header = try #require(stored)
        let captured = try await world.pool.read { db in try AIWriteTarget.capture(message: header, db: db) }
        let target = try #require(captured)
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            guard AITextMessageCallerTests.Backend.prompt(request.body) == "system_prompt_summary" else {
                return AITextMessageCallerTests.Backend.streamed(["action": "none", "body": "Sure.", "text_message": "Sure."])
            }
            return AITextMessageCallerTests.Backend.streamed([
                "summary": "The budget is due.", "todos": ["Send the budget"], "text_message": "Fixture body",
                "reminder": ["due_date": NSNull(), "due_time": NSNull(), "content": NSNull()],
            ])
        }
        let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
        let queue = ActiveAIQueue()
        await queue.setDispatchSuppressedForTesting(true)
        for type in [ActiveAIQueue.AIJob.JobType.summary, .action] {
            _ = await queue.executeJobForTesting(
                ActiveAIQueue.AIJob(headerId: header.id, accountId: account.id, jobType: type),
                message: header, plainText: "Fixture body 4.", account: account, target: target, aiService: service)
        }
        let blurb = try await world.pool.read { db in try MessageHeader.fetchOne(db, key: header.id)?.summaryBlurb }
        #expect(blurb?.isEmpty == false, "control: the email got its summary")
        log.note("the summary is stored")
    }

    private func eventually(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// What happened, with the seconds since the start.
    @MainActor private final class Log {
        private let start = ContinuousClock.now
        private(set) var lines: [String] = []

        func note(_ text: String) {
            let passed = (ContinuousClock.now - start).components
            lines.append(String(format: "%.2f s ", Double(passed.seconds) + Double(passed.attoseconds) / 1e18) + text)
        }
    }

    private static func date(_ number: Int) -> Date { Date().addingTimeInterval(-Double(5 - number) * 60) }

    private static func seed(_ number: Int) -> StatefulGmailActionServer.Seed {
        StatefulGmailActionServer.Seed(
            rfc822MessageId: "<check-\(number)@example.com>", providerMessageId: "check-\(number)",
            labels: ["INBOX", "UNREAD"], internalDate: date(number), bodyText: "Fixture body \(number).",
            headers: ["Subject": "Check subject \(number) end"])
    }

    private static func message(_ number: Int) -> FakeIMAPServer.Message {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return FakeIMAPServer.makeMessage(uid: number, rfc822Text: """
            From: Check Sender <sender@example.com>\r
            To: Recipient <recipient@example.com>\r
            Subject: Check subject \(number) end\r
            Date: \(formatter.string(from: date(number)))\r
            Message-ID: <check-\(number)@example.com>\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            Fixture body \(number).\r

            """)
    }
}
