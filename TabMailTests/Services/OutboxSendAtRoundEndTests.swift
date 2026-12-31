/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// THE SYSTEM PROPERTY: an email the user sends goes out by itself, once, also when Send is pressed while an Outbox
/// round ends (#2438). A round looks for the next email for the last time a moment before it lets the Outbox go, and
/// in between the send's own round is refused.
@Suite("Outbox: a send pressed while a round ends goes out by itself", .serialized, .processGlobalState)
struct OutboxSendAtRoundEndTests {
    /// Watches the Outbox's reads and can hold a round at its last one, which comes after its last look for an email.
    private final class Reads: Sendable {
        private struct State {
            var armed = false, isHeld = false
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
        func letGo() { release.signal() }

        /// On the database's own queue, before the statement runs.
        func statement(_ sql: String) {
            guard sql.hasPrefix(#"SELECT * FROM "outboxMessage" WHERE"#) else { return }
            if sql.hasSuffix(#"WHERE "status" = ?"#) { state.withLock { $0.repairs += 1 } }
            guard sql.contains(#"("status" = ?) AND ("sentAt" IS NULL)"#) else { return }
            let holds = state.withLock { state in
                state.rounds += 1
                defer { state.armed = false }
                if state.armed { state.isHeld = true }
                return state.armed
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

        /// A round held at its last read, with the Outbox still its own.
        func roundHeldAtItsEnd() async throws -> Task<Void, Never> {
            reads.holdTheNextRound()
            let round = Task { await AccountManager.shared.drainOutbox() }
            let held = await eventually { reads.isHeld }
            try #require(held, "control: the round is held at its last read")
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

        /// The Outbox has come to rest and stays there.
        func expectRest(rounds: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try #require(await OutboxDrainLatch.waitForClear(), "the Outbox never came to rest", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(500))
            #expect(reads.rounds == rounds, "rounds", sourceLocation: sourceLocation)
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
                round = try await fixture.roundHeldAtItsEnd()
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
            let round = try await fixture.roundHeldAtItsEnd()
            for subject in ["One", "Two", "Three"] { _ = try await fixture.send(subject) }
            fixture.reads.letGo()
            await round.value

            let allSent = await fixture.eventually(within: 20) { await fixture.mail.sentDrafts.count >= 3 }
            #expect(allSent, "the emails never went out")
            try await fixture.expectRest(rounds: 2)
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["One", "Two", "Three"])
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
            let round = try await fixture.roundHeldAtItsEnd()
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
            let round = try await fixture.roundHeldAtItsEnd()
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
            let round = try await fixture.roundHeldAtItsEnd()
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
}
