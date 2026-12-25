/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
@testable import TabMail

// A calendar change the user confirmed is sent once, at once, or not at all (ADR-IOS-133). When no
// answer came, the calendar is read, never written again, and the user is told what it shows.

@Suite("A confirmed calendar change is sent once or not at all", .serialized, .processGlobalState)
@MainActor
struct CalendarNeverWaitsTests {

    nonisolated static let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 3_600).rounded() * 3_600 + 3 * 86_400)
    static let lost = URLError(.networkConnectionLost)

    static func event(_ id: String = "ev-1", title: String = "Planning", notes: String? = nil, guests: [GCalAttendee]? = nil) -> GCalEvent {
        GCalEvent(
            id: id, summary: title, location: "Room 1", description: notes,
            start: GCalDateTime(dateTime: start.iso8601String(), date: nil, timeZone: "UTC"),
            end: GCalDateTime(dateTime: start.addingTimeInterval(3_600).iso8601String(), date: nil, timeZone: "UTC"),
            attendees: guests, organizer: nil, recurrence: nil, transparency: nil, status: "confirmed", htmlLink: nil,
            created: nil, updated: nil, recurringEventId: nil)
    }

    enum Kind: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case create, edit, delete
        var testDescription: String { rawValue }
        /// What the calendar gives before and after this change.
        @MainActor var before: GCalEvent? { self == .create ? nil : CalendarNeverWaitsTests.event() }
        @MainActor var after: GCalEvent? {
            switch self {
            case .create: CalendarNeverWaitsTests.event("new-1")
            case .edit: CalendarNeverWaitsTests.event(title: "Planning (moved rooms)")
            case .delete: nil
            }
        }
    }

    static func op(_ kind: Kind, account: String, event: String = "ev-1", title: String = "Planning") -> PendingCalendarOperation {
        switch kind {
        case .create:
            PendingCalendarOperation(
                operationType: .create, accountId: account, eventId: "new-\(UUID().uuidString)", calendarId: "primary",
                arguments: ["title": .string(title), "timezone": .string("UTC"),
                            "start_iso": .string(GraphFixture.naive(start)), "end_iso": .string(GraphFixture.naive(start.addingTimeInterval(3_600)))],
                eventTitle: title)
        case .edit:
            PendingCalendarOperation(
                operationType: .edit, accountId: account, eventId: event, calendarId: "primary",
                arguments: ["title": .string("Planning (moved rooms)")], eventTitle: title)
        case .delete:
            PendingCalendarOperation(
                operationType: .delete, accountId: account, eventId: event, calendarId: "primary", arguments: [:], eventTitle: title)
        }
    }

    /// Runs `body` with a fresh database and a scripted calendar for `account`.
    static func with(
        _ account: String, isolation: isolated (any Actor)? = #isolation,
        _ body: (MockCalendarProvider, DatabasePool) async throws -> Void
    ) async throws {
        let db = try CalendarQueueTestDatabase(accountId: account)
        let mock = MockCalendarProvider()
        let wasConnected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        await AccountManager.shared.registerCalendarProviderForTesting(accountId: account, provider: mock)
        var failure: Error?
        do { try await body(mock, db.pool) } catch { failure = error }
        await AccountManager.shared.clearAuthFailed(account)
        await AccountManager.shared.unregisterCalendarProviderForTesting(accountId: account)
        NetworkMonitor.setConnectedForTesting(wasConnected)
        db.finish()
        if let failure { throw failure }
    }

    static func make(_ ops: [PendingCalendarOperation], wait: Double = 1) async throws -> [CalendarOpOutcome] {
        try await AccountManager.shared.makeCalendarChanges(ops, timeoutSeconds: wait)
    }

    static func rows(_ pool: DatabasePool) async throws -> [PendingCalendarOperation] {
        try await pool.read { db in try PendingCalendarOperation.order(Column("createdAt")).fetchAll(db) }
    }

    /// The tool is told first and the row is marked as told right after, so a test waits for the mark.
    static func waitUntilSeen(_ pool: DatabasePool) async throws -> Bool {
        for _ in 0..<500 {
            if try await rows(pool).allSatisfy(\.failureSeen) { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    static func banners() async -> [String] {
        let store = LateCalendarFailureStore()
        await store.reload()
        return store.failures.map(\.bannerText)
    }

    nonisolated static func reason(_ outcome: CalendarOpOutcome) -> String? {
        switch outcome {
        case .permanentFailure(let reason, _, _), .unknown(let reason): reason
        default: nil
        }
    }

    nonisolated static func isSuccess(_ outcome: CalendarOpOutcome) -> Bool { if case .success = outcome { true } else { false } }
    nonisolated static func isUnknown(_ outcome: CalendarOpOutcome) -> Bool { if case .unknown = outcome { true } else { false } }
    nonisolated static func isFailure(_ outcome: CalendarOpOutcome) -> Bool { if case .permanentFailure = outcome { true } else { false } }

    // MARK: - The three ends

    @Test("without a connection nothing is written down or sent", arguments: Kind.allCases)
    func offline(_ kind: Kind) async throws {
        let account = "never-waits-offline-\(kind)"
        try await Self.with(account) { mock, pool in
            NetworkMonitor.setConnectedForTesting(false)
            let asked = ContinuousClock.now
            let outcome = try await Self.make([Self.op(kind, account: account)], wait: 5)[0]
            #expect(ContinuousClock.now - asked < .seconds(5), "it was written down, and the user waited for nothing")
            #expect(Self.isFailure(outcome) && Self.reason(outcome) == AccountManager.notConnectedReason)
            #expect(try await Self.rows(pool).isEmpty)
            NetworkMonitor.setConnectedForTesting(true)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.writeCount == 0)
        }
    }

    enum Refusal: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case notConnected, noHost, noRoute, dns, noData, roaming, call, locked, early, tooMany, mailboxFull, changedElsewhere
        case noPermission, signInRefused, calDAVSignIn, grantGone
        var testDescription: String { rawValue }
        var error: Error {
            switch self {
            case .notConnected: URLError(.notConnectedToInternet)
            case .noHost: URLError(.cannotFindHost)
            case .noRoute: URLError(.cannotConnectToHost)
            case .dns: URLError(.dnsLookupFailed)
            case .noData: URLError(.dataNotAllowed)
            case .roaming: URLError(.internationalRoamingOff)
            case .call: URLError(.callIsActive)
            case .locked: CalDAVError.httpError(423, nil)
            case .early: GoogleCalendarError.httpError(425, nil)
            case .tooMany: ExchangeCalendarError.httpError(429, nil)
            case .mailboxFull: ExchangeCalendarError.mailboxFull
            case .changedElsewhere: CalDAVError.preconditionFailed
            case .noPermission: ExchangeCalendarError.missingScope
            case .signInRefused: GoogleCalendarError.httpError(401, nil)
            case .calDAVSignIn: CalDAVError.authFailed
            case .grantGone: OAuthError.tokenExchangeFailed("invalid_grant")
            }
        }
    }

    @Test("an error that proves nothing was changed ends the change: it is told once, and never sent later", arguments: Refusal.allCases)
    func refused(_ refusal: Refusal) async throws {
        let account = "never-waits-refused-\(refusal)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: refusal.error, reads: Kind.edit.before)
            let outcome = try await Self.make([Self.op(.edit, account: account)], wait: 5)[0]
            #expect(Self.isFailure(outcome) && Self.reason(outcome)?.hasPrefix("No") == true, "\(outcome)")
            #expect(try await Self.waitUntilSeen(pool), "told in the chat, and the inbox would tell it again")
            #expect(try await Self.rows(pool).map(\.status) == [PendingStatus.failed.rawValue])
            await mock.answer(writes: nil, reads: Kind.edit.before)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.writeCount == 1)
            #expect(await Self.banners().isEmpty)
        }
    }

    enum Open: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case lost, timedOut, server, unavailable, timeout408, conflict
        var testDescription: String { rawValue }
        var error: Error {
            switch self {
            case .lost: URLError(.networkConnectionLost)
            case .timedOut: URLError(.timedOut)
            case .server: GoogleCalendarError.httpError(500, nil)
            case .unavailable: CalDAVError.httpError(503, nil)
            case .timeout408: ExchangeCalendarError.httpError(408, nil)
            case .conflict: ExchangeCalendarError.httpError(409, nil)
            }
        }
    }

    @Test("no clear answer, and the calendar shows the change: it is told as made", arguments: Kind.allCases, Open.allCases)
    func madeWithoutAnswer(_ kind: Kind, _ open: Open) async throws {
        let account = "never-waits-made-\(kind)-\(open)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: open.error, reads: kind.before)
            await mock.setWriteHook { await mock.answer(writes: open.error, reads: kind.after) }
            await mock.setDeleteEventHook { await mock.answer(writes: open.error, reads: kind.after) }
            let outcome = try await Self.make([Self.op(kind, account: account)])[0]
            #expect(Self.isSuccess(outcome), "\(outcome)")
            if kind == .create, case .success(_, let id) = outcome { #expect(id == "new-1") }
            #expect(try await Self.rows(pool).isEmpty)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.writeCount == 1)
            #expect(await Self.banners().isEmpty)
        }
    }

    @Test("no clear answer, and the calendar doesn't show it: one more reading decides, and nothing is sent again",
          arguments: Kind.allCases, [true, false])
    func decidedByTheNextReading(_ kind: Kind, appearsLater: Bool) async throws {
        let account = "never-waits-later-\(kind)-\(appearsLater)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: Self.lost, reads: kind.before)
            let outcome = try await Self.make([Self.op(kind, account: account)])[0]
            #expect(Self.isUnknown(outcome) && Self.reason(outcome) == AccountManager.notShownYetReason, "\(outcome)")
            #expect(try await Self.rows(pool).map(\.status) == [PendingStatus.queued.rawValue])

            await mock.answer(writes: nil, reads: appearsLater ? kind.after : kind.before)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await Self.banners() == [appearsLater
                ? "Your change to Planning was made."
                : "Your calendar doesn't show your change to Planning. Please ask again if you still want it."])
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.writeCount == 1)
        }
    }

    @Test("while the calendar can't be read the change stays to be read, and is never sent", arguments: Kind.allCases)
    func cannotBeRead(_ kind: Kind) async throws {
        let account = "never-waits-unread-\(kind)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: Self.lost, reads: kind.before)
            await mock.setWriteHook { await mock.answer(writes: Self.lost, reads: nil, readError: Self.lost) }
            await mock.setDeleteEventHook { await mock.answer(writes: Self.lost, reads: nil, readError: Self.lost) }
            let outcome = try await Self.make([Self.op(kind, account: account)])[0]
            #expect(Self.isUnknown(outcome) && Self.reason(outcome) == AccountManager.cantTellReason, "\(outcome)")
            await AccountManager.shared.drainCalendarQueue()
            await AccountManager.shared.drainCalendarQueue()
            #expect(try await Self.rows(pool).map(\.status) == [PendingStatus.queued.rawValue])
            #expect(await Self.banners().isEmpty)
            await mock.answer(writes: nil, reads: kind.after)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await Self.banners() == ["Your change to Planning was made."])
            #expect(await mock.writeCount == 1)
        }
    }

    enum SignIn: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case noPermission, refused, calDAV, grantGone
        var testDescription: String { rawValue }
        var error: Error {
            switch self {
            case .noPermission: GoogleCalendarError.httpError(403, nil)
            case .refused: ExchangeCalendarError.httpError(401, nil)
            case .calDAV: CalDAVError.authFailed
            case .grantGone: OAuthError.tokenExchangeFailed("invalid_grant")
            }
        }
        /// Whether the queue asks for a new sign-in. A gone grant is told by the token accessor, and CalDAV has no such line.
        var asksForSignIn: Bool { self == .noPermission || self == .refused }
    }

    @Test("a sign-in that ends before the calendar is read back says nothing about the change: it is read after the next sign-in",
          arguments: SignIn.allCases)
    func signInEndsBeforeTheReading(_ signIn: SignIn) async throws {
        let account = "never-waits-sign-in-\(signIn)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: Self.lost, reads: Kind.edit.before)
            await mock.setWriteHook { await mock.answer(writes: Self.lost, reads: nil, readError: signIn.error) }
            let outcome = try await Self.make([Self.op(.edit, account: account)])[0]
            #expect(Self.isUnknown(outcome) && Self.reason(outcome) == AccountManager.cantTellReason, "\(outcome)")
            await AccountManager.shared.drainCalendarQueue()
            #expect(try await Self.rows(pool).map(\.status) == [PendingStatus.queued.rawValue])
            #expect(await Self.banners().isEmpty)
            #expect(await AccountManager.shared.authFailedAccounts.contains(account) == signIn.asksForSignIn)
            await mock.answer(writes: nil, reads: Kind.edit.after)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await Self.banners() == ["Your change to Planning was made."])
            #expect(await mock.writeCount == 1)
        }
    }

    // MARK: - Closing the app

    @Test("a change the app was closed on is read, never sent", arguments: Kind.allCases, [PendingStatus.queued, .inFlight])
    func closedApp(_ kind: Kind, _ status: PendingStatus) async throws {
        let account = "never-waits-closed-\(kind)-\(status.rawValue)"
        try await Self.with(account) { mock, pool in
            var op = Self.op(kind, account: account)
            op.markAsNew()
            op.status = status.rawValue
            try await pool.write { [op] db in try op.insert(db) }
            let reopened = try AppDatabase(pool: pool, runStartupResets: false)
            AppDatabase.shared.withLock { $0 = reopened }
            await mock.answer(writes: nil, reads: kind.before)
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.writeCount == 0)
            #expect(try await Self.rows(pool).map(\.failureKind) == [.notShown])
        }
    }

    @Test("a change an older version queued is still sent, and one already begun is finished")
    func olderAndBegunRows() async throws {
        let account = "never-waits-older"
        try await Self.with(account) { mock, pool in
            let older = Self.op(.delete, account: account)
            try await pool.write { db in try older.insert(db) }
            await mock.answer(writes: nil, reads: Self.event())
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.deletedEvents.count == 1)

            var begun = PendingCalendarOperation(
                operationType: .edit, accountId: account, eventId: "ser-1", calendarId: "primary",
                arguments: ["edit_scope": .string("this_and_following"), "title": .string("Planning (moved rooms)"),
                            "recurrence_id": .string(GraphFixture.naive(Self.start)), "timezone": .string("UTC")],
                eventTitle: "Planning")
            begun.markAsNew()
            begun.setReservedArguments([SplitRecord.argumentKey: SplitRecord(
                seriesId: "ser-1", newPartId: "part-2", splitAt: GraphFixture.naive(Self.start), mode: .reset, fields: []).argument])
            try await pool.write { [begun] db in try begun.insert(db) }
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.finishSplitCalls.count == 1)
            #expect(await Self.banners() == ["Your change to Planning was made."])
        }
    }

    // MARK: - Several changes

    @Test("behind a change that isn't settled a new one is not sent, and says so")
    func behindAnUnsettledChange() async throws {
        let account = "never-waits-behind"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: Self.lost, reads: nil, readError: Self.lost)
            var earlier = Self.op(.delete, account: account)
            earlier.markAsNew()
            try await pool.write { [earlier] db in try earlier.insert(db) }
            let outcome = try await Self.make([Self.op(.create, account: account, title: "Lunch")], wait: 5)[0]
            #expect(Self.isFailure(outcome) && Self.reason(outcome) == AccountManager.earlierNotSettledReason, "\(outcome)")
            #expect(await mock.writeCount == 0)
        }
    }

    @Test("an earlier event that is there after all stops a second one, and the assistant hears which it is")
    func earlierEventIsThere() async throws {
        let account = "never-waits-second-create"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Self.event("new-1"))
            var earlier = Self.op(.create, account: account)
            earlier.markAsNew()
            try await pool.write { [earlier] db in try earlier.insert(db) }
            let outcome = try await Self.make([Self.op(.create, account: account, title: "Lunch")], wait: 5)[0]
            #expect(Self.isFailure(outcome), "\(outcome)")
            guard case .permanentFailure(let reason, let title, _) = outcome else { return }
            #expect(title == "Planning")
            #expect(!reason.contains("Planning") && !reason.contains("Lunch"), "the sentence repeats an event's own text: \(reason)")
            #expect(await mock.writeCount == 0)
        }
    }

    @Test("an earlier edit that is there stops only another edit of the same event", arguments: ["ev-1", "ev-2"])
    func earlierEditIsThere(_ event: String) async throws {
        let account = "never-waits-second-edit-\(event)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Kind.edit.after)
            await mock.setUpdateResult(Self.event(event))
            var earlier = Self.op(.edit, account: account)
            earlier.markAsNew()
            try await pool.write { [earlier] db in try earlier.insert(db) }
            let outcome = try await Self.make([Self.op(.edit, account: account, event: event)], wait: 5)[0]
            #expect(Self.isFailure(outcome) == (event == "ev-1"), "\(outcome)")
            #expect(await mock.writeCount == (event == "ev-1" ? 0 : 1))
        }
    }

    // MARK: - A start of the queue while it runs

    /// Queues `op` as a tool does and starts the queue, which must be running: the start finds it so before this returns.
    nonisolated static func queueWhileRunning(_ op: PendingCalendarOperation) async {
        Task { try? await AccountManager.shared.makeCalendarChanges([op], timeoutSeconds: 10) }
        await waitForItsTool(op)
        await AccountManager.shared.drainCalendarQueue()
    }

    nonisolated private static func waitForItsTool(_ op: PendingCalendarOperation) async {
        for _ in 0..<1_000 {
            if await AccountManager.shared.calendarOpAwaiters[op.id] != nil { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("no tool waits for \(op.id)")
    }

    static func deletes(_ count: Int, account: String) -> [PendingCalendarOperation] {
        (0..<count).map { op(.delete, account: account, event: "ev-\($0)") }
    }

    /// A run looks for new changes twice after its first one, so the third is the last it can find.
    @Test("a change queued after a run's last look goes out at once")
    func queuedAfterTheLastLook() async throws {
        let account = "never-waits-last-look"
        try await Self.with(account) { mock, _ in
            await mock.answer(writes: nil, reads: Self.event())
            let ops = Self.deletes(4, account: account)
            await mock.setDeleteEventHook {
                let sent = await mock.deletedEvents.count
                if sent < 4 { await Self.queueWhileRunning(ops[sent]) }
            }
            _ = try await Self.make([ops[0]], wait: 5)
            try await waitUntil { await mock.deletedEvents.count == 4 }
            #expect(await mock.deletedEvents.map(\.eventId) == ops.map(\.eventId))
        }
    }

    /// The main actor is held, so the run stays at its last step, where it has the inbox's lines read again.
    @Test("a change queued while a run ends goes out at once")
    func queuedAtTheEnd() async throws {
        let account = "never-waits-run-ends"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Self.event())
            var all = Self.deletes(4, account: account)
            all[2].setWaitReason(.mailboxFull)
            let ops = all
            let third = AsyncStream<Void>.makeStream(), goOn = AsyncStream<Void>.makeStream()
            await mock.setDeleteEventHook {
                let sent = await mock.deletedEvents.count
                if sent < 3 { return await Self.queueWhileRunning(ops[sent]) }
                guard sent == 3 else { return }
                third.continuation.yield()
                for await _ in goOn.stream { break }
            }
            async let first = Self.make([ops[0]], wait: 5)
            for await _ in third.stream { break }

            let isQueued = DispatchSemaphore(value: 0)
            Task.detached {
                goOn.continuation.yield()
                for _ in 0..<1_000 {
                    if (try? await pool.read { db in try PendingCalendarOperationQueries.row(db, id: ops[2].id) == nil }) == true { break }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                await Self.queueWhileRunning(ops[3])
                isQueued.signal()
            }
            #expect(Self.holdMainActor(until: isQueued))
            _ = try await first
            try await waitUntil { await mock.deletedEvents.count == 4 }
            #expect(await mock.deletedEvents.map(\.eventId) == ops.map(\.eventId))
        }
    }

    private static func holdMainActor(until signal: DispatchSemaphore) -> Bool { signal.wait(timeout: .now() + 10) == .success }

    @Test("a change withdrawn while the queue ran is not sent by the run after it", arguments: [false, true])
    func withdrawnBeforeTheNextRun(isStopped: Bool) async throws {
        let account = "never-waits-withdrawn-run-\(isStopped)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Self.event())
            let ops = Self.deletes(5, account: account)
            await mock.setDeleteEventHook {
                let sent = await mock.deletedEvents.count
                guard sent < 4 else { return }
                guard sent == 3 else { return await Self.queueWhileRunning(ops[sent]) }
                let tool = Task {
                    try await AccountManager.shared.makeCalendarChanges([ops[3]], timeoutSeconds: isStopped ? 60 : 0.1)
                }
                if isStopped {
                    await Self.waitForItsTool(ops[3])
                    tool.cancel()
                }
                _ = try? await tool.value
                await Self.queueWhileRunning(ops[4])
            }
            _ = try await Self.make([ops[0]], wait: 5)
            try await waitUntil { await mock.deletedEvents.count == 4 }
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.deletedEvents.map(\.eventId) == ["ev-0", "ev-1", "ev-2", "ev-4"])
        }
    }

    @Test("the run after a change that didn't go through doesn't send the next one past it")
    func behindTheOneBefore() async throws {
        let account = "never-waits-run-behind"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Self.event())
            let ops = Self.deletes(4, account: account)
            await mock.setDeleteEventHook {
                let sent = await mock.deletedEvents.count
                if sent == 3 { await mock.answer(writes: Self.lost, reads: nil, readError: Self.lost) }
                if sent < 4 { await Self.queueWhileRunning(ops[sent]) }
            }
            _ = try await Self.make([ops[0]], wait: 5)
            try await waitUntil { (try? await Self.rows(pool).contains { $0.id == ops[3].id && $0.failureKind != nil }) == true }
            let last = try #require(try await Self.rows(pool).first { $0.id == ops[3].id })
            #expect(last.failureKind == .notSent && last.failureReason == AccountManager.earlierNotSettledReason)
            #expect(await mock.deletedEvents.count == 3)
        }
    }

    @Test("a start of the queue while it runs reads nothing again when no new change waits")
    func noSecondReading() async throws {
        let account = "never-waits-no-second-reading"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: nil, readError: Self.lost)
            let reads = Mutex(0)
            await mock.setReadHook {
                reads.withLock { $0 += 1 }
                await AccountManager.shared.drainCalendarQueue()
            }
            var op = Self.op(.edit, account: account)
            op.markAsNew()
            let row = op
            try await pool.write { db in try PendingCalendarOperationQueries.addRow(db, row) }
            await AccountManager.shared.drainCalendarQueue()
            // A second run would be going now.
            try await waitUntil { await !AccountManager.shared.isDrainingCalendar }
            #expect(reads.withLock { $0 } == 1)
        }
    }

    /// The run reads the open change once, so the readings count the runs.
    @Test("a start while the queue runs gives one more run, also when the change that waits can't be sent")
    func oneMoreRun() async throws {
        let account = "never-waits-one-more"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: nil, readError: Self.lost)
            let reads = Mutex(0)
            // Its account has no calendar.
            var other = Account(emailAddress: "other@example.com", displayName: "Other", provider: .outlook)
            other.id = "never-waits-no-calendar"
            try await pool.write { [other] db in try other.insert(db) }
            let waiting = Self.op(.edit, account: other.id)
            let tool = Mutex<Task<Void, Never>?>(nil)
            await mock.setReadHook {
                guard reads.withLock({ $0 += 1; return $0 }) == 1 else { return }
                let task = Task { _ = try? await AccountManager.shared.makeCalendarChanges([waiting], timeoutSeconds: 60) }
                tool.withLock { $0 = task }
                await Self.waitForItsTool(waiting)
                await AccountManager.shared.drainCalendarQueue()
            }
            var op = Self.op(.edit, account: account)
            op.markAsNew()
            let row = op
            try await pool.write { db in try PendingCalendarOperationQueries.addRow(db, row) }
            await AccountManager.shared.drainCalendarQueue()
            try await waitUntil { reads.withLock { $0 } >= 2 }
            // Time for a third run, if there were one.
            try await Task.sleep(for: .milliseconds(200))
            #expect(reads.withLock { $0 } == 2)
            let running = tool.withLock { $0 }
            running?.cancel()
            await running?.value
        }
    }

    // MARK: - Slow calendars

    @Test("a change still unsent when its tool stops waiting is withdrawn")
    func withdrawnUnsent() async throws {
        let account = "never-waits-withdrawn"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Self.event())
            await mock.setDeleteEventHook { try? await Task.sleep(for: .seconds(2)) }
            let slow = Self.op(.delete, account: account)
            async let first = Self.make([slow], wait: 10)
            try await waitUntil { await mock.deletedEvents.count == 1 }
            let outcome = try await Self.make([Self.op(.create, account: account)], wait: 0.3)[0]
            #expect(Self.isFailure(outcome) && Self.reason(outcome) == AccountManager.noAnswerReason, "\(outcome)")
            #expect(try await Self.isSuccess(first[0]))
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.createdEvents.isEmpty)
            #expect(try await Self.rows(pool).isEmpty)
        }
    }

    @Test("a change made after its tool stopped waiting is told in the inbox")
    func madeAfterTheWait() async throws {
        let account = "never-waits-late"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Self.event())
            await mock.setDeleteEventHook { try? await Task.sleep(for: .seconds(2)) }
            let outcome = try await Self.make([Self.op(.delete, account: account)], wait: 0.3)[0]
            #expect(Self.isUnknown(outcome), "\(outcome)")
            try await waitUntil { await Self.banners() == ["Your change to Planning was made."] }
            await AccountManager.shared.drainCalendarQueue()
            #expect(await mock.deletedEvents.count == 1)
        }
    }

    @Test("a series' write that goes out while its tool reads the calendar keeps its row, which holds what must be put back",
          arguments: [SeriesEditRecord.Write.sent, .landed])
    func writeGoesOutDuringTheReading(_ write: SeriesEditRecord.Write) async throws {
        let account = "never-waits-reading-\(write.rawValue)"
        try await Self.with(account) { mock, pool in
            await mock.answer(writes: nil, reads: Kind.edit.after)
            await mock.setUpdateResult(Kind.edit.after)
            await mock.setWriteHook { try? await Task.sleep(for: .seconds(2)) }
            let op = Self.op(.edit, account: account)
            await mock.setReadHook {
                // Only the tool's reading: the queue reads the event too, before it writes.
                guard await mock.updatedEvents.count == 1 else { return }
                try? await AccountManager.shared.recordSeriesEdit(
                    opId: op.id, SeriesEditRecord(seriesId: "ev-1", capture: "{}", write: write, seriesEtag: "v1"))
            }
            let outcome = try await Self.make([op], wait: 0.3)[0]
            if write == .landed {
                guard case .stillQueued = outcome else { Issue.record("\(outcome)"); return }
            } else {
                #expect(Self.isUnknown(outcome) && Self.reason(outcome) == AccountManager.cantTellReason, "\(outcome)")
            }
            #expect(try await Self.rows(pool).count == 1, "the row is gone, and with it what must be put back")
            try await waitUntil { await Self.banners() == ["Your change to Planning was made."] }
        }
    }

    private func waitUntil(_ met: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while await !met() {
            guard ContinuousClock.now < end else { Issue.record("the wait ran out"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - Reading back

    @Test("a tool call can't set the queue's own mark")
    func markIsReserved() {
        let op = PendingCalendarOperation(
            operationType: .edit, accountId: "a", eventId: "ev-1", calendarId: "primary",
            arguments: [PendingCalendarOperation.neverWaitsKey: .bool(true)], eventTitle: "Planning")
        #expect(!op.neverWaits)
    }

    @Test("an edit is there only when every value it asked for is", arguments: [
        (["title": .string("Planning")], true), (["title": .string("Lunch")], false),
        (["location": .string("Room 1 ")], true), (["location": .string("Room 2")], false),
        (["description": .string("Bring notes")], true), (["description": .string("Bring cake")], false),
        (["add_attendees": .array([.string("ann@example.com")])], true), (["add_attendees": .array([.string("cy@example.com")])], false),
        (["remove_attendees": .array([.string("cy@example.com")])], true), (["remove_attendees": .array([.string("ann@example.com")])], false),
        (["all_day": .bool(false)], true), (["all_day": .bool(true)], false),
    ] as [([String: JSONValue], Bool)])
    func showsEdit(_ asked: [String: JSONValue], _ isThere: Bool) throws {
        let event = Self.event(
            notes: "<html><body>Bring\r\n<b>notes</b></body></html>",
            guests: [GCalAttendee(email: "Ann@example.com", displayName: nil, responseStatus: nil, organizer: nil, self: nil)])
        #expect(try CalendarToolHelpers.shows(event, edit: asked) == isThere)
        // Every value must be there, not just one.
        var both = asked
        both["start_iso"] = .string(GraphFixture.naive(Self.start.addingTimeInterval(3_600)))
        both["timezone"] = .string("UTC")
        #expect(try CalendarToolHelpers.shows(event, edit: both) == false)
        both["start_iso"] = .string(GraphFixture.naive(Self.start))
        #expect(try CalendarToolHelpers.shows(event, edit: both) == isThere)
    }

    @Test("an edit's end, its free time and its removed guests are read back too", arguments: [
        (["transparency": .string("busy")], true), (["transparency": .string("free")], false),
        (["end_iso": .string(GraphFixture.naive(start.addingTimeInterval(3_600)))], true),
        (["end_iso": .string(GraphFixture.naive(start.addingTimeInterval(5_400)))], false),
        (["remove_attendees": .array([.string("*")])], false),
        (["remove_attendees": .array([.string("*")]), "add_attendees": .array([.string("ann@example.com")])], true),
    ] as [([String: JSONValue], Bool)])
    func showsEndFreeAndGuests(_ asked: [String: JSONValue], _ isThere: Bool) throws {
        func guest(_ email: String, organizer: Bool? = nil) -> GCalAttendee {
            GCalAttendee(email: email, displayName: nil, responseStatus: nil, organizer: organizer, self: nil)
        }
        let event = Self.event(guests: [guest("me@example.com", organizer: true), guest("ann@example.com")])
        #expect(try CalendarToolHelpers.shows(event, edit: asked.merging(["timezone": .string("UTC")]) { $1 }) == isThere)
        // Only the organizer is left: that is a meeting without guests.
        let alone = Self.event(guests: [guest("me@example.com", organizer: true)])
        #expect(try CalendarToolHelpers.shows(alone, edit: ["remove_attendees": .array([.string("*")])]))
    }

    @Test("an all-day event's dates are read back as dates", arguments: [("start_iso", 0, true), ("start_iso", 1, false), ("end_iso", 1, true), ("end_iso", 2, false)])
    func showsAllDayDates(_ field: String, _ days: Int, _ isThere: Bool) throws {
        func day(_ n: Int) -> String { String(GraphFixture.naive(Self.start.addingTimeInterval(Double(n) * 86_400)).prefix(10)) }
        let event = GCalEvent(
            id: "ev-1", summary: "Planning", location: nil, description: nil,
            start: GCalDateTime(dateTime: nil, date: day(0), timeZone: nil), end: GCalDateTime(dateTime: nil, date: day(1), timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil, status: "confirmed", htmlLink: nil,
            created: nil, updated: nil, recurringEventId: nil)
        // A zone far from the date's own: the date alone counts.
        #expect(try CalendarToolHelpers.shows(event, edit: [field: .string(day(days)), "timezone": .string("Pacific/Kiritimati")]) == isThere)
    }

    @Test("an edit of every occurrence named by one of them is read back on the series, an edit of one on that one",
          arguments: ["all", "this_only"])
    func readsTheEditedItem(_ scope: String) async throws {
        let account = "never-waits-item-\(scope)"
        func item(_ id: String, _ title: String, of series: String?) -> GCalEvent {
            GCalEvent(
                id: id, summary: title, location: nil, description: nil,
                start: GCalDateTime(dateTime: Self.start.iso8601String(), date: nil, timeZone: "UTC"),
                end: GCalDateTime(dateTime: Self.start.addingTimeInterval(3_600).iso8601String(), date: nil, timeZone: "UTC"),
                attendees: nil, organizer: nil, recurrence: series == nil ? ["RRULE:FREQ=WEEKLY"] : nil, transparency: nil,
                status: "confirmed", htmlLink: nil, created: nil, updated: nil, recurringEventId: series)
        }
        try await Self.with(account) { mock, _ in
            // Only the item the edit wrote has the new title.
            await mock.setEvents([
                item("ser-1", scope == "all" ? "Team planning" : "Planning", of: nil),
                item("ser-1-occ", scope == "all" ? "Planning" : "Team planning", of: "ser-1"),
            ])
            let op = PendingCalendarOperation(
                operationType: .edit, accountId: account, eventId: "ser-1-occ", calendarId: "primary",
                arguments: ["edit_scope": .string(scope), "title": .string("Team planning")], eventTitle: "Planning")
            let read = try await AccountManager.shared.readCalendarChange(op, provider: mock)
            #expect(read.isThere)
        }
    }

    @Test("an edit of one occurrence named by its series is read back on that occurrence, at its new start when it was moved",
          arguments: [false, true])
    func readsTheOccurrenceNamedByItsSeries(moved: Bool) async throws {
        let account = "never-waits-named-\(moved)"
        let start = Self.start.addingTimeInterval(moved ? 7_200 : 0)
        func item(_ id: String, _ title: String, from start: Date, of series: String?) -> GCalEvent {
            GCalEvent(
                id: id, summary: title, location: nil, description: nil,
                start: GCalDateTime(dateTime: start.iso8601String(), date: nil, timeZone: "UTC"),
                end: GCalDateTime(dateTime: start.addingTimeInterval(3_600).iso8601String(), date: nil, timeZone: "UTC"),
                attendees: nil, organizer: nil, recurrence: series == nil ? ["RRULE:FREQ=WEEKLY"] : nil, transparency: nil,
                status: "confirmed", htmlLink: nil, created: nil, updated: nil, recurringEventId: series)
        }
        try await Self.with(account) { mock, _ in
            await mock.setEvents([item("ser-1", "Planning", from: Self.start, of: nil)])
            await mock.setOccurrenceResult(item("ser-1-occ", "Team planning", from: start, of: "ser-1"))
            var asked: [String: JSONValue] = [
                "edit_scope": .string("this_only"), "recurrence_id": .string(GraphFixture.naive(Self.start)),
                "title": .string("Team planning"), "timezone": .string("UTC"),
            ]
            if moved { asked["start_iso"] = .string(GraphFixture.naive(start)) }
            let op = PendingCalendarOperation(
                operationType: .edit, accountId: account, eventId: "ser-1", calendarId: "primary", arguments: asked, eventTitle: "Planning")
            let read = try await AccountManager.shared.readCalendarChange(op, provider: mock)
            #expect(read.isThere)
            let calls = await mock.occurrenceCalls
            #expect(calls.map(\.recurrenceId) == [GraphFixture.naive(start)] && calls.map(\.eventId) == ["ser-1"])
        }
    }

    static func asked(_ id: String) -> GCalEventInput {
        var input = GCalEventInput()
        input.id = id
        return input
    }

    @Test("Outlook: a new event is found by the id it was sent with, on any page, near its start only")
    func outlookCreatedEvent() async throws {
        let graph = FakeGraphCalendar((0..<5).map { GraphFixture.event(id: "a-\($0)", online: false) })
        graph.eventPageSize.withLock { $0 = 2 }
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        graph.install(on: http)
        let provider = ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session)
        var input = GCalEventInput()
        input.id = "sent-1"
        input.summary = "Planning"
        input.startDateTime = GraphFixture.rfc3339(GraphFixture.start)
        input.endDateTime = GraphFixture.rfc3339(GraphFixture.start.addingTimeInterval(3_600))
        let created = try await provider.createEvent(calendarId: "primary", event: input, sendUpdates: "all")
        #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent-1"), start: GraphFixture.start, askedAt: Date()) == created.id)
        #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent-2"), start: GraphFixture.start, askedAt: Date()) == nil)
        #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent-1"), start: GraphFixture.start.addingTimeInterval(30 * 86_400), askedAt: Date()) == nil)
    }

    /// Hours after the start asked for. The first day a series' rule names can be days later.
    @Test("Outlook: a new event that starts somewhat off the start asked for is found", arguments: [-20, 6 * 24])
    func outlookCreatedEventNearby(_ hours: Int) async throws {
        var event = GraphFixture.event(id: "a-1", start: GraphFixture.start.addingTimeInterval(Double(hours) * 3_600), online: false)
        event["transactionId"] = "sent-1"
        let graph = FakeGraphCalendar([event])
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        graph.install(on: http)
        let provider = ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session)
        #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent-1"), start: GraphFixture.start, askedAt: Date()) == "a-1")
    }

    @Test("Outlook: when the answer to a create is lost, the event is found where and when it was asked for",
          arguments: ["primary", FakeGraphCalendar.secondCalendar], [true, false])
    func outlookCreateLosesItsAnswer(calendar: String, allDay: Bool) async throws {
        let account = "never-waits-outlook-create-\(calendar)-\(allDay)"
        try await Self.with(account) { _, pool in
            let graph = FakeGraphCalendar([])
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            graph.install(on: http)
            await AccountManager.shared.registerCalendarProviderForTesting(accountId: account, provider: ExchangeCalendarProvider(
                mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session))
            // Far enough ahead that a search around today, or around the tap, misses it.
            let start = GraphFixture.start.addingTimeInterval(20 * 86_400), end = start.addingTimeInterval(3_600)
            let op = PendingCalendarOperation(
                operationType: .create, accountId: account, eventId: "sent-1", calendarId: calendar,
                arguments: ["title": .string("Planning"), "timezone": .string("UTC"), "all_day": .bool(allDay),
                            "start_iso": .string(allDay ? GraphFixture.utcDay(start) : GraphFixture.naive(start)),
                            "end_iso": .string(allDay ? GraphFixture.utcDay(start) : GraphFixture.naive(end))],
                eventTitle: "Planning")
            graph.loseNextResponse("POST")
            let outcome = try await Self.make([op], wait: 5)[0]
            guard case .success(_, let id) = outcome else {
                Issue.record("the event is there, and the user hears: \(outcome)")
                return
            }
            #expect(id != nil && graph.event(id ?? "")?["transactionId"] as? String == "sent-1")
            #expect(graph.writes.count == 1, "\(graph.writes)")
            #expect(try await Self.rows(pool).isEmpty)
        }
    }

    @Test("Google: a new event is found by its own id, and a cancelled one is not there")
    func googleCreatedEvent() async throws {
        let google = FakeGoogleCalendar([["id": "sent1", "status": "confirmed", "summary": "Planning"]])
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        google.install(on: http)
        let provider = GoogleCalendarProvider(accessToken: { _ in "test-token" }, session: http.session)
        #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent1"), start: Self.start, askedAt: Date()) == "sent1")
        #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent2"), start: Self.start, askedAt: Date()) == nil)
        for reads in [FakeGoogleCalendar.DeletedRead.cancelled, .status(404), .status(410)] {
            google.userDeletes("sent1", reads: reads)
            #expect(try await provider.createdEventId(calendarId: "primary", event: Self.asked("sent1"), start: Self.start, askedAt: Date()) == nil)
        }
    }

    @Test("CalDAV: a new event is found at the address it was written to", arguments: [404, 410])
    func calDAVCreatedEvent(_ gone: Int) async throws {
        typealias W = OccurrenceWireFixture
        let store = FakeCalDAVStore(servesETags: true)
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/cal/", method: "GET") { store.handleGET($0) }
        let path = W.calendarId + "sent1.ics"
        store.seed(path: path, ics: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n")
        let provider = W.makeProvider(http)
        #expect(try await provider.createdEventId(calendarId: W.calendarId, event: Self.asked("sent1"), start: Self.start, askedAt: Date()) == path)
        #expect(try await provider.createdEventId(calendarId: W.calendarId, event: Self.asked("sent2"), start: Self.start, askedAt: Date()) == nil)
        store.userDeletes(path: path, reads: gone)
        #expect(try await provider.createdEventId(calendarId: W.calendarId, event: Self.asked("sent1"), start: Self.start, askedAt: Date()) == nil)
    }
}
