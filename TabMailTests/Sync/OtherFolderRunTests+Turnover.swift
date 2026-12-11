/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

// MARK: - A run's slice that finds an other folder renumbered only arms it

/// A run's slice applies through the change apply, which arms a renumbered
/// folder's turnover reaction. The reaction (a purge, a fresh read and a stamp)
/// never runs inside the slice: the slice hands the account's turn on first, a
/// new-mail read queued behind it reads before any reaction, and the next change
/// pass's re-drive, after its own read, runs it. RED before the apply stopped
/// running the reaction inline: the slice ran it while it held the turn.
extension OtherFolderIMAPTests {

    /// The server renumbers `path`: a new UIDVALIDITY, and the old numbering's
    /// messages replaced by two under new UIDs.
    static func renumber(_ w: World, _ path: String) {
        w.server.setUidValidity(epoch + 1, for: path)
        w.server.setMessages([message(101, in: path), message(102, in: path)], in: path)
    }

    /// Records, per folder, whether the folder's reaction reached its purge
    /// (nil: it never did) and, when `inboxUid` is given, whether the Inbox
    /// message at that UID was stored by then.
    final class ReactionWatch: Sendable {
        private let seen = Mutex<[String: Bool]>([:])
        func reached(_ folderId: String) -> Bool? { seen.withLock { $0[folderId] } }

        func install(_ w: World, inboxUid: Int? = nil) {
            let pool = w.pool
            let inboxId = w.id("INBOX")
            for folderId in w.otherIds {
                AccountManager.uidValidityResetCheckpointHooksForTesting.withLock {
                    $0[.afterPurgeBeforeStamp(folderId: folderId)] = { [self] in
                        var stored = true
                        if let inboxUid {
                            stored = try await pool.read { db in
                                try MessageHeader.filter(Column("folderId") == inboxId && Column("messageId") == "\(inboxUid)")
                                    .fetchCount(db)
                            } == 1
                        }
                        self.seen.withLock { $0[folderId] = stored }
                    }
                }
            }
        }

        static func remove() { AccountManager.uidValidityResetCheckpointHooksForTesting.withLock { $0 = [:] } }
    }

    @Test("A run's slice that finds an other folder renumbered only arms its turnover reaction: the run ends with the folder's rows untouched, and the next change pass's re-drive, after its read, runs the reaction",
          arguments: Server.allCases)
    func aSliceOnlyArmsTheTurnover(server kind: Server) async throws {
        // QRESYNC: the slice's read is refused for the new epoch and the apply arms. Plain: the slice's
        // STATUS shows the new epoch and the untracked folder's refresh arms.
        try await Self.withWorld("turnover-arm-\(kind)", kind) { w in
            try await w.runOnce()
            if kind == .qresync {
                let bookmarked = try w.folder(Self.alpha).changeCursor != nil
                #expect(bookmarked, "precondition: the first run stored Alpha's bookmark")
            }
            Self.renumber(w, Self.alpha)
            let alphaId = w.id(Self.alpha)
            let watch = ReactionWatch()
            watch.install(w)
            defer { ReactionWatch.remove() }

            try await TestProviderRegistry.withRegisteredProvider(accountId: w.accountId, provider: w.provider) {
                try await w.runOnce()
            }
            let armed = try w.folder(Self.alpha)
            let rows = try w.uids(in: Self.alpha)
            #expect(watch.reached(alphaId) == nil, "the run's slice ran the turnover reaction")
            #expect(armed.uidValidityResetPendingAt != nil, "the slice armed the reaction")
            #expect(armed.lastKnownUidValidity == Self.epoch, "the old epoch stays stored until the reaction")
            #expect(rows == Set(Self.held), "the slice purged nothing")

            let account = try w.account()
            await TestProviderRegistry.withRegisteredProvider(accountId: w.accountId, provider: w.provider) {
                _ = try? await w.engine.performChangePass(account: account, provider: w.provider)
            }
            let after = try w.folder(Self.alpha)
            let left = try w.uids(in: Self.alpha)
            #expect(watch.reached(alphaId) == true, "the next change pass's re-drive ran the reaction")
            #expect(after.uidValidityResetPendingAt == nil, "the re-drive completed the reaction")
            #expect(after.lastKnownUidValidity == Self.epoch + 1, "the new epoch is stored")
            #expect(left.isDisjoint(with: Set(Self.held)), "no row of the old numbering survives: \(left)")
        }
    }

    @Test("A new-mail trigger that finds a run's slice holding the turn while that slice finds its folder renumbered: the slice hands the turn on with the reaction only armed, the stage 2 reads the new mail first, and its re-drive then runs the reaction",
          arguments: Server.allCases)
    func aQueuedNewMailReadStartsBeforeTheTurnover(server kind: Server) async throws {
        try await Self.withWorld("turnover-queued-\(kind)", kind) { w in
            try await w.runOnce()
            // The Inbox's bookmark, so the stage 2's change read is what brings
            // the new mail (a pass that must list the Inbox lists it in its full
            // sync, which comes after the re-drive by design: promise 8 bounds
            // only the change read).
            // A plain server's Inbox has no bookmark: its change read is the STATUS check and listing.
            if kind == .qresync {
                try await TestProviderRegistry.withRegisteredProvider(accountId: w.accountId, provider: w.provider) {
                    for _ in 0..<3 where try w.folder("INBOX").changeCursor == nil {
                        _ = try await w.engine.sync(account: try w.account())
                        await w.settle()
                    }
                }
                let inboxBookmarked = try w.folder("INBOX").changeCursor != nil
                #expect(inboxBookmarked, "setup: the Inbox has its bookmark")
            }
            let engine = w.engine
            let accountId = w.accountId
            let inboxId = w.id("INBOX")
            let newUid = w.nextUid(in: "INBOX")
            let first = OtherFolderShared<String?>(nil)
            let watch = ReactionWatch()
            watch.install(w, inboxUid: newUid)
            defer { ReactionWatch.remove() }
            // The run's first slice: its first folder is renumbered and that
            // folder's STATUS is held at the server.
            await w.watchSlices { folderIds in
                guard !folderIds.contains(inboxId), first.get == nil, let firstId = folderIds.first else { return }
                let path = w.path(ofId: firstId)
                Self.renumber(w, path)
                first.set(path)
                w.holdStatus(of: path)
            }
            func stop(_ reason: Comment) async {
                Issue.record(reason)
                await w.watchSlices()
                w.releaseStatus(of: first.get)
                await w.settle()
            }

            let account = try w.account()
            var reachedTheEnd = false
            try await TestProviderRegistry.withRegisteredProvider(accountId: accountId, provider: w.provider) {
                await engine.startOtherFolderRun(account: account)
                guard await OneSyncAtATimeTests.eventually({ w.isHoldingStatus(of: first.get) }) else {
                    return await stop("precondition: the run's first slice holds the turn, its read held at the server")
                }
                // The slice's time runs out while its read is held: it applies
                // that folder's read and ends.
                w.offset.add(SyncConfig.catchUpSliceSeconds + 1)
                w.deliver(newUid, to: "INBOX")
                let deadline = Date().addingTimeInterval(SyncConfig.backgroundPerAccountTimeoutSeconds)
                let foundBusy = try await engine.backgroundDeltaSync(account: account, inboxOnly: false, deadline: deadline) == nil
                #expect(foundBusy, "precondition: the trigger found the slice holding the turn")
                let followUp = Task { try await engine.followUpPass(accountId: accountId, mayStart: { true }) }
                guard await OneSyncAtATimeTests.eventually({ await engine.syncPassWaiters[accountId]?.count == 1 }) else {
                    await stop("precondition: the stage 2 waits for the slice's turn")
                    _ = await followUp.result
                    return
                }
                w.releaseStatus(of: first.get)
                let ran = try await followUp.value
                await w.settle()
                #expect(ran != nil, "the stage 2 ran")
                reachedTheEnd = true
            }

            guard reachedTheEnd, let path = first.get else { return }
            let folder = try w.folder(path)
            let stored = try w.holds(newUid, in: "INBOX")
            #expect(stored, "the stage 2 read the new mail")
            #expect(watch.reached(w.id(path)) == true,
                    "the reaction ran only after the stage 2 read the new mail (false: before it; nil: it never ran)")
            #expect(folder.uidValidityResetPendingAt == nil, "the stage 2's re-drive completed the reaction")
            #expect(folder.lastKnownUidValidity == Self.epoch + 1, "the new epoch is stored")
        }
    }
}
