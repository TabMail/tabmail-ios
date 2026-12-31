/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// MARK: - A listing in which requests failed is repeated (ADR-IOS-107)
//
// A listing waits at a failing request for at most the hold bound, then goes on
// past it and completes. The folder is then listed again: at once, then daily,
// until a listing completes with no failed request.
extension IMAPMissingByUIDTests {

    /// How the header reads of one visit fail.
    enum VisitFault: String, Sendable {
        case refused, timedOut, cut
        /// No session can be opened at all.
        case offline
    }

    struct FailedVisits: Sendable, CustomTestStringConvertible {
        let first: VisitFault, second: VisitFault
        let minutesApart: Int
        var testDescription: String { "\(first.rawValue), then \(second.rawValue) \(minutesApart) min later" }
    }

    static let failedVisits: [FailedVisits] = [
        FailedVisits(first: .refused, second: .refused, minutesApart: 62),
        FailedVisits(first: .timedOut, second: .timedOut, minutesApart: 62),
        FailedVisits(first: .cut, second: .cut, minutesApart: 62),
        FailedVisits(first: .timedOut, second: .offline, minutesApart: 62),
    ]

    static func arm(_ fault: VisitFault, _ w: World) {
        switch fault {
        case .refused: w.server.failEveryCommand(containing: "ENVELOPE", message: "Server busy")
        case .timedOut: w.server.stallNextCommandWatchingClient(containing: "ENVELOPE", seconds: 600)
        case .cut: w.server.killConnectionOnEveryCommand(containing: "ENVELOPE")
        case .offline:
            w.server.killConnectionOnEveryCommand(containing: "LOGIN")
            while w.server.dropLastLoggedInSession() {}
        }
    }

    static func disarm(_ w: World) {
        w.server.stopFailingCommands(containing: "ENVELOPE")
        w.server.stopFailingCommands(containing: "LOGIN")
    }

    /// 150 messages, of which the window listing takes the newest 50 and leaves
    /// 100 to the catch-up.
    static let arrivedWhileAway = Array(951...1100)

    static func missingArrivals(_ w: World) throws -> [Int] {
        let held = Set(try w.held())
        return arrivedWhileAway.filter { !held.contains($0) }
    }

    @Test("A tracked folder's listing goes past requests that failed at two visits over the hold bound apart: the next visit lists the folder again",
          arguments: failedVisits)
    @MainActor
    func listingWithFailedRequestsIsRepeated(_ visits: FailedVisits) async throws {
        let held = Array(1...20)
        try await Self.withWorld("repeat-\(visits.first.rawValue)-\(visits.second.rawValue)", capabilities: Self.qresync,
                                 server: held, local: held, tracked: true) { w in
            w.server.setMessages(w.server.messages(in: Self.path) + Self.arrivedWhileAway.map { Self.message($0) }, in: Self.path)
            try await w.makeFullSyncDue()
            try await w.foregroundSync()
            #expect(try Self.missingArrivals(w).count == 100, "setup: the window listing took the newest 50")

            var minute = 0
            for (fault, wait) in [(visits.first, 0), (visits.second, visits.minutesApart)] {
                minute += wait
                let offset = Double(minute) * 60
                // The visit's sync comes first; a stall is one-shot, so it is armed
                // for the check itself.
                if fault == .timedOut { try await w.foregroundSync(); Self.arm(fault, w) } else { Self.arm(fault, w); try await w.foregroundSync() }
                // Only the visit whose request must time out runs under the app's own limit.
                let timeout = fault == .timedOut ? SyncConfig.catchUpRequestTimeoutSeconds : Self.untimedRequestTimeout
                try await w.workerRun(requestTimeout: timeout, intervalSeconds: SyncConfig.catchUpSliceIntervalSeconds,
                                      clock: { Date().addingTimeInterval(offset) })
                Self.disarm(w)
            }
            #expect(try !Self.missingArrivals(w).isEmpty, "setup: requests failed at both visits")

            let offset = Double(minute + 300) * 60
            try await w.foregroundSync()
            try await w.workerRun(clock: { Date().addingTimeInterval(offset) })

            let missing = try Self.missingArrivals(w)
            #expect(missing.isEmpty, "\(missing.count) of 150 messages did not load in the repeated listing")
        }
    }

    /// A request that never works costs one repeat at once and one listing a day,
    /// never a loop; the first listing with no failed request ends it. The screens'
    /// one progress entry follows: complete, not while a repeat is owed, complete again.
    @Test("A listing whose requests keep failing is repeated at once, then daily, and no more once they work")
    @MainActor
    func repeatsAtOnceThenDaily() async throws {
        let server = Array(1...20) + Array(1001...1060)
        try await Self.withWorld("repeat-schedule", capabilities: Self.qresync, server: server, local: server, tracked: true) { w in
            try await w.dropLocal([12])
            let folderId = w.folderId
            try await w.pool.write { db in try SyncEngine.markCatchUpLapse(folderId: folderId, db: db) }
            let clock = CatchUpTestClock()
            func rangesOfOneSlice() async -> Int {
                let start = w.server.recordedCommands().count
                await w.slice(clock: clock)
                return Self.listingRanges(w.server.recordedCommands().dropFirst(start)).count
            }
            func shown() async throws -> BackfillProgress {
                try await PublishedProgressFixture.read(w.engine, accountId: w.accountId, pool: w.pool, keepingEntry: true)
            }
            await AccountManager.shared.clearBackfillProgress(accountId: w.accountId)
            Self.arm(.refused, w)
            for expected in [1, 2] {
                await w.slice(clock: clock)
                #expect(try w.catchUpState()?.listing != nil, "listing \(expected) starts at once and waits at the failed request")
                let waiting = try await shown()
                #expect(waiting.isFullyComplete == (expected == 1), "a failure inside the hold bound alone does not show")
                clock.advance(by: Self.pastTheHold)
                await w.slice(clock: clock)
                #expect(try w.catchUpState()?.listing == nil, "listing \(expected) completes past the hold bound")
                #expect(try w.catchUpState()?.failedListings == expected)
                let owed = try await shown()
                #expect(!owed.isFullyComplete, "not complete while a repeat is owed")
                #expect(owed.headersDone, "the walk stays done: only what is shown changes")
            }
            for _ in 0..<5 {
                clock.advance(by: Self.pastTheHold)
                let ranges = await rangesOfOneSlice()
                #expect(ranges == 0, "no third listing before the daily interval")
            }
            clock.advance(by: SyncConfig.catchUpFullCheckIntervalSeconds)
            let daily = await rangesOfOneSlice()
            #expect(daily > 0, "listed again a day after the second listing")

            Self.disarm(w)
            for _ in 0..<5 where try w.catchUpState()?.listing != nil { await w.slice(clock: clock) }
            let state = try #require(try w.catchUpState())
            #expect(state.listing == nil && state.failedListings == nil, "a listing with no failed request ends the repeats")
            #expect(try w.held().contains(12))
            let repeated = try await shown()
            #expect(repeated.isFullyComplete, "complete again after the clean repeat")
            await AccountManager.shared.clearBackfillProgress(accountId: w.accountId)
            clock.advance(by: 2 * SyncConfig.catchUpFullCheckIntervalSeconds)
            let after = await rangesOfOneSlice()
            #expect(after == 0, "a tracked folder has no other periodic listing")
        }
    }

    /// The server answers every request; the client cannot read one record.
    /// Listing again would meet the same record, so nothing is repeated.
    @Test("A listing that passes over a record it cannot read is not repeated")
    @MainActor
    func unreadableRecordIsNotRepeated() async throws {
        let server = Array(1...20) + Array(1001...1060)
        try await Self.withWorld("repeat-unreadable", capabilities: Self.qresync, server: server, local: server, tracked: true) { w in
            var messages = server.map(Self.message)
            messages[11] = Self.message(12, date: "not a date")
            w.server.setMessages(messages, in: Self.path)
            w.server.suppressFetchInternalDate(in: Self.path, uids: [12])
            try await w.dropLocal([12])
            let folderId = w.folderId
            try await w.pool.write { db in try SyncEngine.markCatchUpLapse(folderId: folderId, db: db) }
            let clock = CatchUpTestClock()
            await w.slice(clock: clock)
            clock.advance(by: Self.pastTheHold)
            await w.slice(clock: clock)
            let state = try #require(try w.catchUpState())
            #expect(state.listing == nil, "setup: the listing completed past the hold bound")
            #expect(state.failedListings == nil, "no request failed")
            let shown = try await PublishedProgressFixture.read(w.engine, accountId: w.accountId, pool: w.pool)
            #expect(shown.isFullyComplete, "no repeat is owed")
            clock.advance(by: 2 * SyncConfig.catchUpFullCheckIntervalSeconds)
            let start = w.server.recordedCommands().count
            await w.slice(clock: clock)
            #expect(Self.listingRanges(w.server.recordedCommands().dropFirst(start)).isEmpty)
        }
    }
}
