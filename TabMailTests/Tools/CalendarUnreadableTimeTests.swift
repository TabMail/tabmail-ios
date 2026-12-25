/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// A start or end the calendar tools can't read ("tomorrow") must not reach the card: the user would say yes to it, the
// calendar would leave it out, and the assistant would read "updated". What can be read is written as before.

@Suite("A start or end that can't be read is refused before the card", .serialized, .processGlobalState)
@MainActor
struct CalendarUnreadableTimeTests {
    typealias Edit = CalendarEditNoChangeTests
    nonisolated static let calendars = [AccountProvider.outlook, .icloud, .gmail]
    static let zone = AllDaySpelling.label
    static let start = GraphFixture.onDevice(days: 0, hour: 23).addingTimeInterval(1_800)
    static let timed = GoogleAssistantCalendarProviderTests.event(start: start)
    static let allDay = """
        {"id":"event-1","summary":"Offsite","status":"confirmed","start":{"date":"\(AllDaySpelling.day)"},"end":{"date":"\(AllDaySpelling.nextDay)"}}
        """

    private static func times(_ start: String, _ end: String, allDay: Bool? = nil) -> [String: JSONValue] {
        var args: [String: JSONValue] = ["start_iso": .string(start), "end_iso": .string(end), "timezone": .string(zone)]
        if let allDay { args["all_day"] = .bool(allDay) }
        return args
    }

    @Test("Refused: no card, nothing queued, nothing written, and the assistant is told the form", arguments: calendars, [false, true])
    func refused(provider: AccountProvider, isAllDay: Bool) async throws {
        try await Edit.with(provider, event: isAllDay ? Self.allDay : Self.timed) { id, pool, calendar, chat in
            for value in ["tomorrow", "11:00", "next Tuesday"] {
                for key in ["start_iso", "end_iso"] {
                    for stated in [nil, isAllDay] {
                        var args: [String: JSONValue] = ["title": .string("Lunch"), key: .string(value)]
                        if let stated { args["all_day"] = .bool(stated) }
                        let (ok, error) = try Edit.answer(try await Edit.edit(args, account: id, pool: pool, chat: chat))
                        #expect(ok == false && error.contains("NOT changed"), "\(key) '\(value)': \(error)")
                        #expect(!error.contains(value), "repeats the value: \(error)")
                    }
                }
            }
            #expect(chat.cards.isEmpty)
            #expect(await calendar.writeCount == 0)
            #expect(try await pool.read { try PendingCalendarOperation.fetchCount($0) } == 0)
        }
    }

    /// Before, the card had a line with nothing behind it, an empty title wiped the title in Google and Outlook, and an
    /// empty availability made a free meeting busy.
    @Test("An empty title, start, end or availability beside a new place is as if left out: the card says only the place, and only it is sent",
          arguments: calendars, [false, true])
    func emptyIsLeftOut(provider: AccountProvider, isAllDay: Bool) async throws {
        try await Edit.with(provider, event: isAllDay ? Self.allDay : Self.timed) { id, pool, calendar, chat in
            var forms: [[String: JSONValue]] = ["title", "start_iso", "end_iso", "transparency"].flatMap { [[$0: .string("")], [$0: .string(" ")]] }
            forms.append(Edit.allEmpty)
            for form in forms {
                _ = try await Edit.edit(form.merging(["location": .string("Room 2")]) { $1 }, account: id, pool: pool, chat: chat)
            }
            let written = await calendar.updatedEvents.map(\.event)
            #expect(chat.cards.count == forms.count && written.count == forms.count, "\(chat.cards.count) cards, \(written.count) writes")
            for card in chat.cards { #expect(card.calendarEvents.first?.changes == ["location → Room 2"]) }
            for event in written {
                #expect(event.location == "Room 2" && event.summary == nil && event.transparency == nil, "\(event)")
                #expect(event.startDateTime == nil && event.startDate == nil && event.endDateTime == nil && event.endDate == nil)
            }
        }
    }

    @Test("An empty place or description clears it: the card says so, and each calendar is told", arguments: calendars)
    func emptyTextClears(provider: AccountProvider) async throws {
        try await Edit.with(provider, event: Self.timed) { id, pool, calendar, chat in
            for key in ["location", "description"] {
                _ = try await Edit.edit([key: .string("")], account: id, pool: pool, chat: chat)
            }
            #expect(chat.cards.map { $0.calendarEvents.first?.changes } == [["location → (cleared)"], ["description → (cleared)"]])
            let written = await calendar.updatedEvents.map(\.event)
            #expect(written.map(\.location) == ["", nil] && written.map(\.description) == [nil, ""])
        }
        var patch = GCalEventInput()
        (patch.location, patch.description) = ("", "")
        switch provider {
        case .outlook:
            let sent = ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }).toGraphEventJSON(patch)
            #expect((sent["location"] as? [String: Any])?["displayName"] as? String == "" && sent["body"] != nil, "\(sent)")
        case .icloud:
            let ics = ["BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:one@example.com", "DTSTART:20990520T170000Z", "DTEND:20990520T180000Z",
                       "SUMMARY:Planning", "LOCATION:Room 1", "DESCRIPTION:Agenda", "END:VEVENT", "END:VCALENDAR", ""].joined(separator: "\r\n")
            let merged = try CalDAVProvider.mergePatchIntoICS(ics, patch: patch)
            #expect(merged.contains("SUMMARY:Planning") && !merged.contains("LOCATION") && !merged.contains("DESCRIPTION"), "\(merged)")
        default:
            let sent = patch.toJSON()
            #expect(sent["location"] as? String == "" && sent["description"] as? String == "", "\(sent)")
        }
    }

    @Test("Every form that can be read is asked about and written: with and without seconds, Z, an offset, a date alone", arguments: calendars)
    func timedForms(provider: AccountProvider) async throws {
        let end = Self.start.addingTimeInterval(3_600)
        let zone = try #require(TimeZone(identifier: Self.zone))
        let midnight = try #require(CalendarToolHelpers.toolInstant(AllDaySpelling.day, timeZone: zone))
        try await Edit.with(provider, event: Self.timed) { id, pool, calendar, chat in
            var expected: [(Date, Date)] = []
            for spelling in StartSpelling.allCases {
                _ = try await Edit.edit(Self.times(spelling.spell(Self.start, label: Self.zone), spelling.spell(end, label: Self.zone)), account: id, pool: pool, chat: chat)
                expected.append((Self.start, end))
            }
            _ = try await Edit.edit(Self.times(AllDaySpelling.day, "\(AllDaySpelling.day)T01:00"), account: id, pool: pool, chat: chat)
            expected.append((midnight, midnight.addingTimeInterval(3_600)))
            let written = await calendar.updatedEvents.map(\.event)
            #expect(chat.cards.count == expected.count && written.count == expected.count, "\(chat.cards.count) cards, \(written.count) writes")
            for (event, times) in zip(written, expected) {
                #expect(event.startDateTime.flatMap(Date.fromISO8601) == times.0 && event.endDateTime.flatMap(Date.fromISO8601) == times.1,
                        "\(event.startDateTime ?? "nil") to \(event.endDateTime ?? "nil")")
            }
        }
    }

    @Test("An all-day event still takes a date alone, one at midnight, and one with a time and an offset when all_day is stated", arguments: calendars)
    func allDayForms(provider: AccountProvider) async throws {
        let (day, next) = ("2099-06-10", "2099-06-11")
        try await Edit.with(provider, event: Self.allDay) { id, pool, calendar, chat in
            var forms = ["", "T00:00:00", " 00:00"].map { Self.times(day + $0, next + $0) }
            forms += [Self.times(day, next, allDay: true)] + AllDaySpelling.allCases.map { Self.times($0.spell(day), $0.spell(next), allDay: true) }
            for form in forms { _ = try await Edit.edit(form, account: id, pool: pool, chat: chat) }
            let written = await calendar.updatedEvents.map(\.event)
            #expect(chat.cards.count == forms.count && written.count == forms.count, "\(chat.cards.count) cards, \(written.count) writes")
            for event in written { #expect(event.startDate == day && event.endDate == next, "\(event.startDate ?? "nil")") }
        }
    }
}
