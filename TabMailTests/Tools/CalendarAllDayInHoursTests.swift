/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

// INVARIANT (#2200): an all-day event is found by any hours of a day it covers.
//
//  * `calendar_read` and `calendar_search` list it for any hours of that day in the listing's
//    zone, once, and list no all-day event of the day before or after.
//  * An event with a time is listed only for hours it is in.
//  * `calendar_event_read` opens it by its own start and finds no neighbour.
//  * Each calendar is asked for its events once.
//
//  * One stored with a length instead of an end (CalDAV) covers all the days that length gives.
//
// The real tools over the real Google, Outlook and CalDAV providers. Each fake calendar gives
// only the events its own rule finds in the range it is asked for: Google places an all-day
// event's dates in the calendar's zone, Outlook and CalDAV in UTC.
@Suite("An all-day event is found by any hours of its day", .serialized, .processGlobalState)
struct CalendarAllDayInHoursTests {

    enum Service: String, CaseIterable, Sendable { case google, outlook, calDAV }

    /// The seven zones, and the days the clocks change in the ones that change them.
    static let zones = [
        "Pacific/Pago_Pago", "America/Los_Angeles", "America/St_Johns", "UTC", "Asia/Kathmandu", "Pacific/Auckland", "Pacific/Kiritimati",
    ]

    /// One zone's days: `day(0)` is the day off.
    struct Clock {
        let zone: TimeZone
        private let base: Date
        private let calendar: Calendar

        init(_ id: String, on instant: Date? = nil) throws {
            zone = try #require(TimeZone(identifier: id))
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = zone
            calendar = gregorian
            base = gregorian.startOfDay(for: instant ?? Date().addingTimeInterval(10 * 86_400))
        }

        /// An ordinary day, and the zone's next two days on which the clocks change.
        static func days(_ id: String) throws -> [Clock] {
            let zone = try #require(TimeZone(identifier: id))
            var clocks = [try Clock(id)]
            var next = zone.nextDaylightSavingTimeTransition(after: Date())
            while let change = next, clocks.count < 3 {
                clocks.append(try Clock(id, on: change))
                next = zone.nextDaylightSavingTimeTransition(after: change)
            }
            return clocks
        }

        func at(_ offset: Int, _ hour: Int) throws -> Date {
            let day = try #require(calendar.date(byAdding: .day, value: offset + hour / 24, to: base))
            return try #require(calendar.date(bySettingHour: hour % 24, minute: 0, second: 0, of: day))
        }
        /// The digits of a day `offset` days on, with `hour` when one is given.
        func text(_ offset: Int, _ hour: Int? = nil) throws -> String {
            let parts = calendar.dateComponents([.year, .month, .day], from: try at(offset, hour ?? 12))
            let day = String(format: "%04d-%02d-%02d", try #require(parts.year), try #require(parts.month), try #require(parts.day))
            return hour.map { day + String(format: "T%02d:00:00", $0 % 24) } ?? day
        }
    }

    /// An event as each fake stores it: the dates of an all-day one, the instants of a timed one.
    struct Stored: Sendable {
        let title: String
        let dates: (first: String, end: String)?
        let times: (start: Date, end: Date)?
        /// CalDAV only: the DURATION an all-day event is stored with instead of its end.
        var duration: String? = nil
        /// CalDAV only: the first day of a weekly series this event is the second meeting of, moved to its dates.
        var movedInSeries: String? = nil
        /// CalDAV only: the first day of a weekly series whose second meeting this event is, where the rule puts it.
        var secondInSeries: String? = nil

        /// Whether a calendar that places dates in `zone` finds it from `from` to `to`.
        func isFound(from: Date, to: Date, datesIn zone: TimeZone) -> Bool {
            let (start, end) = times ?? (Self.midnight(dates?.first, zone), Self.midnight(dates?.end, zone))
            return start == end ? start >= from && start < to : start < to && end > from
        }
        private static func midnight(_ date: String?, _ zone: TimeZone) -> Date {
            CalendarToolHelpers.allDayAnchor(date ?? "", timeZone: zone) ?? .distantPast
        }
    }

    /// The all-day events only CalDAV can hold that cover `day(0)`: one with no length, and ones stored with a length.
    private static let calDAVOnly = ["length", "length-last", "moved", "point", "second", "week"]

    private static func stored(_ clock: Clock, _ service: Service) throws -> [Stored] {
        func off(_ title: String, _ first: Int, _ end: Int) throws -> Stored {
            Stored(title: title, dates: (try clock.text(first), try clock.text(end)), times: nil)
        }
        func timed(_ title: String, _ offset: Int, _ from: Int, _ to: Int) throws -> Stored {
            Stored(title: title, dates: nil, times: (try clock.at(offset, from), try clock.at(offset, to)))
        }
        var all = [
            try off("before", -1, 0), try off("off", 0, 1), try off("after", 1, 2), try off("away", -1, 2),
            try timed("yesterday", -1, 18, 19), try timed("early", 0, 6, 7), try timed("late", 0, 20, 21), try timed("tomorrow", 1, 6, 7),
        ]
        // Google and Outlook keep no all-day event without a length.
        if service == .calDAV {
            all += [try off("point-before", -1, -1), try off("point", 0, 0), try off("point-after", 1, 1)]
            func lasting(
                _ title: String, _ first: Int, _ days: Int, _ duration: String, movedInSeries: String? = nil, secondInSeries: String? = nil
            ) throws -> Stored {
                Stored(title: title, dates: (try clock.text(first), try clock.text(first + days)), times: nil, duration: duration,
                       movedInSeries: movedInSeries, secondInSeries: secondInSeries)
            }
            all += [
                try lasting("length-before", -3, 3, "P3D"), try lasting("length", -1, 3, "P3D"), try lasting("length-last", -2, 3, "P3D"),
                try lasting("length-after", 1, 3, "P3D"), try lasting("week-before", -7, 7, "P1W"), try lasting("week", -6, 7, "P1W"),
                try lasting("second", -1, 3, "P3D", secondInSeries: try clock.text(-8)),
                try lasting("second-before", -3, 3, "P3D", secondInSeries: try clock.text(-10)),
                try lasting("moved", -1, 3, "P3D", movedInSeries: try clock.text(-30)),
                try lasting("moved-before", -3, 3, "P3D", movedInSeries: try clock.text(-30)),
            ]
        }
        return all
    }

    /// The real provider over a fake calendar holding `events`, all of the range it is asked for.
    private static func provider(
        _ service: Service, _ events: [Stored], on http: FakeHTTP.Scenario, googleZone: TimeZone
    ) -> any CalendarProvider {
        @Sendable func query(_ request: FakeHTTP.Request, _ name: String) -> Date? {
            URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == name }?.value.flatMap(Date.fromISO8601)
        }
        @Sendable func found(_ from: Date?, _ to: Date?, _ zone: TimeZone) -> [Stored] {
            guard let from, let to else { return [] }
            return events.filter { $0.isFound(from: from, to: to, datesIn: zone) }
        }
        switch service {
        case .google:
            http.register(path: "/calendarList", method: "GET", response: .json(
                raw: #"{"items":[{"id":"primary","summary":"Work","primary":true,"selected":true,"accessRole":"owner"}]}"#))
            http.register(path: "/calendars/primary/events", method: "GET") { request in
                let items = found(query(request, "timeMin"), query(request, "timeMax"), googleZone).map { event in
                    let (start, end) = event.dates.map { (#""date":"\#($0.first)""#, #""date":"\#($0.end)""#) }
                        ?? event.times.map { (#""dateTime":"\#($0.start.iso8601String())""#, #""dateTime":"\#($0.end.iso8601String())""#) }
                        ?? ("", "")
                    return #"{"id":"\#(event.title)","summary":"Trip \#(event.title)","status":"confirmed","start":{\#(start)},"end":{\#(end)}}"#
                }
                return .json(raw: #"{"items":[\#(items.joined(separator: ","))]}"#)
            }
            return GoogleCalendarProvider(accessToken: { _ in "test-token" }, session: http.session)
        case .outlook:
            http.register(path: "/v1.0/me/calendars", method: "GET", response: .json(
                raw: #"{"value":[{"id":"primary","name":"Calendar","isDefaultCalendar":true,"color":"auto"}]}"#))
            http.register(path: "/v1.0/me/calendarView", method: "GET") { request in
                let items = found(query(request, "startDateTime"), query(request, "endDateTime"), .gmt).map { event in
                    let (start, end) = event.dates.map { ("\($0.first)T00:00:00", "\($0.end)T00:00:00") }
                        ?? event.times.map { (String($0.start.iso8601String(timeZone: .gmt).prefix(19)), String($0.end.iso8601String(timeZone: .gmt).prefix(19))) }
                        ?? ("", "")
                    return """
                        {"id":"\(event.title)","subject":"Trip \(event.title)","isAllDay":\(event.dates != nil),\
                        "start":{"dateTime":"\(start).0000000","timeZone":"UTC"},"end":{"dateTime":"\(end).0000000","timeZone":"UTC"}}
                        """
                }
                return .json(raw: #"{"value":[\#(items.joined(separator: ","))]}"#)
            }
            return ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session)
        case .calDAV:
            @Sendable func answer(_ responses: String) -> FakeHTTP.CannedResponse {
                .raw(statusCode: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data("""
                    <?xml version="1.0" encoding="utf-8"?>
                    <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">\(responses)</d:multistatus>
                    """.utf8))
            }
            http.register(path: "/cal/", method: "PROPFIND", response: answer("""
                <d:response><d:href>/cal/</d:href><d:propstat><d:prop><d:displayname>Work</d:displayname>
                <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
                <d:current-user-privilege-set><d:privilege><d:write/></d:privilege></d:current-user-privilege-set>
                <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
                </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                """))
            http.register(path: "/cal/", method: "REPORT") { request in
                func digits(_ date: Date) -> String {
                    date.iso8601String(timeZone: .gmt).prefix(19).replacingOccurrences(of: "[-:]", with: "", options: .regularExpression) + "Z"
                }
                let body = String(decoding: request.body ?? Data(), as: UTF8.self)
                func bound(_ name: String) -> Date? {
                    guard let range = body.range(of: #"\#(name)="[0-9TZ]+""#, options: .regularExpression) else { return nil }
                    let value = Array(body[range].filter { $0.isNumber })
                    guard value.count == 14 else { return nil }
                    let part = { (from: Int, to: Int) in String(value[from..<to]) }
                    return Date.fromISO8601("\(part(0, 4))-\(part(4, 6))-\(part(6, 8))T\(part(8, 10)):\(part(10, 12)):\(part(12, 14))Z")
                }
                return answer(found(bound("start"), bound("end"), .gmt).map { event in
                    let date = { (day: String) in ";VALUE=DATE:" + day.replacingOccurrences(of: "-", with: "") }
                    let (start, end) = event.dates.map { (date($0.first), date($0.end)) }
                        ?? event.times.map { (":" + digits($0.start), ":" + digits($0.end)) } ?? ("", "")
                    let head = ["BEGIN:VEVENT", "UID:\(event.title)", "DTSTAMP:20260101T000000Z"]
                    var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//x//EN"]
                    var place: [String] = []
                    if let first = event.movedInSeries, let firstDay = RecurrenceTail.Day(iso: first) {
                        lines += head + ["SUMMARY:Trip series", "DTSTART\(date(first))", "DURATION:P1D", "RRULE:FREQ=WEEKLY;COUNT=2", "END:VEVENT"]
                        place = ["RECURRENCE-ID\(date(firstDay.adding(days: 7).description))"]
                    }
                    let rule = event.secondInSeries == nil ? [] : ["RRULE:FREQ=WEEKLY;COUNT=2"]
                    lines += head + place + rule + ["SUMMARY:Trip \(event.title)", "DTSTART\(event.secondInSeries.map(date) ?? start)", event.duration.map { "DURATION:\($0)" } ?? "DTEND\(end)"]
                    let ics = (lines + ["END:VEVENT", "END:VCALENDAR", ""]).joined(separator: "\r\n")
                    return """
                        <d:response><d:href>/cal/\(event.title).ics</d:href><d:propstat><d:prop><d:getetag>"1"</d:getetag>
                        <c:calendar-data>\(ics)</c:calendar-data></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                        """
                }.joined())
            }
            return OccurrenceWireFixture.makeProvider(http)
        }
    }

    /// Runs `body` with the fake calendar of `service` as the only account's, and gives it the
    /// number of times the calendar was asked for events so far.
    private static func with(
        _ service: Service, _ clock: Clock, _ body: (_ asked: () -> Int) async throws -> Void
    ) async throws {
        let id = "all-day-\(service.rawValue)", http = FakeHTTP.Scenario()
        defer { http.close() }
        // The Google calendar's zone is the one furthest from the listing's.
        let east = clock.zone.secondsFromGMT() > 0
        let googleZone = try #require(TimeZone(identifier: east ? "Pacific/Pago_Pago" : "Pacific/Kiritimati"))
        let provider = Self.provider(service, try stored(clock, service), on: http, googleZone: googleZone)
        let db = try CalendarQueueTestDatabase(accountId: id)
        await AccountManager.shared.registerCalendarProviderForTesting(accountId: id, provider: provider)
        var failure: Error?
        do {
            try await body {
                http.recordedCalls().filter {
                    $0.method == "REPORT" || $0.url.contains("/calendarView?") || $0.url.contains("/primary/events?")
                }.count
            }
        } catch { failure = error }
        await AccountManager.shared.unregisterCalendarProviderForTesting(accountId: id)
        db.finish()
        if let failure { throw failure }
    }

    /// The events an answer names, sorted, each as often as it stands there.
    private static func titles(_ answer: String) -> [String] {
        answer.matches(of: /Trip ([a-z-]+)/).map { String($0.1) }.sorted()
    }

    @Test("both lists show the day off for any hours of it, once, and no neighbour", arguments: Service.allCases, zones)
    func anyHours(service: Service, zone: String) async throws {
        for clock in try Clock.days(zone) {
            let day = try clock.text(0)
            try await Self.with(service, clock) { asked in
                for (from, to) in [(0, 1), (8, 10), (9, 12), (17, 21), (17, 23), (23, 24), (0, 24)] {
                    let arguments: [String: JSONValue] = [
                        "from_date": .string(try clock.text(0, from)), "to_date": .string(try clock.text(0, to)), "timezone": .string(zone),
                    ]
                    var expected = ["away", "off"]
                    if service == .calDAV { expected += Self.calDAVOnly }
                    if from < 7, to > 6 { expected.append("early") }
                    if from < 21, to > 20 { expected.append("late") }
                    let before = asked()
                    let read = try await CalendarReadTool().execute(arguments: arguments)
                    #expect(Self.titles(read) == expected.sorted(), "\(day) \(from)-\(to): \(read)")
                    let search = try await CalendarSearchTool().execute(arguments: arguments.merging(["query": .string("Trip")]) { $1 })
                    #expect(Self.titles(search) == expected.sorted(), "\(day) \(from)-\(to): \(search)")
                    #expect(asked() - before == 2, "each tool asks the calendar once")
                }
            }
        }
    }

    @Test("whole days list what covers them, and nothing of the days beside them", arguments: Service.allCases, zones)
    func wholeDays(service: Service, zone: String) async throws {
        for clock in try Clock.days(zone) {
            try await Self.with(service, clock) { _ in
                let day = try clock.text(0)
                let read = try await CalendarReadTool().execute(
                    arguments: ["from_date": .string(day), "to_date": .string(day), "timezone": .string(zone)])
                #expect(Self.titles(read) == (["away", "early", "late", "off"] + (service == .calDAV ? Self.calDAVOnly : [])).sorted(), "\(read)")
                guard service == .calDAV else { return }
                for title in ["length", "moved", "second"] {
                    #expect(read.contains("All day, \(try clock.text(-1)) to \(try clock.text(1)): Trip \(title)"), "\(read)")
                }
            }
        }
    }

    @Test("the day off opens by its own start, and an event with a time by its own", arguments: Service.allCases, zones)
    func opensByStart(service: Service, zone: String) async throws {
        for clock in try Clock.days(zone) {
            try await Self.with(service, clock) { asked in
                let tool = CalendarEventReadTool(
                    context: ToolContext(db: try TestDatabase.make(), translator: ChatIdTranslator.createIsolated(), deviceZone: .gmt))
                func open(_ start: String) async throws -> [String] {
                    Self.titles(try await tool.execute(arguments: ["start_iso": .string(start), "timezone": .string(zone)]))
                }
                let atMidnight = try await open(clock.text(0, 0)), atSix = try await open(clock.text(0, 6)), atNoon = try await open(clock.text(0, 12))
                #expect(atMidnight == ["off"] + (service == .calDAV ? ["point"] : []))
                #expect(atSix == ["early"])
                #expect(atNoon == [])
                #expect(asked() == 3)
            }
        }
    }
}
