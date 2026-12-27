/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftMail
import Synchronization
import Testing
@testable import TabMail

/// A send whose answer was lost, or that the app's end broke off, may already be out (#2167).
///
/// THE SYSTEM PROPERTY: the app looks for it in Sent and sends it again by itself only when it isn't there, with a
/// growing gap; it never ends as Failed for this, never asks the user, and holds up no other message.
@Suite("Outbox: a send whose answer was lost is looked for in Sent first", .serialized, .processGlobalState)
struct OutboxLostAnswerTests {
    private static let deadline: TimeInterval = 20
    private static let halfHour: TimeInterval = 30 * 60

    private struct Fixture {
        let pool: DatabasePool
        let account: Account
        let mail = MockEmailProvider()

        func queue(_ subject: String, status: OutboxStatus = .queued, draftId: String? = nil) throws -> String {
            var message = OutboxMessage(
                accountId: account.id, draft: DraftMessage(to: ["recipient@example.com"], subject: subject, body: "Body"))
            message.status = status.rawValue
            message.holdUntil = Date().addingTimeInterval(-60)
            message.sentMessageId = "\(UUID().uuidString)@example.com"
            message.draftId = draftId
            message.instanceEpoch = draftId.map { _ in "E1" }
            let row = message
            try pool.writeWithoutTransaction { try row.insert($0) }
            return row.id
        }

        func row(_ id: String) throws -> OutboxMessage? {
            try pool.unsafeRead { try OutboxMessage.fetchOne($0, key: id) }
        }

        func change(_ id: String, _ sql: String, _ value: (any DatabaseValueConvertible)?) throws {
            try pool.writeWithoutTransaction {
                try $0.execute(sql: "UPDATE outboxMessage SET \(sql) = ? WHERE id = ?", arguments: [value, id])
            }
        }

        /// The message's wait is over, and a round starts, as its timer would start it.
        func waitIsOver(_ id: String) async throws {
            try change(id, "holdUntil", Date().addingTimeInterval(-1))
            await AccountManager.shared.drainOutbox()
        }

        func idle() async throws {
            try #require(await OutboxDrainLatch.waitForClear(), "the outbox never came to rest")
        }

        func expectEventually(
            _ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool
        ) async throws {
            let end = Date().addingTimeInterval(OutboxLostAnswerTests.deadline)
            var holds = try await condition()
            while !holds, Date() < end {
                try await Task.sleep(for: .milliseconds(20))
                holds = try await condition()
            }
            #expect(holds, comment, sourceLocation: sourceLocation)
        }
    }

    private static func lost(_ reason: SMTPSendError.Reason = .connectionLost) -> SMTPSendError {
        SMTPSendError(phase: .content, acceptance: .ambiguous, reason: reason)
    }

    private static func withAccount(
        sentFolder: Bool = true, trace: (@Sendable (String) -> Void)? = nil, _ body: (Fixture) async throws -> Void
    ) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB(trace: trace)
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let account = try FolderEpochTestFixture.makeAccount(
            id: "lost-\(UUID().uuidString.prefix(8).lowercased())", provider: .imap, pool: pool)
        if sentFolder {
            try await pool.writeWithoutTransaction {
                try Folder(name: "Sent", path: "Sent", role: .sent, accountId: account.id).insert($0)
            }
        }
        let fixture = Fixture(pool: pool, account: account)
        try await fixture.idle()
        try await TestProviderRegistry.withRegisteredProvider(accountId: account.id, provider: fixture.mail) {
            try await body(fixture)
        }
        try await fixture.idle()
    }

    @Test("In Sent: it is filed as sent and never sent again", arguments: [
        OutboxLostAnswerTests.lost(.connectionLost), OutboxLostAnswerTests.lost(.timedOut), OutboxLostAnswerTests.lost(.cancelled),
        HTTPAnswerLost(cause: URLError(.timedOut)),
    ] as [any Error])
    func foundInSent(_ error: any Error) async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(error)
            await fixture.mail.setInSent { _ in true }
            let id = try fixture.queue("Lost")
            let messageId = try #require(try fixture.row(id)?.sentMessageId)
            await AccountManager.shared.drainOutbox()
            try await fixture.expectEventually("it was never filed") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.count == 1)
            #expect(await fixture.mail.lookedForInSent.first == "\(messageId) in Sent")
            #expect(await fixture.mail.appendedToSent.map(\.messageId) == [messageId])
            let filed = try await fixture.pool.unsafeRead {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM messageHeader WHERE folderId = ?", arguments: ["\(fixture.account.id):Sent"])
            }
            #expect(filed == 1, "the email doesn't show in Sent")
        }
    }

    /// Where a send ends before any of the message is out.
    enum EarlyEnd: CaseIterable { case connecting, signingIn, signInCancelled }

    private final class SubmitCounter: Sendable {
        private let calls = Mutex(0)
        var count: Int { calls.withLock { $0 } }
        func add() { calls.withLock { $0 += 1 } }
    }

    private struct EarlyEndSession: SMTPSubmissionSession {
        let end: EarlyEnd?
        let submitted: SubmitCounter

        func openConnection() async throws {
            if end == .connecting { throw SMTPError.connectionFailed("Connection reset") }
        }
        func authenticate(username: String, password: String) async throws {
            if end == .signingIn { throw SMTPError.connectionFailed("Connection reset") }
            if end == .signInCancelled { throw CancellationError() }
        }
        func submit(_ email: Email) async throws { submitted.add() }
        func close() async throws {}
    }

    @Test("Ended while connecting or signing in: nothing was sent, so it goes out again without a look or a wait",
          arguments: EarlyEnd.allCases)
    func endedBeforeTheMessage(_ end: EarlyEnd) async throws {
        try await Self.withAccount { fixture in
            let ends = Mutex<EarlyEnd?>(end), submitted = SubmitCounter()
            let provider = IMAPProvider(
                host: "127.0.0.1", port: 1, username: "user@example.com", password: "password",
                senderEmail: "user@example.com", smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            provider.setSMTPSessionFactoryForTesting {
                EarlyEndSession(end: ends.withLock { let now = $0; $0 = nil; return now }, submitted: submitted)
            }
            try await TestProviderRegistry.withRegisteredProvider(accountId: fixture.account.id, provider: provider) {
                let id = try fixture.queue("Early")
                await AccountManager.shared.drainOutbox()
                try await fixture.idle()
                let row = try #require(try fixture.row(id))
                #expect(row.outboxStatus == .queued, "it was taken for a lost answer")
                #expect((row.holdUntil ?? .distantPast) < Date(), "it waits as if its answer were lost")
                #expect(submitted.count == 0)
                await AccountManager.shared.drainOutbox()
                try await fixture.expectEventually("the next round did not send it") { submitted.count == 1 }
                try await fixture.idle()
            }
        }
    }

    @Test("Not in Sent: it waits ten seconds from the end of its try, then goes out again by itself, once")
    func notInSent() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.lost())
            let ends = Mutex(Date.distantPast)
            await fixture.mail.setSendHook {
                try? await Task.sleep(for: .seconds(1))
                ends.withLock { $0 = Date() }
            }
            let id = try fixture.queue("Lost")
            await AccountManager.shared.drainOutbox()
            let ended = ends.withLock { $0 }
            try await fixture.idle()
            let waiting = try #require(try fixture.row(id))
            #expect(waiting.outboxStatus == .lookThenSend)
            #expect(waiting.errorMessage == nil)
            #expect(abs(try #require(waiting.holdUntil).timeIntervalSince(ended) - 10) < 0.9, "the gap counts from the end of the try")
            #expect(await !fixture.mail.lookedForInSent.isEmpty, "the first look waits for nothing")
            #expect(await fixture.mail.sentDrafts.count == 1, "it went out again before its wait was over")

            await fixture.mail.setSendThrows(nil)
            try await fixture.waitIsOver(id)
            try await fixture.expectEventually("it never went out again") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.count == 2)
            #expect(await Set(fixture.mail.sentDrafts.map(\.messageId)).count == 1, "both tries carry one Message-ID")
        }
    }

    @Test("Every further lost answer doubles the gap, without an end and never as Failed")
    func gapDoubles() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.lost())
            let id = try fixture.queue("Lost")
            await AccountManager.shared.drainOutbox()
            for gap in [Self.halfHour, Self.halfHour * 2, Self.halfHour * 4, Self.halfHour * 8] {
                try await fixture.idle()
                try await fixture.waitIsOver(id)
                try await fixture.expectEventually("no next try") {
                    try fixture.row(id)?.outboxStatus == .lookThenSend && fixture.row(id)?.holdUntil ?? .distantPast > Date()
                }
                let row = try #require(try fixture.row(id))
                #expect(abs(try #require(row.holdUntil).timeIntervalSinceNow - gap) < 5)
            }
            #expect(await fixture.mail.sentDrafts.count == 5)
        }
        #expect(OutboxTries(retryCount: 400).waitForAnotherSend > OutboxTries(retryCount: 390).waitForAnotherSend)
    }

    @Test("A real refusal keeps its own three tries, whatever was lost before; Retry starts over")
    func refusalsKeepTheirOwnCount() async throws {
        try await Self.withAccount { fixture in
            let id = try fixture.queue("Refused")
            try fixture.change(id, "retryCount", 40)
            await fixture.mail.setSendThrows(SMTPSendError(
                phase: .rcptTo, acceptance: .notAccepted, reason: .reply(SMTPResponse(code: 550, message: "no"))))
            for expected in [OutboxStatus.queued, .queued, .failed] {
                await AccountManager.shared.drainOutbox()
                #expect(try fixture.row(id)?.outboxStatus == expected)
            }
            #expect(OutboxTries(retryCount: try #require(try fixture.row(id)).retryCount).unanswered == 4)
            await fixture.mail.setSendThrows(Self.lost())
            #expect(AccountManager.shared.retryOutboxMessage(id))
            try await fixture.expectEventually("Retry sent nothing") { try fixture.row(id)?.outboxStatus == .lookThenSend }
            #expect(try fixture.row(id)?.retryCount == 10)
        }
    }

    private static func serverError(_ status: Int) -> HTTPAnswerLost {
        HTTPAnswerLost(cause: HTTPError.networkError(statusCode: status))
    }

    @Test("A server that always answers with its own error: three sends, each after a look and a round of its own, then Failed")
    func serverErrors() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.serverError(500))
            let id = try fixture.queue("Error")
            await AccountManager.shared.drainOutbox()
            for sends in 1...3 {
                try await fixture.expectEventually("send \(sends) never came") {
                    try fixture.row(id)?.retryCount == sends
                }
                try await fixture.idle()
                #expect(try fixture.row(id)?.outboxStatus == .lookThenSend)
                #expect(await fixture.mail.lookedForInSent.count >= sends, "the first look waits for nothing")
                // Before the rounds below, which set the time themselves.
                let timed = try await fixture.pool.unsafeRead { try AccountManager.earliestFutureHoldWakeTarget(now: .distantPast, db: $0) }
                let wakesAt = try #require(timed?.holdUntil)
                #expect(wakesAt <= Date(), "a timer would try it more often than the rounds do")
                // Two more rounds, one second after the error: too soon for the server to have filed its copy.
                try await fixture.waitIsOver(id)
                try await fixture.waitIsOver(id)
                try await fixture.idle()
                #expect(await fixture.mail.sentDrafts.count == sends, "sent again within ten seconds")
                #expect(try fixture.row(id)?.outboxStatus == .lookThenSend)
                try fixture.change(id, "holdUntil", Date().addingTimeInterval(-10))
                await AccountManager.shared.drainOutbox()
            }
            try await fixture.expectEventually("it never ended") { try fixture.row(id)?.outboxStatus == .failed }
            #expect(try fixture.row(id)?.errorMessage == "The message couldn't be sent. Retry, or move it to Drafts.")
            await AccountManager.shared.drainOutbox()
            try await fixture.idle()
            #expect(await fixture.mail.sentDrafts.count == 3)
            #expect(await Set(fixture.mail.sentDrafts.map(\.messageId)).count == 1)
        }
    }

    @Test("The third server error, and the message is in Sent: it is filed as sent, not Failed")
    func lastServerErrorButSent() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.serverError(500))
            await fixture.mail.setInSent { _ in true }
            let id = try fixture.queue("Error")
            try fixture.change(id, "retryCount", 2)
            await AccountManager.shared.drainOutbox()
            try await fixture.expectEventually("it was never filed") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.count == 1)
            #expect(await fixture.mail.appendedToSent.count == 1)
        }
    }

    @Test("A server that asks to be tried again later: a look before every try, no growing gap, never Failed")
    func serverUnavailable() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(Self.serverError(503))
            let id = try fixture.queue("Unavailable")
            for sends in 1...4 {
                await AccountManager.shared.drainOutbox()
                try await fixture.expectEventually("send \(sends) never came") {
                    let sent = await fixture.mail.sentDrafts.count
                    return try sent == sends && fixture.row(id)?.outboxStatus == .lookThenSend
                }
                try await fixture.idle()
                #expect(try fixture.row(id)?.retryCount == 0)
                #expect(await fixture.mail.lookedForInSent.count >= sends)
                try fixture.change(id, "holdUntil", Date().addingTimeInterval(-10))
            }
        }
    }

    @Test("Several messages with server errors: one try each per round someone asked for, however long the rounds take")
    func severalServerErrors() async throws {
        try await Self.withAccount { fixture in
            let mail = fixture.mail
            // Two of each: 500 uses up tries, 503 none, so only the rounds limit it.
            await mail.setSendHook {
                let unavailable = await mail.sentDrafts.last?.subject.hasPrefix("Unavailable") == true
                await mail.setSendThrows(Self.serverError(unavailable ? 503 : 500))
            }
            var ids: [String] = []
            for subject in ["Error 1", "Unavailable 1", "Error 2", "Unavailable 2"] { ids.append(try fixture.queue(subject)) }
            let messageIds = try ids.map { try #require(try fixture.row($0)?.sentMessageId) }
            // With the gap between two sends a round of four lasts longer than the ten seconds after the first error.
            #expect(Double(ids.count) * SyncConfig.outboxMinSendGapSeconds > SyncConfig.outboxFirstLookGapSeconds)
            for asked in 1...2 {
                await AccountManager.shared.drainOutbox()
                try await fixture.expectEventually("a message had no try in round \(asked)") {
                    let sent = await mail.sentDrafts.map(\.messageId)
                    return messageIds.allSatisfy { id in sent.count { $0 == id } >= asked }
                }
                try await fixture.idle()
                let sent = await mail.sentDrafts.map(\.messageId)
                #expect(messageIds.map { id in sent.count { $0 == id } } == [asked, asked, asked, asked])
                #expect(try ids.map { try fixture.row($0)?.retryCount } == [asked, 0, asked, 0])
                #expect(try ids.allSatisfy { try fixture.row($0)?.outboxStatus == .lookThenSend })
            }
        }
    }

    @Test("A server error's next try comes with the round of a new message's undo time, not with that of a lost answer or of an email that waits",
          arguments: [OutboxStatus.queued, .lookThenSend, .waits])
    func whoseTimer(_ other: OutboxStatus) async throws {
        try await Self.withAccount { fixture in
            await AccountManager.shared.drainOutbox()
            let error = Date(), ends = error.addingTimeInterval(SyncConfig.outboxFirstLookGapSeconds + 1)
            let failed = try fixture.queue("Error", status: .lookThenSend)
            try fixture.change(failed, "errorMessage", "The message couldn't be sent. Retry, or move it to Drafts.")
            try fixture.change(failed, "holdUntil", error)
            let waiting = try fixture.queue("Waiting", status: other)
            try fixture.change(waiting, "holdUntil", ends)
            // Arms the timer and isn't asked for from outside, so only the timer's round can count.
            await AccountManager.shared.drainOutbox(forLostAnswer: true)
            try await fixture.expectEventually("the timer sent nothing") { try fixture.row(waiting) == nil }
            #expect(Date() >= ends)
            if other == .queued {
                try await fixture.expectEventually("no try with that round") { try fixture.row(failed) == nil }
            }
            try await fixture.idle()
            #expect(try (fixture.row(failed) == nil) == (other == .queued))
        }
    }

    @Test("A round asked for while another runs still counts")
    func askedDuringARound() async throws {
        try await Self.withAccount { fixture in
            let mail = fixture.mail
            await mail.setSendHook {
                switch await mail.sentDrafts.count {
                case 1: await mail.setSendThrows(Self.serverError(500))
                case 2:
                    await mail.setSendThrows(nil)
                    await AccountManager.shared.drainOutbox()
                    try? await Task.sleep(for: .seconds(SyncConfig.outboxFirstLookGapSeconds))
                default: break
                }
            }
            let failed = try fixture.queue("Error")
            _ = try fixture.queue("Slow")
            await AccountManager.shared.drainOutbox()
            try await fixture.expectEventually("the round asked for was forgotten") { try fixture.row(failed) == nil }
            #expect(await mail.sentDrafts.map(\.subject) == ["Error", "Slow", "Error"])
        }
    }

    @Test("The look gets the time the message was queued, and the copy it names becomes the Sent row")
    func lookPassesOn() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setInSent { _ in true }
            await fixture.mail.setSendResult(SentCopyIdentity(providerMessageId: "gm-found", threadId: "thread-found"))
            let id = try fixture.queue("Lost", status: .lookThenSend)
            let queuedAt = Date().addingTimeInterval(-3600)
            try fixture.change(id, "createdAt", queuedAt)
            await AccountManager.shared.drainOutbox()
            try await fixture.expectEventually("it was never filed") { try fixture.row(id) == nil }
            let since = try #require(await fixture.mail.lookedSince.first)
            #expect(abs(since.timeIntervalSince(queuedAt)) < 1)
            #expect(await fixture.mail.callLog.contains(#"fetchMessageHeaders(ids:["gm-found"])"#))
        }
    }

    @Test("A look that fails changes nothing; the next round looks again")
    func failedLook() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setInSent { _ in throw URLError(.notConnectedToInternet) }
            let id = try fixture.queue("Lost", status: .lookThenSend)
            let before = try #require(try fixture.row(id))
            await AccountManager.shared.drainOutbox()
            try await fixture.idle()
            let after = try #require(try fixture.row(id))
            #expect(after.outboxStatus == .lookThenSend && after.holdUntil == before.holdUntil)
            #expect(await fixture.mail.sentDrafts.isEmpty, "it went out although nobody could look")
            await fixture.mail.setInSent { _ in true }
            await AccountManager.shared.drainOutbox()
            try await fixture.expectEventually("not in time") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.isEmpty)
        }
    }

    @Test("A mail server that says nothing ends the look, and the next round looks again")
    func silentServer() async throws {
        try await Self.withAccount { fixture in
            let server = FakeIMAPServer(mailboxes: ["Sent": []])
            try server.start()
            defer { server.stop() }
            server.holdGreetings()
            let provider = IMAPProvider(
                host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
                smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
            try await TestProviderRegistry.withRegisteredProvider(accountId: fixture.account.id, provider: provider) {
                let id = try fixture.queue("Lost", status: .lookThenSend)
                try fixture.change(id, "holdUntil", Date().addingTimeInterval(Self.halfHour))
                for look in 1...2 {
                    await AccountManager.shared.drainOutbox()
                    try await fixture.expectEventually("no look reached the server") { server.heldGreetingCount() >= look }
                    try await fixture.expectEventually("the look never ended") { await AccountManager.shared.lostAnswerLooks.isEmpty }
                    #expect(try fixture.row(id)?.outboxStatus == .lookThenSend)
                }
            }
        }
    }

    @Test("An account without a Sent folder has nowhere to look: it goes out again when its wait is over")
    func noSentFolder() async throws {
        try await Self.withAccount(sentFolder: false) { fixture in
            let id = try fixture.queue("Lost", status: .lookThenSend)
            await AccountManager.shared.drainOutbox()
            try await fixture.expectEventually("not in time") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.count == 1)
            #expect(await fixture.mail.lookedForInSent.isEmpty)
        }
    }

    @Test("A look that hangs holds up no send, and a wait that ends during it is not forgotten")
    func slowLookHoldsUpNothing() async throws {
        try await Self.withAccount { fixture in
            let answer = OneShotGate(), looking = OneShotGate()
            defer { answer.open() }
            await fixture.mail.setInSent { _ in
                looking.open()
                await answer.wait()
                return false
            }
            let id = try fixture.queue("Lost", status: .lookThenSend)
            // Ends during the send gap of the round below.
            let waitEnds = Date().addingTimeInterval(SyncConfig.outboxMinSendGapSeconds - 0.5)
            try fixture.change(id, "holdUntil", waitEnds)
            await AccountManager.shared.drainOutbox()
            await looking.wait()
            #expect(Date() < waitEnds, "precondition: the look began after the wait")
            let other = try fixture.queue("Other")
            await AccountManager.shared.drainOutbox()
            #expect(try fixture.row(other) == nil, "a new email waited for the look")
            #expect(Date() > waitEnds, "precondition: the wait outlived the round")
            #expect(try fixture.row(id)?.outboxStatus == .lookThenSend)
            try await fixture.expectEventually("no second look was asked for") { await AccountManager.shared.lostAnswerLooks[fixture.account.id] == true }
            answer.open()
            try await fixture.expectEventually("the wait that ended during the look was forgotten") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.map(\.subject) == ["Other", "Lost"])
            #expect(await fixture.mail.lookedForInSent.count == 2, "sent again on a look that began before its wait was over")
        }
    }

    private final class WaitEnd: Sendable {
        let date = Mutex<Date?>(nil)
    }

    @Test("A wait that ends while the round starts its looks wakes the Outbox")
    func waitEndsWithTheRound() async throws {
        let waitEnd = WaitEnd()
        let looksRead: @Sendable (String) -> Void = { sql in
            guard sql.contains("\"sentAt\" IS NULL"), let end = waitEnd.date.withLock({ $0 }) else { return }
            Thread.sleep(until: end.addingTimeInterval(0.5))
        }
        try await Self.withAccount(trace: looksRead) { fixture in
            let id = try fixture.queue("Waiting")
            let end = Date().addingTimeInterval(1)
            try fixture.change(id, "holdUntil", end)
            waitEnd.date.withLock { $0 = end }
            await AccountManager.shared.drainOutbox()
            #expect(Date() > end, "precondition: the round read its looks until after the wait")
            waitEnd.date.withLock { $0 = nil }
            try await fixture.expectEventually("nothing sent it once its wait was over") { try fixture.row(id) == nil }
            #expect(await fixture.mail.sentDrafts.count == 1)
        }
    }

    private final class Flag: Sendable {
        private let value = Mutex(false)
        func set(_ isOn: Bool) { value.withLock { $0 = isOn } }
        var isOn: Bool { value.withLock { $0 } }
        /// Whether it was on; off from now on.
        func take() -> Bool { value.withLock { let was = $0; $0 = false; return was } }
    }

    @Test("A round that reads the Outbox while a look files a message leaves the Sent copy to the look")
    func roundDuringTheFiling() async throws {
        let answer = OneShotGate(), roundEnded = Flag(), filing = DispatchSemaphore(value: 0)
        let isArmed = Flag(), rowsAreNext = Flag(), readAfterTheStamp = Flag()
        // The round has noted which messages are being sent, and reads the rows only once the look has stamped this one.
        // Held at its BEGIN: a read sees the database as it was right after that, before its SELECT. The round's first
        // read is of the rows that aren't queued; its second is this one.
        let readsLate: @Sendable (String) -> Void = { sql in
            if sql.contains("\"status\" <> "), isArmed.take() {
                rowsAreNext.set(true)
            } else if sql.hasPrefix("BEGIN DEFERRED"), rowsAreNext.take() {
                answer.open()
                readAfterTheStamp.set(filing.wait(timeout: .now() + Self.deadline) == .success)
            }
        }
        try await Self.withAccount(trace: readsLate) { fixture in
            let looking = OneShotGate()
            await fixture.mail.setInSent { _ in
                looking.open()
                await answer.wait()
                return true
            }
            await fixture.mail.setAppendHook {
                filing.signal()
                // Files until the round is over; not for ever, if the round waits to file a copy too.
                let end = Date().addingTimeInterval(5)
                while !roundEnded.isOn, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
            }
            let id = try fixture.queue("Lost", status: .lookThenSend)
            await AccountManager.shared.drainOutbox()
            await looking.wait()
            isArmed.set(true)
            await AccountManager.shared.drainOutbox()
            #expect(readAfterTheStamp.isOn, "precondition: the round read the rows after the look's stamp")
            #expect(try fixture.row(id)?.sentAt != nil, "precondition: the look still files it")
            roundEnded.set(true)
            try await fixture.expectEventually("it was never filed") { try fixture.row(id) == nil }
            #expect(await fixture.mail.appendedToSent.count == 1, "two copies in Sent")
            #expect(await fixture.mail.sentDrafts.isEmpty)
        }
    }

    @Test("Moved to Drafts during the look: it stays there, found or not", arguments: [true, false])
    func movedDuringTheLook(found: Bool) async throws {
        try await Self.withAccount { fixture in
            let answer = OneShotGate(), looking = OneShotGate()
            defer { answer.open() }
            await fixture.mail.setInSent { _ in
                looking.open()
                await answer.wait()
                return found
            }
            let id = try fixture.queue("Lost", status: .lookThenSend)
            await AccountManager.shared.drainOutbox()
            await looking.wait()
            #expect(AccountManager.shared.discardOutboxMessageConfirmed(id))
            answer.open()
            try await fixture.idle()
            #expect(try fixture.row(id) == nil)
            #expect(await fixture.mail.sentDrafts.isEmpty)
            #expect(await fixture.mail.appendedToSent.isEmpty)
        }
    }

    @Test("The app closed while sending, again and again: one try per return, ten seconds after it, not counted")
    func closedWhileSending() async throws {
        try await Self.withAccount { fixture in
            await fixture.mail.setSendThrows(URLError(.networkConnectionLost))
            let id = try fixture.queue("Big")
            for round in 1...4 {
                // The app ended during the send: the row stands as the claim left it.
                try fixture.change(id, "status", OutboxStatus.sending.rawValue)
                let returned = Date()
                await AccountManager.shared.reconcileOutboxOnForeground()
                try await fixture.idle()
                let row = try #require(try fixture.row(id))
                #expect(row.outboxStatus == .lookThenSend)
                #expect(row.retryCount == 0, "an end of the app isn't a lost answer")
                #expect(abs(try #require(row.holdUntil).timeIntervalSince(returned) - 10) < 5)
                #expect(await fixture.mail.sentDrafts.count == round - 1, "it went out before the look")
                try await fixture.waitIsOver(id)
                try await fixture.expectEventually("no try after the return") { try fixture.row(id)?.outboxStatus == .queued }
                try await fixture.idle()
                #expect(await fixture.mail.sentDrafts.count == round, "more than one try for one return")
            }
        }
    }

    @Test("The app closed during a second try: the first try's error doesn't delay the third")
    func closedDuringTheSecondTry() async throws {
        try await Self.withAccount { fixture in
            let id = try fixture.queue("Again")
            try fixture.change(id, "errorMessage", "The message couldn't be sent. Retry, or move it to Drafts.")
            try fixture.change(id, "status", OutboxStatus.sending.rawValue)
            let sentAt = Mutex<Date?>(nil)
            await fixture.mail.setSendHook { sentAt.withLock { $0 = Date() } }
            let returned = Date()
            await AccountManager.shared.reconcileOutboxOnForeground()
            // Nothing else starts a round: only the timer of the ten seconds.
            try await fixture.expectEventually("it waits for another round") { sentAt.withLock { $0 } != nil }
            let waited = try #require(sentAt.withLock { $0 }).timeIntervalSince(returned)
            #expect(waited >= SyncConfig.outboxFirstLookGapSeconds)
            #expect(waited < SyncConfig.outboxFirstLookGapSeconds + 5)
            try await fixture.expectEventually("it was never filed") { try fixture.row(id) == nil }
        }
    }

    @Test("The round's timer covers the wait")
    func timer() async throws {
        try await Self.withAccount { fixture in
            let id = try fixture.queue("Lost", status: .lookThenSend)
            let now = Date()
            try fixture.change(id, "holdUntil", now.addingTimeInterval(1800))
            let target = try fixture.pool.unsafeRead { try AccountManager.earliestFutureHoldWakeTarget(now: now, db: $0) }
            #expect(target?.id == id)
        }
    }

    @Test("Sending the same draft again meanwhile is refused with a plain line")
    func sameDraftAgain() async throws {
        try await Self.withAccount { fixture in
            let draftId = "draft-\(UUID().uuidString)"
            var draft = Draft(
                id: draftId, accountId: fixture.account.id, toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
                subject: "Lost", body: "Body", replyToId: nil, isForward: false, editHistoryJSON: nil,
                createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970)
            draft.instanceEpoch = "E1"
            let kept = draft
            try await fixture.pool.writeWithoutTransaction { try kept.insert($0) }
            _ = try fixture.queue("Lost", status: .lookThenSend, draftId: draftId)
            let error = await #expect(throws: OutboxAdmissionError.self) {
                _ = try await AccountManager.persistQueuedSend(
                    draft: DraftMessage(to: ["recipient@example.com"], subject: "Lost", body: "Body"),
                    accountId: fixture.account.id, replyToHeaderId: nil, isForward: false, serverDraftId: nil,
                    draftId: draftId, instanceEpoch: "E1")
            }
            #expect(error?.errorDescription == "TabMail is still sending this email. You can find it in the Outbox.")
            #expect(try await fixture.pool.unsafeRead { try OutboxMessage.fetchCount($0) } == 1)
        }
    }

    @Test("Meanwhile the Outbox offers Move to Drafts and no Retry; the chat says Sending")
    func whatTheUserSees() {
        let held = OutboxHeldState.resolve(status: .lookThenSend, sentAt: nil, holdUntil: .distantFuture, at: Date())
        #expect(held.action == .moveToDrafts)
        #expect(!held.retryAvailable)
        let bubble = ChatUnsentReply(
            outboxId: "o", status: .lookThenSend, sentAt: nil, holdUntil: .distantFuture,
            draftId: nil, instanceEpoch: nil, textMessage: nil)
        #expect(bubble.caption == "Sending")
    }

    @Test("IMAP looks in the Sent folder for exactly this Message-ID", arguments: [
        ("lost-1@example.com", true), ("other-lost-1@example.com", false),
    ])
    func imapLook(present: String, found: Bool) async throws {
        let message = FakeIMAPServer.makeMessage(uid: 7, rfc822Text: """
            From: user@example.com\r
            To: recipient@example.com\r
            Subject: Lost\r
            Message-ID: <\(present)>\r
            \r
            Body\r
            """)
        let server = FakeIMAPServer(mailboxes: ["Sent": [message]])
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(
            host: "127.0.0.1", port: server.port, username: server.username, password: server.password,
            smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        let look = try await provider.lookInSent(
            messageId: "lost-1@example.com", sentFolderPath: "Sent", queuedAt: Date())
        #expect(look == (found ? .found(nil) : .missing))
        try? await provider.disconnect()
    }
}
