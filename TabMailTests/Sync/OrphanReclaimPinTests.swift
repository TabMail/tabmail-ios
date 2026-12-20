/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// A row another folder holds under this folder's key, which this folder's
/// listing or change read lists again, is taken back in place: the same row,
/// with its body, AI fields and chat pills, now in this folder with the
/// server's header fields. Pinned at both sites that take a row back, the
/// full sync's listing and the change apply.
@Suite("Taking a row back into its folder", .serialized, .processGlobalState)
struct OrphanReclaimPinTests {
    private typealias G = GmailDeltaApplyInvariantTests
    private typealias C = ChangeApplyTests

    private static let body = "the row's own body"
    private static let summary = "the row's own summary"
    private static let pill = 9301

    /// Gives the row a body, a chat pill, an AI summary, an address epoch and
    /// a reply mark, and leaves it in `folderId` / `folderPath`.
    private static func leave(_ rowId: String, in folderId: String, path: String, pool: DatabasePool) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE messageHeader SET folderId = ?, folderPath = ?, isInInbox = 0, observedUidValidity = 7,
                    isReplied = 1, subject = 'the old subject', summaryBlurb = ? WHERE id = ?
                """, arguments: [folderId, path, summary, rowId])
            try MessageBody(contentKey: ContentKey(rawValue: rowId), htmlContent: body).insert(db)
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [pill, rowId])
        }
    }

    /// The row's local data is still its own.
    private static func expectKept(_ rowId: String, pool: DatabasePool) throws {
        let (row, stored, mapped) = try pool.read { db in
            (try MessageHeader.fetchOne(db, key: rowId),
             try MessageBody.fetchOne(db, key: ContentKey(rawValue: rowId)),
             try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [pill]))
        }
        #expect(row?.summaryBlurb == summary, "the AI summary was not kept")
        #expect(stored?.htmlContent == body, "the body was not kept")
        #expect(mapped == rowId, "the chat pill no longer names the row: \(String(describing: mapped))")
        #expect(row?.isReplied == true, "a reply mark is never cleared by a server that does not report one")
    }

    @Test("The full sync's listing takes the row back in place, with the server's fields and labels")
    func listingTakesTheRowBack() async throws {
        try await G.withWorld(seeds: [G.seed("rc1", labels: ["INBOX", "STARRED", G.userLabelId],
                                             headers: ["Subject": "the server's subject"])]) { w in
            // A folder this account's pass never walks, so only INBOX's listing meets the row.
            let elsewhere = Folder(name: "Elsewhere", path: "ELSEWHERE", role: .custom, accountId: "rcpin-other")
            try await w.pool.write { db in
                var other = Account(emailAddress: "rcpin-other@example.com", displayName: "Other", provider: .gmail)
                other.id = "rcpin-other"
                try other.insert(db)
                try elsewhere.insert(db)
            }
            let row = try w.insertRow("rc1", in: w.inbox, isRead: false, isFlagged: false)
            try Self.leave(row.id, in: elsewhere.id, path: elsewhere.path, pool: w.pool)

            try await w.foregroundPassWithFullSyncDue()

            let held = try w.rows("rc1").filter { $0.id == row.id }
            #expect(held.count == 1)
            guard let back = held.first else { return }
            #expect(back.folderId == w.inbox.id && back.folderPath == "INBOX" && back.isInInbox)
            #expect(back.observedUidValidity == nil, "a row taken across folders keeps no address epoch")
            #expect(back.subject == "the server's subject")
            #expect(back.isRead && back.isFlagged, "the server's flags")
            #expect(back.rfc822MessageId == G.normalized("rc1"))
            #expect(try w.userLabels(ofHeader: back.id).contains(G.userLabelId), "the server's labels")
            try Self.expectKept(row.id, pool: w.pool)
        }
    }

    @Test("The change apply takes the row back in place, with the record's fields and address epoch")
    func changeApplyTakesTheRowBack() async throws {
        try await C.withWorld { w in
            try w.insertRow("rc2", in: w.inboxId, path: "INBOX")
            let rowId = "\(w.accountId):INBOX:rc2"
            try Self.leave(rowId, in: w.archiveId, path: "Archive", pool: w.pool)
            let inboxId = w.inboxId
            await w.script([{ _, request in
                C.tracked(request, records: [inboxId: [ChangeRecord(header: C.info("rc2", isRead: true, isFlagged: true))]])
            }])

            try await w.pass()

            let back = try #require(try w.row("rc2", in: w.inboxId), "the row is back in INBOX")
            #expect(back.id == rowId && back.folderPath == "INBOX" && back.isInInbox)
            #expect(back.observedUidValidity == nil, "the record's address epoch (none on this read)")
            #expect(back.subject == "apply rc2")
            #expect(back.isRead && back.isFlagged, "the record's flags")
            #expect(back.rfc822MessageId == C.rfc("rc2"))
            #expect(try w.row("rc2", in: w.archiveId) == nil)
            try Self.expectKept(rowId, pool: w.pool)
        }
    }
}
