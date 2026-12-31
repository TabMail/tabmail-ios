/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

@Suite("CalendarToolHelpers Argument Parsing")
struct CalendarToolHelpersArgTests {

    @Test("stringArg extracts string value")
    func stringArgExtractsValue() {
        let args: [String: JSONValue] = ["title": .string("Meeting")]
        #expect(CalendarToolHelpers.stringArg(args, "title") == "Meeting")
    }

    @Test("stringArg returns empty for missing key")
    func stringArgMissingKey() {
        let args: [String: JSONValue] = [:]
        #expect(CalendarToolHelpers.stringArg(args, "title") == "")
    }

    @Test("stringArg returns empty for non-string value")
    func stringArgNonString() {
        let args: [String: JSONValue] = ["count": .int(5)]
        #expect(CalendarToolHelpers.stringArg(args, "count") == "")
    }

    @Test("stringArg trims whitespace")
    func stringArgTrims() {
        let args: [String: JSONValue] = ["title": .string("  Meeting  ")]
        #expect(CalendarToolHelpers.stringArg(args, "title") == "Meeting")
    }

    @Test("stringArgOpt returns nil for missing key")
    func stringArgOptMissing() {
        let args: [String: JSONValue] = [:]
        #expect(CalendarToolHelpers.stringArgOpt(args, "title") == nil)
    }

    @Test("stringArgOpt returns string for present key")
    func stringArgOptPresent() {
        let args: [String: JSONValue] = ["loc": .string("Room A")]
        #expect(CalendarToolHelpers.stringArgOpt(args, "loc") == "Room A")
    }

    @Test("stringArgOpt returns nil for non-string value")
    func stringArgOptNonString() {
        let args: [String: JSONValue] = ["count": .bool(true)]
        #expect(CalendarToolHelpers.stringArgOpt(args, "count") == nil)
    }

    @Test("boolArg extracts bool value")
    func boolArgExtractsValue() {
        let args: [String: JSONValue] = ["is_all_day": .bool(true)]
        #expect(CalendarToolHelpers.boolArg(args, "is_all_day") == true)
    }

    @Test("boolArg returns nil for missing key")
    func boolArgMissing() {
        let args: [String: JSONValue] = [:]
        #expect(CalendarToolHelpers.boolArg(args, "is_all_day") == nil)
    }

    @Test("boolArg returns nil for non-bool value")
    func boolArgNonBool() {
        let args: [String: JSONValue] = ["flag": .string("true")]
        #expect(CalendarToolHelpers.boolArg(args, "flag") == nil)
    }
}

@Suite("CalendarToolHelpers buildGCalEventInput")
struct CalendarToolHelpersBuildInputTests {

    /// The tool boundary reads a start one way: an offset spelling names the instant it spells, one
    /// without names the wall time in the edit's zone, and either is handed on spelled with that
    /// zone's offset, so its wall time is the instant's wall time in the zone it is labelled with.
    @Test("A start and end spelled with or without an offset are handed on at the instant they name, in the edit's zone",
          arguments: StartSpelling.allCases, ["America/Los_Angeles", "Pacific/Kiritimati", "UTC"])
    func spelledStartIsReadOnce(_ spelling: StartSpelling, _ zoneId: String) throws {
        let zone = try #require(TimeZone(identifier: zoneId))
        let start = try #require(Date.fromISO8601("2099-03-02T07:30:00Z"))
        let input = try CalendarToolHelpers.buildGCalEventInput([
            "start_iso": .string(spelling.spell(start, label: zoneId)),
            "end_iso": .string(spelling.spell(start.addingTimeInterval(1_800), label: zoneId)),
            "timezone": .string(zoneId),
        ], isAllDay: false)
        #expect(input.startDateTime == start.iso8601String(timeZone: zone))
        #expect(input.endDateTime == start.addingTimeInterval(1_800).iso8601String(timeZone: zone))
    }

    /// A timed start and end spelled as a bare date are midnight in the edit's zone, handed on
    /// spelled with that zone's offset.
    @Test("A timed start and end spelled as a bare date are midnight in the edit's zone",
          arguments: ["America/Los_Angeles", "Pacific/Kiritimati", "UTC"])
    func timedBareDateIsMidnightInZone(_ zoneId: String) throws {
        let zone = try #require(TimeZone(identifier: zoneId))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let start = try #require(cal.date(from: DateComponents(year: 2099, month: 3, day: 2)))
        let end = try #require(cal.date(from: DateComponents(year: 2099, month: 3, day: 3)))
        let input = try CalendarToolHelpers.buildGCalEventInput([
            "start_iso": .string("2099-03-02"),
            "end_iso": .string("2099-03-03"),
            "timezone": .string(zoneId),
        ], isAllDay: false)
        #expect(input.startDateTime == start.iso8601String(timeZone: zone))
        #expect(input.endDateTime == end.iso8601String(timeZone: zone))
        #expect(input.startDate == nil)
    }

    /// An all-day start and end are plain dates: the date spelled, whatever offset follows it.
    @Test("An all-day start and end spelled with a time and an offset keep the spelled dates",
          arguments: AllDaySpelling.allCases)
    func allDaySpelledDateIsKept(_ spelling: AllDaySpelling) throws {
        let input = try CalendarToolHelpers.buildGCalEventInput([
            "start_iso": .string(spelling.spell(AllDaySpelling.day)),
            "end_iso": .string(spelling.spell(AllDaySpelling.nextDay)),
            "timezone": .string(AllDaySpelling.label),
        ], isAllDay: true)
        #expect(input.startDate == AllDaySpelling.day)
        #expect(input.endDate == AllDaySpelling.nextDay)
        #expect(input.startDateTime == nil)
    }

    @Test("Sets summary from title argument")
    func setsSummary() throws {
        let args: [String: JSONValue] = ["title": .string("Team Standup")]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.summary == "Team Standup")
    }

    @Test("Sets location from argument")
    func setsLocation() throws {
        let args: [String: JSONValue] = ["location": .string("Room 42")]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.location == "Room 42")
    }

    @Test("Sets description from argument")
    func setsDescription() throws {
        let args: [String: JSONValue] = ["description": .string("Discuss Q2")]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.description == "Discuss Q2")
    }

    @Test("Transparency free maps to transparent")
    func transparencyFree() throws {
        let args: [String: JSONValue] = ["transparency": .string("free")]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.transparency == "transparent")
    }

    @Test("Transparency busy maps to opaque")
    func transparencyBusy() throws {
        let args: [String: JSONValue] = ["transparency": .string("busy")]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.transparency == "opaque")
    }

    @Test("All-day event uses date-only format")
    func allDayUsesDateOnly() throws {
        let args: [String: JSONValue] = [
            "start_iso": .string("2024-03-15T10:00:00"),
            "end_iso": .string("2024-03-16T10:00:00")
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: true)
        #expect(input.startDate == "2024-03-15")
        #expect(input.endDate == "2024-03-16")
        #expect(input.startDateTime == nil)
        #expect(input.endDateTime == nil)
    }

    @Test("Timed event uses RFC3339 format")
    func timedEventUsesRFC3339() throws {
        let args: [String: JSONValue] = [
            "start_iso": .string("2024-03-15T10:00:00"),
            "end_iso": .string("2024-03-15T11:00:00")
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: false)
        #expect(input.startDateTime != nil)
        #expect(input.endDateTime != nil)
        #expect(input.startDate == nil)
        #expect(input.endDate == nil)
        #expect(input.startTimeZone != nil)
    }

    @Test("Attendees from array of dictionaries")
    func attendeesFromDicts() throws {
        let args: [String: JSONValue] = [
            "attendees": .array([
                .dictionary(["email": .string("alice@test.com"), "name": .string("Alice")]),
                .dictionary(["email": .string("bob@test.com")])
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.attendees?.count == 2)
        #expect(input.attendees?[0].email == "alice@test.com")
        #expect(input.attendees?[0].name == "Alice")
        #expect(input.attendees?[1].email == "bob@test.com")
        #expect(input.attendees?[1].name == nil)
    }

    @Test("Attendees from array of strings")
    func attendeesFromStrings() throws {
        let args: [String: JSONValue] = [
            "attendees": .array([
                .string("alice@test.com"),
                .string("bob@test.com")
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.attendees?.count == 2)
        #expect(input.attendees?[0].email == "alice@test.com")
        #expect(input.attendees?[0].name == nil)
    }

    @Test("Empty email attendees filtered out")
    func emptyEmailAttendees() throws {
        let args: [String: JSONValue] = [
            "attendees": .array([
                .dictionary(["email": .string(""), "name": .string("Ghost")]),
                .string(""),
                .dictionary(["email": .string("real@test.com")])
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.attendees?.count == 1)
        #expect(input.attendees?[0].email == "real@test.com")
    }

    @Test("Recurrence with freq and count")
    func recurrenceFreqAndCount() throws {
        let args: [String: JSONValue] = [
            "recurrence": .dictionary([
                "freq": .string("weekly"),
                "count": .int(10)
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.recurrence?.count == 1)
        #expect(input.recurrence?[0].contains("FREQ=WEEKLY") == true)
        #expect(input.recurrence?[0].contains("COUNT=10") == true)
    }

    @Test("Recurrence with interval")
    func recurrenceWithInterval() throws {
        let args: [String: JSONValue] = [
            "recurrence": .dictionary([
                "freq": .string("daily"),
                "interval": .int(2)
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.recurrence?[0].contains("INTERVAL=2") == true)
    }

    @Test("No arguments produces empty input")
    func noArguments() throws {
        let args: [String: JSONValue] = [:]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.summary == nil)
        #expect(input.location == nil)
        #expect(input.startDateTime == nil)
        #expect(input.attendees == nil)
        #expect(input.recurrence == nil)
    }
}

// ⚠️ DISPLAY NAME DISAMBIGUATED (R18c-F3). This suite and the type
// `FormatDetailedEventTests` (in `TabMailTests/Providers/GCalEventTests.swift`
// — a FILE name, not a type qualifier) both read
// `@Suite("CalendarToolHelpers formatDetailedEvent")`, and the run log prints
// the DISPLAY name — so the `MIS-013` countermeasure ("reconcile executed vs
// expected PER SUITE by display name") could not tell the two apart, and a
// suite that silently ran zero tests would have been covered by its twin's
// line. `-only-testing:` is NOT affected: it selects by Swift TYPE name, and
// the two types were always distinct.
@Suite("CalendarToolHelpers formatDetailedEvent — field rendering")
struct CalendarToolHelpersFormatTests {

    @Test("Format event with all fields")
    func formatFullEvent() {
        let event = GCalEvent(
            id: "evt-123",
            summary: "Team Standup",
            location: "Room 42",
            description: "Daily standup",
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T10:30:00Z", date: nil, timeZone: nil),
            attendees: [
                GCalAttendee(email: "alice@test.com", displayName: "Alice", responseStatus: "accepted", organizer: nil, self: nil)
            ],
            organizer: GCalOrganizer(email: "bob@test.com", displayName: "Bob", self: nil),
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: "https://calendar.google.com/event/123",
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("event_id: evt-123"))
        #expect(output.contains("title: Team Standup"))
        #expect(output.contains("all_day: no"))
        #expect(output.contains("availability: busy"))
        #expect(output.contains("Location: Room 42"))
        #expect(output.contains("Organizer: Bob <bob@test.com>"))
        #expect(output.contains("alice@test.com"))
        #expect(output.contains("ACCEPTED"))
        #expect(output.contains("description: Daily standup"))
        #expect(output.contains("link: https://calendar.google.com/event/123"))
    }

    @Test("an online meeting's join link is its own conference_url line after the description, as the add-on writes it")
    func formatConferenceUrl() {
        func event(conferenceUrl: String?) -> GCalEvent {
            GCalEvent(
                id: "evt-online", summary: "Planning", location: nil, description: "Agenda",
                start: GCalDateTime(dateTime: "2099-03-15T10:00:00Z", date: nil, timeZone: nil),
                end: GCalDateTime(dateTime: "2099-03-15T10:30:00Z", date: nil, timeZone: nil),
                attendees: nil, organizer: nil, recurrence: nil, transparency: nil, status: nil,
                htmlLink: nil, created: nil, updated: nil, conferenceUrl: conferenceUrl
            )
        }
        let lines = CalendarToolHelpers.formatDetailedEvent(event(conferenceUrl: "https://meet.example.com/meet/0000000000"))
            .components(separatedBy: "\n")
        let description = lines.firstIndex(of: "description: Agenda")
        let conference = lines.firstIndex(of: "conference_url: https://meet.example.com/meet/0000000000")
        #expect(description != nil && conference == description.map { $0 + 1 }, "lines: \(lines)")
        #expect(!CalendarToolHelpers.formatDetailedEvent(event(conferenceUrl: nil)).contains("conference_url"))
    }

    @Test("an event pill's notes put the join link first, then the description; without a join link they are the description")
    func pillNotesCarryTheJoinLink() {
        func event(description: String?, conferenceUrl: String?) -> GCalEvent {
            GCalEvent(
                id: "evt-online", summary: "Planning", location: nil, description: description,
                start: nil, end: nil, attendees: nil, organizer: nil, recurrence: nil, transparency: nil, status: nil,
                htmlLink: nil, created: nil, updated: nil, conferenceUrl: conferenceUrl
            )
        }
        let link = "https://meet.example.com/meet/0000000000"
        #expect(CalendarToolHelpers.eventPillNotes(from: event(description: "Agenda", conferenceUrl: link)) == "Join: \(link)\nAgenda")
        #expect(CalendarToolHelpers.eventPillNotes(from: event(description: nil, conferenceUrl: link)) == "Join: \(link)")
        #expect(CalendarToolHelpers.eventPillNotes(from: event(description: "", conferenceUrl: link)) == "Join: \(link)")
        #expect(CalendarToolHelpers.eventPillNotes(from: event(description: "Agenda", conferenceUrl: nil)) == "Agenda")
        #expect(CalendarToolHelpers.eventPillNotes(from: event(description: "Agenda", conferenceUrl: "")) == "Agenda")
        #expect(CalendarToolHelpers.eventPillNotes(from: event(description: nil, conferenceUrl: nil)) == nil)
    }

    @Test("Format all-day event")
    func formatAllDayEvent() {
        let event = GCalEvent(
            id: "evt-allday",
            summary: "Holiday",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: nil, date: "2024-03-25", timeZone: nil),
            end: GCalDateTime(dateTime: nil, date: "2024-03-26", timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("all_day: yes"))
        #expect(output.contains("title: Holiday"))
        #expect(!output.contains("Location:"))
        #expect(!output.contains("link:"))
    }

    @Test("Format transparent event shows free")
    func formatTransparentEvent() {
        let event = GCalEvent(
            id: "evt-free",
            summary: "Focus Time",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T14:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T16:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: "transparent",
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("availability: free"))
    }

    @Test("Format recurring event")
    func formatRecurringEvent() {
        let event = GCalEvent(
            id: "evt-rec",
            summary: "Weekly",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: ["RRULE:FREQ=WEEKLY"],
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("recurring: yes"))
        #expect(output.contains("recurrence: {\"freq\":\"WEEKLY\"}"))
        #expect(!output.contains("RRULE"))
    }

    @Test("No title shows (No title)")
    func noTitleEvent() {
        let event = GCalEvent(
            id: "evt-notitle",
            summary: nil,
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("title: (No title)"))
    }

    @Test("Empty summary shows (No title)")
    func emptySummaryEvent() {
        let event = GCalEvent(
            id: "evt-empty",
            summary: "",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("title: (No title)"))
    }

    @Test("Organizer with email only (no name)")
    func organizerEmailOnly() {
        let event = GCalEvent(
            id: "evt-org-email",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: GCalOrganizer(email: "org@test.com", displayName: nil, self: nil),
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("Organizer:"))
        #expect(output.contains("org@test.com"))
    }

    @Test("Organizer with name only (no email)")
    func organizerNameOnly() {
        let event = GCalEvent(
            id: "evt-org-name",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: GCalOrganizer(email: nil, displayName: "OrgName", self: nil),
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("Organizer: OrgName"))
    }

    @Test("Organizer with both empty name and email omits line")
    func organizerBothEmpty() {
        let event = GCalEvent(
            id: "evt-org-empty",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: GCalOrganizer(email: nil, displayName: nil, self: nil),
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(!output.contains("Organizer:"))
    }

    @Test("Attendee with no response status")
    func attendeeNoStatus() {
        let event = GCalEvent(
            id: "evt-att-nostatus",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: [
                GCalAttendee(email: "test@test.com", displayName: "Test User", responseStatus: nil, organizer: nil, self: nil)
            ],
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("attendees:"))
        #expect(output.contains("Test User"))
        #expect(output.contains("test@test.com"))
    }

    @Test("Attendee with empty response status")
    func attendeeEmptyStatus() {
        let event = GCalEvent(
            id: "evt-att-emptystatus",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: [
                GCalAttendee(email: "test@test.com", displayName: nil, responseStatus: "", organizer: nil, self: nil)
            ],
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(output.contains("attendees:"))
        #expect(output.contains("<test@test.com>"))
    }

    @Test("Whitespace-only description omits description line")
    func whitespaceOnlyDescription() {
        let event = GCalEvent(
            id: "evt-ws-desc",
            summary: "Meeting",
            location: nil,
            description: "   ",
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(!output.contains("description:"))
    }

    @Test("Event with no start date omits start_iso line")
    func eventNoStartDate() {
        let event = GCalEvent(
            id: "evt-nostart",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: nil,
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatDetailedEvent(event)
        #expect(!output.contains("start_iso:"))
        #expect(!output.contains("end_iso:"))
    }
}

// MARK: - formatGroupedSummary Tests

@Suite("CalendarToolHelpers formatGroupedSummary")
struct CalendarToolHelpersGroupedSummaryTests {

    @Test("Empty events list returns empty string")
    func emptyEvents() {
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [])
        #expect(output == "")
    }

    @Test("Single timed event formats correctly")
    func singleTimedEvent() {
        let event = GCalEvent(
            id: "evt-1",
            summary: "Standup",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T10:30:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output.contains("date:"))
        #expect(output.contains("timezone:"))
        #expect(output.contains("Standup"))
        #expect(output.contains("event_id: evt-1"))
    }

    @Test("All-day event shows 'All day'")
    func allDayEventGrouped() {
        let event = GCalEvent(
            id: "evt-allday",
            summary: "Holiday",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: nil, date: "2024-03-25", timeZone: nil),
            end: GCalDateTime(dateTime: nil, date: "2024-03-26", timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output.contains("All day: Holiday"))
    }

    @Test("Recurring event shows recurrence marker")
    func recurringEventGrouped() {
        let event = GCalEvent(
            id: "evt-rec",
            summary: "Weekly",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: ["RRULE:FREQ=WEEKLY"],
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        // The marker carries the rule in the fields the tools write (#552): "(↻ {...})".
        #expect(output.contains(#"(\#u{21BB} {"freq":"WEEKLY"})"#))
    }

    @Test("Transparent event shows [free] marker")
    func transparentEventGrouped() {
        let event = GCalEvent(
            id: "evt-free",
            summary: "Focus",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T14:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T16:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: "transparent",
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output.contains("[free]"))
    }

    @Test("No title event shows (No title)")
    func noTitleGrouped() {
        let event = GCalEvent(
            id: "evt-notitle",
            summary: nil,
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output.contains("(No title)"))
    }

    @Test("Event with no end date uses toNaiveISO for time range")
    func eventNoEndDate() {
        let event = GCalEvent(
            id: "evt-noend",
            summary: "Open-ended",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output.contains("Open-ended"))
        #expect(output.contains("event_id: evt-noend"))
    }

    @Test("Events with no start date are skipped")
    func eventNoStartDateSkipped() {
        let event = GCalEvent(
            id: "evt-nostart",
            summary: "Ghost",
            location: nil,
            description: nil,
            start: nil,
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output == "")
    }

    @Test("Multiple events on same day grouped together")
    func sameDayGrouped() {
        let event1 = GCalEvent(
            id: "evt-1",
            summary: "Morning",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T09:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let event2 = GCalEvent(
            id: "evt-2",
            summary: "Afternoon",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T14:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T15:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event1, event2])
        // Should have exactly one "date:" header since both events are on the same day
        let dateOccurrences = output.components(separatedBy: "date:").count - 1
        #expect(dateOccurrences == 1)
        #expect(output.contains("Morning"))
        #expect(output.contains("Afternoon"))
    }

    @Test("Events on different days produce separate groups")
    func differentDaysGrouped() {
        let event1 = GCalEvent(
            id: "evt-1",
            summary: "Day1",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let event2 = GCalEvent(
            id: "evt-2",
            summary: "Day2",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-16T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-16T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event1, event2])
        let dateOccurrences = output.components(separatedBy: "date:").count - 1
        #expect(dateOccurrences == 2)
        #expect(output.contains("Day1"))
        #expect(output.contains("Day2"))
    }

    @Test("Non-transparent event omits [free] marker")
    func opaqueEventNoFreeMarker() {
        let event = GCalEvent(
            id: "evt-opaque",
            summary: "Busy Event",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: "opaque",
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(!output.contains("[free]"))
    }

    @Test("Empty recurrence array does not show recurrence marker")
    func emptyRecurrenceNoMarker() {
        let event = GCalEvent(
            id: "evt-norec",
            summary: "Once",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: [],
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(!output.contains("(\u{21BB})"))
    }

    @Test("Event with nil id outputs empty event_id")
    func nilEventIdGrouped() {
        let event = GCalEvent(
            id: nil,
            summary: "No ID",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event])
        #expect(output.contains("event_id: "))
    }
}

// MARK: - resolveDateRange Tests

@Suite("CalendarToolHelpers resolveDateRange")
struct CalendarToolHelpersDateRangeTests {

    @Test("Both from_date and to_date provided")
    func bothDatesProvided() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2024-03-15T00:00:00"),
            "to_date": .string("2024-03-20T00:00:00")
        ]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let cal = Calendar.current
        let startComps = cal.dateComponents([.year, .month, .day], from: start)
        let endComps = cal.dateComponents([.year, .month, .day], from: end)
        #expect(startComps.year == 2024)
        #expect(startComps.month == 3)
        #expect(startComps.day == 15)
        #expect(endComps.year == 2024)
        #expect(endComps.month == 3)
        #expect(endComps.day == 20)
    }

    @Test("Date-only to_date is inclusive (+1 day bump so target day's events are visible)")
    func dateOnlyToDateInclusive() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2026-04-28"),
            "to_date": .string("2026-04-30")
        ]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        // Window should span 3 days: April 28 00:00 → May 1 00:00 (so events
        // on April 30 are included since Google's events.list returns rows
        // with start < timeMax).
        let interval = end.timeIntervalSince(start)
        #expect(interval == 86400 * 3)
    }

    @Test("Datetime to_date is verbatim, no +1 day bump")
    func datetimeToDateVerbatim() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2026-04-28T00:00:00"),
            "to_date": .string("2026-04-30T15:00:00")
        ]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        // Window is exactly the user-specified range — no +1 day bump.
        let interval = end.timeIntervalSince(start)
        #expect(interval == 86400 * 2 + 3600 * 15)
    }

    @Test("Single-day date-only to_date (==from_date) covers that one day")
    func singleDayInclusive() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2026-04-28"),
            "to_date": .string("2026-04-28")
        ]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        // Should cover April 28 entirely: 24h window, not 0h.
        let interval = end.timeIntervalSince(start)
        #expect(interval == 86400)
    }

    @Test("A day ends at the next midnight, also on the days the clocks change",
          arguments: ["America/Los_Angeles", "America/St_Johns", "Pacific/Auckland", "America/Santiago", "Africa/Cairo"])
    func clockChangeDays(zone id: String) throws {
        let zone = try #require(TimeZone(identifier: id))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var change = Date()
        var lengths: Set<TimeInterval> = []
        for _ in 0..<2 {
            change = try #require(zone.nextDaylightSavingTimeTransition(after: change))
            let midnight = calendar.startOfDay(for: change)
            // In Santiago and Cairo the clocks go forward at midnight: that day begins at 01:00, the next at 00:00.
            let next = calendar.startOfDay(for: try #require(calendar.date(byAdding: .hour, value: 36, to: midnight)))
            let parts = calendar.dateComponents([.year, .month, .day], from: midnight)
            let day = String(format: "%04d-%02d-%02d", try #require(parts.year), try #require(parts.month), try #require(parts.day))
            let both = CalendarToolHelpers.resolveDateRange(["from_date": .string(day), "to_date": .string(day)], in: zone)
            let fromOnly = CalendarToolHelpers.resolveDateRange(["from_date": .string(day)], in: zone)
            #expect(both.0 == midnight)
            #expect(EKEventStoreHelper.parseNaiveISO("\(day)T00:00:00", timeZone: zone) == midnight)
            #expect(both.1 == next)
            #expect(fromOnly.1 == next)
            lengths.insert(next.timeIntervalSince(midnight) / 3600)
        }
        #expect(lengths == [23, 25], "both changes were tried")
    }

    @Test("A start at a time with no end that can be read covers a day from that time, not only until midnight", arguments: [nil, "tomorrow"])
    func startAtATimeAlone(to: String?) throws {
        let zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        var arguments: [String: JSONValue] = ["from_date": .string("\(CalendarToolHelpersAllDayDayKeyTests.dayDigits(offset: 1))T22:00:00")]
        arguments["to_date"] = to.map { .string($0) }
        let range = CalendarToolHelpers.resolveDateRange(arguments, in: zone)
        #expect(range.0 == EKEventStoreHelper.parseNaiveISO("\(CalendarToolHelpersAllDayDayKeyTests.dayDigits(offset: 1))T22:00:00", timeZone: zone))
        #expect(range.1.timeIntervalSince(range.0) == 86_400)
    }

    @Test("No arguments defaults to today start and +1 day")
    func noArguments() throws {
        let args: [String: JSONValue] = [:]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let expectedStart = Calendar.current.startOfDay(for: Date())
        let expectedEnd = try #require(Calendar.current.date(byAdding: .day, value: 1, to: expectedStart))
        #expect(abs(start.timeIntervalSince(expectedStart)) < 1)
        #expect(abs(end.timeIntervalSince(expectedEnd)) < 1)
    }

    @Test("Only from_date provided, to_date defaults to +1 day")
    func onlyFromDate() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2024-06-01T00:00:00")
        ]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let expectedEnd = start.addingTimeInterval(86400)
        #expect(abs(end.timeIntervalSince(expectedEnd)) < 1)
    }

    @Test("Only to_date provided, from_date defaults to today")
    func onlyToDate() throws {
        let args: [String: JSONValue] = [
            "to_date": .string("2024-12-31T23:59:59")
        ]
        let (start, _) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let expectedStart = Calendar.current.startOfDay(for: Date())
        #expect(abs(start.timeIntervalSince(expectedStart)) < 1)
    }

    @Test("Invalid from_date falls back to today")
    func invalidFromDate() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("not-a-date")
        ]
        let (start, _) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let expectedStart = Calendar.current.startOfDay(for: Date())
        #expect(abs(start.timeIntervalSince(expectedStart)) < 1)
    }

    @Test("Invalid to_date falls back to from_date +1 day")
    func invalidToDate() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2024-03-15T00:00:00"),
            "to_date": .string("garbage")
        ]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let expectedEnd = start.addingTimeInterval(86400)
        #expect(abs(end.timeIntervalSince(expectedEnd)) < 1)
    }

    @Test("Empty string from_date falls back to today")
    func emptyFromDate() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("")
        ]
        let (start, _) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let expectedStart = Calendar.current.startOfDay(for: Date())
        #expect(abs(start.timeIntervalSince(expectedStart)) < 1)
    }

    @Test("Date-only format works for from_date")
    func dateOnlyFromDate() throws {
        let args: [String: JSONValue] = [
            "from_date": .string("2024-03-15")
        ]
        let (start, _) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day], from: start)
        #expect(comps.year == 2024)
        #expect(comps.month == 3)
        #expect(comps.day == 15)
    }

    @Test("widens default range when query is supplied (~30 days back to ~365 days forward)")
    func widensDefaultRangeForQuery() throws {
        // Regression: with `query` set and no dates, the LLM is searching by
        // name and needs to find future occurrences of recurring events. The
        // old default (today+1d) caused the LLM to miss the second half of a
        // split series. With a query, the window must span enough on both
        // sides for recurring events to surface.
        let args: [String: JSONValue] = ["query": .string("Weekly sync")]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let diffDays = end.timeIntervalSince(start) / 86400
        #expect(diffDays > 300, "expected ~395 days, got \(diffDays)")
        #expect(diffDays < 450, "expected ~395 days, got \(diffDays)")
        // Start should be in the past relative to now.
        #expect(start.timeIntervalSinceNow < 0)
        // End should be roughly a year out.
        #expect(end.timeIntervalSinceNow > 300 * 86400)
    }

    @Test("keeps tight default range when no query (overview mode)")
    func tightDefaultRangeNoQuery() throws {
        let args: [String: JSONValue] = [:]
        let (start, end) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        let diffDays = end.timeIntervalSince(start) / 86400
        // 1-day window when no query supplied — keeps overview compact.
        #expect(diffDays > 0.9)
        #expect(diffDays < 1.5)
    }
}

// MARK: - buildGCalEventInput Additional Coverage

@Suite("CalendarToolHelpers buildGCalEventInput - Additional")
struct CalendarToolHelpersBuildInputAdditionalTests {

    @Test("Recurrence with until string")
    func recurrenceWithUntil() throws {
        let args: [String: JSONValue] = [
            "recurrence": .dictionary([
                "freq": .string("daily"),
                "until": .string("2024-12-31T23:59:59")
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.recurrence?.count == 1)
        #expect(input.recurrence?[0].contains("FREQ=DAILY") == true)
        #expect(input.recurrence?[0].contains("UNTIL=") == true)
    }

    @Test("Recurrence with double interval")
    func recurrenceWithDoubleInterval() throws {
        let args: [String: JSONValue] = [
            "recurrence": .dictionary([
                "freq": .string("weekly"),
                "interval": .double(3.0)
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.recurrence?[0].contains("INTERVAL=3") == true)
    }

    @Test("Recurrence with double count")
    func recurrenceWithDoubleCount() throws {
        let args: [String: JSONValue] = [
            "recurrence": .dictionary([
                "freq": .string("monthly"),
                "count": .double(5.0)
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.recurrence?[0].contains("COUNT=5") == true)
    }

    @Test("Recurrence with interval=1 does not add INTERVAL")
    func recurrenceIntervalOne() throws {
        let args: [String: JSONValue] = [
            "recurrence": .dictionary([
                "freq": .string("daily"),
                "interval": .int(1)
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.recurrence?[0].contains("INTERVAL") == false)
    }

    @Test("toRFC3339 with date-only string (no time component)")
    func timedEventDateOnlyISO() throws {
        let args: [String: JSONValue] = [
            "start_iso": .string("2024-03-15")
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: false)
        // toRFC3339 falls back to date-only parsing and produces RFC3339 output
        #expect(input.startDateTime != nil)
        #expect(input.startDateTime?.contains("2024-03-15") == true)
    }

    @Test("A start or end that can't be read is refused by the builder, never handed to a calendar",
          arguments: ["start_iso", "end_iso"], ["not-a-date-at-all", "tomorrow", "11:00", ""])
    func unreadableTimeIsRefused(_ key: String, _ value: String) {
        for isAllDay in [true, false, nil] {
            #expect(throws: CalendarProviderError.self, "all day: \(String(describing: isAllDay))") {
                try CalendarToolHelpers.buildGCalEventInput([key: .string(value)], isAllDay: isAllDay)
            }
        }
    }

    @Test("Mixed attendees: dicts and strings together")
    func mixedAttendees() throws {
        let args: [String: JSONValue] = [
            "attendees": .array([
                .dictionary(["email": .string("alice@test.com"), "name": .string("Alice")]),
                .string("bob@test.com"),
                .int(42)  // invalid type, should be filtered
            ])
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: nil)
        #expect(input.attendees?.count == 2)
    }
}

// MARK: - cacheEventDetailsForPills Tests

@Suite("CalendarToolHelpers cacheEventDetailsForPills")
struct CalendarToolHelpersCacheTests {

    @Test("Caches event details to translator")
    func cachesEventDetails() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: "evt-cache-1",
            summary: "Cached Meeting",
            location: "Room 1",
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-03-15T11:00:00Z", date: nil, timeZone: nil),
            attendees: [
                GCalAttendee(email: "alice@test.com", displayName: "Alice", responseStatus: "accepted", organizer: nil, self: nil)
            ],
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: "https://cal.example.com/evt-cache-1",
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)

        // Verify the event was cached by looking it up
        let numericId = await translator.toNumericId("evt-cache-1")
        let detail = await translator.resolveEventDetail(numericId)
        #expect(detail != nil)
        #expect(detail?.title == "Cached Meeting")
        #expect(detail?.location == "Room 1")
        #expect(detail?.htmlLink == "https://cal.example.com/evt-cache-1")
        #expect(detail?.attendees.count == 1)
        #expect(detail?.attendees[0].email == "alice@test.com")
    }

    @Test("Skips events with nil id")
    func skipsNilId() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: nil,
            summary: "No ID",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)
        // No events should be cached (translator shouldn't have any mappings)
        let detail = await translator.resolveEventDetail(1)
        #expect(detail == nil)
    }

    @Test("Skips events with empty id")
    func skipsEmptyId() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: "",
            summary: "Empty ID",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)
        let detail = await translator.resolveEventDetail(1)
        #expect(detail == nil)
    }

    @Test("Caches event with no summary as (No title)")
    func cachesNoTitle() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: "evt-notitle",
            summary: nil,
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)
        let numericId = await translator.toNumericId("evt-notitle")
        let detail = await translator.resolveEventDetail(numericId)
        #expect(detail?.title == "(No title)")
    }

    @Test("Caches transparent event as free availability")
    func cachesTransparentAsFree() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: "evt-free",
            summary: "Focus",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: "transparent",
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)
        let numericId = await translator.toNumericId("evt-free")
        let detail = await translator.resolveEventDetail(numericId)
        #expect(detail?.availability == "free")
    }

    @Test("Caches recurring event")
    func cachesRecurring() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: "evt-rec",
            summary: "Weekly",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: ["RRULE:FREQ=WEEKLY"],
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)
        let numericId = await translator.toNumericId("evt-rec")
        let detail = await translator.resolveEventDetail(numericId)
        #expect(detail?.isRecurring == true)
    }

    @Test("Filters attendees with empty email")
    func filtersEmptyEmailAttendees() async {
        let translator = MockChatIdTranslator()
        let event = GCalEvent(
            id: "evt-att",
            summary: "Meeting",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-03-15T10:00:00Z", date: nil, timeZone: nil),
            end: nil,
            attendees: [
                GCalAttendee(email: "valid@test.com", displayName: "Valid", responseStatus: "accepted", organizer: nil, self: nil),
                GCalAttendee(email: "", displayName: "NoEmail", responseStatus: nil, organizer: nil, self: nil),
                GCalAttendee(email: nil, displayName: "NilEmail", responseStatus: nil, organizer: nil, self: nil)
            ],
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        await CalendarToolHelpers.cacheEventDetailsForPills([event], translator: translator)
        let numericId = await translator.toNumericId("evt-att")
        let detail = await translator.resolveEventDetail(numericId)
        #expect(detail?.attendees.count == 1)
        #expect(detail?.attendees[0].email == "valid@test.com")
    }

    @Test("Multiple events all cached")
    func multipleEventsCached() async {
        let translator = MockChatIdTranslator()
        let events = (1...3).map { i in
            GCalEvent(
                id: "evt-\(i)",
                summary: "Event \(i)",
                location: nil,
                description: nil,
                start: GCalDateTime(dateTime: "2024-03-15T\(10 + i):00:00Z", date: nil, timeZone: nil),
                end: nil,
                attendees: nil,
                organizer: nil,
                recurrence: nil,
                transparency: nil,
                status: nil,
                htmlLink: nil,
                created: nil,
                updated: nil
            )
        }
        await CalendarToolHelpers.cacheEventDetailsForPills(events, translator: translator)
        for i in 1...3 {
            let numericId = await translator.toNumericId("evt-\(i)")
            let detail = await translator.resolveEventDetail(numericId)
            #expect(detail?.title == "Event \(i)")
        }
    }
}

// MARK: - Timezone Resolution Tests

@Suite("CalendarToolHelpers Timezone Resolution")
struct CalendarToolHelpersTimezoneTests {

    @Test("resolveTimeZone returns device timezone when no timezone arg")
    func resolveTimeZoneDefault() throws {
        let args: [String: JSONValue] = [:]
        let tz = try CalendarToolHelpers.resolveTimeZone(args)
        #expect(tz == .current)
    }

    @Test("resolveTimeZone returns specified IANA timezone")
    func resolveTimeZoneExplicit() throws {
        let args: [String: JSONValue] = ["timezone": .string("Asia/Tokyo")]
        let tz = try CalendarToolHelpers.resolveTimeZone(args)
        #expect(tz.identifier == "Asia/Tokyo")
    }

    @Test("resolveTimeZone refuses a zone it does not know, by its name, never the device's zone", arguments: ["Not/A/Timezone", "NZDT"])
    func resolveTimeZoneInvalid(_ name: String) {
        #expect {
            _ = try CalendarToolHelpers.resolveTimeZone(["timezone": .string(name)])
        } throws: { error in
            (error as? CalendarToolHelpers.UnknownReadTimeZone)?.name == name
        }
    }

    @Test("resolveTimeZone reads a Windows zone name as its CLDR zone")
    func windowsTimeZoneArgument() throws {
        let args: [String: JSONValue] = ["timezone": .string("Pacific Standard Time")]
        #expect(try CalendarToolHelpers.resolveTimeZone(args).identifier == "America/Los_Angeles")
    }

    @Test("buildGCalEventInput reads a Windows timezone at that zone's instants and refuses an unknown one")
    func buildInputTimeZone() throws {
        let input = try CalendarToolHelpers.buildGCalEventInput([
            "title": .string("Planning"), "start_iso": .string("2099-07-15T10:00:00"),
            "end_iso": .string("2099-07-15T11:00:00"), "timezone": .string("Pacific Standard Time"),
        ], isAllDay: false)
        #expect(input.startTimeZone == "America/Los_Angeles")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        formatter.timeZone = zone
        let expected = try #require(formatter.date(from: "2099-07-15T10:00:00"))
        #expect(input.startDateTime.flatMap { Date.fromISO8601($0) } == expected, "\(String(describing: input.startDateTime))")
        #expect {
            _ = try CalendarToolHelpers.buildGCalEventInput([
                "title": .string("Planning"), "start_iso": .string("2099-07-15T10:00:00"),
                "timezone": .string("Not/AZone"),
            ], isAllDay: false)
        } throws: { error in
            guard case CalendarProviderError.notSupported(let reason) = error else { return false }
            return reason.contains("\"Not/AZone\"")
        }
    }

    @Test("resolveTimeZone ignores empty string")
    func resolveTimeZoneEmpty() throws {
        let args: [String: JSONValue] = ["timezone": .string("")]
        let tz = try CalendarToolHelpers.resolveTimeZone(args)
        #expect(tz == .current)
    }

    @Test("resolveDateRange uses timezone for parsing")
    func resolveDateRangeWithTimezone() throws {
        let argsTokyo: [String: JSONValue] = [
            "from_date": .string("2024-06-15T09:00:00"),
            "timezone": .string("Asia/Tokyo")
        ]
        let argsLa: [String: JSONValue] = [
            "from_date": .string("2024-06-15T09:00:00"),
            "timezone": .string("America/Los_Angeles")
        ]
        let (startTokyo, _) = try CalendarToolHelpers.resolveDateRange(argsTokyo, in: CalendarToolHelpers.resolveTimeZone(argsTokyo))
        let (startLa, _) = try CalendarToolHelpers.resolveDateRange(argsLa, in: CalendarToolHelpers.resolveTimeZone(argsLa))
        // Same naive time in different timezones = different absolute Date values
        #expect(startTokyo != startLa)
        let diffHours = startLa.timeIntervalSince(startTokyo) / 3600
        #expect(abs(diffHours - 16) < 1)
    }

    @Test("buildGCalEventInput uses timezone for startTimeZone")
    func buildInputTimezone() throws {
        let args: [String: JSONValue] = [
            "start_iso": .string("2024-06-15T10:00:00"),
            "end_iso": .string("2024-06-15T11:00:00"),
            "timezone": .string("Europe/Berlin")
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: false)
        #expect(input.startTimeZone == "Europe/Berlin")
        #expect(input.endTimeZone == "Europe/Berlin")
    }

    @Test("buildGCalEventInput without timezone uses device timezone")
    func buildInputNoTimezone() throws {
        let args: [String: JSONValue] = [
            "start_iso": .string("2024-06-15T10:00:00"),
        ]
        let input = try CalendarToolHelpers.buildGCalEventInput(args, isAllDay: false)
        #expect(input.startTimeZone == TimeZone.current.identifier)
    }

    @Test("resolveDateRange fallback startOfDay uses resolved timezone")
    func resolveDateRangeFallbackTimezone() throws {
        // When from_date is omitted but timezone is specified,
        // startOfDay should be computed in the specified timezone
        let args: [String: JSONValue] = [
            "timezone": .string("Asia/Tokyo")
        ]
        let (start, _) = try CalendarToolHelpers.resolveDateRange(args, in: CalendarToolHelpers.resolveTimeZone(args))
        // Verify the start is midnight in Tokyo time, not device time
        var cal = Calendar.current
        cal.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let components = cal.dateComponents([.hour, .minute, .second], from: start)
        #expect(components.hour == 0)
        #expect(components.minute == 0)
        #expect(components.second == 0)
    }

    @Test("formatDetailedEvent uses specified timezone for start_iso/end_iso")
    func formatDetailedEventTimezone() {
        // 2024-06-15 00:00:00 UTC = 2024-06-15 09:00:00 JST
        let event = GCalEvent(
            id: "evt-tz",
            summary: "TZ Test",
            location: nil,
            description: nil,
            start: GCalDateTime(dateTime: "2024-06-15T00:00:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "2024-06-15T01:00:00Z", date: nil, timeZone: nil),
            attendees: nil,
            organizer: nil,
            recurrence: nil,
            transparency: nil,
            status: nil,
            htmlLink: nil,
            created: nil,
            updated: nil
        )
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let utc = TimeZone(identifier: "UTC")!
        let outputTokyo = CalendarToolHelpers.formatDetailedEvent(event, timeZone: tokyo)
        let outputUTC = CalendarToolHelpers.formatDetailedEvent(event, timeZone: utc)
        // In Tokyo (UTC+9), midnight UTC = 09:00 JST
        #expect(outputTokyo.contains("start_iso: 2024-06-15T09:00:00"))
        #expect(outputUTC.contains("start_iso: 2024-06-15T00:00:00"))
    }
}

// The add/remove rule itself (`AttendeeChange.apply`) is covered in
// `TabMailTests/Providers/AttendeeChangeTests.swift`.

@Suite("CalendarToolHelpers attendee delta parsers")
struct CalendarToolHelpersAttendeeParsersTests {

    @Test("parseAttendeeAdds handles object items with name + email")
    func parseAddsObjectItems() {
        let value: JSONValue = .array([
            .dictionary(["email": .string("alice@example.com"), "name": .string("Alice")]),
            .dictionary(["email": .string("bob@example.com")]),
        ])
        let result = CalendarToolHelpers.parseAttendeeAdds(value)
        #expect(result.count == 2)
        guard result.count == 2 else { return }
        #expect(result[0].email == "alice@example.com")
        #expect(result[0].name == "Alice")
        #expect(result[1].email == "bob@example.com")
        #expect(result[1].name == nil)
    }

    @Test("parseAttendeeAdds accepts bare email strings")
    func parseAddsBareString() {
        let value: JSONValue = .array([.string("alice@example.com")])
        let result = CalendarToolHelpers.parseAttendeeAdds(value)
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].email == "alice@example.com")
    }

    @Test("parseAttendeeAdds strips mailto: prefix")
    func parseAddsStripsMailto() {
        let value: JSONValue = .array([.dictionary(["email": .string("MAILTO:alice@example.com")])])
        let result = CalendarToolHelpers.parseAttendeeAdds(value)
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].email == "alice@example.com")
    }

    @Test("parseAttendeeAdds drops empty / star-only entries")
    func parseAddsDropsEmptyAndStar() {
        let value: JSONValue = .array([
            .dictionary(["email": .string("")]),
            .dictionary(["email": .string("*")]),
            .dictionary(["email": .string("alice@example.com")]),
        ])
        let result = CalendarToolHelpers.parseAttendeeAdds(value)
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].email == "alice@example.com")
    }

    @Test("parseAttendeeRemoves preserves '*' clear-all marker")
    func parseRemovesKeepsStar() {
        let value: JSONValue = .array([.dictionary(["email": .string("*")])])
        let result = CalendarToolHelpers.parseAttendeeRemoves(value)
        #expect(result == ["*"])
    }

    @Test("parseAttendeeRemoves strips mailto: prefix")
    func parseRemovesStripsMailto() {
        let value: JSONValue = .array([.dictionary(["email": .string("mailto:alice@example.com")])])
        let result = CalendarToolHelpers.parseAttendeeRemoves(value)
        #expect(result == ["alice@example.com"])
    }

    @Test("every repeated or spaced mailto: prefix is stripped, adds and removes alike")
    func repeatedMailtoIsStripped() {
        #expect(CalendarToolHelpers.stripMailto(" mailto:MAILTO: mailto:alice@example.com ") == "alice@example.com")
        let value: JSONValue = .array([.string("mailto:mailto:alice@example.com")])
        #expect(CalendarToolHelpers.parseAttendeeAdds(value).map(\.email) == ["alice@example.com"])
        #expect(CalendarToolHelpers.parseAttendeeRemoves(value) == ["alice@example.com"])
    }

    @Test("parseAttendeeAdds returns empty for non-array JSONValue")
    func parseAddsNonArray() {
        #expect(CalendarToolHelpers.parseAttendeeAdds(.string("not an array")).isEmpty)
        #expect(CalendarToolHelpers.parseAttendeeAdds(nil).isEmpty)
    }

    @Test("parseAttendeeAdds returns empty for an explicit empty array")
    func parseAddsEmptyArray() {
        // LLM might emit `add_attendees: []` instead of omitting the key —
        // `AttendeeChange(arguments:)` then gives no change, so no guest list
        // is written and nobody is notified again.
        #expect(CalendarToolHelpers.parseAttendeeAdds(.array([])).isEmpty)
    }

    @Test("parseAttendeeRemoves returns empty for an explicit empty array")
    func parseRemovesEmptyArray() {
        #expect(CalendarToolHelpers.parseAttendeeRemoves(.array([])).isEmpty)
    }
}

// MARK: - Event Pill Attendee Parsing

/// Regression coverage for the `EventPillAttendee` builders that feed the chat
/// event-pill popover. Previously the create/read cache sites hardcoded
/// `attendees: []`, so a freshly-created event's pill showed no attendees until
/// the in-memory cache was evicted and a live re-fetch ran.
@Suite("CalendarToolHelpers eventPillAttendees")
struct EventPillAttendeeParsingTests {

    private func attendee(_ email: String?, _ name: String? = nil, _ status: String? = nil) -> GCalAttendee {
        GCalAttendee(email: email, displayName: name, responseStatus: status, organizer: nil, self: nil)
    }

    private func eventWith(attendees: [GCalAttendee]?) -> GCalEvent {
        GCalEvent(
            id: "evt-1", summary: "Sync", location: nil, description: nil,
            start: nil, end: nil, attendees: attendees, organizer: nil,
            recurrence: nil, transparency: nil, status: nil, htmlLink: nil,
            created: nil, updated: nil
        )
    }

    // MARK: from event

    @Test("from event: maps email, name, and response status")
    func fromEventMapsFields() {
        let event = eventWith(attendees: [
            attendee("alice@test.com", "Alice", "accepted"),
            attendee("bob@test.com", "Bob", "declined"),
        ])
        let result = CalendarToolHelpers.eventPillAttendees(from: event)
        #expect(result.count == 2)
        guard result.count == 2 else { return }
        #expect(result[0].email == "alice@test.com")
        #expect(result[0].name == "Alice")
        #expect(result[0].status == "accepted")
        #expect(result[1].status == "declined")
    }

    @Test("from event: missing responseStatus defaults to needsAction")
    func fromEventDefaultsStatus() {
        let result = CalendarToolHelpers.eventPillAttendees(from: eventWith(attendees: [attendee("c@test.com", "C", nil)]))
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].status == "needsAction")
    }

    @Test("from event: drops attendees with missing or empty email")
    func fromEventDropsEmpty() {
        let result = CalendarToolHelpers.eventPillAttendees(from: eventWith(attendees: [
            attendee("", "Ghost", "accepted"),
            attendee(nil, "NoEmail", "accepted"),
            attendee("real@test.com", "Real", "accepted"),
        ]))
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].email == "real@test.com")
    }

    @Test("from event: nil attendee list yields empty")
    func fromEventNilList() {
        #expect(CalendarToolHelpers.eventPillAttendees(from: eventWith(attendees: nil)).isEmpty)
    }

    // MARK: fromArguments

    @Test("fromArguments: dictionary form maps email and name, status needsAction")
    func fromArgsDicts() {
        let args: [String: JSONValue] = ["attendees": .array([
            .dictionary(["email": .string("alice@test.com"), "name": .string("Alice")]),
            .dictionary(["email": .string("bob@test.com")]),
        ])]
        let result = CalendarToolHelpers.eventPillAttendees(fromArguments: args)
        #expect(result.count == 2)
        guard result.count == 2 else { return }
        #expect(result[0].email == "alice@test.com")
        #expect(result[0].name == "Alice")
        #expect(result[0].status == "needsAction")
        #expect(result[1].name == nil)
    }

    @Test("fromArguments: bare-string form maps email with nil name")
    func fromArgsStrings() {
        let args: [String: JSONValue] = ["attendees": .array([.string("alice@test.com")])]
        let result = CalendarToolHelpers.eventPillAttendees(fromArguments: args)
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].email == "alice@test.com")
        #expect(result[0].name == nil)
    }

    @Test("fromArguments: drops empty emails and tolerates missing key")
    func fromArgsDropsEmptyAndMissing() {
        let withEmpty: [String: JSONValue] = ["attendees": .array([
            .dictionary(["email": .string("")]),
            .string(""),
            .dictionary(["email": .string("real@test.com")]),
        ])]
        let result = CalendarToolHelpers.eventPillAttendees(fromArguments: withEmpty)
        #expect(result.count == 1)
        guard result.count == 1 else { return }
        #expect(result[0].email == "real@test.com")
        // Missing key → empty
        #expect(CalendarToolHelpers.eventPillAttendees(fromArguments: [:]).isEmpty)
    }
}

// MARK: - AM/PM cue tests (#99, TB parity #31)

@Suite("CalendarToolHelpers grouped summary AM/PM cues")
struct CalendarToolHelpersAmPmCueTests {
    private static let utc = TimeZone(identifier: "UTC")!

    /// A day a week from now, rendered as `yyyy-MM-dd` in UTC, so the
    /// fixtures never go stale (no hardcoded dates).
    private static func dayKey() -> String {
        let day = Calendar(identifier: .gregorian).date(byAdding: .day, value: 7, to: Date())!
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = utc
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: day)
    }

    private static func timed(id: String, title: String, start: String, end: String) -> GCalEvent {
        let d = dayKey()
        return GCalEvent(
            id: id, summary: title, location: nil, description: nil,
            start: GCalDateTime(dateTime: "\(d)T\(start)Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "\(d)T\(end)Z", date: nil, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
    }

    @Test("Morning entry keeps the 24-hour value and adds an a.m. cue")
    func morningCue() {
        let event = Self.timed(id: "am", title: "Early run", start: "05:00:00", end: "06:00:00")
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event], timeZone: Self.utc)
        #expect(output.contains("05:00 (5 a.m.) - 06:00 (6 a.m.): Early run\tevent_id: am"))
        #expect(output.contains("timezone: \(Self.utc.identifier)"))
    }

    @Test("Evening entry keeps the 24-hour value and adds a p.m. cue with minutes")
    func eveningCue() {
        let event = Self.timed(id: "pm", title: "Dinner", start: "17:30:00", end: "18:00:00")
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event], timeZone: Self.utc)
        #expect(output.contains("17:30 (5:30 p.m.) - 18:00 (6 p.m.): Dinner\tevent_id: pm"))
    }

    @Test("Single-digit minutes are zero-padded in the cue on a real tuple entry")
    func singleDigitMinutePadding() {
        let d = Self.dayKey()
        let event = GCalEvent(
            id: "pad", summary: "Standup", location: nil, description: nil,
            start: GCalDateTime(dateTime: "\(d)T17:03:00Z", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "\(d)T17:09:00Z", date: nil, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
        let entries: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] = [(event, "acct-a", "cal-a", nil)]
        let output = CalendarToolHelpers.formatGroupedSummary(entries, timeZone: Self.utc)
        #expect(output.contains("17:03 (5:03 p.m.) - 17:09 (5:09 p.m.): Standup"))
    }

    @Test("All-day entry rendering is unchanged and carries no clock cue")
    func allDayUnchanged() {
        let d = Self.dayKey()
        let event = GCalEvent(
            id: "ad", summary: "Holiday", location: nil, description: nil,
            start: GCalDateTime(dateTime: nil, date: d, timeZone: nil),
            end: GCalDateTime(dateTime: nil, date: d, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event], timeZone: Self.utc)
        #expect(output.contains("All day: Holiday\tevent_id: ad"))
        #expect(!output.contains("a.m."))
        #expect(!output.contains("p.m."))
    }

    @Test("Cue maps midnight and noon onto 12 a.m. / 12 p.m. and honours the zone")
    func cueBoundaries() {
        let d = Self.dayKey()
        let iso = DateFormatter()
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.timeZone = Self.utc
        iso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let midnight = iso.date(from: "\(d)T00:00:00")!
        let noon = iso.date(from: "\(d)T12:00:00")!
        let lateEvening = iso.date(from: "\(d)T23:59:00")!
        #expect(CalendarToolHelpers.twelveHourCue(midnight, timeZone: Self.utc) == "12 a.m.")
        #expect(CalendarToolHelpers.twelveHourCue(noon, timeZone: Self.utc) == "12 p.m.")
        #expect(CalendarToolHelpers.twelveHourCue(lateEvening, timeZone: Self.utc) == "11:59 p.m.")
        #expect(CalendarToolHelpers.formatHourWithCue(midnight, timeZone: Self.utc) == "00:00 (12 a.m.)")
        // 12:00 UTC is 05:00 in UTC-7, so the cue must follow the zone the 24-hour value is in.
        let minusSeven = TimeZone(secondsFromGMT: -7 * 3600)!
        #expect(CalendarToolHelpers.formatHourWithCue(noon, timeZone: minusSeven) == "05:00 (5 a.m.)")
    }

    @Test("Grouped rows carry both endpoints in the requested non-UTC zone, cue included")
    func groupedRowsFollowRequestedZone() {
        // 05:00Z–06:00Z in a fractional-offset zone (+05:45) is 10:45–11:45, so
        // both the hour and the minute of each endpoint prove the forwarded zone.
        let kathmandu = TimeZone(identifier: "Asia/Kathmandu")!
        let event = Self.timed(id: "ktm", title: "Standup", start: "05:00:00", end: "06:00:00")
        let output = CalendarToolHelpers.formatGroupedSummary([(event: event, accountId: "acct-a", calendarId: "cal-a", accessRole: nil)], timeZone: kathmandu)
        #expect(output.contains("timezone: \(kathmandu.identifier)"))
        #expect(output.contains("10:45 (10:45 a.m.) - 11:45 (11:45 a.m.): Standup"))
        #expect(!output.contains("05:00 (5 a.m.)"))
    }

    @Test("Detailed start_iso / end_iso stay naive ISO with no cue text")
    func detailedIsoUntouched() {
        let event = Self.timed(id: "iso", title: "Sync", start: "17:00:00", end: "18:00:00")
        let output = CalendarToolHelpers.formatDetailedEvent(event, timeZone: Self.utc)
        let lines = output.split(separator: "\n").map(String.init)
        let startLine = lines.first { $0.hasPrefix("start_iso:") } ?? ""
        let endLine = lines.first { $0.hasPrefix("end_iso:") } ?? ""
        // Both fields must be present AND exactly naive ISO — no cue text on either.
        #expect(startLine == "start_iso: \(Self.dayKey())T17:00:00")
        #expect(endLine == "end_iso: \(Self.dayKey())T18:00:00")
    }
}


// MARK: - All-day day-key frame tests (#166)

@Suite("CalendarToolHelpers grouped summary all-day day key")
struct CalendarToolHelpersAllDayDayKeyTests {
    /// A display zone far west of any plausible device zone, so device-local
    /// midnight of the date is still the PREVIOUS evening there.
    fileprivate static let farWest = TimeZone(identifier: "Etc/GMT+12")!

    fileprivate static func dayDigits(offset: Int) -> String {
        let day = Calendar(identifier: .gregorian).date(byAdding: .day, value: offset, to: Date())!
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: day)
    }

    /// Calendar-date arithmetic on digits alone (no zone, no instant).
    fileprivate static func dayDigits(offset: Int, from day: String) -> String {
        let parts = day.split(separator: "-").map { Int($0)! }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let base = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!
        let moved = cal.date(byAdding: .day, value: offset, to: base)!
        let c = cal.dateComponents([.year, .month, .day], from: moved)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    private static func allDay(id: String, title: String, day: String) -> GCalEvent {
        GCalEvent(
            id: id, summary: title, location: nil, description: nil,
            start: GCalDateTime(dateTime: nil, date: day, timeZone: nil),
            end: GCalDateTime(dateTime: nil, date: day, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
    }

    // Host note: `GCalEvent.startDate` parses an all-day date as DEVICE-local
    // midnight, so which of these fixtures also fail on the pre-fix code depends
    // on the host zone (the western cases on any device east of Etc/GMT+12, the
    // eastern ordering case on any device west of Pacific/Kiritimati). The
    // rendering assertions themselves hold on every host.

    @Test("All-day row is grouped under its own calendar date in a western display zone")
    func allDayKeyedByOwnDate() {
        let day = Self.dayDigits(offset: 7)
        let event = Self.allDay(id: "ad", title: "Holiday", day: day)
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event], timeZone: Self.farWest)
        let expectedHeader = Self.headerFor(day: day, in: Self.farWest)
        let prevDay = Self.dayDigits(offset: 6)
        let prevHeader = Self.headerFor(day: prevDay, in: Self.farWest)
        #expect(output.contains("date: \(expectedHeader)"))
        #expect(!output.contains("date: \(prevHeader)"))
        #expect(output.contains("All day: Holiday\tevent_id: ad"))
    }

    @Test("All-day and timed rows on the same date share one header and the all-day row sorts first")
    func allDaySortsFirstWithinItsDay() {
        let day = Self.dayDigits(offset: 7)
        let allDay = Self.allDay(id: "ad", title: "Holiday", day: day)
        let timed = GCalEvent(
            id: "t", summary: "Sync", location: nil, description: nil,
            start: GCalDateTime(dateTime: "\(day)T10:00:00-12:00", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "\(day)T11:00:00-12:00", date: nil, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [timed, allDay], timeZone: Self.farWest)
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        Self.expectAllDayFirst(output)
    }

    /// Both rows present, all-day first; a missing row records a failure
    /// instead of trapping the test process.
    private static func expectAllDayFirst(_ output: String, allDay: String = "All day: Holiday", timed: String = ": Sync") {
        let allDayRange = output.range(of: allDay)
        let timedRange = output.range(of: timed)
        #expect(allDayRange != nil)
        #expect(timedRange != nil)
        guard let allDayRange, let timedRange else { return }
        #expect(allDayRange.lowerBound < timedRange.lowerBound)
    }

    @Test("Timed rows keep the display-zone day key")
    func timedRowsUnchanged() {
        let day = Self.dayDigits(offset: 7)
        let timed = GCalEvent(
            id: "t", summary: "Sync", location: nil, description: nil,
            start: GCalDateTime(dateTime: "\(day)T10:00:00-12:00", date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: "\(day)T11:00:00-12:00", date: nil, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [timed], timeZone: Self.farWest)
        let expectedHeader = Self.headerFor(day: day, in: Self.farWest)
        #expect(output.contains("date: \(expectedHeader)"))
    }

    /// Header text for a calendar date derived WITHOUT the anchor under test:
    /// noon of that date in the display zone always exists.
    fileprivate static func headerFor(day: String, in tz: TimeZone) -> String {
        let parts = day.split(separator: "-").map { Int($0)! }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let noon = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))!
        return EKEventStoreHelper.prettyDate(noon, timeZone: tz)
    }

    private static func timed(id: String, title: String, start: String, end: String) -> GCalEvent {
        GCalEvent(
            id: id, summary: title, location: nil, description: nil,
            start: GCalDateTime(dateTime: start, date: nil, timeZone: nil),
            end: GCalDateTime(dateTime: end, date: nil, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: nil, transparency: nil,
            status: nil, htmlLink: nil, created: nil, updated: nil
        )
    }

    @Test("Eastern display zone: the all-day row still sorts before a timed row whose instant precedes device midnight")
    func allDaySortsFirstInEasternDisplayZone() {
        // Pacific/Kiritimati is UTC+14, east of every device zone, so the
        // device-local midnight `startDate` yields for the all-day date is
        // LATER than a 10:00 meeting that day in the display zone. Sorting by
        // that instant (the pre-fix sort key) puts the meeting first.
        let farEast = TimeZone(identifier: "Pacific/Kiritimati")!
        let day = Self.dayDigits(offset: 7)
        let allDay = Self.allDay(id: "ad", title: "Holiday", day: day)
        let timed = Self.timed(id: "t", title: "Sync", start: "\(day)T10:00:00+14:00", end: "\(day)T11:00:00+14:00")
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [timed, allDay], timeZone: farEast)
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        #expect(output.contains("date: \(Self.headerFor(day: day, in: farEast))"))
        Self.expectAllDayFirst(output)
    }

    @Test("An appointment right after the first instant of the day still sorts after the all-day row")
    func allDayPrecedesEarliestAppointment() {
        let day = Self.dayDigits(offset: 7)
        let allDay = Self.allDay(id: "ad", title: "Holiday", day: day)
        let timed = Self.timed(id: "t", title: "Sync", start: "\(day)T00:30:00-12:00", end: "\(day)T01:00:00-12:00")
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [timed, allDay], timeZone: Self.farWest)
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        Self.expectAllDayFirst(output)
    }

    @Test("A zone that skipped the whole civil date has no anchor for it, and the row is omitted rather than relabelled")
    func skippedCivilDateHasNoAnchor() {
        // Samoa jumped from 2011-12-29 straight to 2011-12-31 (historical fixture: the
        // date is fixed by the zone's own rules, not by today's clock).
        let apia = TimeZone(identifier: "Pacific/Apia")!
        #expect(CalendarToolHelpers.allDayAnchor("2011-12-30", timeZone: apia) == nil)
        #expect(CalendarToolHelpers.allDayAnchor("2011-12-31", timeZone: apia) != nil)
        let skipped = Self.allDay(id: "ad", title: "Holiday", day: "2011-12-30")
        let timed = Self.timed(id: "t", title: "Sync", start: "2011-12-31T10:00:00+14:00", end: "2011-12-31T11:00:00+14:00")
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [skipped, timed], timeZone: apia)
        #expect(!output.contains("Holiday"))
        #expect(output.contains(": Sync"))
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        #expect(output.contains("date: \(Self.headerFor(day: "2011-12-31", in: apia))"))
    }

    /// The next date, within about a year, on which one of these zones springs
    /// forward AT local midnight, so "yyyy-MM-dd 00:00:00" does not exist there.
    private static func nextMidnightGap() -> (zone: TimeZone, day: String)? {
        let zones = ["America/Havana", "America/Santiago", "America/Asuncion", "Asia/Beirut"].compactMap { TimeZone(identifier: $0) }
        let probe = DateFormatter()
        probe.locale = Locale(identifier: "en_US_POSIX")
        probe.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        for offset in 1...400 {
            let day = Self.dayDigits(offset: offset)
            for zone in zones {
                probe.timeZone = zone
                if probe.date(from: "\(day)T00:00:00") == nil { return (zone, day) }
            }
        }
        return nil
    }

    @Test("A display zone with no midnight on the date keeps both rows under that date")
    func midnightGapKeepsRowsUnderTheirOwnDate() {
        // The anchor assertion is the load-bearing one: a wall-clock parse of
        // "00:00:00" returns nil on the transition day and the old fallback
        // then keyed the group off the DEVICE instant. The rendered-output
        // assertions below hold on any device zone; they only also fail on
        // the old code when the device zone is east of the display zone.
        guard let gap = Self.nextMidnightGap() else {
            Issue.record("no zone in the fixture list springs forward at midnight within 400 days")
            return
        }
        let parts = gap.day.split(separator: "-").map { Int($0)! }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = gap.zone
        // Every valid calendar date has an anchor in every zone, and it lies
        // ON that date there even when the date has no midnight.
        let anchor = CalendarToolHelpers.allDayAnchor(gap.day, timeZone: gap.zone)
        #expect(anchor != nil)
        if let anchor {
            let c = cal.dateComponents([.year, .month, .day], from: anchor)
            #expect([c.year, c.month, c.day] == parts.map { Optional($0) })
        }
        let allDay = Self.allDay(id: "ad", title: "Holiday", day: gap.day)
        // A meeting mid-morning of the same date, expressed in the zone's
        // post-transition offset via the zone itself.
        // A meeting thirty minutes after the day's first instant (01:00 on a
        // gap day), so an anchor later than the first instant would sort after it.
        // Derived from the Calendar, not from the anchor under test.
        let early = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!.addingTimeInterval(1800)
        let iso = ISO8601DateFormatter()
        let timed = Self.timed(id: "t", title: "Sync", start: iso.string(from: early), end: iso.string(from: early.addingTimeInterval(3600)))
        let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [timed, allDay], timeZone: gap.zone)
        let prevDay = Self.dayDigits(offset: -1, from: gap.day)
        #expect(output.contains("date: \(Self.headerFor(day: gap.day, in: gap.zone))"))
        #expect(!output.contains("date: \(Self.headerFor(day: prevDay, in: gap.zone))"))
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        #expect(output.contains("All day: Holiday\tevent_id: ad"))
        Self.expectAllDayFirst(output)
    }

    @Test("Production tuple overload: compound ids, one header, all-day row first")
    func productionOverloadKeepsAllDayUnderItsDate() {
        let day = Self.dayDigits(offset: 7)
        let allDay = Self.allDay(id: "ad", title: "Holiday", day: day)
        let timed = Self.timed(id: "t", title: "Sync", start: "\(day)T10:00:00-12:00", end: "\(day)T11:00:00-12:00")
        let rows: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] = [
            (event: timed, accountId: "acct", calendarId: "cal", accessRole: "owner"),
            (event: allDay, accountId: "acct", calendarId: "cal", accessRole: "owner"),
        ]
        let output = CalendarToolHelpers.formatGroupedSummary(rows, timeZone: Self.farWest)
        let prevDay = Self.dayDigits(offset: 6)
        #expect(output.contains("date: \(Self.headerFor(day: day, in: Self.farWest))"))
        #expect(!output.contains("date: \(Self.headerFor(day: prevDay, in: Self.farWest))"))
        #expect(output.contains("timezone: \(Self.farWest.identifier)"))
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        #expect(output.contains("All day: Holiday\tevent_id: acct:ad"))
        #expect(output.contains(": Sync\tevent_id: acct:t"))
        Self.expectAllDayFirst(output)
    }

    @Test("The provider date is fixed; every display zone labels the all-day row with that date")
    func displayZoneMatrixKeepsTheProviderDate() {
        let day = Self.dayDigits(offset: 7)
        let prevDay = Self.dayDigits(offset: 6)
        let nextDay = Self.dayDigits(offset: 8)
        let event = Self.allDay(id: "ad", title: "Holiday", day: day)
        let zones = ["Etc/GMT+12", "America/Vancouver", "UTC", "Asia/Kathmandu", "Pacific/Kiritimati"]
            .compactMap { TimeZone(identifier: $0) }
        #expect(zones.count == 5)
        for zone in zones {
            let output = CalendarToolHelpers.formatGroupedSummary(gcalEvents: [event], timeZone: zone)
            #expect(output.contains("date: \(Self.headerFor(day: day, in: zone))"), "\(zone.identifier)")
            #expect(!output.contains("date: \(Self.headerFor(day: prevDay, in: zone))"), "\(zone.identifier)")
            #expect(!output.contains("date: \(Self.headerFor(day: nextDay, in: zone))"), "\(zone.identifier)")
            #expect(output.contains("All day: Holiday\tevent_id: ad"), "\(zone.identifier)")
        }
    }

    @Test("Malformed or non-existent DATE digits have no anchor and are omitted without disturbing the neighbouring row")
    func malformedDateDigitsAreOmitted() {
        let day = Self.dayDigits(offset: 7)
        // The CalDAV ICS parser turns `DTSTART;VALUE=DATE:abcdefgh` into
        // `abcd-ef-gh` (a failed parse still yields eight characters).
        // `0000-01-01` round-trips as year 1 (fails only the year check) and
        // `0001-00-01` as month 12 of the prior year (fails only the month check),
        // so each comparison in the anchor's round-trip guard has its own witness.
        let malformed = ["abcd-ef-gh", "", "2026", "2026-13-05", "2026-02-30", "2026-00-10", "0000-01-01", "0001-00-01"]
        for digits in malformed {
            #expect(CalendarToolHelpers.allDayAnchor(digits, timeZone: Self.farWest) == nil, "\(digits)")
            let bad = Self.allDay(id: "bad", title: "Broken", day: digits)
            let good = Self.allDay(id: "ad", title: "Holiday", day: day)
            let rows: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] = [
                (event: bad, accountId: "acct", calendarId: "cal", accessRole: "owner"),
                (event: good, accountId: "acct", calendarId: "cal", accessRole: "owner"),
            ]
            let output = CalendarToolHelpers.formatGroupedSummary(rows, timeZone: Self.farWest)
            #expect(!output.contains("Broken"), "\(digits)")
            #expect(output.components(separatedBy: "date:").count - 1 == 1, "\(digits)")
            #expect(output.contains("date: \(Self.headerFor(day: day, in: Self.farWest))"), "\(digits)")
            #expect(output.contains("All day: Holiday\tevent_id: acct:ad"), "\(digits)")
        }
        // Positive control for the guard under test.
        #expect(CalendarToolHelpers.allDayAnchor(day, timeZone: Self.farWest) != nil)
    }

    @Test("The day key is Gregorian ASCII: the anchor keys to the provider's own digits and matches a timed instant on that date")
    func dayKeyIsGregorianAscii() {
        // Both row kinds go through `EKEventStoreHelper.dayKey`; a device
        // locale with its own numerals or calendar must not split one date
        // into two groups, so the key is pinned to `yyyy-MM-dd` ASCII.
        let day = Self.dayDigits(offset: 7)
        let zones = ["Etc/GMT+12", "Asia/Kathmandu", "Pacific/Kiritimati"].compactMap { TimeZone(identifier: $0) }
        #expect(zones.count == 3)
        for zone in zones {
            guard let anchor = CalendarToolHelpers.allDayAnchor(day, timeZone: zone) else {
                Issue.record("no anchor in \(zone.identifier)")
                continue
            }
            let key = EKEventStoreHelper.dayKey(anchor, timeZone: zone)
            #expect(key == day, "\(zone.identifier)")
            #expect(key.unicodeScalars.allSatisfy { $0.isASCII }, "\(zone.identifier)")
            #expect(EKEventStoreHelper.dayKey(anchor.addingTimeInterval(10 * 3600), timeZone: zone) == key, "\(zone.identifier)")
        }
    }
}

/// The demo provider is the one in-process WRITER of `GCalDateTime.date`, so
/// its output — not a hand-built fixture — is what the grouped summary must
/// place. Installs `AppDatabase.shared`, hence `.serialized`.
@Suite("CalendarToolHelpers all-day rows from the demo writer", .serialized, .processGlobalState)
struct CalendarToolHelpersDemoAllDayWriterTests {
    /// Gregorian UTC midnight of `yyyy-MM-dd`, built from components — no
    /// DateFormatter, so it cannot share a calendar mistake with the codec.
    private static func gregorianUtcMidnightMs(_ day: String) -> Int64 {
        let parts = day.split(separator: "-").map { Int($0)! }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let date = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!
        return Int64(date.timeIntervalSince1970 * 1000)
    }

    private func install() throws -> (DatabasePool, URL, AppDatabase?) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-allday-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path,
            configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        return (pool, directory, previous)
    }

    @Test("An all-day event the demo provider wrote is emitted as Gregorian ASCII digits and keyed under its own date")
    func demoAllDayRowKeepsItsDate() async throws {
        let fixture = try install()
        defer {
            InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1)
        }
        let farWest = CalendarToolHelpersAllDayDayKeyTests.farWest
        let day = CalendarToolHelpersAllDayDayKeyTests.dayDigits(offset: 7)
        let prevDay = CalendarToolHelpersAllDayDayKeyTests.dayDigits(offset: 6)
        let nextDay = CalendarToolHelpersAllDayDayKeyTests.dayDigits(offset: 8)

        let provider = DemoCalendarProvider(accountId: "demo-acct")
        var input = GCalEventInput()
        input.summary = "Holiday"
        input.startDate = day
        input.endDate = nextDay
        let created = try await provider.createEvent(calendarId: "primary", event: input, sendUpdates: "none")
        // Provider DATE contract: the digits that went in come back unchanged.
        // A device-locale formatter would answer in the device calendar and
        // numerals, which the date-only consumers cannot place.
        #expect(created.start?.date == day)
        #expect(created.end?.date == nextDay)
        #expect(created.isAllDay)

        // Independent oracle on the DURABLE instants: a parser and writer that
        // share a wrong calendar round-trip the text perfectly while storing a
        // different century, so the stored ms are checked against Gregorian
        // UTC midnight built without either formatter.
        let expectedStartMs = Self.gregorianUtcMidnightMs(day)
        let expectedEndMs = Self.gregorianUtcMidnightMs(nextDay)
        let stored = try await fixture.0.read { db -> (Int64, Int64)? in
            try Row.fetchOne(db, sql: "SELECT startMs, endMs FROM demoCalendarEvent WHERE id = ?", arguments: [created.id])
                .map { ($0["startMs"], $0["endMs"]) }
        }
        #expect(stored?.0 == expectedStartMs)
        #expect(stored?.1 == expectedEndMs)

        // A bounded window on that Gregorian day, as calendar_read supplies,
        // must find the row; a window a week earlier must not.
        let windowMin = Date(timeIntervalSince1970: TimeInterval(expectedStartMs) / 1000)
        let windowMax = Date(timeIntervalSince1970: TimeInterval(expectedEndMs) / 1000)
        let listed = try await provider.listEvents(
            calendarId: "primary", timeMin: windowMin, timeMax: windowMax, query: nil,
            singleEvents: true, maxResults: 10, orderBy: "startTime")
        #expect(listed.count == 1)
        let earlier = try await provider.listEvents(
            calendarId: "primary", timeMin: windowMin.addingTimeInterval(-7 * 86_400),
            timeMax: windowMax.addingTimeInterval(-7 * 86_400), query: nil,
            singleEvents: true, maxResults: 10, orderBy: "startTime")
        #expect(earlier.isEmpty)
        guard listed.count == 1 else { return }
        let row = listed[0]
        #expect(row.start?.date == day)

        // The shared parser also serves updateEvent: move the event a day and
        // re-check the durable instant against the independent oracle.
        var moved = input
        moved.startDate = nextDay
        moved.endDate = CalendarToolHelpersAllDayDayKeyTests.dayDigits(offset: 9)
        let updated = try await provider.updateEvent(calendarId: "primary", eventId: created.id ?? "", event: moved, sendUpdates: "none")
        #expect(updated.start?.date == nextDay)
        #expect(updated.end?.date == moved.endDate)
        let storedAfter = try await fixture.0.read { db -> (Int64, Int64)? in
            try Row.fetchOne(db, sql: "SELECT startMs, endMs FROM demoCalendarEvent WHERE id = ?", arguments: [created.id])
                .map { ($0["startMs"], $0["endMs"]) }
        }
        // Both endpoints moved: an update that kept the earlier end would let
        // the older create beat the newer move.
        #expect(storedAfter?.0 == expectedEndMs)
        #expect(storedAfter?.1 == Self.gregorianUtcMidnightMs(moved.endDate!))

        let output = CalendarToolHelpers.formatGroupedSummary(
            [(event: row, accountId: "demo-acct", calendarId: "primary", accessRole: "owner")],
            timeZone: farWest)
        #expect(output.contains("date: \(CalendarToolHelpersAllDayDayKeyTests.headerFor(day: day, in: farWest))"))
        #expect(!output.contains("date: \(CalendarToolHelpersAllDayDayKeyTests.headerFor(day: prevDay, in: farWest))"))
        #expect(output.components(separatedBy: "date:").count - 1 == 1)
        #expect(output.contains("All day: Holiday\tevent_id: demo-acct:\(row.id ?? "")"))
    }
}
