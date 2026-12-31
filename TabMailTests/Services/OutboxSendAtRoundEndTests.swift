/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Synchronization
import Testing
@testable import TabMail

/// THE SYSTEM PROPERTY: an email the user sends goes out by itself, once, also when Send is pressed while an Outbox
/// round ends (#2438). A round looks for the next email for the last time a moment before it lets the Outbox go, and
/// in between the send's own round is refused. The same goes for Retry on an email the open round has just tried.
@Suite("Outbox: a send pressed while a round ends goes out by itself", .serialized, .processGlobalState)
struct OutboxSendAtRoundEndTests {
    /// Watches the Outbox's reads and can hold a round at its last one, which comes after its last look for an email, or
    /// at a look.
    private final class Reads: Sendable {
        private struct State {
            var armed = false, armedAtLook = false, isHeld = false
            var rounds = 0, repairs = 0
        }
        private let state = Mutex(State())
        private let release = DispatchSemaphore(value: 0)

        var isHeld: Bool { state.withLock { $0.isHeld } }
        /// Rounds that came to their end, the held one included.
        var rounds: Int { state.withLock { $0.rounds } }
        /// Runs of `reconcileOutbox`.
        var repairs: Int { state.withLock { $0.repairs } }
        func holdTheNextRound() { state.withLock { $0.armed = true } }
        /// The look then has the Outbox as it is now: what is stored meanwhile comes too late for it.
        func holdTheNextLook() { state.withLock { $0.armedAtLook = true } }
        func letGo() { release.signal() }

        /// On the database's own queue, before the statement runs but after its read has fixed what it sees.
        func statement(_ sql: String) {
            guard sql.hasPrefix(#"SELECT * FROM "outboxMessage" WHERE"#) else { return }
            if sql.hasSuffix(#"WHERE "status" = ?"#) { state.withLock { $0.repairs += 1 } }
            let isLook = sql.contains(#""status" IN ("#) && sql.contains(#"ORDER BY "createdAt""#)
            let isLast = sql.contains(#"("status" = ?) AND ("sentAt" IS NULL)"#)
            let holds = state.withLock { state in
                if isLast { state.rounds += 1 }
                let holds = isLast && state.armed || isLook && state.armedAtLook
                if holds { (state.armed, state.armedAtLook, state.isHeld) = (false, false, true) }
                return holds
            }
            // The limit only ends a test that failed before it let go.
            if holds { _ = release.wait(timeout: .now() + 20) }
        }
    }

    private struct Fixture {
        let pool: DatabasePool
        let account: Account
        let mail = MockEmailProvider()
        let reads: Reads

        /// Send, as the Send button queues it. Returns once the send's own round has asked for the Outbox.
        func send(_ subject: String, holdsForUndo: Bool = false) async throws -> (outboxId: String, holdUntil: Date?) {
            var draft = Draft(
                id: "draft-\(subject)", accountId: account.id, toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
                subject: subject, body: "Body", replyToId: nil, isForward: false, editHistoryJSON: nil,
                createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970)
            draft.instanceEpoch = "E1"
            let stored = draft
            try await pool.write { try stored.insert($0) }
            let before = Date()
            let queued = try await AccountManager.shared.queueSend(
                draft: DraftMessage(to: ["recipient@example.com"], subject: subject, body: "Body"),
                from: account, draftId: stored.id, instanceEpoch: "E1", holdsForUndo: holdsForUndo)
            let asked = await eventually { await AccountManager.shared.outboxAskedAt >= before }
            try #require(asked, "control: the send's own round came")
            return queued
        }

        /// A round held at its last read, or at its look, with the Outbox still its own.
        func heldRound(atItsLook: Bool = false) async throws -> Task<Void, Never> {
            if atItsLook { reads.holdTheNextLook() } else { reads.holdTheNextRound() }
            let round = Task { await AccountManager.shared.drainOutbox() }
            let held = await eventually { reads.isHeld }
            try #require(held, "control: the round is held")
            try #require(await AccountManager.shared.isDrainingOutbox, "control: the round still owns the Outbox")
            return round
        }

        func row(_ id: String) async throws -> OutboxMessage? {
            try await pool.read { try OutboxMessage.fetchOne($0, key: id) }
        }

        func eventually(within seconds: TimeInterval = 5, _ condition: () async throws -> Bool) async rethrows -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if try await condition() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return try await condition()
        }

        /// The Outbox has come to rest and stays there. `rounds`: how many it took, where a test counts them.
        func expectRest(rounds: Int?, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try #require(await OutboxDrainLatch.waitForClear(), "the Outbox never came to rest", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(500))
            if let rounds { #expect(reads.rounds == rounds, "rounds", sourceLocation: sourceLocation) }
            #expect(await !AccountManager.shared.outboxRoundIsDue, "a round is still owed", sourceLocation: sourceLocation)
        }
    }

    private static func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let reads = Reads()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB(trace: { reads.statement($0) })
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let restoreAI = AITestSetting.save()
        defer { restoreAI() }
        AITestSetting.set(aiOff: true)
        let wasConnected = NetworkMonitor.checkConnected()
        defer { NetworkMonitor.setConnectedForTesting(wasConnected) }
        NetworkMonitor.setConnectedForTesting(true)
        let account = try FolderEpochTestFixture.makeAccount(
            id: "round-end-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        try #require(await OutboxDrainLatch.waitForClear(), "an earlier round still owns the Outbox")
        let fixture = Fixture(pool: pool, account: account, reads: reads)
        try await TestProviderRegistry.withRegisteredProvider(accountId: account.id, provider: fixture.mail) {
            defer { reads.letGo() }
            try await body(fixture)
        }
        _ = await OutboxDrainLatch.waitForClear()
    }

    enum Pressed: CaseIterable, CustomTestStringConvertible {
        /// The control: the round has let the Outbox go.
        case afterTheRound
        case whileTheRoundEnds
        var testDescription: String { self == .afterTheRound ? "after the round" : "while the round ends" }
    }

    @Test("It goes out once, by itself, when its undo window is over", arguments: Pressed.allCases)
    func goesOutByItself(_ pressed: Pressed) async throws {
        try await Self.withFixture { fixture in
            // A round with nothing to send, as the regular check for new mail starts one.
            let round: Task<Void, Never>
            if pressed == .whileTheRoundEnds {
                round = try await fixture.heldRound()
            } else {
                round = Task { await AccountManager.shared.drainOutbox() }
                await round.value
            }
            let queued = try await fixture.send("Hello", holdsForUndo: true)
            fixture.reads.letGo()
            await round.value

            let holdUntil = try #require(queued.holdUntil, "control: the send has an undo window")
            let wentOut = try await fixture.eventually(within: holdUntil.timeIntervalSinceNow + 10) {
                try await fixture.row(queued.outboxId) == nil
            }
            let status = try await fixture.row(queued.outboxId)?.status ?? "gone"
            #expect(wentOut, "10 s after its undo window the email is still \(status)")
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["Hello"])
        }
    }

    @Test("Three emails sent while a round ends go out once each, in one more round")
    func severalSendsStartOneRound() async throws {
        try await Self.withFixture { fixture in
            let round = try await fixture.heldRound()
            for subject in ["One", "Two", "Three"] { _ = try await fixture.send(subject) }
            let askedAt = await AccountManager.shared.outboxAskedAt
            fixture.reads.letGo()
            await round.value

            let allSent = await fixture.eventually(within: 20) { await fixture.mail.sentDrafts.count >= 3 }
            #expect(allSent, "the emails never went out")
            try await fixture.expectRest(rounds: 2)
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["One", "Two", "Three"])
            // An email after a web server's error gets its next counted try only when a round is asked for.
            #expect(await AccountManager.shared.outboxAskedAt == askedAt, "the extra round counts as asked for by nobody")
        }
    }

    @Test("An email sent while a round looks for the next one goes out in one more round")
    func sentDuringALook() async throws {
        try await Self.withFixture { fixture in
            let round = try await fixture.heldRound(atItsLook: true)
            _ = try await fixture.send("Hello")
            fixture.reads.letGo()
            await round.value

            let sent = await fixture.eventually { await !fixture.mail.sentDrafts.isEmpty }
            #expect(sent, "the email never went out")
            try await fixture.expectRest(rounds: 2)
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    /// The round's next look serves what was asked for during a send, so no other round follows it.
    @Test("An email that fails while another round is asked for isn't tried again at once")
    func failedEmailWaitsForTheNextRound() async throws {
        try await Self.withFixture { fixture in
            let answer = OneShotGate(), onTheWire = OneShotGate()
            await fixture.mail.setSendHook { onTheWire.open(); await answer.wait() }
            await fixture.mail.setSendThrows(URLError(.notConnectedToInternet))
            defer { answer.open() }
            let queued = try await fixture.send("Hello")
            await onTheWire.wait()
            await AccountManager.shared.drainOutbox()
            #expect(await AccountManager.shared.outboxRoundIsDue, "control: that round was refused")
            answer.open()

            try await fixture.expectRest(rounds: 1)
            #expect(try await fixture.row(queued.outboxId)?.outboxStatus == .queued, "control: the send failed and may be tried again")
            #expect(await fixture.mail.sentDrafts.count == 1, "it was tried again at once")
        }
    }

    @Test("A round cancelled while it ends still leaves a round for the send, and only one")
    func cancelledRoundStartsOneMore() async throws {
        try await Self.withFixture { fixture in
            let round = try await fixture.heldRound()
            _ = try await fixture.send("Hello")
            round.cancel()
            fixture.reads.letGo()
            await round.value

            let sent = await fixture.eventually { await !fixture.mail.sentDrafts.isEmpty }
            #expect(sent, "the email never went out")
            try await fixture.expectRest(rounds: 2)
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    @Test("Without a network the round that is owed is dropped, and the reconnect's round sends the email")
    func offlineOwesNothing() async throws {
        try await Self.withFixture { fixture in
            let round = try await fixture.heldRound()
            let queued = try await fixture.send("Hello")
            NetworkMonitor.setConnectedForTesting(false)
            fixture.reads.letGo()
            await round.value

            try await fixture.expectRest(rounds: 1)
            #expect(try await fixture.row(queued.outboxId)?.outboxStatus == .queued)
            #expect(await fixture.mail.sentDrafts.isEmpty, "control: nothing goes out without a network")

            NetworkMonitor.setConnectedForTesting(true)
            await AccountManager.shared.drainOutbox()
            try await fixture.expectRest(rounds: 2)
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    @Test("A return to the app and a send while a round ends start one repair and one round")
    func repairAndRoundStartOnce() async throws {
        try await Self.withFixture { fixture in
            let round = try await fixture.heldRound()
            await AccountManager.shared.reconcileOutboxOnForeground()
            #expect(await AccountManager.shared.outboxReconcileIsDue, "control: the repair had to wait")
            _ = try await fixture.send("Hello")
            #expect(fixture.reads.repairs == 0, "control: no repair ran yet")
            fixture.reads.letGo()
            await round.value

            let sent = await fixture.eventually { await !fixture.mail.sentDrafts.isEmpty }
            #expect(sent, "the email never went out")
            try await fixture.expectRest(rounds: 2)
            #expect(fixture.reads.repairs == 1)
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    // MARK: - Retry

    /// What the person does with an email that just ended Failed.
    enum AfterFailed: CaseIterable, CustomTestStringConvertible {
        /// The control: the round that failed it is over.
        case retryAfterTheRound
        case retry, retryTwice, retryThenDiscard, retryThenDrafts
        var testDescription: String {
            switch self {
            case .retryAfterTheRound: "Retry after the round"
            case .retry: "Retry"
            case .retryTwice: "Retry twice"
            case .retryThenDiscard: "Retry, then Discard"
            case .retryThenDrafts: "Retry, then Move to Drafts"
            }
        }
    }

    /// A round holds the Outbox for some seconds after its last send, and has had its try at the email.
    @Test("Retry on an email the open round has just failed sends it once, unless it is taken back", arguments: AfterFailed.allCases)
    func retryWhileTheRoundIsOpen(_ action: AfterFailed) async throws {
        try await Self.withFixture { fixture in
            try FolderEpochTestFixture.insertFolder(accountId: fixture.account.id, path: "Drafts", role: .drafts, pool: fixture.pool)
            let id = try await Self.failedEmail(fixture)
            if action == .retryAfterTheRound {
                try await fixture.expectRest(rounds: 1)
            } else {
                try #require(await AccountManager.shared.isDrainingOutbox, "control: the round still owns the Outbox")
            }
            #expect(AccountManager.shared.retryOutboxMessage(id), "control: the Retry was taken")
            switch action {
            case .retryAfterTheRound, .retry: break
            case .retryTwice: #expect(!AccountManager.shared.retryOutboxMessage(id), "control: the second tap changes nothing")
            case .retryThenDiscard: #expect(AccountManager.shared.discardOutboxMessageConfirmed(id), "control: it was discarded")
            case .retryThenDrafts:
                let result = AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(id)
                #expect(result == .moved, "control: it was moved to Drafts")
            }

            let isTakenBack = action == .retryThenDiscard || action == .retryThenDrafts
            let tries = isTakenBack ? 1 : 2
            let sent = await fixture.eventually(within: 10) { await fixture.mail.sentDrafts.count == tries }
            #expect(sent, "10 s after Retry the email hasn't gone out")
            try await fixture.expectRest(rounds: isTakenBack ? nil : 2)
            #expect(await fixture.mail.sentDrafts.count == tries, "tries, the failed one included")
            #expect(try await fixture.row(id) == nil)
        }
    }

    @Test("A Retry leaves an email that may already be out to its look in Sent, and its wait as long as it was")
    func retryKeepsTheLookInSent() async throws {
        try await Self.withFixture { fixture in
            try FolderEpochTestFixture.insertFolder(accountId: fixture.account.id, path: "Sent", role: .sent, pool: fixture.pool)
            var other = OutboxMessage(
                accountId: fixture.account.id,
                draft: DraftMessage(to: ["recipient@example.com"], subject: "Maybe out", body: "Body"))
            other.status = OutboxStatus.lookThenSend.rawValue
            other.sentMessageId = "maybe-out@example.com"
            other.holdUntil = Date().addingTimeInterval(60)
            let maybeOut = other
            try await fixture.pool.write { try maybeOut.insert($0) }
            let before = try #require(try await fixture.row(maybeOut.id))

            let id = try await Self.failedEmail(fixture)
            #expect(AccountManager.shared.retryOutboxMessage(id), "control: the Retry was taken")
            let sent = await fixture.eventually(within: 10) { await fixture.mail.sentDrafts.count == 2 }
            #expect(sent, "10 s after Retry the email hasn't gone out")
            // Its looks read what a round's last read does, so the rounds aren't counted here.
            try await fixture.expectRest(rounds: nil)
            await AccountManager.shared.outboxWakeUp?.cancel()

            let after = try #require(try await fixture.row(maybeOut.id))
            #expect(after.outboxStatus == .lookThenSend)
            #expect(after.holdUntil == before.holdUntil)
            #expect(after.retryCount == before.retryCount)
            #expect(await !fixture.mail.lookedForInSent.isEmpty, "control: it was looked for in Sent")
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["Hello", "Hello"])
        }
    }

    /// The round the first Retry starts takes both emails, and the round the second one asks for takes them again.
    @Test("Two failed emails retried together get two tries each while the server refuses them, and go out once each")
    func retriedTogetherGetTwoTriesEach() async throws {
        try await Self.withFixture { fixture in
            let ids = [try await Self.failedEmail(fixture, "One"), try await Self.failedEmail(fixture, "Two")]
            try await fixture.expectRest(rounds: nil)
            let before = await fixture.mail.sentDrafts.count
            await fixture.mail.setSendThrows(SMTPSendError(
                phase: .rcptTo, acceptance: .notAccepted,
                reason: .reply(SMTPResponse(code: 550, message: "550 5.1.1 No such user"))))
            for id in ids { #expect(AccountManager.shared.retryOutboxMessage(id), "control: the Retry was taken") }

            let tried = await fixture.eventually(within: 20) { await fixture.mail.sentDrafts.count == before + 4 }
            #expect(tried, "control: both emails were tried twice")
            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.dropFirst(before).map(\.subject).sorted() == ["One", "One", "Two", "Two"])
            for id in ids {
                let row = try #require(try await fixture.row(id))
                #expect(row.outboxStatus == .queued)
                #expect(OutboxTries(retryCount: row.retryCount).refused == 2)
            }

            await fixture.mail.setSendThrows(nil)
            await AccountManager.shared.drainOutbox()
            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.dropFirst(before + 4).map(\.subject).sorted() == ["One", "Two"])
            for id in ids { #expect(try await fixture.row(id) == nil) }
        }
    }

    /// An email whose send just ended Failed; the next one would go through.
    private static func failedEmail(_ fixture: Fixture, _ subject: String = "Hello") async throws -> String {
        await fixture.mail.setSendThrows(SMTPError.messageTooLarge(messageSizeOctets: 2, maximumMessageSizeOctets: 1))
        let queued = try await fixture.send(subject)
        let failed = try await fixture.eventually { try await fixture.row(queued.outboxId)?.outboxStatus == .failed }
        try #require(failed, "control: the email ended Failed")
        await fixture.mail.setSendThrows(nil)
        return queued.outboxId
    }
}
