/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// The read behind both body queues' refills (`ActiveBodyQueue.admissionItems` for the inbox,
/// `BackfillBodyQueue.admissionItems` for every other folder): the newest
/// `SyncConfig.bodyFetchRepopulateLimit` headers of EACH account that still wait for a body (#1455). One
/// window over all accounts let an account whose emails cannot be downloaded (no password, a refused sign-in,
/// a server that is down) fill it, and the older mail of every other account waited.
///
/// QUERY COST (keep this note; QueryCostNoteFenceTests checks it): every query, index, table or column added
/// here, and every query that reads them, must be as cheap as the data allows. It must not add a new table or
/// index scan unless no index or plainer query can avoid it; then state why at the query. Prove a query or
/// index change on a mail-sized database with the DBProof harness
/// (TabMailTests/Helpers/DBProofHarness.swift).
enum BodyQueueAdmission {

    /// Holds only the headers that wait for a body, per account and scope in date order. Built by the
    /// background maintenance pass (`SyncEngine.deferredIndexes`), which drops the two indexes it replaces in
    /// the same write: only the two refills read those.
    static let index = SyncEngine.DeferredIndex(
        name: "messageHeader_bodyWaiting",
        sql: """
            CREATE INDEX IF NOT EXISTS messageHeader_bodyWaiting
            ON messageHeader(accountId, isInInbox, date)
            WHERE headerComplete = 1 AND bodyComplete = 0 AND bodyEmptyConfirmed = 0 AND bodyMetadataOversized = 0
            """,
        replaces: ["messageHeader_bodyRepopulateV2", "messageHeader_bodyRepopulate"])

    /// One account's window. The index is named for a database that also holds one of the earlier indexes:
    /// going back to an older version builds that one again, and SQLite then walked it, statistics or not, and
    /// read 60 to 1,300 times the pages when only one account had emails waiting. Without the earlier ones it
    /// chooses this index by itself. The four literals match the index's WHERE; SQLite does not match it
    /// against parameters.
    static let accountWindowSQL = """
        SELECT id, accountId, folderPath, messageId, isInInbox, date
        FROM messageHeader INDEXED BY messageHeader_bodyWaiting
        WHERE headerComplete = 1 AND bodyComplete = 0 AND bodyEmptyConfirmed = 0 AND bodyMetadataOversized = 0
          AND accountId = ? AND isInInbox = ?
        ORDER BY date DESC
        LIMIT \(SyncConfig.bodyFetchRepopulateLimit)
        """

    /// Every account's window, newest first over all of them. Until the index is built, `beforeIndexSQL`: the
    /// one window over all accounts, through an index that goes only in the write that builds the new one.
    /// The check and the reads share the caller's transaction, so the named index is there when it is read.
    static func rows(_ db: Database, isInInbox: Bool, beforeIndexSQL: String) throws -> [Row] {
        guard try SyncEngine.missingDeferredIndexNames(db, among: [index]).isEmpty else {
            return try Row.fetchAll(db, sql: beforeIndexSQL)
        }
        var waiting: [(date: String, row: Row)] = []
        for accountId in try String.fetchAll(db, sql: "SELECT id FROM account") {
            for row in try Row.fetchAll(db, sql: accountWindowSQL, arguments: [accountId, isInInbox]) {
                waiting.append((String.fromDatabaseValue(row["date"]) ?? "", row))
            }
        }
        return waiting.sorted { $0.date > $1.date }.map(\.row)
    }
}
