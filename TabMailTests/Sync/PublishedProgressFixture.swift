/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// What the screens show for an account: the progress the backfill worker
/// publishes for it now, with every stored message's body settled first, so only
/// the folders' state decides whether it reads complete. The entry is published new
/// and cleared again, unless `keepingEntry`: then the one published before is updated
/// and stays, as between the worker's cycles, and the caller clears it at its end.
enum PublishedProgressFixture {
    static func read(_ engine: SyncEngine, accountId: String, pool: DatabasePool, keepingEntry: Bool = false) async throws -> BackfillProgress {
        let account = try #require(try await pool.read { db in try Account.fetchOne(db, key: accountId) })
        try await pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET bodyEmptyConfirmed = 1 WHERE accountId = ?", arguments: [accountId])
        }
        if !keepingEntry { await AccountManager.shared.clearBackfillProgress(accountId: accountId) }
        await engine.updateBackfillProgressForAccount(account)
        let progress = await AccountManager.shared._backfillBacking[accountId]
        if !keepingEntry { await AccountManager.shared.clearBackfillProgress(accountId: accountId) }
        return try #require(progress, "the account publishes its progress")
    }
}
