/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

// MARK: - The delete card says when a repeating series goes with every occurrence (#639)
//
// INVARIANT (system property): the confirmation card for a delete that removes a repeating
// series says so, and names its rule, before any delete request is sent; a card for one
// occurrence says the rest of the series stays instead, true on every provider (Google,
// Outlook and CalDAV delete only it; CalDAV refuses with nothing deleted where it can't); an event that does not repeat gets no line. Google
// Calendar asks the same question in its delete dialog. The event the card is built from is
// the one the tool reads, so the shapes below are the ones each provider reads back: a series
// (a rule, no series it belongs to), a Google or Outlook occurrence (no rule, its series
// named), a CalDAV occurrence (its series' rule AND its series named, or no rule on a row of a
// resource holding only changed occurrences), and a single event. The CalDAV cases, end to end
// on a fake server, are pinned in `CalDAVOccurrenceDeleteToolToWireTests`.

@Suite("calendar_event_delete: the card says when a repeating series is deleted", .serialized, .processGlobalState)
struct CalendarSeriesDeleteCardTests {

    /// Keeps each card and declines it, so nothing is queued and the card alone is tested.
    @MainActor
    private final class DecliningSink: AgentUISink {
        // The user has answered: these tests are about what comes after.
        func seriesQuestionAnswered(_ series: String) -> Bool { true }
        var confirmations: [AgentToolRouter.ActionConfirmation] = []
        func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
            confirmations.append(confirmation)
            confirmation.onRespond(false)
        }
    }

    private static func event(
        id: String, recurrence: [String]?, recurringEventId: String?,
        start: Date = Date().addingTimeInterval(7 * 24 * 60 * 60), zone: String? = nil
    ) -> GCalEvent {
        return GCalEvent(
            id: id, summary: "Standup", location: nil, description: nil,
            start: GCalDateTime(dateTime: start.iso8601String(), date: nil, timeZone: zone),
            end: GCalDateTime(dateTime: start.addingTimeInterval(30 * 60).iso8601String(), date: nil, timeZone: nil),
            attendees: nil, organizer: nil, recurrence: recurrence, transparency: nil,
            status: "confirmed", htmlLink: nil, created: nil, updated: nil,
            recurringEventId: recurringEventId)
    }

    /// The lines on the card `calendar_event_delete` shows for `event`, read through a mock
    /// provider; the card is declined, and the test checks that no delete was sent.
    private func cardLines(for event: GCalEvent, accountId: String, scope: String? = nil) async throws -> [String] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        try await pool.writeWithoutTransaction { db in
            var account = Account(emailAddress: "cal@example.com", displayName: "Cal", provider: .gmail)
            account.id = accountId
            try account.insert(db)
        }
        let mock = MockCalendarProvider()
        await mock.setGetEventResult(event)
        await AccountManager.shared.registerCalendarProviderForTesting(accountId: accountId, provider: mock)
        defer {
            Task { await AccountManager.shared.unregisterCalendarProviderForTesting(accountId: accountId) }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        }

        let compound = CompoundEventId.make(accountId: accountId, eventId: event.id ?? "")
        var arguments: [String: JSONValue] = ["event_id": .string(compound)]
        if let scope { arguments["delete_scope"] = .string(scope) }
        let sink = DecliningSink()
        await #expect(throws: ToolDeclinedError.self) {
            _ = try await CalendarEventDeleteTool(context: ToolContext(db: pool, translator: MockChatIdTranslator())).execute(
                arguments: WhichOnesArguments.delete(arguments),
                invocation: ToolInvocation(uiSink: sink, sessionKey: accountId))
        }
        let deleted = await mock.deletedEvents
        #expect(deleted.isEmpty, "a delete was sent for a card the user declined: \(deleted.map(\.eventId))")
        let cards = await MainActor.run { sink.confirmations.map { $0.calendarEvents.flatMap(\.changes) } }
        #expect(cards.count == 1, "expected one confirmation card, got \(cards.count)")
        return cards.first ?? []
    }

    @Test("a series read by its own id: the card says every occurrence will be deleted and names the rule")
    func seriesCardSaysItRepeats() async throws {
        let series = Self.event(
            id: "series-1", recurrence: ["RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=10"], recurringEventId: nil)
        let lines = try await cardLines(for: series, accountId: "series-delete-card", scope: "all")
        #expect(lines == [CalendarToolHelpers.seriesDeleteNote, "Repeats weekly on Monday, Wednesday (10 times)"],
                "the card for deleting a repeating series does not say it repeats: \(lines)")
    }

    /// The occurrence card's line, written out so this suite also compiles, and fails, on the code
    /// before the line existed (the red-first run for #639).
    static let occurrenceLine = "One occurrence of a repeating event; the rest of the series stays."

    @Test("one occurrence, on Google or Outlook (no rule) and on CalDAV (its series' rule, or none on a changed-only row): the card says the rest of the series stays")
    func occurrenceCardsSayTheRestStays() async throws {
        let shapes = [
            ("google-outlook-occurrence", Self.event(id: "series-1_occurrence", recurrence: nil, recurringEventId: "series-1")),
            ("caldav-occurrence", Self.event(
                id: CalDAVOccurrences.OccurrenceId.make(seriesHref: "/cal/standup.ics", key: "20990105T140000Z"),
                recurrence: ["RRULE:FREQ=WEEKLY"], recurringEventId: "/cal/standup.ics")),
            ("caldav-changed-only-row", Self.event(
                id: CalDAVOccurrences.OccurrenceId.make(seriesHref: "/cal/invite.ics", key: "20990105T140000Z"),
                recurrence: nil, recurringEventId: "/cal/invite.ics")),
        ]
        for (name, event) in shapes {
            let lines = try await cardLines(for: event, accountId: "occurrence-delete-card-\(name)", scope: "this_only")
            #expect(lines == [Self.occurrenceLine], "the \(name) card does not say only one occurrence is meant: \(lines)")
        }
    }

    @Test("an event that does not repeat: no line")
    func singleEventCardHasNoLine() async throws {
        let single = Self.event(id: "single-1", recurrence: nil, recurringEventId: nil)
        let lines = try await cardLines(for: single, accountId: "single-delete-card")
        #expect(lines.isEmpty, "the card for an event that does not repeat has a line: \(lines)")
    }

    private static func words(_ recurrence: [String]) -> String? {
        CalendarToolHelpers.storedRecurrenceSummary(event(id: "series-2", recurrence: recurrence, recurringEventId: nil))
    }

    @Test("a stored rule in the card's words: interval, days, months, count, until", arguments: [
        (["RRULE:FREQ=DAILY"], "daily"),
        (["RRULE:FREQ=MONTHLY;INTERVAL=2;BYDAY=-1FR"], "every 2 months on the last Friday"),
        (["EXDATE:20990105", "RRULE:FREQ=YEARLY;BYMONTH=3;BYMONTHDAY=1"], "yearly on day 1 in March"),
        (["RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=10;WKST=SU"], "weekly on Monday, Wednesday week starts Sunday (10 times)"),
        // One weekday and one position of it are that numbered weekday, as Outlook stores it.
        (["RRULE:FREQ=MONTHLY;BYDAY=TU;BYSETPOS=2"], "monthly on the second Tuesday"),
    ] as [([String], String)])
    func storedRuleInWords(_ recurrence: [String], _ expected: String) {
        #expect(Self.words(recurrence) == expected)
    }

    @Test("a stored end is the day of the last occurrence, in the device's zone")
    func storedEndInWords() throws {
        // A daily series at noon in the device's zone, so its last day has one name there.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.startOfDay(for: Date())
        let start = try #require(calendar.date(byAdding: .hour, value: 12, to: today))
        let last = try #require(calendar.date(byAdding: .day, value: 30, to: start))
        let shown = FixedDateFormat.formatter("yyyy-MM-dd", timeZone: .current).string(from: last)
        // The end as an instant at the last occurrence, one second before the next, and as a bare date.
        let utc = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss'Z'", timeZone: .gmt)
        let next = try #require(calendar.date(byAdding: .day, value: 1, to: last))
        for until in [utc.string(from: last), utc.string(from: next.addingTimeInterval(-1)),
                      FixedDateFormat.formatter("yyyyMMdd", timeZone: .current).string(from: last)] {
            let series = Self.event(id: "series-2", recurrence: ["RRULE:FREQ=DAILY;UNTIL=\(until)"], recurringEventId: nil,
                                    start: start, zone: TimeZone.current.identifier)
            #expect(CalendarToolHelpers.storedRecurrenceSummary(series) == "daily (until \(shown))", "stored \(until)")
        }
    }

    @Test("a rule the words can't say whole gets none, and the card still says every occurrence goes (#704)", arguments: [
        ["RRULE:FREQ=MONTHLY;BYDAY=TU,TH;BYSETPOS=2"],
        ["RRULE:FREQ=YEARLY;BYWEEKNO=20;BYDAY=MO"],
        ["RRULE:FREQ=YEARLY;BYYEARDAY=100"],
        ["RRULE:FREQ=DAILY;BYHOUR=9,17"],
        ["RRULE:FREQ=HOURLY;INTERVAL=2"],
        ["RRULE:FREQ=YEARLY;BYMONTH=13"],
        ["RRULE:FREQ=FORTNIGHTLY"],
        ["RRULE:FREQ=WEEKLY;BYDAY=MO", "RRULE:FREQ=WEEKLY;BYDAY=TH"],
        ["RRULE:FREQ=WEEKLY;BYDAY=MO", "RDATE:20990105T100000Z"],
        ["RDATE:20990105"],
    ])
    func unsayableRuleGetsNoWords(_ recurrence: [String]) {
        #expect(Self.words(recurrence) == nil, "shown as \(Self.words(recurrence) ?? "none")")
        let series = Self.event(id: "series-2", recurrence: recurrence, recurringEventId: nil)
        #expect(CalendarToolHelpers.seriesDeleteLines(series) == [CalendarToolHelpers.seriesDeleteNote])
        #expect(CalendarToolHelpers.followingDeleteLines(series: series, moved: nil).count == 1)
    }

    /// The event popover's line, exactly as `EventPillPopover.describeRecurrence` gave it before
    /// it moved to `CalendarToolHelpers` (#639): the move must not change it. The old function was
    /// private to the view, so this pin was checked against its removed source by a side-by-side
    /// run over these same inputs before the move landed.
    @Test("the event popover's rule line is unchanged by the move", arguments: [
        (nil, "Recurring"),
        ("", "Recurring"),
        ("RRULE:FREQ=WEEKLY", "Repeats weekly"),
        ("RRULE:FREQ=WEEKLY;INTERVAL=2", "Repeats every 2 weeks"),
        ("rrule:freq=monthly;interval=3", "Repeats every 3 months"),
        ("FREQ=DAILY", "Repeats daily"),
        ("RRULE:FREQ=YEARLY;INTERVAL=1", "Repeats yearly"),
        ("RRULE:FREQ=HOURLY;INTERVAL=2", "Recurring"),
        ("RRULE:INTERVAL=2", "Recurring"),
        ("RRULE:FREQ=DAILY;INTERVAL=0", "Repeats daily"),
        ("RRULE:FREQ=DAILY;INTERVAL=x", "Repeats daily"),
        ("RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=10;INTERVAL=4", "Repeats every 4 weeks"),
        ("RRULE:FREQ", "Recurring"),
        ("RRULE:FREQ=MINUTELY", "Recurring"),
    ] as [(String?, String)])
    func popoverLineUnchanged(_ rrule: String?, _ expected: String) {
        #expect(CalendarToolHelpers.popoverRecurrenceLine(rrule) == expected)
    }
}
