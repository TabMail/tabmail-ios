/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// #1735: an email confirmed to have no content (no text, no attachments) is written with the
/// local no-content summary and the delete tag and never gets a reply. Its reply work is done:
/// no reply job stays unfinished for it, no drain brings it back to the queue, and nothing on the
/// screen shows a reply being written.
@Suite("A confirmed-empty email wants no reply")
struct ConfirmedEmptyReplyTests {
    /// Two recent Inbox rows with their bodies done and no reply stored: one confirmed empty (the
    /// no-content summary and the delete tag, as the body fetch writes them), one ordinary.
    static func world() throws -> (db: DatabaseQueue, empty: String, ordinary: String) {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db)
        let folder = try TestDatabase.insertFolder(db)
        let now = Date()
        let empty = try TestDatabase.insertMessageHeader(
            db, messageId: "empty", date: now, folderId: folder.id, isInInbox: true, actionTag: .delete)
        let ordinary = try TestDatabase.insertMessageHeader(
            db, messageId: "ordinary", date: now.addingTimeInterval(-60), folderId: folder.id, isInInbox: true, actionTag: .reply)
        try db.write { db in
            try db.execute(sql: "UPDATE messageHeader SET bodyComplete = 1, cachedReply = NULL WHERE id IN (?, ?)",
                           arguments: [empty.id, ordinary.id])
            try db.execute(sql: "UPDATE messageHeader SET summaryBlurb = ? WHERE id = ?",
                           arguments: [MessageHeader.noContentSummary, empty.id])
            try db.execute(sql: "UPDATE messageHeader SET summaryBlurb = 'A summary.' WHERE id = ?",
                           arguments: [ordinary.id])
        }
        return (db, empty.id, ordinary.id)
    }

    @Test("Every drain's repopulation leaves a confirmed-empty email out and still finds an ordinary one missing its reply")
    func drainDoesNotRepopulateAConfirmedEmptyEmail() throws {
        let w = try Self.world()
        for _ in 0..<3 {
            let ids = try w.db.read { try ActiveAIQueue.recoveryCandidateHeaderIdsForTesting(db: $0) }
            #expect(!ids.contains(w.empty), "the confirmed-empty email is never queued again")
            #expect(ids.contains(w.ordinary), "an ordinary email without a reply still is")
        }
    }

    @Test("A confirmed-empty email still missing its action tag is still queued for it")
    func confirmedEmptyWithoutActionIsStillQueued() throws {
        let w = try Self.world()
        try w.db.write { db in
            try db.execute(sql: "UPDATE messageHeader SET actionTag = NULL WHERE id = ?", arguments: [w.empty])
        }
        let ids = try w.db.read { try ActiveAIQueue.recoveryCandidateHeaderIdsForTesting(db: $0) }
        #expect(ids.contains(w.empty), "only the reply is waived, not the action")
    }

    @Test("A reply job on a confirmed-empty email is done, for the queue and the chat alike; on an ordinary email it is not",
          arguments: [false, true])
    func replyJobIsDoneForAConfirmedEmptyEmail(_ forChat: Bool) throws {
        let w = try Self.world()
        let empty = try #require(try w.db.read { try MessageHeader.fetchOne($0, key: w.empty) })
        let ordinary = try #require(try w.db.read { try MessageHeader.fetchOne($0, key: w.ordinary) })
        let emptyJob = ActiveAIQueue.AIJob(headerId: w.empty, accountId: "acc1", jobType: .reply, forChat: forChat)
        let ordinaryJob = ActiveAIQueue.AIJob(headerId: w.ordinary, accountId: "acc1", jobType: .reply, forChat: forChat)
        #expect(ActiveAIQueue.jobDone(empty, for: emptyJob), "forChat \(forChat): nothing to reply to, so done")
        #expect(!ActiveAIQueue.jobDone(ordinary, for: ordinaryJob), "forChat \(forChat): an ordinary email still wants its reply")
    }

    @Test("Nothing shows a reply being written for a confirmed-empty email; an ordinary one still waiting for its reply shows it everywhere",
          .processGlobalState, arguments: [true, false])
    @MainActor
    func noShimmerForAConfirmedEmptyEmail(_ confirmedEmpty: Bool) async throws {
        let w = try Self.world()
        let found = try await w.db.read { try MessageHeader.fetchOne($0, key: confirmedEmpty ? w.empty : w.ordinary) }
        let email = try #require(found)
        #expect(email.actionTag != nil && email.suggestion == nil, "control: tagged, with no reply stored")
        let writes = !confirmedEmpty

        // The value the inbox row and the Triage card read (`ChatReplyFieldTests` pins that they do).
        let row = MessageSnapshot(from: email)
        #expect(row.isReplyProcessed == confirmedEmpty)
        let rowShimmers = AIWorkingRule.writesReply(tagged: true, replyProcessed: row.isReplyProcessed, subscribed: true)
        #expect(rowShimmers == writes, "a single row")

        // A thread's row: its other email already has its reply.
        var answered = email
        answered.id = "answered"
        answered.cachedReply = "Tuesday works."
        let members = [row, MessageSnapshot(from: answered)]
        let thread = ThreadGroup(id: "t", representative: row, memberCount: members.count, allSenders: [], threadTag: row.actionTag,
                                 hasUnread: false, members: members)
        let info = try #require(thread.displayInfo(showsRecipients: false))
        #expect(info.anyMemberStillProcessingReply == writes, "a thread's row")

        // The email screen.
        let gate = AIGateTestState()
        defer { gate.restore() }
        AISubscriptionGate.shared.openGate()
        #expect(MessageViewHelpers.showShimmer(email, givenUp: AIGivenUp()) == writes, "the email screen")

        // The chat's working bubble.
        let bubble = ChatReplyField.suggestionPhase(newest: email, usersTurn: false, onlyTo: nil, sendingAccountId: nil,
                                                    aiSourceEnabled: true, subscribed: true, givenUp: AIGivenUp())
        #expect((bubble == .writing) == writes, "the chat")
    }

    /// A reply that Device Sync brought or the user edited can have no text message, and a filtered email stores an empty
    /// reply. The chat may still ask for the text message of the first, but no reply is being written for either.
    @Test("Nothing shows a reply being written for a stored reply without a text message, or for a filtered email",
          .processGlobalState, arguments: ["Tuesday works.", ""])
    @MainActor
    func noShimmerForAStoredReplyWithoutATextMessage(_ reply: String) async throws {
        let w = try Self.world()
        let found = try await w.db.read { try MessageHeader.fetchOne($0, key: w.ordinary) }
        var email = try #require(found)
        let gate = AIGateTestState()
        defer { gate.restore() }
        AISubscriptionGate.shared.openGate()
        func phase() -> ChatSuggestionPhase? {
            ChatReplyField.suggestionPhase(newest: email, usersTurn: false, onlyTo: nil, sendingAccountId: nil,
                                           aiSourceEnabled: true, subscribed: true, givenUp: AIGivenUp())
        }
        #expect(!MessageSnapshot(from: email).isReplyProcessed && MessageViewHelpers.showShimmer(email, givenUp: AIGivenUp()) && phase() == .writing,
                "control: all three show it while no reply is stored")

        email.cachedReply = reply
        #expect(email.suggestion != nil && email.suggestion?.textMessage == nil, "control: stored, with no text message")
        #expect(MessageSnapshot(from: email).isReplyProcessed, "the rows")
        #expect(!MessageViewHelpers.showShimmer(email, givenUp: AIGivenUp()), "the email screen")
        #expect(phase() == nil, "the chat")
    }

    /// The live query text, explained on the query fence's schemas next to the same text without the
    /// no-content filter: the filter only drops rows the window already read, so the plan is unchanged.
    @Test("The no-content filter leaves the repopulation query's plan as it was",
          arguments: DatabaseIndexTests.StatisticsRegime.allCases)
    func filterLeavesThePlanUnchanged(_ regime: DatabaseIndexTests.StatisticsRegime) throws {
        let directory = try DatabaseIndexTests.makeFenceDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let schemas = try DatabaseIndexTests.fenceSchemas(regime, stagingDirectory: directory)
        let site = try #require(try QueryCensusScanner.scan(root: DatabaseIndexTests.repositoryRoot).first {
            $0.file == "TabMail/Services/AI/ActiveAIQueue.swift" && $0.context == "ActiveAIQueue.repopulationCandidates" && $0.kind == "sql"
        })
        let filter = "(replyMissing AND summaryBlurb IS NOT ?)"
        #expect(site.sql.contains(filter), "the live query carries the no-content filter")
        let before = site.sql.replacingOccurrences(of: filter, with: "replyMissing")
        guard case .plans(_, let now) = DatabaseIndexTests.explain(site.sql, in: schemas),
              case .plans(_, let was) = DatabaseIndexTests.explain(before, in: schemas) else {
            Issue.record("[\(regime.rawValue)] the query did not prepare on the fence schemas")
            return
        }
        #expect(!now.isEmpty)
        #expect(now.map(\.plans) == was.map(\.plans), "[\(regime.rawValue)] the plan changed")
    }

    @Test("Opening a confirmed-empty email asks for no reply and reports no failure; an ordinary email with no body does",
          .processGlobalState, arguments: [true, false])
    func openingAConfirmedEmptyEmailReportsNoFailure(_ confirmedEmpty: Bool) async throws {
        try await AITestSetting.with(aiOff: false) {
            try await Self.withSession {
                let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
                defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: dir) }
                _ = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: .imap, pool: pool)
                try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
                // Summary and action done, no reply stored, and no text (as the body fetch leaves a
                // confirmed-empty email). The control has an ordinary summary instead.
                var header = MessageHeader(
                    messageId: "1", subject: "Plans", from: "Sender", fromAddress: "sender@example.com",
                    to: "acc1@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX",
                    accountId: "acc1", folderPath: "INBOX", isInInbox: true)
                header.summaryBlurb = confirmedEmpty ? MessageHeader.noContentSummary : "A summary."
                header.setActionTag(confirmedEmpty ? .delete : .reply)
                let row = header
                try await pool.write { db in
                    try row.insert(db)
                    try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: nil).insert(db)
                }

                let failures = FailureLog()
                let rowId = row.id
                let observer = NotificationCenter.default.addObserver(
                    forName: .aiDidFailForMessage, object: nil, queue: nil) { note in
                    if let id = note.object as? String, id == rowId { failures.ids.withLock { $0.append(id) } }
                }
                defer { NotificationCenter.default.removeObserver(observer) }

                // Neither case reaches a model: the direct path reports an empty body before any request.
                await AccountManager.shared.processOpenedMessage(row)

                let reported = failures.ids.withLock { $0 }
                #expect(reported.isEmpty == confirmedEmpty,
                        confirmedEmpty ? "a confirmed-empty email is done: no reply asked, no failure shown"
                                       : "control: an ordinary email with no body still asks for its reply and fails")
            }
        }
    }

    /// The failure notifications seen for the row; the observer runs on the posting thread.
    private final class FailureLog: Sendable {
        let ids = Mutex<[String]>([])
    }

    /// Installs a signed-in session for `body` and restores the previous one after
    /// (as `AppleSignInRevokeTests.withSession`): the direct path does nothing without one.
    private static func withSession<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let previous = TabMailSessionStore.shared.loadActiveSession()?.data
        let expires = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
        let user: [String: Any] = ["id": "test-user", "email": "user@example.com"]
        let json: [String: Any] = [
            "access_token": "test-access", "refresh_token": "test-refresh", "expires_at": expires, "user": user,
        ]
        let session = try JSONSerialization.data(withJSONObject: json)
        // The session install and removal are main-actor methods.
        let restore = {
            await MainActor.run {
                _ = TabMailAuthService.completeSession(mode: .deactivate, notify: false)
                if let previous { _ = try? TabMailSessionStore.shared.installNewSession(previous) }
            }
        }
        do {
            try await MainActor.run {
                _ = TabMailAuthService.completeSession(mode: .deactivate, notify: false)
                _ = try TabMailSessionStore.shared.installNewSession(session)
            }
            let result = try await body()
            await restore()
            return result
        } catch {
            await restore()
            throw error
        }
    }
}
