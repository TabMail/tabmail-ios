/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// MARK: - A listing in which requests failed is repeated (ADR-IOS-107)
//
// As on IMAP (`IMAPMissingByUIDTests+Repeat.swift`), for loads and for the
// proofs of removed messages.
extension OutlookCatchUpTests {

    /// Calls until one makes no progress: a visit's worth of the check.
    static func visit(_ w: R.World, _ engine: SyncEngine, _ path: String) async {
        for _ in 0..<60 where await !pass(w, engine, [path]) { return }
    }

    /// Calls until a listing of `path` has completed, whether or not the next one
    /// is already in progress. False at `limit`.
    static func untilFirstCompleted(_ w: R.World, _ engine: SyncEngine, _ path: String, limit: Int) async throws -> Bool {
        for _ in 0..<limit {
            await pass(w, engine, [path])
            if try state(w, path)?.lastCompletedAt != nil { return true }
        }
        return false
    }

    /// The bookmark was refused and 150 messages arrived meanwhile. The new
    /// baseline's pages fail at two visits more than an hour apart.
    @Test("A new baseline whose pages fail at two visits over the hold bound apart completes at a later visit")
    func baselineCompletesAfterFailedVisits() async throws {
        try await Self.withWorld { w, engine in
            try await w.baselineAll()
            w.server.refuseIssuedLinks(folderId: Self.inbox, status: 410)
            let base = Date().addingTimeInterval(-3_600).timeIntervalSince1970.rounded(.down)
            let ids = (0..<150).map { String(format: "n-%03d", $0) }
            for (i, id) in ids.enumerated() {
                w.server.deliver(Self.seed(id, in: Self.inbox, at: Date(timeIntervalSince1970: base + Double(i))))
            }
            let start = Date()
            for minutes in [0.0, 62] {
                let now = start.addingTimeInterval(minutes * 60)
                Self.setHoldClock(now)
                w.server.failListings(status: 503)
                w.server.failDeltaPages(Array(repeating: FakeHTTP.CannedResponse.status(503), count: 20))
                for id in ids { w.server.injectGetFailure(providerMessageId: id, status: 503) }
                _ = try? await w.read(now: now)
                await Self.visit(w, engine, Self.inbox)
            }
            w.server.clearListingFailures()
            w.server.clearGetFailures()
            for _ in 0..<40 {
                _ = try? await w.read()
                await Self.visit(w, engine, Self.inbox)
                if try Set(ids).isSubset(of: w.rowIds(in: Self.inbox)) { break }
            }
            let missing = Set(ids).subtracting(try w.rowIds(in: Self.inbox))
            #expect(missing.isEmpty, "\(missing.count) of 150 messages did not load")
        }
    }

    @Test("A listing goes past a load that failed at two visits over the hold bound apart: the next visit lists the folder again")
    func listingWithAFailedLoadIsRepeated() async throws {
        let c = Clock()
        try await Self.withWorld(seeds: [
            Self.seed("r-1", in: Self.archive, at: c.daysAgo(2)), Self.seed("m-x", in: Self.archive, at: c.daysAgo(10)),
        ], heldSince: c.daysAgo(0.5)) { w, engine in
            try w.insertRow("r-1", in: w.archive, date: c.daysAgo(2))
            try await w.baselineAll()
            #expect(try w.row("m-x", in: w.archive) == nil, "setup: the baseline does not insert below the held range")
            let start = Date()
            w.server.injectGetFailure(providerMessageId: "m-x", status: 503)
            for minutes in [0.0, 62] {
                Self.setHoldClock(start.addingTimeInterval(minutes * 60))
                await Self.visit(w, engine, w.archive)
            }
            #expect(try w.row("m-x", in: w.archive) == nil, "setup: both visits failed")
            let owed = try await PublishedProgressFixture.read(engine, accountId: w.accountId, pool: w.pool)
            #expect(!owed.isFullyComplete, "not complete while a repeat is owed")

            w.server.clearGetFailures()
            Self.setHoldClock(start.addingTimeInterval(6 * 3_600))
            await Self.visit(w, engine, w.archive)
            #expect(try w.row("m-x", in: w.archive) != nil, "the repeated listing did not load it")
            let after = try await PublishedProgressFixture.read(engine, accountId: w.accountId, pool: w.pool)
            #expect(after.isFullyComplete, "complete again after the clean repeat")
        }
    }

    @Test("A listing goes past a removal proof that failed at two visits over the hold bound apart: the next visit asks again",
          arguments: [429, 503])
    func listingWithAFailedProofIsRepeated(status: Int) async throws {
        let c = Clock()
        try await Self.withWorld(seeds: [Self.seed("keep", in: Self.archive, at: c.daysAgo(3))]) { w, engine in
            try w.insertRow("keep", in: w.archive, date: c.daysAgo(3))
            try w.insertRow("gone", in: w.archive, date: c.daysAgo(5))
            try await w.baselineAll()
            let start = Date()
            w.server.answerBatchItem(providerMessageId: "gone", status: status, body: nil)
            for minutes in [0.0, 62] {
                Self.setHoldClock(start.addingTimeInterval(minutes * 60))
                await Self.visit(w, engine, w.archive)
            }
            #expect(try w.row("gone", in: w.archive) != nil, "setup: a failed proof removes nothing")
            let owed = try await PublishedProgressFixture.read(engine, accountId: w.accountId, pool: w.pool)
            #expect(!owed.isFullyComplete, "not complete while a repeat is owed")

            w.server.clearBatchItemAnswers()
            Self.setHoldClock(start.addingTimeInterval(6 * 3_600))
            await Self.visit(w, engine, w.archive)
            #expect(try w.rowIds(in: w.archive) == ["keep"], "the repeated listing did not remove it")
            let after = try await PublishedProgressFixture.read(engine, accountId: w.accountId, pool: w.pool)
            #expect(after.isFullyComplete, "complete again after the clean repeat")
        }
    }

    /// The answer came, but the client cannot read it: asking again meets the
    /// same answer, so the listing is not repeated for it.
    @Test("A removal proof whose answer cannot be read is let go past the hold bound, and the listing is not repeated")
    func unreadableProofIsNotRepeated() async throws {
        let c = Clock()
        try await Self.withWorld(seeds: [Self.seed("keep", in: Self.archive, at: c.daysAgo(3))]) { w, engine in
            try w.insertRow("keep", in: w.archive, date: c.daysAgo(3))
            try w.insertRow("odd", in: w.archive, date: c.daysAgo(5))
            try await w.baselineAll()
            let start = Date()
            w.server.answerBatchItem(providerMessageId: "odd", status: 200, body: "{}")
            for minutes in [0.0, 62] {
                Self.setHoldClock(start.addingTimeInterval(minutes * 60))
                await Self.visit(w, engine, w.archive)
            }
            let state = try Self.state(w, w.archive)
            #expect(state?.lastCompletedAt != nil && state?.listing == nil, "the listing completed and none follows")
            #expect(state?.failedListings == nil, "an answer that cannot be read counts as a failed request")
            #expect(try w.row("odd", in: w.archive) != nil, "the row stays")
        }
    }
}
