/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// An email its mail server asked to send again later (#654), or whose account's sign-in was refused (#2108).
///
/// THE SYSTEM PROPERTY: it was not taken, so it waits and goes out by itself, once; waiting never counts as a failed
/// try, and its row says why it waits.
@Suite("Outbox: an email that only waits goes out by itself", .serialized, .processGlobalState)
struct OutboxWaitingTests {
    private static let halfHour: TimeInterval = 30 * 60

    private struct Fixture {
        let pool: DatabasePool
        let account: Account
        let mail = MockEmailProvider()

        func queue(_ subject: String, status: OutboxStatus = .queued, holdUntil: Date? = Date().addingTimeInterval(-60),
                   draftId: String? = nil) throws -> String {
            var message = OutboxMessage(
                accountId: account.id, draft: DraftMessage(to: ["recipient@example.com"], subject: subject, body: "Body"))
            message.status = status.rawValue
            message.holdUntil = holdUntil
            message.draftId = draftId
            message.instanceEpoch = draftId.map { _ in "E1" }
            let row = message
            try pool.writeWithoutTransaction { try row.insert($0) }
            return row.id
        }

        func addDraft(_ id: String) throws {
            var draft = Draft(
                id: id, accountId: account.id, toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
                subject: "Waits", body: "Body", replyToId: nil, isForward: false, editHistoryJSON: nil,
                createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970)
            draft.instanceEpoch = "E1"
            let kept = draft
            try pool.writeWithoutTransaction { try kept.insert($0) }
        }

        func row(_ id: String) throws -> OutboxMessage? {
            try pool.unsafeRead { try OutboxMessage.fetchOne($0, key: id) }
        }

        func change(_ id: String, _ column: String, _ value: (any DatabaseValueConvertible)?) throws {
            try pool.writeWithoutTransaction {
                try $0.execute(sql: "UPDATE outboxMessage SET \(column) = ? WHERE id = ?", arguments: [value, id])
            }
        }

        func round() async throws {
            try await idle()
            await AccountManager.shared.drainOutbox()
            try await idle()
        }

        func idle() async throws {
            try #require(await OutboxDrainLatch.waitForClear(), "the outbox never came to rest")
        }

        func sent() async -> [String] { await mail.sentDrafts.map(\.subject) }

        func eventually(_ comment: Comment, _ seconds: TimeInterval = 20, sourceLocation: SourceLocation = #_sourceLocation,
                        _ condition: () async throws -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            var holds = try await condition()
            while !holds, Date() < end {
                try await Task.sleep(for: .milliseconds(20))
                holds = try await condition()
            }
            #expect(holds, comment, sourceLocation: sourceLocation)
        }

        /// The sign-in is refused, and the app asks the user to sign in again.
        func refuseSignIn(_ error: any Error = AuthError.refreshFailed(underlying: "invalid_grant")) async {
            let id = account.id
            await mail.setSendThrows(error)
            await mail.setSendHook { await AccountManager.shared.markAuthFailed(id) }
        }

        func signInAgain() async {
            await mail.setSendThrows(nil)
            await mail.setSendHook(nil)
            await AccountManager.shared.clearAuthFailed(account.id)
        }
    }

    private static func withAccount(
        isolation: isolated (any Actor)? = #isolation, _ body: (Fixture) async throws -> Void
    ) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let account = try FolderEpochTestFixture.makeAccount(
            id: "waits-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        try await pool.writeWithoutTransaction {
            try Folder(name: "Sent", path: "Sent", role: .sent, accountId: account.id).insert($0)
            var drafts = Folder(name: "Drafts", path: "Drafts", role: .drafts, accountId: account.id)
            drafts.lastKnownUidValidity = 1
            try drafts.insert($0)
        }
        let fixture = Fixture(pool: pool, account: account)
        try await fixture.idle()
        let result: Result<Void, any Error>
        do {
            try await TestProviderRegistry.withRegisteredProvider(accountId: account.id, provider: fixture.mail) {
                _ = isolation
                try await body(fixture)
            }
            result = .success(())
        } catch { result = .failure(error) }
        try? await pool.writeWithoutTransaction { try $0.execute(sql: "DELETE FROM outboxMessage") }
        await AccountManager.shared.clearAuthFailed(account.id)
        await AccountManager.shared.setOutboxSendWaitForTesting(SyncConfig.outboxSendWaitSeconds)
        try await fixture.idle()
        try result.get()
    }

    private static func reply(_ code: Int, _ words: String, _ phase: SMTPSendError.Phase = .rcptTo,
                              _ acceptance: SMTPSendError.Acceptance = .notAccepted) -> SMTPSendError {
        SMTPSendError(phase: phase, acceptance: acceptance, reason: .reply(SMTPResponse(code: code, message: "\(code) \(words)")))
    }
    private static let later = reply(451, "4.7.1 Greylisted, try again later")
    private static let laterLine = "Your mail server asked to try again later. It said: \"Greylisted, try again later\"."

    // MARK: - "Try again later"

    @Test("It waits ten seconds, then goes out by itself, once")
    func goesOutByItself() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.later)
            let id = try fixture.queue("Later")
            let began = Date()
            await AccountManager.shared.drainOutbox()
            let row = try #require(try fixture.row(id))
            #expect(row.outboxStatus == .waits)
            let next = try #require(row.holdUntil)
            #expect(next.timeIntervalSince(began) >= SyncConfig.outboxFirstLookGapSeconds - 0.01, "the database keeps milliseconds")
            #expect(row.errorMessage == Self.laterLine)
            #expect(OutboxTries(retryCount: row.retryCount) == OutboxTries(retryCount: 10))
            await fixture.mail.setSendThrows(nil)
            // Rounds and returns to the app don't try earlier.
            try await fixture.round()
            await AccountManager.shared.reconcileOutboxOnForeground()
            #expect(await fixture.sent().count == 1)
            // Nothing else starts a round: only the timer.
            try await fixture.eventually("it never went out") { try fixture.row(id) == nil }
            #expect(Date() >= next)
            #expect(await fixture.sent().count == 2)
        }
    }

    @Test("When its time ends while the same round still sends other emails, it goes out then")
    func itsTimeEndsDuringTheRound() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.later)
            let id = try fixture.queue("Later")
            // The pauses after them outlast its ten seconds.
            let others = Int(SyncConfig.outboxFirstLookGapSeconds / SyncConfig.outboxMinSendGapSeconds) + 1
            for number in 1...others { _ = try fixture.queue("\(number)") }
            let round = Task { await AccountManager.shared.drainOutbox() }
            try await fixture.eventually("it never waited") { try fixture.row(id)?.outboxStatus == .waits }
            await fixture.mail.setSendThrows(nil)
            let next = try #require(try fixture.row(id)?.holdUntil)
            try await fixture.eventually("the others never went out") { await fixture.sent().count > others }
            #expect(await AccountManager.shared.isDrainingOutbox, "control: one round")
            await round.value
            // Nothing else starts a round.
            try await fixture.eventually("it waits for another round") { try fixture.row(id) == nil }
            #expect(Date() >= next)
            #expect(await fixture.sent().filter { $0 == "Later" }.count == 2)
        }
    }

    @Test("A send that outlasts its round and is postponed then goes out by itself")
    func postponedAfterItsRound() async throws {
        try await Self.withAccount { fixture in
            await AccountManager.shared.setOutboxSendWaitForTesting(0.1)
            let answer = OneShotGate()
            await fixture.mail.setSendThrows(Self.later)
            await fixture.mail.setSendHook { await answer.wait() }
            let id = try fixture.queue("Slow")
            await AccountManager.shared.drainOutbox()
            #expect(try fixture.row(id)?.outboxStatus == .sending, "control: the round is over, the send isn't")
            #expect(await !AccountManager.shared.isDrainingOutbox)
            let asked = await AccountManager.shared.outboxAskedAt
            answer.open()
            try await fixture.eventually("it never waited") { try fixture.row(id)?.outboxStatus == .waits }
            await fixture.mail.setSendThrows(nil)
            await AccountManager.shared.setOutboxSendWaitForTesting(SyncConfig.outboxSendWaitSeconds)
            try await fixture.eventually("it never went out") { try fixture.row(id) == nil }
            #expect(await fixture.sent().count == 2)
            #expect(await AccountManager.shared.outboxAskedAt == asked, "nobody asked for its own rounds: another email's server error waits on")
        }
    }

    /// A round takes a row again only after its server postponed it again. Anything else would try it without a pause or an end.
    @Test("In one round, an email whose time is over gets one try", arguments: [false, true])
    func oneTryInARound(claimFails: Bool) async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(SMTPError.connectionFailed("synthetic"))
            let id = try fixture.queue("Once", status: .waits)
            if claimFails {
                try await fixture.pool.writeWithoutTransaction {
                    try $0.execute(sql: """
                        CREATE TRIGGER noClaim BEFORE UPDATE OF status ON outboxMessage WHEN NEW.status = 'sending'
                        BEGIN SELECT RAISE(ABORT, 'synthetic'); END
                        """)
                }
            }
            let isOver = Mutex(false)
            let round = Task {
                await AccountManager.shared.drainOutbox()
                isOver.withLock { $0 = true }
            }
            try await fixture.eventually("the round has no end") { isOver.withLock(\.self) }
            #expect(try fixture.row(id)?.outboxStatus == (claimFails ? .waits : .queued))
            #expect(await fixture.sent().count == (claimFails ? 0 : 1))
            if claimFails { try await fixture.pool.writeWithoutTransaction { try $0.execute(sql: "DROP TRIGGER noClaim") } }
            await round.value
        }
    }

    @Test("The gap doubles without an end, and it never ends as Failed")
    func gapDoubles() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.later)
            let id = try fixture.queue("Full mailbox")
            for (tries, gap) in [(1, 10), (2, Self.halfHour), (3, 2 * Self.halfHour), (4, 4 * Self.halfHour), (5, 8 * Self.halfHour)] {
                let began = Date()
                try await fixture.round()
                let row = try #require(try fixture.row(id))
                #expect(row.outboxStatus == .waits)
                #expect(OutboxTries(retryCount: row.retryCount).refused == 0)
                #expect(abs(try #require(row.holdUntil).timeIntervalSince(began) - gap) < 6, "try \(tries)")
                #expect(await fixture.sent().count == tries)
                try fixture.change(id, "holdUntil", Date().addingTimeInterval(-1))
            }
        }
    }

    @Test("A final refusal after it waited still gets its own three tries, then Failed; those from before it waited count",
          arguments: [(0, [.queued, .queued, .failed]), (2, [.failed])] as [(Int, [OutboxStatus])])
    func finalRefusalAfterWaiting(_ before: Int, _ after: [OutboxStatus]) async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.later)
            let id = try fixture.queue("Refused")
            try fixture.change(id, "retryCount", before)
            try await fixture.round()
            #expect(try fixture.row(id)?.outboxStatus == .waits)
            try fixture.change(id, "holdUntil", Date().addingTimeInterval(-1))
            await fixture.mail.setSendThrows(Self.reply(550, "5.7.1 Blocked"))
            for expected in after {
                try await fixture.round()
                #expect(try fixture.row(id)?.outboxStatus == expected)
            }
            #expect(try fixture.row(id)?.errorMessage == "Your mail server didn't accept the message. It said: \"Blocked\".")
        }
    }

    @Test("Every reply that asks to try later is one, whatever its step and words; no other failure is")
    func whatAsksToTryLater() {
        let words = "Your mail server asked to try again later."
        #expect(AccountManager.postponedLine(Self.reply(400, "")) == words)
        #expect(AccountManager.postponedLine(Self.reply(499, "4.0.0 No", .content, .rejectedTransiently)) == words + " It said: \"No\".")
        #expect(AccountManager.postponedLine(SMTPError.unexpectedResponse(SMTPResponse(code: 454, message: "454 4.7.0 Not now")))
                == words + " It said: \"Not now\".")
        #expect(AccountManager.postponedLine(SMTPError.authenticationFailed("PLAIN: 454 4.7.0 Not now; LOGIN: 535 5.7.8 No"))
                == words + " It said: \"Not now\".")
        let others: [any Error] = [
            Self.reply(421, "4.3.2 Closing"), Self.reply(500, "4.7.1 Try later"), Self.reply(354, "Go"),
            SMTPError.authenticationFailed("535 5.7.8 454 tries"), SMTPError.authenticationFailed("PLAIN: 535 5.7.8 No; LOGIN: 454 4.7.0 Not now"),
            SMTPError.authenticationFailed("Username cannot be empty"), AuthError.refreshFailed(underlying: "invalid_grant"), URLError(.timedOut),
            SMTPSendError(phase: .content, acceptance: .ambiguous, reason: .connectionLost), SMTPError.connectionFailed("454"),
        ]
        for error in others { #expect(AccountManager.postponedLine(error) == nil, "\(error)") }
    }

    @Test("A server that checks no password now, as the mail library reports it", arguments: [
        ("454 4.7.0 Temporary authentication failure", "Your mail server asked to try again later. It said: \"Temporary authentication failure\"."),
        ("535 5.7.8 Authentication credentials invalid", nil),
    ] as [(String, String?)])
    func postponedSignIn(_ answer: String, _ line: String?) async throws {
        let server = FakeSMTPServer(authAnswer: answer)
        try server.start()
        defer { server.stop() }
        let session = SMTPServer(host: "127.0.0.1", port: server.port, transportSecurity: .plainText)
        try await session.connect()
        var refusal: (any Error)?
        do { try await session.login(username: "me@example.com", password: "synthetic-password") } catch { refusal = error }
        try? await session.disconnect()
        #expect(AccountManager.postponedLine(try #require(refusal)) == line)
    }

    // MARK: - The sign-in

    @Test("Two emails of an account wait for the sign-in, untried meanwhile; signing in again sends both, once each, and no other",
          arguments: [AuthError.refreshFailed(underlying: "invalid_grant"), SMTPError.authenticationFailed("535 5.7.8 No")] as [any Error])
    func waitForTheSignIn(_ refusal: any Error) async throws {
        try await Self.withAccount { fixture in
            await fixture.refuseSignIn(refusal)
            // The mail server asked for more time for this one.
            let later = try fixture.queue("Later", status: .waits, holdUntil: Date().addingTimeInterval(3600))
            let ids = [try fixture.queue("One"), try fixture.queue("Two")]
            // Postponed once and refused twice before: waiting neither adds to that nor forgets it.
            try fixture.change(ids[1], "retryCount", 12)
            try await fixture.round()
            for (id, tries) in zip(ids, [0, 12]) {
                let row = try #require(try fixture.row(id))
                #expect(row.outboxStatus == .waits)
                #expect(row.holdUntil == nil && row.errorMessage == nil && row.retryCount == tries)
            }
            for _ in 0..<3 {
                try await fixture.round()
                await AccountManager.shared.reconcileOutboxOnForeground()
            }
            #expect(await fixture.sent().count == 2, "tried again while the app asks to sign in")
            let other = try FolderEpochTestFixture.makeAccount(
                id: "waits-other-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: fixture.pool)
            let others = try fixture.queue("Another account's", status: .waits, holdUntil: nil)
            try fixture.change(others, "accountId", other.id)
            await fixture.signInAgain()
            try await fixture.eventually("they never went out") { try ids.allSatisfy { try fixture.row($0) == nil } }
            #expect(await fixture.sent().sorted() == ["One", "One", "Two", "Two"])
            #expect(try fixture.row(later)?.outboxStatus == .waits && fixture.row(later)?.holdUntil != nil)
            #expect(try fixture.row(others)?.outboxStatus == .waits)
        }
    }

    @Test("Signing in while the round of the refused send still runs sends it at once")
    func signInDuringTheRound() async throws {
        try await Self.withAccount { fixture in
            await fixture.refuseSignIn()
            let id = try fixture.queue("Now")
            let round = Task { await AccountManager.shared.drainOutbox() }
            try await fixture.eventually("it never waited") { try fixture.row(id)?.outboxStatus == .waits }
            #expect(await AccountManager.shared.isDrainingOutbox, "control: the round pauses after its send")
            await fixture.signInAgain()
            await round.value
            try await fixture.eventually("it waits for another round") { try fixture.row(id) == nil }
            #expect(await fixture.sent().count == 2)
        }
    }

    @Test("A sign-in that landed while the refusal was written down sends it at once")
    func signInBeforeItWaits() async throws {
        try await Self.withAccount { fixture in
            let id = try fixture.queue("Now", status: .sending)
            let row = try #require(try fixture.row(id))
            await AccountManager.shared.recordWait(row, AuthError.refreshFailed(underlying: "invalid_grant"), tries: OutboxTries(retryCount: 0), until: nil, line: nil)
            try await fixture.eventually("it still waits") { try fixture.row(id) == nil }
            #expect(await fixture.sent().count == 1)
        }
    }

    @Test("A refused sign-in the app has no warning for is a failed try, as before")
    func refusalWithoutAWarning() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(SMTPError.authenticationFailed("535 5.7.8 No"))
            let id = try fixture.queue("Refused")
            for expected in [OutboxStatus.queued, .queued, .failed] {
                try await fixture.round()
                #expect(try fixture.row(id)?.outboxStatus == expected)
            }
        }
    }

    @Test("At a launch it gets one try, unless a warning already stands", arguments: [false, true])
    func atALaunch(warned: Bool) async throws {
        try await Self.withAccount { fixture in
            if warned { await AccountManager.shared.markAuthFailed(fixture.account.id) }
            let id = try fixture.queue("Launch", status: .waits, holdUntil: nil)
            await AccountManager.shared.reconcileOutbox()
            try await fixture.idle()
            #expect(await fixture.sent().count == (warned ? 0 : 1))
            #expect(try fixture.row(id)?.outboxStatus == (warned ? .waits : nil))
        }
    }

    /// A mail server account without a stored password has no connection (#2481).
    @Test("Without a connection it waits for the sign-in only while the app asks for one, and goes out once however that ends",
          arguments: [false, true])
    func withoutAConnection(warned: Bool) async throws {
        try await Self.withAccount { fixture in
            let account = fixture.account.id
            await AccountManager.shared.unregisterProviderForTesting(accountId: account)
            if warned { await AccountManager.shared.markAuthFailed(account) }
            let id = try fixture.queue("No connection")
            try fixture.change(id, "retryCount", 2)
            for _ in 0..<3 { try await fixture.round() }
            let row = try #require(try fixture.row(id))
            #expect(row.outboxStatus == (warned ? .waits : .queued))
            #expect(row.retryCount == 2)
            #expect(warned || row.sentMessageId == nil, "no round takes it without a reason to write")
            #expect(row.wait?.line(account: "sam@example.com", now: Date())
                    == (warned ? "Waiting until you sign in to sam@example.com again." : nil))
            await AccountManager.shared.registerProviderForTesting(accountId: account, provider: fixture.mail)
            if warned { await AccountManager.shared.clearAuthFailed(account) } else { try await fixture.round() }
            try await fixture.eventually("it never went out") { try fixture.row(id) == nil }
            #expect(await fixture.sent().count == 1)
        }
    }

    @Test("After a new start it waits for the sign-in again as soon as the app asks for it, and goes out after that")
    func aNewStartWithoutAConnection() async throws {
        try await Self.withAccount { fixture in
            let account = fixture.account.id
            await AccountManager.shared.unregisterProviderForTesting(accountId: account)
            let id = try fixture.queue("New start", status: .waits, holdUntil: nil)
            await AccountManager.shared.reconcileOutbox()
            try await fixture.idle()
            #expect(try fixture.row(id)?.outboxStatus == .queued, "no warning yet")
            await AccountManager.shared.markAuthFailed(account)
            try await fixture.round()
            #expect(try fixture.row(id)?.outboxStatus == .waits)
            await AccountManager.shared.registerProviderForTesting(accountId: account, provider: fixture.mail)
            await AccountManager.shared.clearAuthFailed(account)
            try await fixture.eventually("it never went out") { try fixture.row(id) == nil }
            #expect(await fixture.sent().count == 1)
        }
    }

    @Test("Another warning right after the sign-in doesn't hold it: the mail works")
    func anotherWarningAfterTheSignIn() async throws {
        try await Self.withAccount { fixture in
            await fixture.refuseSignIn()
            let id = try fixture.queue("Mail works")
            try await fixture.round()
            await fixture.signInAgain()
            await AccountManager.shared.markAuthFailed(fixture.account.id)
            try await fixture.eventually("it never went out") { try fixture.row(id) == nil }
            #expect(await fixture.sent().count == 2)
        }
    }

    // MARK: - While it waits

    @Test("Moved to Drafts while it waits: the draft is back and nothing is sent, whatever comes after", arguments: [true, false])
    func movedToDrafts(forTheSignIn: Bool) async throws {
        try await Self.withAccount { fixture in
            await AccountManager.shared.markAuthFailed(fixture.account.id)
            let draftId = UUID().uuidString
            try fixture.addDraft(draftId)
            let hold = forTheSignIn ? nil : Date().addingTimeInterval(1)
            let id = try fixture.queue("Waits", status: .waits, holdUntil: hold, draftId: draftId)
            #expect(AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(id) == .moved)
            await AccountManager.shared.clearAuthFailed(fixture.account.id)
            try await Task.sleep(for: .seconds(1.5))
            try await fixture.round()
            #expect(try fixture.row(id) == nil)
            #expect(await fixture.sent().isEmpty)
            #expect(try await fixture.pool.unsafeRead { try Draft.fetchOne($0, key: draftId) } != nil)
        }
    }

    @Test("When it can't go back to Drafts, the user is told that it still goes out")
    func moveToDraftsRefused() async throws {
        try await Self.withAccount { fixture in
            await AccountManager.shared.markAuthFailed(fixture.account.id)
            // Its draft is gone.
            let id = try fixture.queue("Waits", status: .waits, holdUntil: nil, draftId: UUID().uuidString)
            #expect(AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(id) == .refusedNotReturned(willSend: true))
            #expect(try fixture.row(id)?.outboxStatus == .waits)
        }
    }

    @Test("Moved to Drafts in the moment it goes out: sent or back in Drafts, never both")
    func movedInTheMomentOfTheClaim() async throws {
        try await Self.withAccount { fixture in
            for number in 0..<8 {
                let draftId = UUID().uuidString
                try fixture.addDraft(draftId)
                let id = try fixture.queue("\(number)", status: .waits, draftId: draftId)
                try await fixture.idle()
                let round = Task { await AccountManager.shared.drainOutbox() }
                try await Task.sleep(for: .microseconds(Int.random(in: 0...4000)))
                let moved = AccountManager.shared.cancelOutboxMessageReturningDraftConfirmed(id) == .moved
                await round.value
                try await fixture.idle()
                #expect(await fixture.sent().contains("\(number)") == !moved)
            }
        }
    }

    @Test("Sending the same draft again meanwhile is refused with a plain line")
    func sameDraftAgain() async throws {
        try await Self.withAccount { fixture in
            let draftId = UUID().uuidString
            try fixture.addDraft(draftId)
            _ = try fixture.queue("Waits", status: .waits, holdUntil: .distantFuture, draftId: draftId)
            let error = await #expect(throws: OutboxAdmissionError.self) {
                _ = try await AccountManager.persistQueuedSend(
                    draft: DraftMessage(to: ["recipient@example.com"], subject: "Waits", body: "Body"),
                    accountId: fixture.account.id, replyToHeaderId: nil, isForward: false, serverDraftId: nil,
                    draftId: draftId, instanceEpoch: "E1")
            }
            #expect(error?.errorDescription == "TabMail is still sending this email. You can find it in the Outbox.")
        }
    }

    @Test("Its time is no undo window, and no time means a sign-in, not a round")
    func whenItIsDue() {
        let now = Date()
        func due(_ status: OutboxStatus, _ hold: Date?) -> Bool {
            var message = OutboxMessage(accountId: "a", draft: DraftMessage(to: ["recipient@example.com"], subject: "S", body: "B"))
            message.status = status.rawValue
            message.holdUntil = hold
            return AccountManager.isDue(message, at: now)
        }
        #expect(due(.waits, now) && !due(.waits, now.addingTimeInterval(1)) && !due(.waits, nil))
        #expect(due(.queued, now) && !due(.queued, now.addingTimeInterval(1)) && due(.queued, nil))
        #expect(!due(.sending, nil) && !due(.failed, nil) && !due(.lookThenSend, nil))
        let held = OutboxHeldState.resolve(status: .waits, sentAt: nil, holdUntil: .distantFuture, at: now)
        #expect(held.action == .moveToDrafts)
        #expect(!held.retryAvailable)
    }

    @Test("The row says why it waits and when it goes out")
    func rowLine() throws {
        var message = OutboxMessage(accountId: "a", draft: DraftMessage(to: ["recipient@example.com"], subject: "S", body: "B"))
        message.status = OutboxStatus.waits.rawValue
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        func line(_ account: String?) -> String? { message.wait?.line(account: account, now: noon) }
        #expect(line("name@example.com") == "Waiting until you sign in to name@example.com again.")
        #expect(line(nil) == "Waiting until you sign in to this account again.")
        message.errorMessage = Self.laterLine
        let soon = noon.addingTimeInterval(600), tomorrow = noon.addingTimeInterval(24 * 3600)
        message.holdUntil = soon
        #expect(line(nil) == Self.laterLine + " TabMail will try again after \(soon.formatted(date: .omitted, time: .shortened)).")
        message.holdUntil = tomorrow
        #expect(line(nil) == Self.laterLine + " TabMail will try again after \(tomorrow.formatted(date: .abbreviated, time: .shortened)).")
        // Its time is over: the next round takes it.
        message.holdUntil = noon
        #expect(line(nil) == Self.laterLine)
        for status in [OutboxStatus.queued, .sending, .lookThenSend, .failed] {
            message.status = status.rawValue
            #expect(message.wait == nil, "only an email that waits has a line: \(status)")
        }
    }

    @Test("On screen, the time leaves the row once it is over, with nothing else changed; the reason stays")
    @MainActor
    func theRowOnScreen() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the row")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var message = OutboxMessage(accountId: "a", draft: DraftMessage(to: ["recipient@example.com"], subject: "S", body: "B"))
        message.status = OutboxStatus.waits.rawValue
        message.errorMessage = Self.laterLine
        let over = Date().addingTimeInterval(4)
        message.holdUntil = over
        let row = OutboxRow(message: message, actionController: OutboxActionController(), account: nil)
        let controller = UIHostingController(rootView: List { row })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await HostedAccessibility.withAutomation {
            @MainActor func line() -> String? { HostedAccessibility.labels(in: controller.view).first { $0.contains(Self.laterLine) } }
            for _ in 0..<100 where line() == nil { try await Task.sleep(for: .milliseconds(20)) }
            #expect(line()?.contains("TabMail will try again after") == true, "\(HostedAccessibility.labels(in: controller.view))")
            let icons = HostedAccessibility.identifiers(in: controller.view)
            #expect(icons.contains("clock") && !icons.contains("exclamationmark.triangle"), "\(icons)")
            #expect(Date() < over, "control: its time was still ahead")
            while Date() < over.addingTimeInterval(5), line()?.contains("try again after") == true {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(line()?.contains("try again after") == false, "\(line() ?? "no line")")
            #expect(line()?.contains(Self.laterLine) == true)
        }
    }

    // MARK: - The chat it was written in

    /// What a screen with only `view` says, `account` being the second of the user's accounts. Nothing on it opens an address.
    @MainActor
    private static func words(_ view: some View, account: Account) async throws -> [String] {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let store = NavigationStore()
        store.accounts = [Account(emailAddress: "first@example.com", displayName: "First", provider: .imap), account]
        let controller = UIHostingController(rootView: view.environment(store))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 400)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        return try await HostedAccessibility.withAutomation {
            try await ThreadChatTests.settle()
            let links = HostedAccessibility.elements(under: controller.view).filter { $0.accessibilityTraits.contains(.link) }
            #expect(links.isEmpty, "nothing to tap: \(links.map(\.accessibilityLabel))")
            return HostedAccessibility.labels(in: controller.view)
        }
    }

    @MainActor
    private static func bubble(_ reply: ChatUnsentReply) -> ChatUnsentReplyBubble {
        ChatUnsentReplyBubble(reply: reply, retry: {}, delete: {}, undo: {})
    }

    @Test("While it waits, the chat it was written in says what its row in the Outbox says, then Sending, then Sent",
          arguments: [false, true], [false, true])
    @MainActor
    func theChatSaysWhy(isReply: Bool, signInRefused: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the screen")
        // Read as Markdown, the asterisks would be gone and the addresses would open.
        let serverWords = "*Greylisted*, see https://example.com/why or write to help@example.com"
        try await Self.withAccount { fixture in
            if signInRefused { await fixture.refuseSignIn() } else { await fixture.mail.setSendThrows(Self.reply(451, "4.7.1 \(serverWords)")) }
            var message = OutboxMessage(
                accountId: fixture.account.id,
                draft: DraftMessage(to: ["recipient@example.com"], subject: "Lunch", body: "Tuesday works",
                                    inReplyTo: isReply ? "parent-1@example.com" : nil))
            message.holdUntil = Date().addingTimeInterval(-60)
            message.draftId = "draft-1"
            message.instanceEpoch = "E1"
            let queued = message
            try await fixture.pool.write { try queued.insert($0) }
            try await fixture.round()

            // No round takes it while the screens are read.
            let later = Date().addingTimeInterval(3600)
            if !signInRefused { try fixture.change(queued.id, "holdUntil", later) }

            /// The email as its chat reads it: the chat of the email it answers, or a new email's own.
            func inTheChat() async throws -> ChatUnsentReply {
                let found = try await fixture.pool.read { db in
                    isReply ? try ChatUnsentReply.fetch(answering: ["parent-1@example.com"], db: db).first
                        : try ChatNewEmailSend.fetch(.init(draftId: "draft-1"), db: db).reply
                }
                return try #require(found, "control: the chat shows the email")
            }
            let row = try #require(try fixture.row(queued.id))
            #expect(row.outboxStatus == .waits, "control: it waits")
            let expected = try #require(row.wait?.line(account: fixture.account.emailAddress, now: Date()))
            #expect(expected.contains(signInRefused ? fixture.account.emailAddress : serverWords), "control: \(expected)")

            let outbox = try await Self.words(
                List { OutboxRow(message: row, actionController: OutboxActionController(), account: fixture.account.emailAddress) },
                account: fixture.account)
            #expect(outbox.contains { $0.contains(expected) }, "the Outbox says: \(outbox)")
            var reply = try await inTheChat()
            let waiting = try await Self.words(Self.bubble(reply), account: fixture.account)
            #expect(waiting.contains(expected), "the chat says: \(waiting)")
            #expect(!waiting.contains("Sending"), "the chat says: \(waiting)")

            // It has left while the chat still holds what it read last.
            reply.isSent = true
            let filed = try await Self.words(Self.bubble(reply), account: fixture.account)
            #expect(filed.contains("Sent") && !filed.contains(expected), "the chat says: \(filed)")

            // Without its epoch the bubble offers no Undo beside the word.
            try fixture.change(queued.id, "instanceEpoch", nil)
            try fixture.change(queued.id, "holdUntil", later)
            for status in [OutboxStatus.queued, .sending] {
                try fixture.change(queued.id, "status", status.rawValue)
                let again = try await Self.words(Self.bubble(try await inTheChat()), account: fixture.account)
                #expect(again.contains("Sending") && !again.contains(expected), "tried again, the chat says: \(again)")
            }
        }
    }
}
