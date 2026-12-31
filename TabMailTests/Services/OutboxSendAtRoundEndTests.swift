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

    private static func withFixture(suspends: Bool = false, _ body: (Fixture) async throws -> Void) async throws {
        let reads = Reads()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB(suspends: suspends, trace: { reads.statement($0) })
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
            do { try await body(fixture) } catch {
                await AccountManager.shared.setOutboxSendWaitForTesting(SyncConfig.outboxSendWaitSeconds)
                throw error
            }
            await AccountManager.shared.setOutboxSendWaitForTesting(SyncConfig.outboxSendWaitSeconds)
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

    // MARK: - Reconnect

    /// When the network is back, seen from the send that lost it.
    enum Back: CaseIterable, CustomTestStringConvertible {
        /// The control: the send has failed and its round is over.
        case afterTheRound
        case duringTheSend, whileTheRoundEnds
        /// The round has gone on without the send, which fails later.
        case duringASendThatOutlastsItsRound
        var testDescription: String {
            switch self {
            case .afterTheRound: "after the round"
            case .duringTheSend: "during the send"
            case .whileTheRoundEnds: "after the send failed, while its round ends"
            case .duringASendThatOutlastsItsRound: "during a send that outlasts its round"
            }
        }
    }

    /// What `NetworkMonitor` does for the Outbox when the network goes, and when it comes back.
    private static func networkGoes() { NetworkMonitor.setConnectedForTesting(false) }
    private static func networkComesBack() async {
        NetworkMonitor.setConnectedForTesting(true)
        NetworkMonitor.noteUpdate(connected: true, wasConnected: false, interfaceChanged: false)
        await AccountManager.shared.drainOutbox()
    }

    /// An email on its way to the server until `answer` opens; its first `failures` sends fail, set as each one ends, as
    /// the next can start at once. `outlastsItsRound`: the round has gone on without it.
    private static func emailOnTheWire(
        _ fixture: Fixture, failsWith error: any Error, answer: OneShotGate, outlastsItsRound: Bool, failures: Int = 1
    ) async throws -> String {
        if outlastsItsRound { await AccountManager.shared.setOutboxSendWaitForTesting(0.2) }
        let onTheWire = OneShotGate(), mail = fixture.mail
        await mail.setSendHook {
            let isLost = await mail.sentDrafts.count <= failures
            onTheWire.open()
            await answer.wait()
            await mail.setSendThrows(isLost ? error : nil)
        }
        let id = try await fixture.send("Hello").outboxId
        await onTheWire.wait()
        if outlastsItsRound { try await roundIsOver(fixture, "the round is over, the send isn't") }
        return id
    }

    /// Not `OutboxDrainLatch`: that waits for the send too.
    private static func roundIsOver(_ fixture: Fixture, _ control: Comment) async throws {
        let isOver = await fixture.eventually { await !AccountManager.shared.isDrainingOutbox }
        try #require(isOver, control)
    }

    @Test("An email whose send lost the network goes out once when the network is back", arguments: Back.allCases)
    func sendsAfterAReconnect(_ back: Back) async throws {
        try await Self.withFixture { fixture in
            let outlasts = back == .duringASendThatOutlastsItsRound
            let answer = OneShotGate()
            defer { answer.open() }
            let id = try await Self.emailOnTheWire(
                fixture, failsWith: URLError(.networkConnectionLost), answer: answer, outlastsItsRound: outlasts)
            if back == .duringTheSend || outlasts {
                Self.networkGoes()
                await Self.networkComesBack()
            }
            if outlasts {
                try await Self.roundIsOver(fixture, "the reconnect's round is over too")
                #expect(await fixture.mail.sentDrafts.count == 1, "control: it passed over the email being sent")
            }
            let askedAt = await AccountManager.shared.outboxAskedAt
            answer.open()
            // Not where the round is over: the next try then starts at once, and can be done before the row is read.
            if !outlasts {
                let failed = try await fixture.eventually { try await fixture.row(id)?.outboxStatus == .queued }
                try #require(failed, "control: the send failed and the email may go out again")
            }
            if back == .whileTheRoundEnds {
                try #require(await AccountManager.shared.isDrainingOutbox, "control: the round still owns the Outbox")
                Self.networkGoes()
                await Self.networkComesBack()
            }
            if back == .afterTheRound {
                try await fixture.expectRest(rounds: 1)
                #expect(await fixture.mail.sentDrafts.count == 1, "control: it waits for the network")
                Self.networkGoes()
                await Self.networkComesBack()
            }

            let sent = await fixture.eventually(within: 10) { await fixture.mail.sentDrafts.count == 2 }
            #expect(sent, "10 s after the reconnect the email hasn't gone out")
            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.count == 2, "the lost send and one more")
            #expect(try await fixture.row(id) == nil)
            if outlasts {
                #expect(await AccountManager.shared.outboxAskedAt == askedAt, "that round counted as the user's own")
            }
        }
    }

    /// Its round is over, so a round that starts for every failure would show here as a second send.
    @Test("A send that outlasts its round and fails with no reconnect since waits for the next round")
    func noReconnectNoTry() async throws {
        try await Self.withFixture { fixture in
            let answer = OneShotGate()
            defer { answer.open() }
            let id = try await Self.emailOnTheWire(
                fixture, failsWith: URLError(.networkConnectionLost), answer: answer, outlastsItsRound: true, failures: 2)
            answer.open()
            let failed = try await fixture.eventually { try await fixture.row(id)?.outboxStatus == .queued }
            try #require(failed, "control: the send failed and the email may go out again")

            try await fixture.expectRest(rounds: 1)
            #expect(await fixture.mail.sentDrafts.count == 1, "it was tried again at once")
        }
    }

    @Test("Three reconnects during a send that fails give it one more try, not three", arguments: [false, true])
    func oneMoreTryHoweverOftenTheNetworkCameBack(outlastsItsRound: Bool) async throws {
        try await Self.withFixture { fixture in
            let answer = OneShotGate()
            defer { answer.open() }
            let id = try await Self.emailOnTheWire(
                fixture, failsWith: URLError(.networkConnectionLost), answer: answer, outlastsItsRound: outlastsItsRound,
                failures: 2)
            for _ in 1...3 {
                Self.networkGoes()
                await Self.networkComesBack()
            }
            if outlastsItsRound { try await Self.roundIsOver(fixture, "the reconnects' rounds are over") }
            answer.open()

            let triedAgain = await fixture.eventually(within: 10) { await fixture.mail.sentDrafts.count == 2 }
            #expect(triedAgain, "control: it got its one more try")
            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.count == 2)
            #expect(try await fixture.row(id)?.outboxStatus == .queued, "control: that try failed too")
        }
    }

    /// A send that ended without the network being the cause, with what its row then says.
    enum Ending: CaseIterable, CustomTestStringConvertible {
        case refused, mayBeOut, tryLater
        var error: SMTPSendError {
            switch self {
            case .refused: SMTPSendError(
                phase: .rcptTo, acceptance: .notAccepted,
                reason: .reply(SMTPResponse(code: 550, message: "550 5.1.1 No such user")))
            case .mayBeOut: SMTPSendError(phase: .content, acceptance: .ambiguous, reason: .timedOut)
            case .tryLater: SMTPSendError(
                phase: .rcptTo, acceptance: .notAccepted,
                reason: .reply(SMTPResponse(code: 451, message: "451 4.7.1 Try again later")))
            }
        }
        var status: OutboxStatus {
            switch self {
            case .refused: .queued
            case .mayBeOut: .lookThenSend
            case .tryLater: .waits
            }
        }
        var testDescription: String {
            switch self {
            case .refused: "refused"
            case .mayBeOut: "may already be out"
            case .tryLater: "the server asked to try later"
            }
        }
    }

    @Test("A reconnect during the send gives no other email a try",
          arguments: Ending.allCases, [false, true])
    func reconnectGivesNoOtherATry(_ ending: Ending, outlastsItsRound: Bool) async throws {
        try await Self.withFixture { fixture in
            let answer = OneShotGate()
            defer { answer.open() }
            let id = try await Self.emailOnTheWire(
                fixture, failsWith: ending.error, answer: answer, outlastsItsRound: outlastsItsRound)
            Self.networkGoes()
            await Self.networkComesBack()
            if outlastsItsRound { try await Self.roundIsOver(fixture, "the reconnect's round is over") }
            answer.open()
            let ended = try await fixture.eventually { try await fixture.row(id)?.outboxStatus == ending.status }
            try #require(ended, "control: the row says how the send ended")

            try await fixture.expectRest(rounds: nil)
            await AccountManager.shared.outboxWakeUp?.cancel()
            #expect(await fixture.mail.sentDrafts.count == 1, "the reconnect gave it a try")
            #expect(try await fixture.row(id)?.outboxStatus == ending.status)
        }
    }

    @Test("Of two emails, one cut off and one refused, a reconnect sends only the first again")
    func reconnectLeavesTheRefusedOne() async throws {
        try await Self.withFixture { fixture in
            let mail = fixture.mail, refusal = Ending.refused.error
            await mail.setSendHook {
                switch await mail.sentDrafts.count {
                case 1: await mail.setSendThrows(URLError(.networkConnectionLost))
                case 2: await mail.setSendThrows(refusal)
                default: await mail.setSendThrows(nil)
                }
            }
            let cutOff = try await fixture.send("Cut off").outboxId
            let refused = try await fixture.send("Refused").outboxId
            let bothFailed = try await fixture.eventually(within: 10) {
                try await fixture.row(refused).map { OutboxTries(retryCount: $0.retryCount).refused == 1 } ?? false
            }
            try #require(bothFailed, "control: the server refused the second")
            #expect(await mail.sentDrafts.map(\.subject) == ["Cut off", "Refused"], "control: one try each")
            try #require(await AccountManager.shared.isDrainingOutbox, "control: the round still owns the Outbox")
            Self.networkGoes()
            await Self.networkComesBack()

            try await fixture.expectRest(rounds: nil)
            #expect(await mail.sentDrafts.map(\.subject) == ["Cut off", "Refused", "Cut off"])
            #expect(try await fixture.row(cutOff) == nil)
            #expect(try await fixture.row(refused)?.outboxStatus == .queued)
        }
    }

    @Test("An email refused once and then cut off goes out when the network is back")
    func refusedBeforeAndThenCutOff() async throws {
        try await Self.withFixture { fixture in
            let mail = fixture.mail, refusal = Ending.refused.error
            await mail.setSendHook {
                switch await mail.sentDrafts.count {
                case 1: await mail.setSendThrows(refusal)
                case 2:
                    Self.networkGoes()
                    await Self.networkComesBack()
                    await mail.setSendThrows(URLError(.networkConnectionLost))
                default: await mail.setSendThrows(nil)
                }
            }
            let id = try await fixture.send("Hello").outboxId
            let wasRefused = try await fixture.eventually(within: 10) {
                try await fixture.row(id).map { OutboxTries(retryCount: $0.retryCount).refused == 1 } ?? false
            }
            try #require(wasRefused, "control: the server refused it")
            try await fixture.expectRest(rounds: nil)
            #expect(await mail.sentDrafts.count == 1, "control: it waits for the next round")

            await AccountManager.shared.drainOutbox()
            try await fixture.expectRest(rounds: nil)
            #expect(await mail.sentDrafts.count == 3, "the refused send, the one cut off and one more")
            #expect(try await fixture.row(id) == nil)
        }
    }

    @Test("An email moved to Drafts or discarded after its send was cut off stays unsent when the network is back",
          arguments: [false, true])
    func takenBackAfterTheFailure(movesToDrafts: Bool) async throws {
        try await Self.withFixture { fixture in
            try FolderEpochTestFixture.insertFolder(accountId: fixture.account.id, path: "Drafts", role: .drafts, pool: fixture.pool)
            let answer = OneShotGate()
            defer { answer.open() }
            let id = try await Self.emailOnTheWire(
                fixture, failsWith: URLError(.networkConnectionLost), answer: answer, outlastsItsRound: false)
            answer.open()
            let failed = try await fixture.eventually { try await fixture.row(id)?.outboxStatus == .queued }
            try #require(failed, "control: the send failed and the email may go out again")
            if movesToDrafts {
                #expect(AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(id) == .moved, "control: moved to Drafts")
            } else {
                #expect(AccountManager.shared.discardOutboxMessageConfirmed(id), "control: discarded")
            }
            try #require(await AccountManager.shared.isDrainingOutbox, "control: the round still owns the Outbox")
            Self.networkGoes()
            await Self.networkComesBack()

            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.count == 1)
            #expect(try await fixture.row(id) == nil)
        }
    }

    @Test("A send that fails without a network, after one that came and went, waits for the next reconnect",
          arguments: [false, true])
    func failsWithoutANetwork(outlastsItsRound: Bool) async throws {
        try await Self.withFixture { fixture in
            let answer = OneShotGate()
            defer { answer.open() }
            let id = try await Self.emailOnTheWire(
                fixture, failsWith: URLError(.networkConnectionLost), answer: answer, outlastsItsRound: outlastsItsRound)
            Self.networkGoes()
            await Self.networkComesBack()
            if outlastsItsRound { try await Self.roundIsOver(fixture, "the reconnect's round is over") }
            Self.networkGoes()
            answer.open()
            let failed = try await fixture.eventually { try await fixture.row(id)?.outboxStatus == .queued }
            try #require(failed, "control: the send failed and the email may go out again")
            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.count == 1, "it was tried without a network")

            await Self.networkComesBack()
            try await fixture.expectRest(rounds: nil)
            #expect(await fixture.mail.sentDrafts.count == 2)
            #expect(try await fixture.row(id) == nil)
        }
    }

    /// How a send ends when iOS is about to freeze the app: ended by the app itself, or by the lost connection.
    @Test("A send that ends as iOS freezes the app starts no round there, though the network came back during it",
          arguments: [false, true])
    func freezeStartsNoRound(endedByTheApp: Bool) async throws {
        try await Self.withFixture(suspends: true) { fixture in
            defer { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
            let answer = OneShotGate()
            defer { answer.open() }
            let error: any Error = endedByTheApp ? CancellationError() : URLError(.networkConnectionLost)
            let id = try await Self.emailOnTheWire(fixture, failsWith: error, answer: answer, outlastsItsRound: true)
            Self.networkGoes()
            await Self.networkComesBack()
            try await Self.roundIsOver(fixture, "the reconnect's round is over")
            let rounds = fixture.reads.rounds
            NotificationCenter.default.post(name: DatabaseSuspension.aboutToFreeze, object: nil)
            answer.open()
            let ended = await fixture.eventually(within: 10) { await AccountManager.shared.liveOutboxSends.isEmpty }
            try #require(ended, "control: the send ended")
            try await fixture.expectRest(rounds: rounds)
            #expect(await fixture.mail.sentDrafts.count == 1)
            #expect(try await fixture.row(id)?.outboxStatus == .sending, "control: the database took no result")

            NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
            await AccountManager.shared.reconcileOutboxOnForeground()
            // Nothing says how far it got, so Sent is looked at before it goes out again.
            let isLookedFor = try await fixture.eventually { try await fixture.row(id)?.outboxStatus == .lookThenSend }
            #expect(isLookedFor, "the return left it")
            await AccountManager.shared.outboxWakeUp?.cancel()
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
