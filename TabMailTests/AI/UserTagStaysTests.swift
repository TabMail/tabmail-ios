/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// A tag the user sets stays as set, through the real producers.
///
/// THE SYSTEM PROPERTY: an empty tag means "not tagged yet", and an AI answer, a notification's
/// answer or the empty-email Delete only ever fills an empty tag. A tag that is there when the
/// answer lands stays, in the row and in the AI cache. The notification's side is pinned in
/// `NSEGradualMergeTests` and Undo's in `UndoProviderIdentitySafetyTests`.
@Suite("A tag the user sets stays as set", .serialized, .processGlobalState)
struct UserTagStaysTests {
    typealias Fixture = AITextMessageCallerTests.Fixture
    typealias Backend = AITextMessageCallerTests.Backend

    /// How long a wait may take before the test gives up.
    static let bound: TimeInterval = 20

    /// The three writers of an AI action.
    enum Producer: String, CaseIterable, Sendable {
        /// The AI queue's action job.
        case queue
        /// An opened email with no AI yet: summary and action in one write.
        case openedWithoutSummary
        /// An opened email that has its summary and lacks its action.
        case openedWithSummary
    }

    /// The tag the user picks while the model is asked; `nothing` is the control.
    enum Pick: String, CaseIterable, Sendable {
        case nothing, archive, none

        var tag: ActionTag? {
            switch self {
            case .nothing: nil
            case .archive: .archive
            case .none: ActionTag.none
            }
        }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(Self.bound)
        while try !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("A tag picked while the AI is asked for one stays, in the row and in the cache; an empty tag takes the answer",
          arguments: Producer.allCases, Pick.allCases)
    func pickedDuringTheModelCall(producer: Producer, pick: Pick) async throws {
        try await AITestSetting.with(aiOff: false) {
            let fixture = try Fixture()
            let id = fixture.header.id, pool = fixture.pool
            // The queue asks for an action only once the summary is there.
            if producer != .openedWithoutSummary {
                try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET summaryBlurb = 'An earlier summary.' WHERE id = ?", arguments: [id]) }
            }
            let backend = Backend(duringAction: {
                guard let tag = pick.tag else { return }
                do {
                    try pool.write { db in
                        guard var row = try MessageHeader.fetchOne(db, key: id) else { return }
                        row.setActionTag(tag)
                        try row.save(db)
                        try MessageAICache.writeThrough(
                            accountId: "acc1", folderPath: "INBOX", rfc822MessageId: Fixture.rfc, actionTag: tag, db: db)
                    }
                } catch { Issue.record("the user's tag was not stored: \(error)") }
            })
            defer { backend.close(); fixture.close() }
            let header = try #require(try fixture.row())
            #expect(header.actionTag == nil, "control: the producer reads an empty tag")

            switch producer {
            case .queue:
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                _ = await queue.executeJobForTesting(
                    ActiveAIQueue.AIJob(headerId: id, accountId: "acc1", jobType: .action),
                    message: header, plainText: "Can you send the budget?", account: fixture.account,
                    target: fixture.target, aiService: backend.service)
            case .openedWithoutSummary, .openedWithSummary:
                await AccountManager.shared.processMessage(
                    header, body: try fixture.body, account: fixture.account,
                    target: fixture.target, prompts: await .current(), aiService: backend.service)
                // The direct path runs detached: wait for its writes, then for a late one.
                try await waitUntil {
                    let row = try fixture.row()
                    return row?.suggestion != nil && row?.summaryBlurb != nil && row?.actionTag != nil
                }
                try await Task.sleep(for: .milliseconds(500))
            }

            #expect(backend.prompts.contains("system_prompt_action"), "control: the model was asked for an action")
            let expected = pick.tag ?? .reply
            let row = try fixture.row()
            #expect(row?.actionTag == expected)
            #expect(row?.tagSortOrder == expected.sortOrder)
            #expect(try fixture.cache()?.actionTag == expected)
            if producer == .openedWithoutSummary {
                #expect(row?.summaryBlurb == AITextMessageCallerTests.blurb, "the summary of the same answer lands")
            }
        }
    }

    @Test("The user's tag is in the AI cache from the moment the row holds it")
    func manualTagReachesTheCacheWithTheRow() async throws {
        try await AITestSetting.with(aiOff: true) {
            let fixture = try Fixture()
            defer { fixture.close() }
            let id = fixture.header.id
            let seen = Mutex<[String?]>([])
            // Read inside the commit that changes the row: a later cache write is not seen here.
            let observation = DatabaseRegionObservation(tracking: Table("messageHeader")).start(
                in: fixture.pool, onError: { Issue.record("observation failed: \($0)") },
                onChange: { db in
                    guard (try? MessageHeader.fetchOne(db, key: id))?.actionTag == .archive else { return }
                    let cached = try? MessageAICache.fetchOne(db, key: "acc1:INBOX:\(Fixture.rfc)")
                    seen.withLock { $0.append(cached?.actionTag?.rawValue) }
                })
            defer { observation.cancel() }

            await AccountManager.shared.applyManualTag(fixture.header, tag: .archive)

            #expect(seen.withLock { $0.first } == .some("archive"))
        }
    }

    /// Where an empty email is found empty.
    enum EmptyEmail: String, CaseIterable, Sendable { case thirdFetch, opened }

    @Test("An email found empty gets Delete only when it has no tag",
          arguments: EmptyEmail.allCases, Pick.allCases)
    func emptyEmailKeepsTheUsersTag(found: EmptyEmail, pick: Pick) async throws {
        try await AITestSetting.with(aiOff: false) {
            let fixture = try Fixture()
            defer { fixture.close() }
            let h = fixture.header
            try await fixture.pool.write { db in
                var row = try #require(try MessageHeader.fetchOne(db, key: h.id))
                if let tag = pick.tag { row.setActionTag(tag) }
                row.emptyFetchCount = 2
                try row.save(db)
                if found == .thirdFetch {
                    try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [h.id])
                } else {
                    try db.execute(sql: "UPDATE messageBody SET htmlContent = NULL WHERE id = ?", arguments: [h.id])
                }
            }

            switch found {
            case .thirdFetch:
                let (result, _) = await BodyFetchProcessor.process(
                    fetchResult: BodyFetchProcessor.FetchResult(
                        item: BodyFetchProcessor.Item(
                            headerId: h.id, accountId: h.accountId, folderPath: h.folderPath,
                            messageId: h.messageId, isInInbox: true),
                        renderedBody: MessageBody.create(contentKey: ContentKey(rawValue: h.id), htmlBody: nil),
                        plainText: nil, hasAttachments: false, hasUnresolvedICS: false,
                        fetchedRfc822MessageId: Fixture.rfc),
                    enableAI: false)
                #expect(result == .confirmedEmpty, "control: the third empty fetch confirms")
            case .opened:
                await AccountManager.shared.processOpenedMessage(h)
            }

            let row = try fixture.row()
            #expect(row?.summaryBlurb == MessageHeader.noContentSummary, "control: the email was found empty")
            let expected = pick.tag ?? .delete
            #expect(row?.actionTag == expected)
            #expect(row?.tagSortOrder == expected.sortOrder)
        }
    }
}
