/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

// `calendar_read` and `calendar_search` show a repeating event in the same words, its rule included, whatever calendar
// it is in; and so does an opened date of it (ADR-IOS-132). The assistant can't know which list says less. The
// assistant's own Google calendar has the same tests in `AssistantCalendarSwitchTests`.

@Suite("The calendar lists show how often an event repeats", .serialized, .processGlobalState)
struct CalendarListRuleTests {

    enum Service: String, CaseIterable, Sendable { case google, outlook, iCloud }

    /// The lines of both lists that show a repeating event.
    private static func rows(_ from: Date, _ to: Date, query: String) async throws -> (read: [Substring], search: [Substring]) {
        let range: [String: JSONValue] = [
            "from_date": .string(GraphFixture.naive(from)), "to_date": .string(GraphFixture.naive(to)), "timezone": .string("UTC")]
        func repeating(_ said: String) -> [Substring] { said.split(separator: "\n").filter { $0.contains("(↻") } }
        return (repeating(try await CalendarReadTool().execute(arguments: range)),
                repeating(try await CalendarSearchTool().execute(arguments: range.merging(["query": .string(query)]) { $1 })))
    }

    /// Runs `body` with `provider` as the calendar of the only account.
    private static func with(_ provider: any CalendarProvider, id: String, _ body: () async throws -> Void) async throws {
        let db = try CalendarQueueTestDatabase(accountId: id)
        await AccountManager.shared.registerCalendarProviderForTesting(accountId: id, provider: provider)
        var failure: Error?
        do { try await body() } catch { failure = error }
        await AccountManager.shared.unregisterCalendarProviderForTesting(accountId: id)
        db.finish()
        if let failure { throw failure }
    }

    private static func google(_ http: FakeHTTP.Scenario) -> GoogleCalendarProvider {
        @Sendable func event(_ id: String, _ start: Date, _ more: String) -> String {
            """
            {"id":"\(id)","summary":"Standup","status":"confirmed","start":{"dateTime":"\(GraphFixture.rfc3339(start))","timeZone":"UTC"},\
            "end":{"dateTime":"\(GraphFixture.rfc3339(start.addingTimeInterval(1_800)))","timeZone":"UTC"},\(more)}
            """
        }
        http.register(path: "/calendarList", method: "GET", response: .json(
            raw: #"{"items":[{"id":"primary","summary":"Work","primary":true,"selected":true,"accessRole":"owner"}]}"#))
        http.register(path: "/calendars/primary/events", method: "GET") { request in
            switch request.url.lastPathComponent {
            case "events":
                let dates = [GraphFixture.start, GraphFixture.occurrenceStart].enumerated()
                    .map { event("series-1_\($0.offset)", $0.element, #""recurringEventId":"series-1""#) }
                return .json(raw: #"{"items":[\#(dates.joined(separator: ","))]}"#)
            case "series-1": return .json(raw: event("series-1", GraphFixture.start, #""recurrence":["RRULE:FREQ=WEEKLY"]"#))
            default: return .json(raw: event("series-1_0", GraphFixture.start, #""recurringEventId":"series-1""#))
            }
        }
        return GoogleCalendarProvider(accessToken: { _ in "test-token" }, session: http.session)
    }

    private static func outlook(_ http: FakeHTTP.Scenario) -> ExchangeCalendarProvider {
        FakeGraphCalendar([
            GraphFixture.event(id: "ser-1", recurring: true),
            GraphFixture.event(id: "ser-1-occ-1", start: GraphFixture.start, seriesMasterId: "ser-1"),
            GraphFixture.event(id: "ser-1-occ-2", start: GraphFixture.occurrenceStart, seriesMasterId: "ser-1"),
        ]).install(on: http)
        http.register(path: "/v1.0/me/calendars", method: "GET", response: .json(
            raw: #"{"value":[{"id":"primary","name":"Calendar","isDefaultCalendar":true,"color":"auto"}]}"#))
        return ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session)
    }

    @Test("Both lists give the same row with the rule for the same repeating event, and an opened date gives the rule too",
          arguments: Service.allCases)
    func sameRow(_ service: Service) async throws {
        let id = "list-rule-\(service.rawValue)", http = FakeHTTP.Scenario()
        defer { http.close() }
        // `first` and `second` are the two dates of the series the lists are asked for, a day to spare on either side.
        func check(calendar: String, query: String, first: Date = GraphFixture.start, second: Date = GraphFixture.occurrenceStart) async throws {
            let rows = try await Self.rows(first.addingTimeInterval(-86_400), second.addingTimeInterval(86_400), query: query)
            #expect(rows.read.count == 2 && rows.read == rows.search, "\(rows)")
            #expect(rows.read.allSatisfy { $0.contains(#"(↻ {"freq":"WEEKLY""#) }, "\(rows.read)")
            let row = try #require(rows.read.first)
            let event = try #require(CalDAVToolWire.eventIds(in: String(row)).first)
            let rule = try #require(row.firstMatch(of: /\(↻ (\{.*?\})\)/)?.1)
            let translator = ChatIdTranslator.createIsolated()
            // The assistant knows an event by its number.
            let number = try #require(CalDAVToolWire.eventIds(in: await translator.processToolOutputForLLM("event_id: \(event)")).first)
            await translator.cacheEventDetail(
                realId: String(event.dropFirst(id.count + 1)), accountId: id, calendarId: calendar, calendarName: "Work", title: "Standup",
                startDate: nil, endDate: nil, isAllDay: false, location: nil, notes: nil, attendees: [], isRecurring: true,
                recurrenceRule: nil, availability: "busy", htmlLink: nil)
            let opened = try await CalendarEventReadTool(
                context: ToolContext(db: try TestDatabase.make(), translator: translator, deviceZone: .gmt)
            ).execute(arguments: ["event_id": .string(number)])
            #expect(opened.contains("recurring: yes\nrecurrence: \(rule)"), "\(opened)")
        }
        switch service {
        case .google: try await Self.with(Self.google(http), id: id) { try await check(calendar: "primary", query: "Standup") }
        case .outlook: try await Self.with(Self.outlook(http), id: id) { try await check(calendar: "primary", query: "Planning") }
        case .iCloud:
            let harness = try await CalDAVToolWire.makeHarness(accountId: id)
            defer { CalDAVToolWire.tearDown(harness) }
            // Its series is dated from New York's day, the other two from UTC's: the days differ for some hours of each day.
            let first = try harness.fixture.occurrence(2), second = try harness.fixture.occurrence(3)
            // Its rows carry the rule already.
            _ = try await Self.rows(first, second, query: "Standup")
            #expect(!harness.http.recordedCalls().contains { $0.method == "GET" && $0.url.hasSuffix(OccurrenceWireFixture.seriesPath) })
            try await check(calendar: OccurrenceWireFixture.calendarId, query: "Standup", first: first, second: second)
        }
    }

    @Test("A series that can't be read leaves its row with the mark alone, after one try, and the others with their rule")
    func oneSeriesFails() async throws {
        func event(_ id: String, series: String?, rule: [String]?) -> GCalEvent {
            GCalEvent(
                id: id, summary: id, location: nil, description: nil,
                start: GCalDateTime(dateTime: GraphFixture.rfc3339(GraphFixture.start), date: nil, timeZone: "UTC"),
                end: GCalDateTime(dateTime: GraphFixture.rfc3339(GraphFixture.start.addingTimeInterval(1_800)), date: nil, timeZone: "UTC"),
                attendees: nil, organizer: nil, recurrence: rule, transparency: nil, status: "confirmed", htmlLink: nil, created: nil,
                updated: nil, recurringEventId: series)
        }
        let provider = MockCalendarProvider()
        await provider.setListCalendarsResult([GCalCalendar(id: "primary", summary: "Work", primary: true, accessRole: "owner", backgroundColor: nil, selected: true)])
        await provider.setListEventsResult([event("Broken", series: "series-1", rule: nil), event("Whole", series: "series-2", rule: nil)])
        await provider.setEvents([event("series-2", series: nil, rule: ["RRULE:FREQ=MONTHLY"])])
        await provider.setGetEventThrows(GoogleCalendarError.httpError(503, nil))
        try await Self.with(provider, id: "list-rule-fails") {
            let rows = try await Self.rows(GraphFixture.start, GraphFixture.occurrenceStart, query: "e")
            for list in [rows.read, rows.search] {
                #expect(list.contains { $0.contains("Broken (↻)\t") }, "\(list)")
                #expect(list.contains { $0.contains(#"Whole (↻ {"freq":"MONTHLY"})"#) }, "\(list)")
                #expect(list.count == 2)
            }
            #expect(await provider.callLog.count { $0.contains("eventId:series-1") } == 2, "one try for each list")
        }
    }
}
