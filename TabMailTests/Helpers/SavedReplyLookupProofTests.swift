/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// The simulator proof for the lookup of a reply saved before its email moved (`ComposeDraftKey`, #1569), through
/// the `DBProof` harness, on the large proof database with kept drafts added: the statement with its key range (new)
/// against the same lookup without it (old), for a draft that is found and for none. Both sides read one tap's worth.
/// Writes `<TABMAIL_DB_PROOF_DIR>/ios-draft-key-follows/report.txt`. Runs only when the test runner sets
/// `TABMAIL_DB_PROOF_DIR`.
@Suite("Saved reply lookup: with and without its key range on the proof database", .enabled(if: DBProof.outputDirectory != nil))
struct SavedReplyLookupProofTests {
    static let unit = "ios-draft-key-follows"
    static let accounts = 5
    /// Kept drafts per account and kind: far more than anyone keeps.
    static let draftsPerKind = 500

    static func statement(range: Bool, parent: String) -> String {
        let keys = range ? "id >= 'reply:proof-0:' AND id < 'reply:proof-0;' AND " : ""
        return "SELECT * FROM draft WHERE \(keys)replyToId = '\(parent)' ORDER BY updatedAt DESC LIMIT 1"
    }

    @Test("Time, pages read and rows visited, for a found draft and for none")
    func proof() throws {
        guard let output = DBProof.outputDirectory else { return }
        let root = output.appendingPathComponent(Self.unit, isDirectory: true)
        let largeDirectory = root.appendingPathComponent("db-large", isDirectory: true)
        try FileManager.default.createDirectory(at: largeDirectory, withIntermediateDirectories: true)
        let large = try DBProof.prepareBase(in: largeDirectory, shape: .large)
        let draftsDirectory = root.appendingPathComponent("db-drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: draftsDirectory, withIntermediateDirectories: true)
        let base = draftsDirectory.appendingPathComponent("proof-base.sqlite")
        try? FileManager.default.removeItem(at: base)
        try FileManager.default.copyItem(at: large, to: base)

        let queue = try DatabaseQueue(path: base.path)
        let body = String(repeating: "A line of a kept draft. ", count: 100)
        let now = Date().timeIntervalSince1970
        try queue.write { db in
            try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
            let account = try #require(try String.fetchOne(db, sql: "SELECT id FROM account LIMIT 1"))
            for index in 0..<Self.accounts {
                for kind in ["reply", "forward"] {
                    for number in 0..<Self.draftsPerKind {
                        let draft = Draft(
                            id: "\(kind):proof-\(index):old-\(number)", accountId: account, toJSON: "[]", ccJSON: "[]",
                            bccJSON: "[]", subject: "Re: Hello", body: body, replyToId: "proof-\(index):Archive:new-\(number)",
                            isForward: kind == "forward", editHistoryJSON: nil, createdAt: now, updatedAt: now)
                        try draft.insert(db)
                    }
                }
            }
        }
        let found = "proof-0:Archive:new-\(Self.draftsPerKind / 2)", none = "proof-0:Archive:unanswered"
        let plan = try queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + Self.statement(range: true, parent: found))
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("SEARCH draft USING INDEX sqlite_autoindex_draft_1") }, "\(plan)")
        #expect(!plan.contains { $0.contains("SCAN") }, "\(plan)")
        try queue.close()

        func mode(_ name: String, parent: String, empty: Bool) -> DBProof.Mode {
            DBProof.Mode(
                name: name, kind: .read,
                old: DBProof.Variant(sql: [Self.statement(range: false, parent: parent)]),
                new: DBProof.Variant(sql: [Self.statement(range: true, parent: parent)]), emptyResult: empty)
        }
        _ = try DBProof.compare(
            unit: Self.unit,
            modes: [mode("a draft saved before the move", parent: found, empty: false),
                    mode("no saved draft", parent: none, empty: true)],
            base: base, in: output)
    }
}
