/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// A move that retires without a provider result (an app update mid-move, the
/// retry limit) on an IMAP folder with no change bookmark, as a device that never
/// tracked the folder has it. The property every test here pins: after ONE listing
/// of each folder, with no catch-up run, the email is held once, in the folder the
/// server holds it in, and a gesture on it reaches that message. A move whose
/// source folder was renumbered (UIDVALIDITY) is never put back, because the
/// old row would then name a different message.
@Suite("IMAP move retired without a provider result", .serialized, .processGlobalState)
struct IMAPRetiredMovePutBackTests {
    typealias W = IMAPMoveIntoTrackedFolderTests

    static let caps = FakeIMAPServer.defaultCapabilities + W.qresync

    /// One listing of every folder and nothing else: the full sync made due, a
    /// sync, no catch-up. It runs after the completed move's protection has lapsed.
    @MainActor
    static func listEveryFolderOnce(_ w: W.World) async throws {
        let accountId = w.accountId
        try await w.pool.write { db in
            try db.execute(sql: "UPDATE account SET lastFullSyncAt = NULL WHERE id = ?", arguments: [accountId])
        }
        await AccountManager.shared.clearRecentlyCompletedForTesting()
        _ = try await w.engine.sync(account: try w.account())
    }

    /// A read gesture on the held row reaches the message the server holds there,
    /// and no other.
    @MainActor
    static func expectActionable(_ w: W.World, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let held = try w.heldTarget()
        guard held.count == 1, let row = held.first else {
            Issue.record("\(label): held \(held.count) times", sourceLocation: sourceLocation)
            return
        }
        await AccountManager.shared.markRead([row])
        try await w.drain()
        let uid = try #require(Int(row.messageId), sourceLocation: sourceLocation)
        #expect(w.server.flags(in: row.folderPath, uid: uid).contains("\\Seen"),
                "\(label): the read reached \(row.folderPath)/\(uid)", sourceLocation: sourceLocation)
        #expect(w.server.wrongMessageViolations().isEmpty, sourceLocation: sourceLocation)
    }

    /// The move admitted with nothing draining, as a gesture right before an update.
    @MainActor
    static func admitMoveWithoutDraining(_ w: W.World) async throws {
        await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
        await AccountManager.shared.move([try w.seeded()], to: "Archive")
        let ops = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
        #expect(ops == 1, "setup: the move is queued")
    }

    @MainActor
    static func crossReleaseBoundary(_ w: W.World) async throws {
        #expect(try AppDatabase.retirePreviousReleaseActionQueue(
            on: w.pool, currentRelease: ReleaseBoundaryRecheckTests.nextRelease()))
        await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
    }

    // MARK: - Release boundary

    @Test("Release boundary: a move cut off mid-flight that the server never ran is back in its folder and actionable after one listing")
    @MainActor
    func boundaryInFlightMoveTheServerNeverRan() async throws {
        try await W.withWorld("putback-boundary-inflight", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try await Self.admitMoveWithoutDraining(w)
            let accountId = w.accountId
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE pendingOperation SET status = ?, everAttempted = 1 WHERE accountId = ?",
                               arguments: [PendingStatus.inFlight.rawValue, accountId])
            }
            try await Self.crossReleaseBoundary(w)
            try Self.expectPutBackByTheBoundary(w)
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("boundary in flight")
            try await Self.expectActionable(w, "boundary in flight")
        }
    }

    @Test("Release boundary: a queued move never sent is back in its folder and actionable after one listing")
    @MainActor
    func boundaryQueuedMove() async throws {
        try await W.withWorld("putback-boundary-queued", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try await Self.admitMoveWithoutDraining(w)
            try await Self.crossReleaseBoundary(w)
            try Self.expectPutBackByTheBoundary(w)
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("boundary queued")
            try await Self.expectActionable(w, "boundary queued")
        }
    }

    /// The release boundary runs inside the database open, so a put-back there never depends on the filter config: a
    /// move back into INBOX whose email has an AI-cache entry opens the database even when the config cannot load. The
    /// row is back in INBOX with no refill in the open (the AI queue computes its results again), and the cache entry
    /// stays. Every other put-back keeps its refill: the gesture's move back (`gestureMoveBackRefillsInboxAI`), the
    /// retry limit (`retryLimitIsPutBack`) and a refused move (`refusedMoveIsPutBack`).
    @Test("Release boundary: a move back into INBOX with an AI-cache entry opens the database when the filter config cannot load")
    @MainActor
    func boundaryPutBackNeedsNoFilterConfig() async throws {
        try await W.withWorld("putback-boundary-no-config", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            let accountId = w.accountId
            let seeded = try w.seeded()
            let cacheKey = try #require(MessageAICache.cacheKey(
                accountId: accountId, folderPath: "INBOX", rfc822MessageId: seeded.rfc822MessageId))
            try await w.pool.write { db in
                var cache = MessageAICache(key: cacheKey, rfc822MessageId: seeded.rfc822MessageId ?? "")
                cache.summaryBlurb = "cached summary"
                try cache.insert(db)
            }
            try await Self.admitMoveWithoutDraining(w)
            let pool = w.pool
            let release = ReleaseBoundaryRecheckTests.nextRelease()
            let (refillThrew, crossed) = try StoredPatternsLoad.$failure.withValue(.invalidConfig("test: the config cannot load")) {
                // Non-vacuity: in this task, on this write path, the cache refill itself throws.
                let refillThrew = try pool.write { db -> Bool in
                    var header = try #require(try MessageHeader.fetchOne(db, key: seeded.id))
                    do {
                        try MessageAICache.restoreIfCached(into: &header, accountId: accountId, folderPath: "INBOX", db: db)
                        return false
                    } catch {
                        return true
                    }
                }
                return (refillThrew, try AppDatabase.retirePreviousReleaseActionQueue(on: pool, currentRelease: release))
            }
            #expect(refillThrew, "setup: under the failing config the AI-cache refill throws")
            #expect(crossed, "the boundary ran")
            await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: w.provider)
            try Self.expectPutBackByTheBoundary(w)
            let back = try w.seeded()
            #expect(back.isInInbox, "the row is an Inbox row again")
            #expect(back.summaryBlurb == nil, "no AI-cache refill in the open")
            let cached = try await w.pool.read { db in try MessageAICache.fetchOne(db, key: cacheKey) }
            #expect(cached?.summaryBlurb == "cached summary", "the cache entry stays")
        }
    }

    @Test("Release boundary: a move the server DID run before the update (its answer lost) is held once, in the destination, after one listing")
    @MainActor
    func boundaryInFlightMoveTheServerRan() async throws {
        try await W.withWorld("putback-boundary-server-moved", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try await Self.admitMoveWithoutDraining(w)
            let accountId = w.accountId
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE pendingOperation SET status = ?, everAttempted = 1 WHERE accountId = ?",
                               arguments: [PendingStatus.inFlight.rawValue, accountId])
            }
            w.server.setMessages([], in: "INBOX")
            w.server.setMessages([W.filler(50), W.message(uid: 51, id: W.target)], in: "Archive")
            try await Self.crossReleaseBoundary(w)
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("boundary, server moved")
            try await Self.expectActionable(w, "boundary, server moved")
        }
    }

    @Test("Release boundary: a move whose source folder was renumbered after it was queued is not put back")
    @MainActor
    func boundaryRenumberedSourceIsNotPutBack() async throws {
        try await W.withWorld("putback-boundary-renumbered", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try await Self.admitMoveWithoutDraining(w)
            let inboxId = "\(w.accountId):INBOX"
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = ? WHERE id = ?",
                               arguments: [W.epoch + 7, inboxId])
            }
            try await Self.crossReleaseBoundary(w)
            let held = try w.heldTarget()
            #expect(!held.contains { $0.folderPath == "INBOX" },
                    "no row goes back to a folder renumbered since the move: \(held.map { "\($0.folderPath)/\($0.messageId)" })")
        }
    }

    // MARK: - In-drain exits

    @Test("The retry limit: a move the server refused every time is back in its folder at once and actionable after one listing")
    @MainActor
    func retryLimitIsPutBack() async throws {
        var caps = Self.caps
        caps.removeAll { $0 == "MOVE" }
        try await W.withWorld("putback-retry-limit", capabilities: caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            for _ in 0..<SyncConfig.pendingOperationServerRefusalRetryLimit {
                server.failNextCommand(containing: "UID COPY", message: "Server busy")
            }
        } _: { w in
            let accountId = w.accountId
            let seeded = try w.seeded()
            let cacheKey = try #require(MessageAICache.cacheKey(
                accountId: accountId, folderPath: "INBOX", rfc822MessageId: seeded.rfc822MessageId))
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET unreadCount = 1 WHERE id = ?", arguments: ["\(accountId):INBOX"])
                // Archive's true count (unread uid 50), so the move's own recount, whenever it runs, gives the same 2.
                try db.execute(sql: "UPDATE folder SET unreadCount = 1 WHERE id = ?", arguments: ["\(accountId):Archive"])
                var cache = MessageAICache(key: cacheKey, rfc822MessageId: seeded.rfc822MessageId ?? "")
                cache.summaryBlurb = "cached summary"
                try cache.insert(db)
            }
            let tap = MoveRefusalTap(watching: [seeded.id])
            defer { tap.stop() }
            RefusedMailChangeStore.shared.removeAllForTesting()
            // The store is the app's own: leave no warning for the live test host's inbox.
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            // The gesture holds the move while the queue is stopped, so the
            // optimistic state can be read before the retirement.
            await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
            await AccountManager.shared.move([seeded], to: "Archive")
            let moved = try w.seeded()
            #expect(moved.folderPath == "Archive" && !moved.isInInbox && moved.summaryBlurb == nil,
                    "setup: the optimistic move left INBOX, with no Inbox AI fields")
            let movedInboxUnread = try w.folder("INBOX").unreadCount
            let movedArchiveUnread = try w.folder("Archive").unreadCount
            #expect(movedInboxUnread == 0, "setup: the optimistic move took the unread count out of INBOX")
            #expect(movedArchiveUnread == 2, "setup: the optimistic move carried the unread count to Archive")
            await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: w.provider)
            try await w.drain()
            #expect(w.server.uids(in: "INBOX", rfc822MessageId: W.target) == [88], "setup: the move never ran")
            let back = try w.heldTarget()
            #expect(back.count == 1 && back.first?.folderPath == "INBOX" && back.first?.observedUidValidity == W.epoch,
                    "back in INBOX under its numbering: \(back.map { "\($0.folderPath)/\($0.messageId)/\(String(describing: $0.observedUidValidity))" })")
            #expect(back.first?.isInInbox == true, "the row is an Inbox row again")
            #expect(back.first?.summaryBlurb == "cached summary", "its Inbox AI fields are back")
            #expect(tap.snapshot == [seeded.id], "the list releases the row its gesture hid")
            #expect(RefusedMailChangeStore.shared.accounts == [RefusedMailChanges(id: accountId, changes: [
                RefusedMailChange(action: "move", subject: "tracked move 88", emailCount: 1)])],
                    "the inbox warns that the move was refused, naming the email put back (ios#946)")
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("retry limit")
            try await Self.expectActionable(w, "retry limit")
        }
    }

    /// The single not-found arm. An IMAP move never answers `messageNotFound`
    /// (a MOVE the server answers "no such message" settles through the
    /// source-liveness check), so a provider that does answer it stands in, as
    /// `IMAPMoveIntoTrackedFolderTests.notFoundAnswerRetirement` does.
    @Test("Not found: a move whose email another client moved first releases the row it hid, and ends held once where the server holds it, actionable, after one listing")
    @MainActor
    func notFoundConverges() async throws {
        try await W.withWorld("putback-not-found", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            // Another client moved it to Archive first.
            server.setMessages([], in: "INBOX")
            server.setMessages([W.filler(50), W.message(uid: 51, id: W.target)], in: "Archive")
        } _: { w in
            let answering = MockEmailProvider(staleWindowMode: .uid)
            for path in ["INBOX", "Archive"] { await answering.setMockedUidValidity(UInt32(W.epoch), folderPath: path) }
            await answering.setMoveThrows(ProviderError.messageNotFound)
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: answering)
            let seeded = try w.seeded()
            let tap = MoveRefusalTap(watching: [seeded.id])
            defer { tap.stop() }
            await AccountManager.shared.move([seeded], to: "Archive")
            try await w.drain()
            let leftOps = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(leftOps == 0, "setup: the not-found answer retired the move")
            #expect(tap.snapshot == [seeded.id], "the list releases the row its gesture hid")
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("not found")
            try await Self.expectActionable(w, "not found")
        }
    }

    @Test("A move the server refuses outright (NOPERM) is back in its folder at once and actionable after one listing")
    @MainActor
    func refusedMoveIsPutBack() async throws {
        try await W.withWorld("putback-refused", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            server.failNextCommand(containing: "UID MOVE", message: "[NOPERM] Permission denied")
        } _: { w in
            let seeded = try w.seeded()
            try await Self.seedInboxAICache(w, seeded)
            let tap = MoveRefusalTap(watching: [seeded.id])
            defer { tap.stop() }
            RefusedMailChangeStore.shared.removeAllForTesting()
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            await AccountManager.shared.move([seeded], to: "Archive")
            try await w.drain()
            #expect(w.server.uids(in: "INBOX", rfc822MessageId: W.target) == [88], "setup: the server refused the move")
            #expect(try w.seeded().summaryBlurb == "cached summary", "its Inbox AI fields are back")
            let back = try w.heldTarget()
            #expect(back.count == 1 && back.first?.folderPath == "INBOX" && back.first?.observedUidValidity == W.epoch,
                    "back in INBOX under its numbering: \(back.map { "\($0.folderPath)/\($0.messageId)/\(String(describing: $0.observedUidValidity))" })")
            #expect(tap.snapshot == [seeded.id], "the list releases the row its gesture hid")
            #expect(RefusedMailChangeStore.shared.accounts == [RefusedMailChanges(id: w.accountId, changes: [
                RefusedMailChange(action: "move", subject: "tracked move 88", emailCount: 1)])],
                    "the inbox warns once that the move was refused, naming the email put back (ios#2089)")
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("refused")
            try await Self.expectActionable(w, "refused")
        }
    }

    /// The other way a move ends with nothing moved: a mailbox it names is gone. That is no
    /// refusal, so it is not said (ios#2089).
    @Test("A move that ends because its folder or its destination no longer exists warns nothing",
          arguments: ["INBOX", "Archive"])
    @MainActor
    func goneMailboxWarnsNothing(_ gone: String) async throws {
        var caps = Self.caps
        caps.removeAll { $0 == "MOVE" }
        try await W.withWorld("putback-gone-\(gone)", capabilities: caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            server.markMailboxDeleted(gone, includeNonexistentCode: true)
        } _: { w in
            RefusedMailChangeStore.shared.removeAllForTesting()
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            let seeded = try w.seeded()
            await AccountManager.shared.move([seeded], to: "Archive")
            try await w.drain()
            let leftOps = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(leftOps == 0, "setup: the missing mailbox ended the move")
            #expect(try w.seeded().folderPath == "INBOX", "setup: nothing was moved")
            #expect(RefusedMailChangeStore.shared.accounts.isEmpty)
        }
    }

    @Test("A read made while a refused move was pending reaches the email back in its folder (#939)")
    @MainActor
    func readDuringRefusedMoveReachesTheSource() async throws {
        try await W.withWorld("putback-held-read", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            server.failNextCommand(containing: "UID MOVE", message: "[NOPERM] Permission denied")
        } _: { w in
            let seeded = try w.seeded()
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.move([seeded], to: "Archive")
            await AccountManager.shared.markRead([try w.seeded()])
            #expect(try w.seeded().isRead, "setup: the read is shown while the move is pending")
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
            try await w.drain()
            await AccountManager.shared.awaitWriteQueueDrain()
            try await w.drain()
            #expect(w.server.uids(in: "INBOX", rfc822MessageId: W.target) == [88], "setup: the server refused the move")
            #expect(w.server.flags(in: "INBOX", uid: 88).contains("\\Seen"), "the held read was lost")
            #expect(!w.server.flags(in: "Archive", uid: 50).contains("\\Seen"), "the read reached another email")
            #expect(w.server.wrongMessageViolations().isEmpty)
        }
    }

    /// The no-result exits a provider answer can take (#939). Each must release the read held on
    /// the move's email: sent where the email is now, or dropped, never left behind.
    enum HeldReadExit: String, CaseIterable, Sendable {
        case notFound, uidValidityChanged, identityRefused
    }

    @Test("A move that leaves the queue with no result releases the read held on its email (#939)",
          arguments: HeldReadExit.allCases)
    @MainActor
    func heldReadIsReleasedAtEveryNoResultExit(_ exit: HeldReadExit) async throws {
        try await W.withWorld("putback-held-\(exit.rawValue)", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            let answering = MockEmailProvider(staleWindowMode: .uid)
            for path in ["INBOX", "Archive"] { await answering.setMockedUidValidity(UInt32(W.epoch), folderPath: path) }
            switch exit {
            case .notFound:
                await answering.setMoveThrows(ProviderError.messageNotFound)
            case .uidValidityChanged:
                await answering.setMoveThrows(ProviderError.uidValidityChanged(
                    folderPath: "INBOX", stored: UInt32(W.epoch), live: UInt32(W.epoch + 1)))
            case .identityRefused:
                await answering.setMoveThrows(ProviderError.actionIdentityResolutionFailed("88"))
            }
            RefusedMailChangeStore.shared.removeAllForTesting()
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            let seeded = try w.seeded()
            await AccountManager.shared.move([seeded], to: "Archive")
            await AccountManager.shared.markRead([try w.seeded()])
            #expect(await AccountManager.shared.heldFlagChangesForTesting()[seeded.id]?.read == true, "setup: the read is held")
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: answering)
            try await w.drain()
            await AccountManager.shared.awaitWriteQueueDrain()
            let leftMoves = try await w.pool.read { db in try PendingOperation.filter(Column("type") == "move").fetchCount(db) }
            #expect(leftMoves == 0, "setup: the move left the queue")
            #expect(RefusedMailChangeStore.shared.accounts.isEmpty, "the server refused nothing, so nothing is said")
            #expect(await AccountManager.shared.heldFlagChangesForTesting()[seeded.id] == nil, "the held read outlived its move")
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
        }
    }

    /// An Undo made while the archive was on the wire, when that archive then
    /// moves nothing (#521): the email is back in INBOX, where the Undo wanted
    /// it, so no notice says otherwise.
    @Test("An Undo behind a move that is dropped ends with the email in its folder and no failure notice (#521)",
          arguments: HeldReadExit.allCases)
    @MainActor
    func undoBehindADroppedMoveEndsInTheSource(_ exit: HeldReadExit) async throws {
        try await W.withWorld("putback-undo-\(exit.rawValue)", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            defer { UndoService.shared.dismissUndoFailure() }
            UndoService.shared.dismissUndoFailure()
            let answering = MockEmailProvider(staleWindowMode: .uid)
            for path in ["INBOX", "Archive"] { await answering.setMockedUidValidity(UInt32(W.epoch), folderPath: path) }
            switch exit {
            case .notFound:
                await answering.setMoveThrows(ProviderError.messageNotFound)
            case .uidValidityChanged:
                await answering.setMoveThrows(ProviderError.uidValidityChanged(
                    folderPath: "INBOX", stored: UInt32(W.epoch), live: UInt32(W.epoch + 1)))
            case .identityRefused:
                await answering.setMoveThrows(ProviderError.actionIdentityResolutionFailed("88"))
            }
            let seeded = try w.seeded()
            let accountId = w.accountId
            let waited = Mutex(false)
            await answering.setMoveHook {
                _ = await AccountManager.shared.undoMove(
                    accountId: accountId, forwardDestinationPath: "Archive", members: [UndoMember(header: seeded)])
                let count = await AccountManager.shared.deferredMoveSuccessorCountForTesting()
                waited.withLock { $0 = count == 1 }
            }
            await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
            await AccountManager.shared.move([seeded], to: "Archive")
            await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: answering)
            try await w.drain()
            await AccountManager.shared.awaitWriteQueueDrain()
            #expect(waited.withLock { $0 }, "setup: the Undo waited behind the archive")
            #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 0)

            await AccountManager.shared.unregisterProviderForTesting(accountId: accountId)
            await AccountManager.shared.registerProviderForTesting(accountId: accountId, provider: w.provider)
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("undo behind \(exit.rawValue)")
            #expect(try w.heldTarget().map(\.folderPath) == ["INBOX"])
            #expect(UndoService.shared.undoFailureMessage == nil)
        }
    }

    @Test("An Undo behind a move the server refuses ends with the email in its folder and no failure notice (#521)")
    @MainActor
    func undoBehindARefusedMoveEndsInTheSource() async throws {
        try await W.withWorld("putback-undo-refused", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            // The step right before the UID MOVE: the server answers an injected
            // refusal before it looks at a hold, so the MOVE itself cannot be held.
            server.holdNextCommand(containing: "UID STORE 88")
            server.failNextCommand(containing: "UID MOVE", message: "[NOPERM] Permission denied")
        } _: { w in
            defer { UndoService.shared.dismissUndoFailure() }
            UndoService.shared.dismissUndoFailure()
            let seeded = try w.seeded()
            await AccountManager.shared.move([seeded], to: "Archive")
            #expect(await W.eventually { w.server.isHoldingCommand(containing: "UID STORE 88") }, "setup: the archive is on the wire")
            _ = await AccountManager.shared.undoMove(
                accountId: w.accountId, forwardDestinationPath: "Archive", members: [UndoMember(header: seeded)])
            #expect(await AccountManager.shared.deferredMoveSuccessorCountForTesting() == 1, "setup: the Undo waits")
            w.server.releaseHeldCommand(containing: "UID STORE 88")
            try await w.drain()
            await AccountManager.shared.awaitWriteQueueDrain()
            #expect(w.server.uids(in: "INBOX", rfc822MessageId: W.target) == [88], "setup: the server refused the move")
            #expect(try w.heldTarget().map(\.folderPath) == ["INBOX"], "back in INBOX without a listing")
            #expect(UndoService.shared.undoFailureMessage == nil)
        }
    }

    @Test("A read made while a move reached its retry limit reaches the email back in its folder (#939)")
    @MainActor
    func readDuringRetryLimitedMoveReachesTheSource() async throws {
        var caps = Self.caps
        caps.removeAll { $0 == "MOVE" }
        try await W.withWorld("putback-held-retry-limit", capabilities: caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            for _ in 0..<SyncConfig.pendingOperationServerRefusalRetryLimit {
                server.failNextCommand(containing: "UID COPY", message: "Server busy")
            }
        } _: { w in
            let seeded = try w.seeded()
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.move([seeded], to: "Archive")
            await AccountManager.shared.markRead([try w.seeded()])
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
            try await w.drain()
            await AccountManager.shared.awaitWriteQueueDrain()
            try await w.drain()
            #expect(w.server.uids(in: "INBOX", rfc822MessageId: W.target) == [88], "setup: the move never ran")
            #expect(w.server.flags(in: "INBOX", uid: 88).contains("\\Seen"), "the held read was lost")
            #expect(await AccountManager.shared.heldFlagChangesForTesting()[seeded.id] == nil)
            #expect(w.server.wrongMessageViolations().isEmpty)
        }
    }

    /// The Inbox AI-cache entry of `seeded`'s email, holding a summary.
    static func seedInboxAICache(_ w: W.World, _ seeded: MessageHeader) async throws {
        let cacheKey = try #require(MessageAICache.cacheKey(
            accountId: w.accountId, folderPath: "INBOX", rfc822MessageId: seeded.rfc822MessageId))
        try await w.pool.write { db in
            var cache = MessageAICache(key: cacheKey, rfc822MessageId: seeded.rfc822MessageId ?? "")
            cache.summaryBlurb = "cached summary"
            try cache.insert(db)
        }
    }

    @Test("Moving an email back to INBOX while its move out was never sent cancels that move and refills its Inbox AI fields from the cache")
    @MainActor
    func gestureMoveBackRefillsInboxAI() async throws {
        try await W.withWorld("putback-gesture-back", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try await Self.seedInboxAICache(w, try w.seeded())
            try await Self.admitMoveWithoutDraining(w)
            let moved = try w.seeded()
            #expect(moved.folderPath == "Archive" && moved.summaryBlurb == nil, "setup: the move left INBOX, with no Inbox AI fields")
            await AccountManager.shared.move([moved], to: "INBOX")
            let ops = try await w.pool.read { db in try PendingOperation.fetchCount(db) }
            #expect(ops == 0, "the move back cancelled the queued move")
            let back = try w.seeded()
            #expect(back.folderPath == "INBOX" && back.isInInbox, "back in INBOX")
            #expect(back.summaryBlurb == "cached summary", "its Inbox AI fields are back")
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
        }
    }

    /// How many rows the gated read would put back for `op` now (a non-async
    /// accessor, so GRDB's synchronous `read` is the one chosen).
    static func rowsToPutBackCount(_ w: W.World, _ op: PendingOperation) throws -> Int {
        try w.pool.read { db in try AccountOperationExecutor.rowsToPutBack(op, db: db) }.count
    }

    /// Refuses every commit that writes a `messageHeader` row, so a retirement
    /// that writes one is held and replayed (as `FinishTheMoveLocallyTests`).
    private final class HeaderCommitRefuser: TransactionObserver, Sendable {
        struct CommitRefused: Error {}
        private let sawHeaderWrite = Mutex(false)
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            eventKind.tableName == MessageHeader.databaseTableName
        }
        func databaseDidChange(with event: DatabaseEvent) { sawHeaderWrite.withLock { $0 = true } }
        func databaseWillCommit() throws {
            guard sawHeaderWrite.withLock({ $0 }) else { return }
            throw CommitRefused()
        }
        func databaseDidCommit(_ db: Database) { sawHeaderWrite.withLock { $0 = false } }
        func databaseDidRollback(_ db: Database) { sawHeaderWrite.withLock { $0 = false } }
    }

    /// Only the refused move is said (ios#2089): one that ends because its destination is gone is not.
    @Test("A move that moved nothing and whose retirement could not commit is put back, and its hidden row released, by the replay",
          arguments: [true, false])
    @MainActor
    func moveIsPutBackByTheReplay(refused: Bool) async throws {
        var caps = Self.caps
        if !refused { caps.removeAll { $0 == "MOVE" } }
        try await W.withWorld("putback-replay-\(refused)", capabilities: caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { server in
            if refused {
                server.failNextCommand(containing: "UID MOVE", message: "[NOPERM] Permission denied")
            } else {
                server.markMailboxDeleted("Archive", includeNonexistentCode: true)
            }
        } _: { w in
            #expect(await !AccountManager.shared.hasPendingOperationSettlement,
                    "a previous test left a retained retirement on the shared AccountManager")
            let seeded = try w.seeded()
            let tap = MoveRefusalTap(watching: [seeded.id])
            defer { tap.stop() }
            RefusedMailChangeStore.shared.removeAllForTesting()
            defer { RefusedMailChangeStore.shared.removeAllForTesting() }
            await AccountManager.shared.unregisterProviderForTesting(accountId: w.accountId)
            await AccountManager.shared.move([seeded], to: "Archive")
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
            let refuser = HeaderCommitRefuser()
            w.pool.add(transactionObserver: refuser, extent: .databaseLifetime)
            // The move starts a drain of its own, and a drain asked for while one runs returns at once.
            // So the commit is refused until the retirement is held and no drain runs.
            for _ in 0..<300 {
                let quiet = await AccountManager.shared.pendingQueueIsQuiescentForTesting()
                let held = await AccountManager.shared.hasPendingOperationSettlement
                if quiet && held { break }
                if quiet { await AccountManager.shared.drainPendingQueue() }
                try await Task.sleep(for: .milliseconds(10))
            }
            w.pool.remove(transactionObserver: refuser)

            #expect(await AccountManager.shared.hasPendingOperationSettlement,
                    "setup: the move's retirement was held for the replay")
            let held = try w.heldTarget()
            #expect(held.count == 1 && held.first?.folderPath == "Archive", "setup: not put back before the replay")
            #expect(tap.snapshot.isEmpty, "setup: nothing released before the replay")
            #expect(RefusedMailChangeStore.shared.accounts.isEmpty, "setup: no warning before the replay")

            try await w.drain()
            #expect(await !AccountManager.shared.hasPendingOperationSettlement, "the replay committed")
            let back = try w.heldTarget()
            #expect(back.count == 1 && back.first?.folderPath == "INBOX" && back.first?.observedUidValidity == W.epoch,
                    "back in INBOX under its numbering: \(back.map { "\($0.folderPath)/\($0.messageId)" })")
            #expect(tap.snapshot == [seeded.id], "the replay releases the row the gesture hid")
            let warned = refused ? [RefusedMailChanges(id: w.accountId, changes: [
                RefusedMailChange(action: "move", subject: "tracked move 88", emailCount: 1)])] : []
            #expect(RefusedMailChangeStore.shared.accounts == warned,
                    "the inbox warns once that a move was refused, naming the email put back, and only then (ios#2089)")
        }
    }

    @Test("Release boundary: a queued move this release cannot decode is retired and never stops the boundary; a decodable move beside it is still put back")
    @MainActor
    func boundarySkipsAnUndecodableMove() async throws {
        try await W.withWorld("putback-undecodable", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            try await Self.admitMoveWithoutDraining(w)
            var broken = PendingOperation(type: .move, messageIds: ["7"], accountId: w.accountId, folderPath: "INBOX")
            broken.destinationPath = "Archive"
            let brokenOp = broken
            try await w.pool.write { db in
                var row = brokenOp
                try row.insert(db)
                // A value this release cannot decode (an older release's format).
                try db.execute(sql: "UPDATE pendingOperation SET createdAt = 'not a date' WHERE id = ?", arguments: [row.id])
            }
            try await Self.crossReleaseBoundary(w)
            let left = try await w.pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pendingOperation") ?? -1 }
            #expect(left == 0, "every queued row is retired, the undecodable one included")
            let back = try w.heldTarget()
            #expect(back.count == 1 && back.first?.folderPath == "INBOX",
                    "the decodable move is still put back: \(back.map { "\($0.folderPath)/\($0.messageId)" })")
        }
    }

    /// A move retired with no provider result outside the release boundary (the drain's exits) refills the email's
    /// Inbox AI fields from the cache when its rows go back into INBOX.
    @Test("A move retired with no provider result refills the Inbox AI fields of an email it puts back into INBOX")
    @MainActor
    func retiredMovePutBackRefillsInboxAI() async throws {
        try await W.withWorld("putback-retired-refill", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try await Self.seedInboxAICache(w, try w.seeded())
            try await Self.admitMoveWithoutDraining(w)
            #expect(try w.seeded().summaryBlurb == nil, "setup: the move left INBOX, with no Inbox AI fields")
            let op = try Self.queuedMove(w)
            try await w.pool.write { db in
                _ = try AccountOperationExecutor.retireMoveWithoutResult(op, db: db)
            }
            let back = try w.seeded()
            #expect(back.folderPath == "INBOX" && back.isInInbox, "back in INBOX")
            #expect(back.summaryBlurb == "cached summary", "its Inbox AI fields are back")
            await AccountManager.shared.registerProviderForTesting(accountId: w.accountId, provider: w.provider)
        }
    }

    /// The boundary itself put the row back, before any listing: the
    /// listing's stuck-row replace would repair it later and hide a boundary
    /// that left it in the destination.
    static func expectPutBackByTheBoundary(_ w: W.World) throws {
        let held = try w.heldTarget()
        #expect(held.count == 1 && held.first?.folderPath == "INBOX" && held.first?.observedUidValidity == W.epoch,
                "put back by the boundary, before any listing: \(held.map { "\($0.folderPath)/\($0.messageId)" })")
    }

    /// The queued move, read back as the queue holds it.
    static func queuedMove(_ w: W.World) throws -> PendingOperation {
        try #require(try w.pool.read { db in try PendingOperation.fetchOne(db) })
    }

    @Test("A move retired while its source has a UIDVALIDITY reset pending is not put back")
    @MainActor
    func pendingResetIsNotPutBack() async throws {
        try await W.withWorld("putback-reset-pending", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            try await Self.admitMoveWithoutDraining(w)
            let op = try Self.queuedMove(w)
            let wouldGoBack = try Self.rowsToPutBackCount(w, op)
            #expect(wouldGoBack == 1,
                    "control: with no reset pending the row would go back")
            let inboxId = "\(w.accountId):INBOX"
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET uidValidityResetPendingAt = ? WHERE id = ?", arguments: [Date(), inboxId])
                try AccountOperationExecutor.retireMoveWithoutResult(op, db: db)
            }
            let held = try w.heldTarget()
            #expect(held.count == 1 && held.first?.folderPath == "Archive",
                    "not put back into a folder whose reset is pending: \(held.map { "\($0.folderPath)/\($0.messageId)" })")
        }
    }

    @Test("A put-back carries the unread count back: out of the destination, into the source")
    @MainActor
    func putBackCarriesTheUnreadCount() async throws {
        try await W.withWorld("putback-unread", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            // Read right at the retirement, with the queue stopped: a later
            // sync recounts both folders from their rows, which would hide a
            // put-back that left the counts wrong until then.
            let accountId = w.accountId
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE folder SET unreadCount = 1 WHERE id = ?", arguments: ["\(accountId):INBOX"])
                try db.execute(sql: "UPDATE folder SET unreadCount = 0 WHERE id = ?", arguments: ["\(accountId):Archive"])
            }
            try await Self.admitMoveWithoutDraining(w)
            let op = try Self.queuedMove(w)
            // Counts read in the retirement's own write: the world's sync
            // recounts folders from their rows at its own times, so only
            // the change across the retirement is the put-back's.
            let counts: [Int] = try await w.pool.write { db in
                func unread(_ path: String) throws -> Int {
                    try Int.fetchOne(db, sql: "SELECT unreadCount FROM folder WHERE id = ?",
                                     arguments: ["\(accountId):\(path)"]) ?? -1
                }
                let before = [try unread("INBOX"), try unread("Archive")]
                _ = try AccountOperationExecutor.retireMoveWithoutResult(op, db: db)
                return before + [try unread("INBOX"), try unread("Archive")]
            }
            guard counts.count == 4 else { Issue.record("four counts"); return }
            #expect(counts[1] >= 1, "setup: the gesture's unread count is in Archive (\(counts))")
            #expect(counts[2] == counts[0] + 1, "the unread count is back in INBOX (\(counts))")
            #expect(counts[3] == counts[1] - 1, "and gone from Archive (\(counts))")
        }
    }

    @Test("A retired move never moves a row that is no longer in its destination")
    @MainActor
    func rowElsewhereIsNotPutBack() async throws {
        try await W.withWorld("putback-elsewhere", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: [],
                              folders: ["INBOX", "Archive", "C"]) { _ in } _: { w in
            try await Self.admitMoveWithoutDraining(w)
            let op = try Self.queuedMove(w)
            let wouldGoBack = try Self.rowsToPutBackCount(w, op)
            #expect(wouldGoBack == 1,
                    "control: in the destination the row would go back")
            let rowId = try w.seeded().id
            let folderC = "\(w.accountId):C"
            try await w.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET folderId = ?, folderPath = 'C' WHERE id = ?", arguments: [folderC, rowId])
                try AccountOperationExecutor.retireMoveWithoutResult(op, db: db)
            }
            let held = try w.heldTarget()
            #expect(held.count == 1 && held.first?.folderPath == "C",
                    "a row elsewhere stays where it is: \(held.map { "\($0.folderPath)/\($0.messageId)" })")
        }
    }

    @Test("A move retired because the source's UIDVALIDITY changed is not put back")
    @MainActor
    func uidValidityChangedIsNotPutBack() async throws {
        try await W.withWorld("putback-uidvalidity", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            // The server renumbered INBOX; the device's folder still holds the old
            // number, so only the exit itself knows the numbering moved.
            w.server.setUidValidity(W.epoch + 1, for: "INBOX")
            await AccountManager.shared.move([try w.seeded()], to: "Archive")
            try await w.drain()
            let held = try w.heldTarget()
            #expect(!held.contains { $0.folderPath == "INBOX" && $0.observedUidValidity == W.epoch },
                    "not put back under the old numbering: \(held.map { "\($0.folderPath)/\($0.messageId)" })")
        }
    }

    @Test("A queued move the claim retires (its source renumbered) is not put back")
    @MainActor
    func claimTimeRetirementIsNotPutBack() async throws {
        try await W.withWorld("putback-claim", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { _ in } _: { w in
            try await W.moveQueuedThen(w) {
                w.server.setUidValidity(W.epoch + 3, for: "INBOX")
                let inboxId = "\(w.accountId):INBOX"
                try await w.pool.write { db in
                    try db.execute(sql: "UPDATE folder SET lastKnownUidValidity = ? WHERE id = ?", arguments: [W.epoch + 3, inboxId])
                }
            }
            let held = try w.heldTarget()
            #expect(!held.contains { $0.folderPath == "INBOX" },
                    "not put back into a renumbered folder: \(held.map { "\($0.folderPath)/\($0.messageId)" })")
        }
    }

    // MARK: - Rows already stuck

    /// The row as earlier builds leave it after such a retirement: in the
    /// destination under its source key, numbering cleared, no operation left.
    @MainActor
    static func leaveStuckRow(_ w: W.World, chatNumericId: Int) throws {
        let row = try w.seeded()
        try ReleaseBoundaryRecheckTests.moveRowOptimistically(w.pool, headerId: row.id, to: try w.folder("Archive"))
        try w.pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET observedUidValidity = NULL WHERE id = ?", arguments: [row.id])
            try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)", arguments: [chatNumericId, row.id])
        }
    }

    @Test("A row left stuck by an earlier build is replaced at the next listing of its folder: held once there, actionable, its chat pill retired")
    @MainActor
    func stuckRowIsReplacedAtTheListing() async throws {
        try await W.withWorld("putback-stuck", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            let seededId = try w.seeded().id
            try Self.leaveStuckRow(w, chatNumericId: 9101)
            try await Self.listEveryFolderOnce(w)
            try w.expectHeldOnceWhereTheServerHoldsIt("stuck row")
            let pill = try await w.pool.read { db in
                try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = 9101")
            }
            #expect(pill != seededId && (pill?.hasPrefix(ChatIdTranslator.retiredRealIdPrefix) ?? false),
                    "the pill no longer names the row: \(String(describing: pill))")
            try await Self.expectActionable(w, "stuck row")
        }
    }

    /// The user has moved the stuck row on, from Archive to C, and that move is
    /// still queued: INBOX's listing must not replace the row with a fresh one
    /// in INBOX. With no move queued, the same listing replaces it.
    @Test("A stuck row a queued move from another folder names is left where the user put it, and replaced once no move is queued")
    @MainActor
    func stuckRowANewerMoveNamesIsNotReplaced() async throws {
        try await W.withWorld("putback-stuck-queued", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: [],
                              folders: ["INBOX", "Archive", "C"]) { w in
            try Self.leaveStuckRow(w, chatNumericId: 9103)
            let stuck = try #require(try w.heldTarget().first)
            try ReleaseBoundaryRecheckTests.moveRowOptimistically(w.pool, headerId: stuck.id, to: try w.folder("C"))
            try ReleaseBoundaryRecheckTests.queue(
                w.pool, .move, ids: [stuck.stableId], accountId: w.accountId, from: "Archive", to: "C")
            await AccountManager.shared.clearRecentlyCompletedForTesting()

            _ = try await SyncEngine.runListing(
                for: try w.folder("INBOX"), provider: w.provider, limit: 50,
                dbPool: PrioritizedDatabase(pool: w.pool)).requireResult()

            let waiting = try w.heldTarget()
            #expect(waiting.map(\.folderPath) == ["C"], "the user's queued move was undone: \(waiting.map(\.folderPath))")
            let pill = try await w.pool.read { db in
                try String.fetchOne(db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = 9103")
            }
            #expect(pill == stuck.id, "the chat pill no longer names the row: \(String(describing: pill))")

            _ = try await w.pool.write { db in try PendingOperation.deleteAll(db) }
            _ = try await SyncEngine.runListing(
                for: try w.folder("INBOX"), provider: w.provider, limit: 50,
                dbPool: PrioritizedDatabase(pool: w.pool)).requireResult()

            let settled = try w.heldTarget()
            #expect(settled.map(\.folderPath) == ["INBOX"],
                    "with no move queued, it is not held once, in INBOX: \(settled.map(\.folderPath))")
        }
    }

    @Test("A row left stuck by an earlier build, whose source was renumbered since: the new message at that number shows, and the old row is gone")
    @MainActor
    func stuckRowAfterRenumberingGivesWayToTheNewMessage() async throws {
        let other = "renumbered-other@example.com"
        try await W.withWorld("putback-stuck-renumbered", capabilities: Self.caps,
                              archive: [50], local: ["Archive": [50]], tracked: []) { w in
            try Self.leaveStuckRow(w, chatNumericId: 9102)
            w.server.setMessages([W.message(uid: 88, id: other)], in: "INBOX")
            w.server.setUidValidity(W.epoch + 5, for: "INBOX")
            try await Self.listEveryFolderOnce(w)
            try await Self.listEveryFolderOnce(w)
            let inbox88 = try await w.pool.read { db in
                try MessageHeader.fetchOne(db, key: MessageIdentity.headerId(accountId: w.accountId, folderPath: "INBOX", messageId: "88"))
            }
            #expect(inbox88?.rfc822MessageId?.contains(other) == true,
                    "INBOX 88 is the new message: \(String(describing: inbox88?.rfc822MessageId)) in \(String(describing: inbox88?.folderPath))")
            #expect(inbox88?.folderPath == "INBOX")
            #expect(try w.heldTarget().isEmpty, "the old row is gone: the server no longer holds it")
            #expect(w.server.wrongMessageViolations().isEmpty)
        }
    }
}
