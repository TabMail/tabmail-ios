/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

// INVARIANT (#2196): a listing of days says which of them an event covers.
//
//  * An event that began before the first requested day stands on that first day.
//  * The row of an event over several days names the day it begins and the day it ends, in the
//    Thunderbird add-on's words; a one-day event's row is as it always was.
//  * An event that was over when the first requested day began is not listed, and not counted.
//
// The real `calendar_read` and `calendar_search` over a mock calendar that returns what it is
// given, with the listing's zone west of UTC, on it, and east of it.
@MainActor
@Suite("A calendar listing says which days an event covers", .serialized, .processGlobalState)
struct CalendarEventUnderWayTests {

    enum Tool: String, CaseIterable, Sendable { case read, search }
    nonisolated static let zones = ["America/Vancouver", "UTC", "Pacific/Auckland"]

    /// Days and times around today in one zone.
    struct Clock {
        let zone: TimeZone
        private let today: Date
        private let calendar: Calendar

        init(_ id: String) throws {
            zone = try #require(TimeZone(identifier: id))
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = zone
            calendar = gregorian
            today = gregorian.startOfDay(for: Date())
        }

        func at(_ offset: Int, _ hour: Int = 0) throws -> Date {
            let day = try #require(calendar.date(byAdding: .day, value: offset, to: today))
            return try #require(calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day))
        }
        func text(_ date: Date, _ format: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = format
            return formatter.string(from: date)
        }
        func day(_ offset: Int) throws -> String { text(try at(offset, 12), "yyyy-MM-dd") }
        func header(_ offset: Int) throws -> String { "date: " + text(try at(offset, 12), "EEEE, MMMM d, yyyy") }

        /// All day from `first` to `last`, both included; stored with the day after as its end.
        func allDay(_ title: String, _ first: Int, _ last: Int) throws -> GCalEvent {
            Self.event(title, GCalDateTime(dateTime: nil, date: try day(first), timeZone: nil),
                       GCalDateTime(dateTime: nil, date: try day(last + 1), timeZone: nil))
        }
        func timed(_ title: String, _ first: Int, _ from: Int, _ last: Int, _ to: Int, rule: [String]? = nil) throws -> GCalEvent {
            let utc = ISO8601DateFormatter()
            return Self.event(title, GCalDateTime(dateTime: utc.string(from: try at(first, from)), date: nil, timeZone: nil),
                              GCalDateTime(dateTime: utc.string(from: try at(last, to)), date: nil, timeZone: nil), rule)
        }
        /// A start alone, as a CalDAV event with neither an end nor a length gives it.
        func noEnd(_ title: String, _ offset: Int, _ hour: Int) throws -> GCalEvent {
            Self.event(title, GCalDateTime(dateTime: ISO8601DateFormatter().string(from: try at(offset, hour)), date: nil, timeZone: nil), nil)
        }
        private static func event(_ title: String, _ start: GCalDateTime, _ end: GCalDateTime?, _ rule: [String]? = nil) -> GCalEvent {
            GCalEvent(
                id: "evt-\(title)", summary: "Trip \(title)", location: nil, description: nil, start: start, end: end,
                attendees: nil, organizer: nil, recurrence: rule, transparency: nil, status: "confirmed",
                htmlLink: nil, created: nil, updated: nil)
        }
    }

    /// The answer for today and tomorrow, or for `from` to `to`.
    private func answer(_ tool: Tool, _ clock: Clock, _ events: [GCalEvent], from: String? = nil, to: String? = nil) async throws -> String {
        var arguments: [String: JSONValue] = [
            "from_date": .string(try from ?? clock.day(0)), "to_date": .string(try to ?? clock.day(1)),
            "timezone": .string(clock.zone.identifier),
        ]
        if tool == .search { arguments["query"] = .string("Trip") }
        var output = ""
        try await CalendarUnreadCalendarTests().withCalendars(accounts: 1) { fixture in
            await fixture.mockA.setListEventsResult(events)
            output = tool == .read
                ? try await CalendarReadTool().execute(arguments: arguments)
                : try await CalendarSearchTool().execute(arguments: arguments)
        }
        return output
    }

    /// The headers and rows of an answer, in order, without the zone lines and the ids.
    private func rows(_ output: String) -> [String] {
        output.split(separator: "\n").filter { !$0.hasPrefix("timezone: ") }
            .map { String($0.split(separator: "\t")[0]) }
    }

    @Test("an event already under way stands on the first requested day, with its dates", arguments: Tool.allCases, zones)
    func underWay(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let output = try await answer(tool, c, [try c.timed("t", -5, 10, 2, 17), try c.allDay("a", -5, 2)])
        #expect(rows(output) == [
            try c.header(0),
            "All day, \(try c.day(-5)) to \(try c.day(2)): Trip a",
            "\(try c.day(-5)) 10:00 (10 a.m.) - \(try c.day(2)) 17:00 (5 p.m.): Trip t",
        ], "\(output)")
    }

    @Test("and one that ends on that day", arguments: Tool.allCases, zones)
    func endsOnFirstDay(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let output = try await answer(tool, c, [try c.allDay("a", -1, 0), try c.timed("t", -1, 22, 0, 1)])
        #expect(rows(output) == [
            try c.header(0),
            "All day, \(try c.day(-1)) to \(try c.day(0)): Trip a",
            "\(try c.day(-1)) 22:00 (10 p.m.) - \(try c.day(0)) 01:00 (1 a.m.): Trip t",
        ], "\(output)")
    }

    @Test("an event that was over when the first day began is not listed", arguments: Tool.allCases, zones)
    func over(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let gone = [try c.allDay("a", -3, -1), try c.allDay("b", -1, -1), try c.timed("t", -1, 22, 0, 0), try c.timed("u", -1, 9, -1, 10)]
        #expect(rows(try await answer(tool, c, gone + [try c.allDay("c", 0, 0)])) == [try c.header(0), "All day: Trip c"])
        let nothing = try await answer(tool, c, gone)
        #expect(nothing.hasPrefix("No calendar events found "), "\(nothing)")
    }

    @Test("an event that begins on a requested day stays there, with its dates when it ends on another", arguments: Tool.allCases, zones)
    func beginsInRange(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let output = try await answer(tool, c, [try c.timed("t", 0, 20, 1, 9), try c.allDay("a", 1, 3)])
        #expect(rows(output) == [
            try c.header(0),
            "\(try c.day(0)) 20:00 (8 p.m.) - \(try c.day(1)) 09:00 (9 a.m.): Trip t",
            try c.header(1),
            "All day, \(try c.day(1)) to \(try c.day(3)): Trip a",
        ], "\(output)")
    }

    @Test("a one-day event's row is as before, also when it ends at midnight or has no length", arguments: Tool.allCases, zones)
    func oneDay(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let output = try await answer(tool, c, [try c.timed("m", 0, 20, 1, 0), try c.timed("z", 0, 0, 0, 0), try c.allDay("a", 0, 0)])
        #expect(rows(output) == [
            try c.header(0),
            "All day: Trip a",
            "00:00 (12 a.m.) - 00:00 (12 a.m.): Trip z",
            "20:00 (8 p.m.) - 00:00 (12 a.m.): Trip m",
        ], "\(output)")
    }

    @Test("all-day events lead the day, then those under way, then by the clock", arguments: Tool.allCases, zones)
    func order(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let events = [
            try c.timed("late", 0, 18, 0, 19), try c.timed("under-way", -2, 23, 1, 9), try c.timed("early", 0, 8, 0, 9),
            try c.allDay("today", 0, 0), try c.allDay("a", -2, 0),
        ]
        let expected = ["a", "today", "under-way", "early", "late"]
        let output = try await answer(tool, c, events)
        #expect(rows(output).dropFirst().map { $0.components(separatedBy: "Trip ").last } == expected, "\(output)")
        // The fetch hands its events over by their start; the listing puts them in order whatever order it gets.
        let listed = CalendarToolHelpers.formatGroupedSummary(
            events.map { (event: $0, accountId: "a", calendarId: "c", accessRole: nil) }, timeZone: c.zone, from: try c.at(0))
        #expect(rows(listed).dropFirst().map { $0.components(separatedBy: "Trip ").last } == expected, "\(listed)")
    }

    @Test("a range that starts at a time of day places events by its day", arguments: Tool.allCases, zones)
    func startsAtATime(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let output = try await answer(
            tool, c, [try c.timed("t", -1, 9, 0, 18), try c.timed("n", 1, 9, 1, 10)],
            from: "\(try c.day(0))T14:00:00", to: "\(try c.day(1))T12:00:00")
        #expect(rows(output) == [
            try c.header(0), "\(try c.day(-1)) 09:00 (9 a.m.) - \(try c.day(0)) 18:00 (6 p.m.): Trip t",
            try c.header(1), "09:00 (9 a.m.) - 10:00 (10 a.m.): Trip n",
        ], "\(output)")
    }

    @Test("an event with a time is listed only for hours it is in, whatever the calendar gives", arguments: Tool.allCases, zones)
    func onlyItsHours(tool: Tool, zone: String) async throws {
        let c = try Clock(zone)
        let output = try await answer(tool, c, [
            try c.timed("ends-then", 0, 8, 0, 9), try c.timed("over", 0, 7, 0, 7), try c.timed("moment", 0, 9, 0, 9), try c.timed("long", -1, 9, 0, 10),
            try c.timed("in", 0, 10, 0, 11), try c.timed("starts-then", 0, 12, 0, 13), try c.timed("moment-after", 0, 12, 0, 12),
            try c.noEnd("open-before", -1, 9), try c.noEnd("open", 0, 11),
        ], from: "\(try c.day(0))T09:00:00", to: "\(try c.day(0))T12:00:00")
        #expect(rows(output).dropFirst().map { $0.components(separatedBy: "Trip ").last } == ["long", "moment", "in", "open"], "\(output)")
    }

    @Test("a repeating event whose occurrences are not known keeps its own first date", arguments: Tool.allCases)
    func occurrencesNotKnown(tool: Tool) async throws {
        let c = try Clock("America/Vancouver")
        var series = try c.timed("s", -40, 9, -40, 10, rule: ["RRULE:FREQ=HOURLY"])
        series.occurrencesNotListed = true
        let output = try await answer(tool, c, [series])
        #expect(output.contains(try c.header(-40)), "\(output)")
        #expect(output.contains(CalendarToolHelpers.occurrencesNotListedNote), "\(output)")
    }

    @Test("an event opens by its start with hundreds of others in the two days before it")
    func opensAfterManyOthers() async throws {
        let c = try Clock("UTC")
        let earlier = try (0..<400).map { try c.timed("\($0)", -1, 9, -1, 10) }
        try await CalendarUnreadCalendarTests().withCalendars(accounts: 1) { fixture in
            await fixture.mockA.setListEventsResult(earlier + [try c.timed("asked", 0, 9, 0, 10)])
            let output = try await CalendarEventReadTool().execute(
                arguments: ["start_iso": .string("\(try c.day(0))T09:00:00"), "timezone": .string("UTC")])
            #expect(output.contains("title: Trip asked"), "\(output)")
        }
    }

    @Test("an event that was over takes no place on a page of a search")
    func overIsNotCounted() async throws {
        let c = try Clock("UTC")
        let matches = try (0..<100).map { try c.timed("\($0)", 0, 9, 0, 10) }
        let output = try await answer(.search, c, [try c.allDay("gone", -1, -1)] + matches)
        #expect(!output.contains("--- Page"), "\(output.suffix(200))")
        #expect(rows(output).count == 101)
    }

    @Test("an event under way keeps its place on a later page of a search")
    func laterPage() throws {
        let c = try Clock("UTC")
        let events = try (0...100).map { try c.timed("\($0)", -2, 9, 1, 10) }
        let entries: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] =
            events.map { (event: $0, accountId: "", calendarId: "", accessRole: nil) }
        let output = CalendarSearchTool().paginateAndFormat(
            events: entries, calendarNames: [:], pageIndex: 2, timeZone: c.zone, from: try c.at(0))
        #expect(output.contains(try c.header(0)), "\(output)")
        #expect(output.contains("Trip 100"), "\(output)")
    }
}
