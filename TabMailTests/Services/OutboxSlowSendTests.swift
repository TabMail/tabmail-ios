/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Synchronization
import Testing
@testable import TabMail

/// A send has no limit as a whole (#2167), so one can take minutes.
///
/// THE SYSTEM PROPERTY: such a send holds up no other message for longer than `SyncConfig.outboxSendWaitSeconds`,
/// and it still goes out once and is filed once, whatever else starts a round or a clean-up meanwhile.
@Suite("Outbox: a slow send holds up nothing", .serialized, .processGlobalState)
struct OutboxSlowSendTests {
    /// Short, so a round goes on at once; the real value is pinned below.
    private static let wait: TimeInterval = 0.3
    /// Well past what three quick sends with their gaps need, for the build that never goes on.
    private static let deadline: TimeInterval = 20

    private struct Fixture {
        let pool: DatabasePool
        let first: Account, second: Account
        let mail = MockEmailProvider(), otherMail = MockEmailProvider()

        func queue(_ subject: String, on account: Account, age: TimeInterval) throws -> String {
            var message = OutboxMessage(
                accountId: account.id, draft: DraftMessage(to: ["recipient@example.com"], subject: subject, body: "Body"))
            message.createdAt = Date().addingTimeInterval(-age)
            message.holdUntil = Date().addingTimeInterval(-age)
            let row = message
            try pool.writeWithoutTransaction { try row.insert($0) }
            return row.id
        }

        func row(_ id: String) throws -> OutboxMessage? {
            try pool.unsafeRead { try OutboxMessage.fetchOne($0, key: id) }
        }

        func addSentFolders() throws {
            try pool.writeWithoutTransaction { db in
                for account in [first, second] {
                    try Folder(name: "Sent", path: "Sent", role: .sent, accountId: account.id).insert(db)
                }
            }
        }

        func expectEventually(
            _ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool
        ) async throws {
            let end = Date().addingTimeInterval(OutboxSlowSendTests.deadline)
            var holds = try await condition()
            while !holds, Date() < end {
                try await Task.sleep(for: .milliseconds(20))
                holds = try await condition()
            }
            #expect(holds, comment, sourceLocation: sourceLocation)
        }
    }

    private static func withAccounts(suspends: Bool = false, _ body: (Fixture) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB(suspends: suspends)
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let fixture = Fixture(
            pool: pool,
            first: try FolderEpochTestFixture.makeAccount(
                id: "slow-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool),
            second: try FolderEpochTestFixture.makeAccount(
                id: "slow-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool))
        try #require(await OutboxDrainLatch.waitForClear(), "an earlier drain still owns the outbox")
        await AccountManager.shared.setOutboxSendWaitForTesting(wait)
        try await TestProviderRegistry.withRegisteredProvider(accountId: fixture.first.id, provider: fixture.mail) {
            try await TestProviderRegistry.withRegisteredProvider(accountId: fixture.second.id, provider: fixture.otherMail) {
                try await body(fixture)
            }
        }
        try #require(await OutboxDrainLatch.waitForClear(), "the last send never ended")
        await AccountManager.shared.setOutboxSendWaitForTesting(SyncConfig.outboxSendWaitSeconds)
    }

    /// Holds only the first call; every later one passes.
    private static func holdFirstCall(until gate: OneShotGate, reached: OneShotGate) -> @Sendable () async -> Void {
        let calls = CallCounter()
        return {
            guard calls.next() == 1 else { return }
            reached.open()
            await gate.wait()
        }
    }

    private final class CallCounter: Sendable {
        private let count = Mutex(0)
        func next() -> Int { count.withLock { $0 += 1; return $0 } }
    }

    @Test("Messages behind a send that hangs go out, on its account and another; it goes out once, however often the app returns")
    func slowSendHoldsUpNoOther() async throws {
        try await Self.withAccounts { fixture in
            let answer = OneShotGate(), onTheWire = OneShotGate()
            await fixture.mail.setSendHook(Self.holdFirstCall(until: answer, reached: onTheWire))
            defer { answer.open() }
            let big = try fixture.queue("Big", on: fixture.first, age: 30)
            let small = try fixture.queue("Small", on: fixture.first, age: 20)
            let other = try fixture.queue("Other", on: fixture.second, age: 10)

            let started = Date()
            let round = Task { await AccountManager.shared.drainOutbox() }
            await onTheWire.wait()
            try await fixture.expectEventually("a message waited for the hanging one") { try fixture.row(small) == nil && fixture.row(other) == nil }
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["Big", "Small"])
            #expect(await fixture.otherMail.sentDrafts.map(\.subject) == ["Other"])
            #expect(Date().timeIntervalSince(started) >= 2 * SyncConfig.outboxMinSendGapSeconds,
                    "the gap between two sends was lost")
            // The round itself ends too: the poll, a start and the network monitor wait for it.
            try await fixture.expectEventually("not in time") { await !AccountManager.shared.isDrainingOutbox }

            for _ in 0..<3 {
                await AccountManager.shared.reconcileOutboxOnForeground()
                #expect(try fixture.row(big)?.outboxStatus == .sending, "a send on the wire was put back")
            }
            #expect(await fixture.mail.sentDrafts.count == 2, "the hanging message was sent a second time")
            #expect(!AccountManager.shared.discardOutboxMessageConfirmed(big))

            answer.open()
            try await fixture.expectEventually("the slow send was never finished") { try fixture.row(big) == nil }
            await round.value
            #expect(await fixture.mail.sentDrafts.count == 2)
            #expect(await fixture.mail.appendedToSent.map(\.draft.subject).sorted() == ["Big", "Small"])
        }
    }

    /// Gmail and Outlook send with one web request, which may stand still for minutes (`HTTPConfig.sendIdleTimeoutSeconds`).
    @Test("Messages behind a web send that hangs go out, on its account and another", arguments: [AccountProvider.gmail, .outlook])
    func slowWebSendHoldsUpNoOther(_ kind: AccountProvider) async throws {
        try await Self.withAccounts { fixture in
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let answer = DispatchSemaphore(value: 0), sends = CallCounter()
            let onTheWire = OneShotGate()
            defer { answer.signal() }
            let done = FakeHTTP.CannedResponse.json(raw: #"{"id":"sent-1","threadId":"thread-1"}"#)
            for path in ["/messages/send", "/sendMail"] {
                http.register(path: path, method: "POST") { _ in
                    guard sends.next() == 1 else { return done }
                    onTheWire.open()
                    return .parked { answer.wait(); return done }
                }
            }
            http.register(path: "/messages/sent-1", method: "GET", response: .json(raw: #"{"id":"sent-1","threadId":"thread-1"}"#))
            let web = try FolderEpochTestFixture.makeAccount(
                id: "web-\(UUID().uuidString.prefix(8).lowercased())", provider: kind, pool: fixture.pool)
            let provider: any EmailProvider = kind == .gmail
                ? GmailProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session)
                : ExchangeProvider(userEmail: "user@example.com", accessToken: { _ in "token" }, session: http.session)
            try await TestProviderRegistry.withRegisteredProvider(accountId: web.id, provider: provider) {
                let big = try fixture.queue("Big", on: web, age: 30)
                let small = try fixture.queue("Small", on: web, age: 20)
                let other = try fixture.queue("Other", on: fixture.second, age: 10)
                let round = Task { await AccountManager.shared.drainOutbox() }
                await onTheWire.wait()
                try await fixture.expectEventually("a message waited for the hanging one") {
                    try fixture.row(small) == nil && fixture.row(other) == nil
                }
                #expect(try fixture.row(big)?.outboxStatus == .sending, "control: the first one still hangs")
                #expect(sends.next() == 3, "each message was sent once")
                try await fixture.expectEventually("not in time") { await !AccountManager.shared.isDrainingOutbox }

                answer.signal()
                try await fixture.expectEventually("the slow send was never finished") { try fixture.row(big) == nil }
                await round.value
                #expect(sends.next() == 4, "a message was sent a second time")
            }
        }
    }

    @Test("A return during a round: the repair after it leaves a send that still runs alone and takes one that nothing runs")
    func repairAfterTheRound() async throws {
        try await Self.withAccounts { fixture in
            let answer = OneShotGate(), onTheWire = OneShotGate()
            await fixture.mail.setSendHook(Self.holdFirstCall(until: answer, reached: onTheWire))
            defer { answer.open() }
            let big = try fixture.queue("Big", on: fixture.first, age: 30)
            let left = try fixture.queue("Left", on: fixture.second, age: 20)
            try await fixture.pool.writeWithoutTransaction {
                try $0.execute(sql: "UPDATE outboxMessage SET status = ? WHERE id = ?", arguments: [OutboxStatus.sending.rawValue, left])
            }
            let round = Task { await AccountManager.shared.drainOutbox() }
            await onTheWire.wait()
            await AccountManager.shared.reconcileOutboxOnForeground()
            #expect(await AccountManager.shared.outboxReconcileIsDue, "precondition: the return found no round")
            #expect(try fixture.row(left)?.outboxStatus == .sending, "the return pushed through the round")

            await round.value
            try await fixture.expectEventually("the message nothing sends stayed at Sending") { try fixture.row(left) == nil }
            try await fixture.expectEventually("not in time") { await !AccountManager.shared.isDrainingOutbox }
            #expect(await fixture.otherMail.sentDrafts.map(\.subject) == ["Left"], "the repaired message didn't go out exactly once")
            #expect(try fixture.row(big)?.outboxStatus == .sending, "a send on the wire was put back")
            #expect(await fixture.mail.sentDrafts.count == 1, "the running send was started a second time")
            #expect(await !AccountManager.shared.outboxReconcileIsDue, "the repair would run without an end")

            answer.open()
            try await fixture.expectEventually("the slow send was never finished") { try fixture.row(big) == nil }
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    @Test("A sent message whose Sent copy is still being filed is filed once")
    func slowSentCopyIsFiledOnce() async throws {
        try await Self.withAccounts { fixture in
            let answer = OneShotGate(), filing = OneShotGate()
            await fixture.mail.setAppendHook(Self.holdFirstCall(until: answer, reached: filing))
            defer { answer.open() }
            let big = try fixture.queue("Big", on: fixture.first, age: 30)
            let round = Task { await AccountManager.shared.drainOutbox() }
            await filing.wait()
            try await fixture.expectEventually("not in time") { await !AccountManager.shared.isDrainingOutbox }
            await AccountManager.shared.reconcileOutboxOnForeground()
            #expect(await fixture.mail.appendedToSent.count == 1, "the Sent copy was filed a second time")

            answer.open()
            try await fixture.expectEventually("not in time") { try fixture.row(big) == nil }
            await round.value
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    @Test("A slow send that fails after its round went on is tried again by the next round")
    func slowFailureIsTriedAgain() async throws {
        try await Self.withAccounts { fixture in
            let answer = OneShotGate(), onTheWire = OneShotGate()
            await fixture.mail.setSendHook(Self.holdFirstCall(until: answer, reached: onTheWire))
            await fixture.mail.setSendThrows(URLError(.networkConnectionLost))
            defer { answer.open() }
            let big = try fixture.queue("Big", on: fixture.first, age: 30)
            await AccountManager.shared.drainOutbox()
            answer.open()
            try await fixture.expectEventually("not in time") { try fixture.row(big)?.outboxStatus == .queued }
            #expect(try fixture.row(big)?.retryCount == 0)

            await fixture.mail.setSendThrows(nil)
            try #require(await OutboxDrainLatch.waitForClear())
            await AccountManager.shared.drainOutbox()
            #expect(try fixture.row(big) == nil)
            #expect(await fixture.mail.sentDrafts.count == 2)
        }
    }

    @Test("An answer lost after the round went on: looked for in Sent, then sent again by the timer alone")
    func answerLostAfterTheRound() async throws {
        try await Self.withAccounts { fixture in
            try fixture.addSentFolders()
            let answer = OneShotGate(), onTheWire = OneShotGate()
            await fixture.mail.setSendHook(Self.holdFirstCall(until: answer, reached: onTheWire))
            await fixture.mail.setSendThrows(SMTPSendError(phase: .content, acceptance: .ambiguous, reason: .connectionLost))
            defer { answer.open() }
            let big = try fixture.queue("Big", on: fixture.first, age: 30)
            await AccountManager.shared.drainOutbox()
            #expect(await !AccountManager.shared.isDrainingOutbox)
            #expect(try fixture.row(big)?.outboxStatus == .sending, "precondition: the send ended within its round")

            answer.open()
            try await fixture.expectEventually("not in time") { try fixture.row(big)?.outboxStatus == .lookThenSend }
            await fixture.mail.setSendThrows(nil)
            // From here on nothing in this test starts a round.
            try await fixture.expectEventually("nobody looked for it") { await !fixture.mail.lookedForInSent.isEmpty }
            let waitEnds = try #require(try fixture.row(big)?.holdUntil)
            try await fixture.expectEventually("it never went out again") { try fixture.row(big) == nil }
            #expect(Date() >= waitEnds, "it went out again before its wait was over")
            #expect(await fixture.mail.sentDrafts.count == 2)
            #expect(await Set(fixture.mail.sentDrafts.map(\.messageId)).count == 1, "both tries carry one Message-ID")
        }
    }

    @Test("One look at a time per account; a slow one holds up no other account, and the next message has its turn")
    func oneLookAtATimePerAccount() async throws {
        try await Self.withAccounts { fixture in
            try fixture.addSentFolders()
            let answer = OneShotGate(), looking = OneShotGate(), looksForStuck = CallCounter()
            defer { answer.open() }
            let stuck = try fixture.queue("Stuck", on: fixture.first, age: 30)
            let same = try fixture.queue("Same", on: fixture.first, age: 20)
            let other = try fixture.queue("Other", on: fixture.second, age: 10)
            try await fixture.pool.writeWithoutTransaction { db in
                for id in [stuck, same, other] {
                    try db.execute(
                        sql: "UPDATE outboxMessage SET status = ?, sentMessageId = ? WHERE id = ?",
                        arguments: [OutboxStatus.lookThenSend.rawValue, "\(id)@example.com", id])
                }
                // Looked for first, and still waiting, so that only a second look can find it.
                try db.execute(
                    sql: "UPDATE outboxMessage SET holdUntil = ? WHERE id = ?", arguments: [Date().addingTimeInterval(1800), stuck])
            }
            await fixture.mail.setInSent { messageId in
                guard messageId.contains(stuck) else { return false }
                guard looksForStuck.next() == 1 else { return true }
                looking.open()
                await answer.wait()
                return false
            }
            let round = Task { await AccountManager.shared.drainOutbox() }
            await looking.wait()
            try await fixture.expectEventually("another account waited for this one's look") { try fixture.row(other) == nil }
            // The round that sent Other holds the Outbox for the gap after it; one asked for meanwhile would only start after it.
            try await fixture.expectEventually("the round never ended") { await !AccountManager.shared.isDrainingOutbox }
            // Asks for another look at Stuck, which must not come before Same's first.
            await AccountManager.shared.drainOutbox()
            #expect(await fixture.mail.lookedForInSent == ["\(stuck)@example.com in Sent"], "two looks at a time on one account")
            #expect(try fixture.row(same)?.outboxStatus == .lookThenSend)
            answer.open()
            try await fixture.expectEventually("the slow look's account was never finished") {
                try fixture.row(stuck) == nil && fixture.row(same) == nil
            }
            #expect(await fixture.mail.lookedForInSent.prefix(2) == ["\(stuck)@example.com in Sent", "\(same)@example.com in Sent"])
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["Same"], "a message found in Sent went out again")
            #expect(await fixture.otherMail.sentDrafts.map(\.subject) == ["Other"])
            await round.value
        }
    }

    @Test("A round that is cancelled ends at once; the send it started goes on")
    func cancelledRoundLeavesTheSend() async throws {
        try await Self.withAccounts { fixture in
            await AccountManager.shared.setOutboxSendWaitForTesting(Self.deadline * 10)
            let answer = OneShotGate(), onTheWire = OneShotGate()
            await fixture.mail.setSendHook(Self.holdFirstCall(until: answer, reached: onTheWire))
            defer { answer.open() }
            let big = try fixture.queue("Big", on: fixture.first, age: 30)
            let round = Task { await AccountManager.shared.drainOutbox() }
            await onTheWire.wait()
            round.cancel()
            try await fixture.expectEventually("not in time") { await !AccountManager.shared.isDrainingOutbox }
            #expect(try fixture.row(big)?.outboxStatus == .sending)
            answer.open()
            try await fixture.expectEventually("the cancelled round took its send with it") { try fixture.row(big) == nil }
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    /// What the send is doing when iOS freezes the app. `connectingStuck`: a step that ignores the cancelled send.
    enum FreezeStep: CaseIterable { case connecting, connectingStuck, uploading }

    @Test("A send under way when iOS freezes the app ends then, costs no try, and goes out again on the return",
          arguments: FreezeStep.allCases)
    func freezeEndsTheSend(_ step: FreezeStep) async throws {
        try await Self.withAccounts { fixture in
            let resume = { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
            defer { resume() }
            let underWay = OneShotGate(), sessions = CallCounter()
            let provider = IMAPProvider(
                host: "127.0.0.1", port: 1, username: "user@example.com", password: "password",
                senderEmail: "user@example.com", smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            provider.setSMTPSessionFactoryForTesting {
                FreezeSession(waitsAt: sessions.next() == 1 ? step : nil, underWay: underWay)
            }
            try await TestProviderRegistry.withRegisteredProvider(accountId: fixture.first.id, provider: provider) {
                let big = try fixture.queue("Big", on: fixture.first, age: 30)
                let round = Task { await AccountManager.shared.drainOutbox() }
                await underWay.wait()
                NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
                resume()
                await round.value
                try await fixture.expectEventually("the send outlived its connection") {
                    await AccountManager.shared.outboxIsIdleForTesting
                }
                let ended = try #require(try fixture.row(big))
                #expect(ended.sentAt == nil)
                #expect(ended.retryCount == 0, "the freeze counted as a refusal by the server")
                await AccountManager.shared.reconcileOutboxOnForeground()
                #expect(try fixture.row(big)?.sentAt != nil, "the return did not send it again")
                #expect(sessions.next() == 3, "one send before the freeze, one after")
            }
        }
    }

    @Test("A frozen send whose result could not be saved is looked for on this return, though its round is still open")
    func freezeRefusesTheResult() async throws {
        try await Self.withAccounts(suspends: true) { fixture in
            let resume = { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
            defer { resume() }
            let underWay = OneShotGate(), sessions = CallCounter()
            let provider = IMAPProvider(
                host: "127.0.0.1", port: 1, username: "user@example.com", password: "password",
                senderEmail: "user@example.com", smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            provider.setSMTPSessionFactoryForTesting {
                FreezeSession(waitsAt: sessions.next() == 1 ? .uploading : nil, underWay: underWay)
            }
            await AccountManager.shared.setOutboxSendWaitForTesting(Self.deadline)
            try await TestProviderRegistry.withRegisteredProvider(accountId: fixture.first.id, provider: provider) {
                let big = try fixture.queue("Big", on: fixture.first, age: 30)
                let round = Task { await AccountManager.shared.drainOutbox() }
                await underWay.wait()
                NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
                try await fixture.expectEventually("the send outlived its connection") {
                    await AccountManager.shared.liveOutboxSends.isEmpty
                }
                #expect(try fixture.row(big)?.outboxStatus == .sending, "precondition: the database took the result")
                resume()
                #expect(await AccountManager.shared.isDrainingOutbox, "precondition: the round ended before the return")
                await AccountManager.shared.reconcileOutboxOnForeground()
                await round.value
                // Nothing says how far it got, so Sent is looked at before it goes out again.
                try await fixture.expectEventually("it stays at Sending until the next return") {
                    try fixture.row(big)?.outboxStatus == .lookThenSend
                }
                #expect(sessions.next() == 2, "it went out again without a look")
            }
        }
    }

    private struct FreezeSession: SMTPSubmissionSession {
        let waitsAt: FreezeStep?
        let underWay: OneShotGate

        private func wait() async throws {
            underWay.open()
            try await Task.sleep(for: .seconds(OutboxSlowSendTests.deadline * 3))
        }
        func openConnection() async throws {
            if waitsAt == .connecting { try await wait() }
            if waitsAt == .connectingStuck {
                try? await wait()
                throw TimeoutError(duration: 1)
            }
        }
        func authenticate(username: String, password: String) async throws {}
        func submit(_ email: Email) async throws {
            guard waitsAt == .uploading else { return }
            do {
                try await wait()
            } catch {
                // What SwiftMail reports for a cancelled upload.
                throw SMTPSendError(phase: .content, acceptance: .notAccepted, reason: .cancelled)
            }
        }
        func close() async throws {}
    }

    @Test("A round waits 30 seconds for one send, as long as a send could take when it had a limit")
    func theRealWait() async {
        #expect(SyncConfig.outboxSendWaitSeconds == 30)
        #expect(await AccountManager.shared.outboxSendWaitSeconds == SyncConfig.outboxSendWaitSeconds)
    }
}
