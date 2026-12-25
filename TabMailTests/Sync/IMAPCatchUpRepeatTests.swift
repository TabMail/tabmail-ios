/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// MARK: - When a completed listing or walk is followed by another listing (ADR-IOS-107)
//
// A tracked folder is listed again only when something asks for it. A result that
// was saved too late, and the end of the folder's walk, both do.
@Suite("IMAP catch-up: a late result is read again, and one listing follows the walk", .serialized, .processGlobalState,
       .timeLimit(imapMissingByUIDTestTimeLimit))
struct IMAPCatchUpRepeatTests {
    private typealias F = IMAPMissingByUIDTests

    /// Later visits, all working: a sync and a check run each, over ten days.
    @MainActor
    static func laterVisits(_ w: IMAPMissingByUIDTests.World) async throws {
        for days in [1.0, 3, 10] {
            try await w.foregroundSync()
            try await w.workerRun(clock: { Date().addingTimeInterval(days * 86_400) })
        }
    }

    @Test("A listing whose loads are applied past the retention writes nothing, and the next run reads the same ranges again")
    @MainActor
    func lateLoadsAreReadAgain() async throws {
        let server = Array(1...20) + Array(1001...1060)
        try await F.withWorld("repeat-over-age", server: server, local: server, tracked: true) { w in
            try await w.dropLocal([12])
            let folderId = w.folderId
            try await w.pool.write { db in try SyncEngine.markCatchUpLapse(folderId: folderId, db: db) }
            let read = try await w.read(CatchUpContext(deadline: .distantFuture, clock: { Date() }, listingRangeMessages: w.rangeMessages))
            let result = try #require(read.results.first)
            #expect(result.completedListing != nil && result.loaded.contains { $0.id == "12" },
                    "setup: one read finished the listing and loaded the missing message")
            let stateBefore = try w.folder().catchUpState
            let overAge = CatchUpWallClock.now().addingTimeInterval(-SyncConfig.catchUpCompletionLogRetentionSeconds - 60)
            _ = await w.engine.applyCatchUpResult(
                result, windowMode: .uid, readStartedAt: overAge, selfHealOwedAtRead: read.owedAtRead)
            try w.expectNotHeld([12], "applied past the retention")
            #expect(try w.folder().catchUpState == stateBefore, "the listing stays where it was")

            try await Self.laterVisits(w)
            #expect(try w.held().contains(12), "the same ranges were read again")
        }
    }

    /// The server leaves one record out of the walk's FETCH. The first listing,
    /// over the part above the walk, has already completed by then.
    @Test("One listing follows the folder's completed walk, and no more", arguments: [true, false])
    @MainActor
    func oneListingFollowsTheWalk(tracked: Bool) async throws {
        let older = Array(1...20), newer = Array(101...150)
        try await F.withWorld("repeat-after-walk-\(tracked)", capabilities: tracked ? F.qresync : FakeIMAPServer.defaultCapabilities,
                                 server: older + newer, local: newer, tracked: tracked, olderMailCursor: 100) { w in
            #expect(try w.catchUpState()?.lastCompletedAt != nil, "setup: the listing above the walk has completed")
            try w.expectNotHeld(older, "before the walk")
            w.server.suppressFetchRecord(in: F.path, uids: [12])
            for _ in 0..<F.restBackfillPasses where !(try w.folder().backfillComplete) {
                _ = await w.engine.runBackfillWalk(account: try w.account(), deadline: Date().addingTimeInterval(30))
            }
            #expect(try w.folder().backfillComplete, "setup: the walk is complete")
            try w.expectNotHeld([12], "after the walk")
            #expect(try w.held().filter { older.contains($0) }.count == 19, "setup: every other older message loaded")
            w.server.suppressFetchRecord(in: F.path, uids: [])

            try await w.workerRun()
            #expect(try w.held().contains(12), "the listing after the walk loaded what the walk's FETCH left out")
            #expect(try w.catchUpState()?.listing == nil, "that listing completed")
            guard tracked else { return }
            let start = w.server.recordedCommands().count
            try await Self.laterVisits(w)
            let ranges = F.listingRanges(w.server.recordedCommands().dropFirst(start))
            #expect(ranges.isEmpty, "a tracked folder is not listed a second time: \(ranges)")
        }
    }
}
