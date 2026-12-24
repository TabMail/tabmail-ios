/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The v79 migration's seed. The column served the clean-up of drafts by number, which is gone
/// (#1685); the shipped migration stays, so its seed keeps its test. The model has no property for the
/// column any more: it is read as stored.
@Suite("v79 seed of draft.lastTouchedSeq")
struct DraftLastTouchedSeqMigrationTests {

    private func draft(id: String, updatedAt: Double) -> Draft {
        Draft(
            id: id, accountId: "acc1", toJSON: "[]", ccJSON: "[]", bccJSON: "[]",
            subject: "subject", body: "authored body for \(id)", replyToId: nil,
            isForward: false, editHistoryJSON: nil, createdAt: updatedAt,
            updatedAt: updatedAt, serverDraftId: nil, serverPushStatus: nil,
            rfc822MessageId: nil, attachmentsDirName: nil)
    }

    @Test("The v79 seed ranks pre-existing drafts distinctly by updatedAt then id")
    func seedRanksLegacyRowsDistinctly() throws {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db)
        let now = Date().timeIntervalSince1970

        // Written straight to the table, so every row still carries the column
        // default of 0 — exactly the pre-upgrade state the v79 seed repairs.
        try db.write { connection in
            try draft(id: "new:c", updatedAt: now).insert(connection)
            try draft(id: "new:a", updatedAt: now - 600).insert(connection)
            // Same wall clock as "new:a" — the tie the seed must break by id.
            try draft(id: "new:b", updatedAt: now - 600).insert(connection)
        }
        let beforeSeed = try db.read { connection in
            try Int.fetchAll(connection, sql: "SELECT lastTouchedSeq FROM draft")
        }
        #expect(beforeSeed.allSatisfy { $0 == 0 })

        try db.write { try AppDatabase.seedDraftLastTouchedSeq($0) }

        let ranks = try db.read { connection in
            try Row.fetchAll(connection, sql: "SELECT id, lastTouchedSeq FROM draft").reduce(into: [String: Int]()) {
                $0[$1["id"]] = $1["lastTouchedSeq"]
            }
        }
        #expect(ranks.count == 3)
        #expect(Set(ranks.values).count == 3)          // distinct, no ties
        #expect(ranks["new:a"] == 1)                   // oldest updatedAt, lowest id
        #expect(ranks["new:b"] == 2)                   // same updatedAt, higher id
        #expect(ranks["new:c"] == 3)                   // newest updatedAt
    }
}
