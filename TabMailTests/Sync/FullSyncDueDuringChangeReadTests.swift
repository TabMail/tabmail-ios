/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Sync timing promise 4 (a pass runs whatever is due): a full sync that the
/// pass's own change read makes due runs in that same pass. The change read's
/// re-drive of an armed turnover can drop a folder's bookmark, which clears the
/// account's `lastFullSyncAt`; the pass decides on the full sync after the
/// read, so it lists that folder now instead of leaving it to the next
/// foreground pass (#1305). Isolated: its own serialized suite, its own
/// database, server and engine.
@Suite("A full sync made due during a pass's change read", .serialized, .processGlobalState)
struct FullSyncDueDuringChangeReadTests {

    @Test("A turnover re-drive that makes the full sync due during the change read: the same pass runs it and lists the folder")
    func fullSyncMadeDueDuringTheReadRunsInTheSamePass() async throws {
        try await IMAPChangeEngineTests.withWorld(
            "eng-due-midpass", capabilities: IMAPChangeEngineTests.condstoreOnly,
            serverUIDs: [1, 2, 3], localUIDs: [1, 2, 3], armedPaths: [IMAPChangeEngineTests.armedPath]
        ) { w in
            let armedId = "\(w.account.id):\(IMAPChangeEngineTests.armedPath)"
            let inboxId = w.folderId
            let accountId = w.account.id
            let pool = w.pool
            let server = w.server
            // The full sync ran just now: by the clock nothing is due at the turn start.
            try await pool.write { db in
                try db.execute(sql: "UPDATE account SET lastFullSyncAt = ? WHERE id = ?", arguments: [Date(), accountId])
            }
            // Inside the re-drive's reaction, the inbox's bookmark is dropped as
            // the reaction's stamp drops a move destination's, clearing the
            // account's full-sync clock. nil until the reaction runs.
            let madeDue = Mutex<(at: Date, commands: Int)?>(nil)
            AccountManager.uidValidityResetCheckpointHooksForTesting.withLock {
                $0[.afterPurgeBeforeStamp(folderId: armedId)] = {
                    try await pool.write { db in
                        try SyncEngine.dropChangeBookmark(folderId: inboxId, onlyIfHeld: false, db: db)
                    }
                    let commands = server.recordedCommands().count
                    madeDue.withLock { $0 = (Date(), commands) }
                }
            }
            defer { AccountManager.uidValidityResetCheckpointHooksForTesting.withLock { $0 = [:] } }

            await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: w.provider) {
                _ = try? await w.engine.sync(account: w.account)
            }

            let seen = try #require(madeDue.withLock { $0 }, "the re-drive's reaction never ran")
            let stamped = try await pool.read { db in
                try Date.fetchOne(db, sql: "SELECT lastFullSyncAt FROM account WHERE id = ?", arguments: [accountId])
            }
            #expect(stamped.map { $0 >= seen.at } == true,
                    "the pass did not run the full sync its change read made due (lastFullSyncAt: \(String(describing: stamped)))")
            let listed = w.commandsNamingFolder(since: seen.commands)
            #expect(!listed.isEmpty, "the pass did not list the folder whose bookmark the re-drive dropped")
        }
    }
}
