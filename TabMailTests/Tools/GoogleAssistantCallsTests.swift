/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

// The most calls one phone sends to Google for the assistant in an account (ADR-IOS-134): at the limit nothing new
// starts, what is under way is finished with a few calls more, and it ends by itself on the day the user is told.

@Suite("The number of calls the assistant sends to Google")
struct GoogleAssistantCallsTests {

    /// A phone whose clock the test sets, in Google's days.
    final class Phone: Sendable {
        let id = "calls-\(UUID().uuidString)"
        private let time = Mutex(Phone.midnight.addingTimeInterval(3_600))

        /// The start of Google's day.
        static let midnight = google.startOfDay(for: Date())
        static let google: Calendar = {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
            return calendar
        }()

        deinit { GoogleAssistantCalls.forget(accountId: id) }

        /// Another one each time, as after a restart.
        var calls: GoogleAssistantCalls { GoogleAssistantCalls(accountId: id, now: { [self] in time.withLock { $0 } }) }

        func set(day: Int, seconds: TimeInterval = 3_600) {
            let start = Self.google.date(byAdding: .day, value: day, to: Self.midnight)!
            time.withLock { $0 = start.addingTimeInterval(seconds) }
        }

        /// What the user reads for the day `offset` days from the first.
        static func name(_ offset: Int) -> String {
            let day = google.date(byAdding: .day, value: offset, to: midnight)!
            return FixedDateFormat.formatter("MMMM d", timeZone: google.timeZone).string(from: day)
        }

        var worksAgain: String? {
            calls.usedUpUntil(.calendar).map { GoogleAssistantError.usedUp(.calendar, until: $0).errorDescription ?? "" }
        }
    }

    static func fill(_ calls: GoogleAssistantCalls, _ count: Int = GoogleAssistantCalls.limit, _ kind: GoogleAssistantPermission = .calendar) {
        for _ in 0..<count { calls.add(kind) }
    }

    @Test("4,000 calls in seven days, for each account, and for the calendar and mail apart")
    func limit() {
        #expect(GoogleAssistantCalls.limit == 4_000 && GoogleAssistantCalls.days == 7)
        let phone = Phone(), other = Phone()
        Self.fill(phone.calls, 3_999)
        #expect(phone.worksAgain == nil)
        phone.calls.add(.calendar)
        #expect(phone.worksAgain == "the assistant has used up its requests to Google Calendar for now. It works again on \(Phone.name(7))")
        #expect(phone.calls.usedUpUntil(.mail) == nil)
        #expect(other.calls.usedUpUntil(.calendar) == nil)
        Self.fill(phone.calls, 4_000, .mail)
        #expect(phone.calls.usedUpUntil(.mail).map { GoogleAssistantError.usedUp(.mail, until: $0).errorDescription }
            == "the assistant has used up its requests to Gmail for now. It works again on \(Phone.name(7))")
    }

    @Test("It works again on the day it says, when enough old calls have dropped out, and not before")
    func daysDropOut() {
        let phone = Phone()
        phone.set(day: 0, seconds: 0)
        Self.fill(phone.calls, 10)
        phone.set(day: 1)
        Self.fill(phone.calls, 1_000)
        phone.set(day: 3)
        Self.fill(phone.calls, 3_100)
        #expect(phone.worksAgain?.hasSuffix(" on \(Phone.name(8))") == true, "the first day's ten aren't enough")
        phone.set(day: 8, seconds: -1)
        #expect(phone.worksAgain?.hasSuffix(" on \(Phone.name(8))") == true)
        phone.set(day: 8, seconds: 0)
        #expect(phone.worksAgain == nil)
        Self.fill(phone.calls, 899)
        #expect(phone.worksAgain == nil)
        phone.calls.add(.calendar)
        #expect(phone.worksAgain?.hasSuffix(" on \(Phone.name(10))") == true)
    }

    @Test("A clock that was ahead and is set back doesn't lock anybody out")
    func clockSetBack() {
        let phone = Phone()
        phone.set(day: 400)
        Self.fill(phone.calls)
        #expect(phone.worksAgain != nil, "control")
        phone.set(day: 0)
        #expect(phone.worksAgain == nil)
        phone.calls.add(.calendar)
        phone.set(day: 400)
        #expect(phone.worksAgain == nil, "the wrong day's number is gone")
    }

    @Test("Calls at the same time are all counted")
    func together() {
        let phone = Phone(), calls = phone.calls
        DispatchQueue.concurrentPerform(iterations: 8) { _ in Self.fill(calls, 500) }
        #expect(phone.worksAgain != nil)
    }

    @Test("Kept are the numbers of seven days and nothing else, and nothing once the account is gone")
    func stored() throws {
        let phone = Phone()
        func kept() -> [String: Any] { UserDefaults.standard.dictionaryRepresentation().filter { $0.key.contains(phone.id) } }
        for day in 0..<10 {
            phone.set(day: day)
            Self.fill(phone.calls, day + 1)
        }
        phone.calls.add(.mail)
        #expect(kept().count == 2)
        let numbers = try #require(kept().first { $0.key.contains("calendar") }?.value as? [String: Int])
        #expect(numbers.values.sorted() == Array(4...10))
        GoogleAssistantCalls.forget(accountId: phone.id)
        #expect(kept().isEmpty)
    }

    // MARK: - The connection

    typealias Wire = GoogleAssistantConnectionTests

    @Test("The last call goes out; the next one isn't sent, and what is under way still is")
    func connection() async throws {
        let server = Wire.Server { _ in Wire.answer(#"{"structuredContent":{}}"#) }
        defer { server.http.close() }
        Self.fill(server.calls, GoogleAssistantCalls.limit - 1)
        #expect(await Wire.failure(server) == nil)
        for tool in Wire.Tool.allCases where tool.permission == .calendar {
            guard case .usedUp(.calendar, _)? = await Wire.failure(server, tool) as? GoogleAssistantError else {
                Issue.record("\(tool) was not refused")
                continue
            }
        }
        #expect(server.sent.count == 1)
        #expect(server.tokens.withLock { $0.count } == 1, "nothing is asked of the sign-in either")
        #expect(await Wire.failure(server, .trashMessage) == nil, "mail has a number of its own")
        _ = try await server.connection.finishing().call(.getEvent, arguments: [:]) { _ in nil }
        #expect(server.sent.count == 3)
    }

    @Test("What is under way has an end too, also at a server that always fails")
    func reserve() async {
        let server = Wire.Server { _ in .status(503) }
        defer { server.http.close() }
        Self.fill(server.calls, GoogleAssistantCalls.limit + GoogleAssistantCalls.reserve - 2)
        func read() async -> GoogleAssistantError? {
            do {
                _ = try await server.connection.finishing().call(.getEvent, arguments: [:]) { _ in nil }
                return nil
            } catch { return error as? GoogleAssistantError }
        }
        for _ in 0..<2 { #expect(await read() == .refused(503)) }
        for _ in 0..<3 {
            guard case .usedUp(.calendar, _)? = await read() else {
                Issue.record("sent past the reserve")
                continue
            }
        }
        #expect(server.sent.count == 2)
        #expect(GoogleAssistantCalls.reserve == 100)
    }

    @Test("Calls at the same time are counted one by one, as many as the server sees")
    func parallelRequests() async {
        let server = Wire.Server { number in number % 3 == 0 ? .status(401) : Wire.answer(#"{"structuredContent":{}}"#) }
        defer { server.http.close() }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<40 { group.addTask { _ = await Wire.failure(server) } }
        }
        let key = "assistantCalls.\(GoogleAssistantPermission.calendar.rawValue).\(server.calls.accountId)"
        let counted = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int])?.values.reduce(0, +)
        #expect(server.sent.count > 40, "control: some went out twice")
        #expect(counted == server.sent.count)
    }

    @Test("Every request counts, also a failed one and one sent again with a new token")
    func countsRequests() async {
        let server = Wire.Server { number in
            switch number {
            case 1: .status(401)
            case 2: Wire.answer(#"{"structuredContent":{}}"#)
            default: .status(503)
            }
        }
        defer { server.http.close() }
        Self.fill(server.calls, GoogleAssistantCalls.limit - 3)
        #expect(await Wire.failure(server) == nil)
        #expect(server.calls.usedUpUntil(.calendar) == nil, "two of three")
        #expect(await Wire.failure(server) as? GoogleAssistantError == .refused(503))
        #expect(server.calls.usedUpUntil(.calendar) != nil)
    }
}

@Suite("The assistant's tools at the limit of calls to Google", .serialized, .processGlobalState)
@MainActor
struct AssistantCalendarCallLimitTests {
    typealias Switch = AssistantCalendarSwitchTests
    typealias Google = GoogleAssistantCalendarProviderTests

    /// A change that has ended keeps its row, which the user was told about and the queue doesn't send.
    static func nothingWaits(_ f: Switch.Fixture) async throws -> Bool {
        try await Switch.rows(f).allSatisfy { $0.status == PendingStatus.failed.rawValue }
    }

    @Test("No tool sends anything, and the assistant hears why and until which day", arguments: Switch.Tool.allCases)
    func tools(_ tool: Switch.Tool) async throws {
        try await Self.refuses(tool, calendar: "primary")
    }

    @Test("So it is for a change to an event whose calendar the app doesn't know", arguments: [Switch.Tool.edit, .delete, .deleteDates])
    func unknownCalendar(_ tool: Switch.Tool) async throws {
        try await Self.refuses(tool, calendar: nil)
    }

    private static func refuses(_ tool: Switch.Tool, calendar: String?) async throws {
        try await Switch.with("limit-\(tool)") { f in
            let calls = GoogleAssistantCalls(accountId: f.id)
            GoogleAssistantCallsTests.fill(calls)
            let until = try #require(calls.usedUpUntil(.calendar))
            Switch.confirm(f.chat)
            let said = try await Switch.run(tool, f, chat: f.chat, calendar: calendar)
            #expect(f.server.sent.isEmpty)
            #expect(await f.ownCalls.isEmpty, "never the account's own calendar instead")
            let reason = try #require(GoogleAssistantError.usedUp(.calendar, until: until).errorDescription)
            #expect(said.contains(reason), "\(said)")
            #expect(!said.contains("could not find"), "\(said)")
            if tool.isChange { #expect(said.contains("othing was changed"), "\(said)") }
            #expect(try await Self.nothingWaits(f))
        }
    }

    @Test("Only an event that may not be there is told as not found; any other reason is given")
    func notRead() {
        func said(_ error: (any Error)?) -> String { CalendarToolHelpers.eventNotRead(tool: "calendar_event_edit", eventId: "7", because: error) }
        for error: (any Error)? in [GoogleAssistantError.toolFailed, GoogleCalendarError.eventNotFound, nil] {
            #expect(said(error).contains("could not find event with id '7'"), "\(said(error))")
        }
        #expect(said(GoogleAssistantError.signInNeeded).contains("nothing was changed, because"))
        #expect(!said(GoogleAssistantError.signInNeeded).contains("could not find"))
    }

    @Test("The user's tap under a question that is open still makes the change", arguments: [Switch.Tool.create, .edit, .delete])
    func answers(_ tool: Switch.Tool) async throws {
        try await Switch.with("limit-answer-\(tool)", asks: true) { f in
            Switch.confirm(f.chat)
            let tap = f.chat.onCard
            f.chat.onCard = { card in
                if card.question != nil { GoogleAssistantCallsTests.fill(GoogleAssistantCalls(accountId: f.id)) }
                tap(card)
            }
            let said = try await Switch.run(tool, f, chat: f.chat)
            #expect(said.contains("successfully"), "\(said)")
            #expect(f.choices == ["ALLOW_ONCE"])
        }
    }

    @Test("A change that meets the limit ends there: nothing was changed, and it isn't tried again", arguments: [Switch.Tool.create, .edit, .delete])
    func lastStep(_ tool: Switch.Tool) async throws {
        typealias Delete = AssistantCalendarDeleteTests
        // As many calls as the tool sends before the change itself.
        var before = 0
        try await Delete.with("limit-control-\(tool)", Delete.Calendar()) { f in
            #expect(try await Switch.run(tool, f, chat: f.chat).contains("successfully"))
            before = try #require(f.server.sent.firstIndex { $0.tool == tool.write })
        }
        try await Delete.with("limit-last-\(tool)", Delete.Calendar()) { f in
            let calls = GoogleAssistantCalls(accountId: f.id)
            GoogleAssistantCallsTests.fill(calls, GoogleAssistantCalls.limit - before)
            let said = try await Switch.run(tool, f, chat: f.chat)
            #expect(f.server.sent.count == before && f.writes(tool) == 0)
            let until = try #require(calls.usedUpUntil(.calendar))
            let reason = try #require(GoogleAssistantError.usedUp(.calendar, until: until).errorDescription)
            #expect(said.contains(reason) && !said.contains("successfully"), "\(said)")
            #expect(f.chat.cards.count == 1, "for a delete the only card would have been Google's question")
            let card = try #require(f.chat.cards.last), shown = Switch.shows(card)
            #expect(shown.first?.hasPrefix("Failed to ") == true && shown.last == "Nothing was changed, because \(reason).", "\(shown)")
            #expect(try await Self.nothingWaits(f))
            GoogleAssistantCalls.forget(accountId: f.id)
            await AccountManager.shared.drainCalendarQueue()
            #expect(f.server.sent.count == before)
            #expect(await f.ownCalls.isEmpty)
        }
    }

    @Test("Finding out how a sent change ended has an end too, and goes on when calls are left again")
    func readsBackEnd() async throws {
        let reads = Mutex(0), isBack = Mutex(false)
        try await Switch.with("limit-end") { f in
            f.server.http.register(path: "calendarmcp.googleapis.com/mcp/v1", method: "POST") { request in
                let body = request.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
                guard !body.contains("delete_event") else { return GoogleAssistantCallsTests.Wire.answer(#"{"resultType":"later"}"#) }
                reads.withLock { $0 += 1 }
                return isBack.withLock { $0 } ? GoogleAssistantCallsTests.Wire.answer(Google.gone) : .status(503)
            }
            let calls = GoogleAssistantCalls(accountId: f.id)
            let outcome = try await AccountManager.shared.makeCalendarChanges([CalendarNeverWaitsTests.op(.delete, account: f.id)], timeoutSeconds: 1)
            #expect(outcome.allSatisfy { CalendarNeverWaitsTests.isUnknown($0) }, "\(outcome)")
            GoogleAssistantCalls.forget(accountId: f.id)
            GoogleAssistantCallsTests.fill(calls, GoogleAssistantCalls.limit + GoogleAssistantCalls.reserve - 3)
            reads.withLock { $0 = 0 }
            for _ in 0..<12 { await AccountManager.shared.drainCalendarQueue() }
            #expect(reads.withLock { $0 } == 3)
            #expect(try await Switch.rows(f).map(\.failureKind) == [nil], "it stays to be read")
            isBack.withLock { $0 = true }
            GoogleAssistantCalls.forget(accountId: f.id)
            await AccountManager.shared.drainCalendarQueue()
            #expect(try await Switch.rows(f).map(\.failureKind) == [.made])
        }
    }

    @Test("How a sent change ended is still found out", arguments: [true, false])
    func readsBack(atOnce: Bool) async throws {
        let reads = Mutex(false)
        try await Switch.with("limit-back-\(atOnce)", answers: { call in
            switch call.tool {
            case "delete_event": #"{"resultType":"later"}"#
            case "get_event": reads.withLock { $0 } ? Google.gone : #"{"resultType":"later"}"#
            default: nil
            }
        }) { f in
            reads.withLock { $0 = atOnce }
            GoogleAssistantCallsTests.fill(GoogleAssistantCalls(accountId: f.id), GoogleAssistantCalls.limit - 1)
            let outcome = try await AccountManager.shared.makeCalendarChanges([CalendarNeverWaitsTests.op(.delete, account: f.id)], timeoutSeconds: 1)
            if atOnce {
                #expect(outcome.allSatisfy { $0.isMade }, "\(outcome)")
            } else {
                #expect(outcome.allSatisfy { CalendarNeverWaitsTests.isUnknown($0) }, "\(outcome)")
                reads.withLock { $0 = true }
                await AccountManager.shared.drainCalendarQueue()
                #expect(try await Switch.rows(f).map(\.failureKind) == [.made])
            }
            #expect(f.server.sent.count { $0.tool == "delete_event" } == 1)
        }
    }
}
