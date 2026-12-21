/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// #1735: an email confirmed to have no content (no text, no attachments) is written with the
/// local no-content summary and the delete tag and never gets a reply. Its reply work is done:
/// no reply job stays unfinished for it, and no drain brings it back to the queue.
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

    @Test("Opening a confirmed-empty email asks for no reply: the direct path asks the one reply-done check")
    func directPathAsksTheReplyDoneCheck() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TabMail/Services/Account/AccountManagerAI.swift"), encoding: .utf8)
        #expect(source.components(separatedBy: "let needsReply = !ActiveAIQueue.replyDone(current, forChat: false)").count == 2)
    }
}
