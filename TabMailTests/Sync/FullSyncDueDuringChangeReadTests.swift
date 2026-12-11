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
/// re-drive of an armed turnover can drop a tracked folder's bookmark, which
/// clears the account's `lastFullSyncAt`; the pass decides on the full sync after
/// the read, so it lists that folder now instead of leaving it to the next
/// foreground pass (#1305). Whether such a pass starts an other-folder run is
/// pinned by `OtherFolderIMAPTests.aListingOnlyFullSyncStartsNoRun` (#1110: only
/// a pass due by its clock as the turn started does). Isolated: its own serialized
/// suite, database, server and engine.
@Suite("A full sync made due during a pass's change read", .serialized, .processGlobalState)
struct FullSyncDueDuringChangeReadTests {

    static let newUID = 4

    /// What the mid-read hook may touch.
    struct MidRead: Sendable {
        let pool: DatabasePool
        let server: FakeIMAPServer
        let accountId: String
        let inboxId: String
    }

    /// A QRESYNC world whose inbox is tracked (it holds its bookmark) and whose
    /// custom folder has its turnover armed; the full sync ran just now. `during`
    /// runs inside the re-drive's reaction, after the change read.
    static func withMidReadHook(
        _ name: String, during: @escaping @Sendable (MidRead) async throws -> Void,
        _ body: (IMAPChangeEngineTests.World, _ hookRan: @escaping @Sendable () -> (at: Date, commands: Int)?) async throws -> Void
    ) async throws {
        try await IMAPChangeEngineTests.withWorld(
            name, capabilities: IMAPChangeEngineTests.qresync,
            serverUIDs: [1, 2, 3], localUIDs: [1, 2, 3], tracked: true, armedPaths: [IMAPChangeEngineTests.armedPath]
        ) { w in
            let armedId = "\(w.account.id):\(IMAPChangeEngineTests.armedPath)"
            let accountId = w.account.id
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE account SET lastFullSyncAt = ? WHERE id = ?", arguments: [Date(), accountId])
            }
            let ran = Mutex<(at: Date, commands: Int)?>(nil)
            let server = w.server
            let mid = MidRead(pool: w.pool, server: server, accountId: accountId, inboxId: w.folderId)
            AccountManager.uidValidityResetCheckpointHooksForTesting.withLock {
                $0[.afterPurgeBeforeStamp(folderId: armedId)] = {
                    let commands = server.recordedCommands().count
                    try await during(mid)
                    ran.withLock { $0 = (Date(), commands) }
                }
            }
            defer { AccountManager.uidValidityResetCheckpointHooksForTesting.withLock { $0 = [:] } }
            try await body(w) { ran.withLock { $0 } }
        }
    }

    @Test("A re-drive that drops a tracked folder's bookmark during the change read: the same pass runs the full sync and lists the folder")
    func fullSyncMadeDueDuringTheReadRunsInTheSamePass() async throws {
        try await Self.withMidReadHook("eng-due-midpass", during: { m in
            // As the reaction's stamp drops a move destination's bookmark: the
            // inbox loses its own, and the account's full-sync clock is cleared.
            try await m.pool.write { db in try SyncEngine.dropChangeBookmark(folderId: m.inboxId, db: db) }
            // A message that arrives after the read: only a listing of the inbox
            // in this pass can store it before the pass returns.
            m.server.setMessages(m.server.messages(in: IMAPChangeEngineTests.path) + [IMAPChangeReaderTests.message(Self.newUID)],
                                 in: IMAPChangeEngineTests.path)
        }) { w, hookRan in
            let accountId = w.account.id
            let before = try w.folder()
            #expect(before.changeCursor != nil && FolderChangeState(raw: before.changeState).tracking,
                    "setup: the inbox holds its bookmark before the pass")

            try await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: w.provider) {
                _ = try await w.engine.sync(account: w.account)
            }

            let seen = try #require(hookRan(), "the re-drive's reaction never ran")
            let stamped = try await w.pool.read { db in
                try Date.fetchOne(db, sql: "SELECT lastFullSyncAt FROM account WHERE id = ?", arguments: [accountId])
            }
            #expect(stamped.map { $0 >= seen.at } == true,
                    "the pass did not run the full sync its change read made due (lastFullSyncAt: \(String(describing: stamped)))")
            #expect(try w.uids().contains("\(Self.newUID)"),
                    "the pass did not list the inbox: the message delivered after its read is not stored")
            let after = try w.folder()
            #expect(after.changeCursor == nil && !FolderChangeState(raw: after.changeState).tracking,
                    "the folder whose bookmark was dropped stays untracked until a new baseline")
        }
    }

    @Test("An account removed during the change read: the pass returns without a full sync and without an error")
    func accountRemovedDuringTheReadRunsNoFullSync() async throws {
        try await Self.withMidReadHook("eng-removed-midpass", during: { m in
            try await m.pool.write { db in
                _ = try Account.deleteOne(db, key: m.accountId)
            }
        }) { w, hookRan in
            var thrown: (any Error)?
            await TestProviderRegistry.withRegisteredProvider(accountId: w.account.id, provider: w.provider) {
                do { _ = try await w.engine.sync(account: w.account) } catch { thrown = error }
            }
            #expect(thrown == nil, "the pass failed: \(String(describing: thrown))")
            let seen = try #require(hookRan(), "the re-drive's reaction never ran")
            let listings = w.server.recordedCommands().dropFirst(seen.commands).filter {
                let upper = $0.uppercased()
                return upper.contains(" LIST ") || upper.hasPrefix("LIST") || upper.contains("SELECT") || upper.contains("EXAMINE")
            }
            #expect(listings.isEmpty, "the removed account's full sync ran: \(Array(listings))")
            let row = try await w.pool.read { db in try Account.fetchOne(db, key: w.account.id) }
            #expect(row == nil, "setup: the account is gone")
        }
    }
}
