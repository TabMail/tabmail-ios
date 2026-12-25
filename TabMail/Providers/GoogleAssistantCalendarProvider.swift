/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// A Google calendar as the assistant's tools use it: through Google's server for assistants only
/// (`GoogleAssistantConnection`), never through the normal Calendar API (ADR-IOS-131).
///
/// A change that Google asks the user about throws `GoogleAsks`: nothing is changed then, and the same change
/// goes on with `answering`. What Google's server can't do (a repeat rule changed, a series split or
/// ended) is refused before anything is sent.
struct GoogleAssistantCalendarProvider: CalendarProvider {

    /// Google wants the user to confirm the change first.
    struct GoogleAsks: Error {
        let open: GoogleAssistantConnection.OpenQuestion
    }

    /// Gives the address Google has for the account. The user can edit the one in the app's settings, so it isn't that one.
    let address: @Sendable () async throws -> String
    private(set) var connection: GoogleAssistantConnection
    /// Shows a question Google asks before a read.
    private(set) var askAboutRead: GoogleAssistantConnection.Ask

    private var known = Known()
    private var tapped: (open: GoogleAssistantConnection.OpenQuestion, choice: String)?

    init(address: @escaping @Sendable () async throws -> String, connection: GoogleAssistantConnection, askAboutRead: @escaping GoogleAssistantConnection.Ask) {
        self.address = address
        self.connection = connection
        self.askAboutRead = askAboutRead
    }

    /// This calendar for one change: the one `open` asks about, sent with the choice the user tapped.
    func answering(_ open: GoogleAssistantConnection.OpenQuestion, choice: String) -> Self {
        var provider = finishing()
        provider.tapped = (open, choice)
        return provider
    }

    /// This calendar for something already under way (`GoogleAssistantConnection.finishing`).
    func finishing() -> Self {
        var provider = self
        provider.connection = connection.finishing()
        return provider
    }

    /// This calendar for one request of the assistant, whose chat `ask` shows questions in.
    func asking(_ ask: @escaping GoogleAssistantConnection.Ask) -> Self {
        var provider = self
        provider.askAboutRead = ask
        return provider
    }

    func withoutQuestions() -> any CalendarProvider { asking { _ in nil } }

    /// This calendar without anything it learned from Google. What is still on its way to the old one stays there.
    func anew() -> Self {
        var provider = self
        provider.known = Known()
        return provider
    }

    var calendarAppName: String { "Google Calendar" }

    // MARK: - Calendars

    /// What Google is asked for once: every call counts against the app's daily number at Google. In memory only,
    /// shared by the copies `answering` and `asking` make.
    private final class Known: Sendable {
        let calendars = Mutex<[GCalCalendar]?>(nil)
        let address = Mutex<String?>(nil)
    }

    /// The account's own address: the ID of its main calendar, and the creator of what it makes. Call it after a
    /// read, which has renewed or refused the sign-in by then.
    private func ownAddress() async throws -> String {
        if let address = known.address.withLock({ $0 }) { return address }
        let address = try await self.address().lowercased()
        // An empty one would match nobody: an event that was made would count as not made.
        guard !address.isEmpty else { throw GoogleAssistantError.unreadableAnswer }
        known.address.withLock { $0 = address }
        return address
    }

    private struct CalendarPage: Decodable {
        struct Item: Decodable {
            let id: String
            let summary: String?
        }
        let calendars: [Item]?
        let nextPageToken: String?
    }

    /// The main calendar first. Google's server doesn't say which one that is: it is the one whose ID is the
    /// account's address (measured). Which calendars show only busy times comes with their events
    /// (`GCalEvent.calendarAccessRole`).
    func listCalendars() async throws -> [GCalCalendar] {
        if let list = known.calendars.withLock({ $0 }) { return list }
        var items: [CalendarPage.Item] = []
        var pageToken: String?
        repeat {
            var arguments: [String: JSONValue] = ["pageSize": .int(Self.pageSize)]
            arguments["pageToken"] = pageToken.map { .string($0) }
            let page: CalendarPage = try Self.decode(await read(.listCalendars, arguments).value)
            items += page.calendars ?? []
            pageToken = page.nextPageToken
        } while pageToken?.isEmpty == false
        let own = try await ownAddress()
        // Without it no calendar would be shown, and the assistant would say there are no events.
        guard items.contains(where: { $0.id.lowercased() == own }) else { throw GoogleAssistantError.unreadableAnswer }
        let list = items.map {
            GCalCalendar(id: $0.id, summary: $0.summary, primary: $0.id.lowercased() == own, accessRole: nil, backgroundColor: nil, selected: nil)
        }.sorted { a, b in
            a.primary == b.primary ? (a.summary ?? "") < (b.summary ?? "") : a.primary == true
        }
        known.calendars.withLock { $0 = list }
        return list
    }

    /// The next `listCalendars` asks Google again.
    func forgetCalendars() { known.calendars.withLock { $0 = nil } }

    func primaryCalendarId() async throws -> String { Self.primary }

    /// Whether `event` is the user's own, in their main calendar. Measured there: Google asks about every
    /// delete. False when it can't be told.
    func isOwnMeeting(_ event: GCalEvent, calendarId: String?) async -> Bool {
        guard let own = try? await ownAddress(), event.organizer?.email?.lowercased() == own else { return false }
        return [Self.primary, own].contains(calendarId?.lowercased())
    }

    private static let primary = "primary"
    /// The most Google gives at once.
    private static let pageSize = 250

    // MARK: - Reading events

    func listEvents(
        calendarId: String, timeMin: Date?, timeMax: Date?, query: String?, singleEvents: Bool, maxResults: Int, orderBy: String
    ) async throws -> [GCalEvent] {
        guard singleEvents, let timeMin, let timeMax else {
            throw CalendarProviderError.notSupported("Google Calendar lists single dates of a given period only")
        }
        return try await events(
            in: calendarId, from: timeMin, to: timeMax, query: query, onlyDefault: true, orderBy: orderBy, limit: maxResults
        ).items.map(\.event)
    }

    private struct Listed {
        let event: GCalEvent
        /// The address of the account that made it.
        let creator: String?
    }

    /// The events of a period, on as many pages as `limit` needs. `onlyDefault` leaves out focus time, birthdays
    /// and the like, as the normal calendar's listing does.
    private func events(
        in calendarId: String, from: Date, to: Date, query: String? = nil, onlyDefault: Bool,
        orderBy: String = "startTime", limit: Int = .max
    ) async throws -> (items: [Listed], serverTime: Date?) {
        struct Page: Decodable {
            let accessRole: String?
            let events: [JSONValue]?
            let nextPageToken: String?
        }
        struct Made: Decodable {
            struct Creator: Decodable { let email: String? }
            let creator: Creator?
        }
        var arguments = Self.calendar(calendarId)
        arguments["startTime"] = .string(Self.localTime(from, in: .current))
        arguments["endTime"] = .string(Self.localTime(to, in: .current))
        arguments["timeZone"] = .string(TimeZone.current.identifier)
        arguments["orderBy"] = .string(orderBy)
        arguments["pageSize"] = .int(min(limit, Self.pageSize))
        if onlyDefault { arguments["eventType"] = .array([.string("DEFAULT")]) }
        if let query, !query.isEmpty { arguments["fullText"] = .string(query) }

        var items: [Listed] = []
        var serverTime: Date?
        repeat {
            let answer = try await read(.listEvents, arguments)
            let page: Page = try Self.decode(answer.value)
            for value in page.events ?? [] {
                var event = try Self.event(value)
                guard event.status != "cancelled" else { continue }
                event.calendarAccessRole = page.accessRole
                items.append(Listed(event: event, creator: (try Self.decode(value) as Made).creator?.email))
            }
            serverTime = answer.serverTime
            arguments["pageToken"] = page.nextPageToken.flatMap { $0.isEmpty ? nil : .string($0) }
        } while arguments["pageToken"] != nil && items.count < limit
        return (Array(items.prefix(limit)), serverTime)
    }

    func getEvent(calendarId: String, eventId: String) async throws -> GCalEvent {
        try Self.event(await read(.getEvent, Self.calendar(calendarId, event: eventId)).value)
    }

    func occurrence(calendarId: String, eventId: String, recurrenceId: String, recurrenceIdZone: TimeZone) async throws -> GCalEvent {
        let window = try GoogleCalendarProvider.occurrenceWindow(recurrenceId: recurrenceId, zone: recurrenceIdZone)
        let named = try await getEvent(calendarId: calendarId, eventId: eventId)
        let seriesId = named.recurringEventId.flatMap { $0.isEmpty ? nil : $0 } ?? eventId
        let around = try await events(in: calendarId, from: window.from, to: window.to, onlyDefault: false).items.map(\.event)
        return try GoogleCalendarProvider.selectOccurrence(
            in: around.filter { $0.recurringEventId == seriesId }, masterId: seriesId, recurrenceId: recurrenceId,
            zone: recurrenceIdZone, naming: seriesId == eventId ? nil : eventId
        ).instance
    }

    /// Google's server takes no ID of the app's, so a new event is known by its title and time, made by this
    /// account after the user's tap. The phone's clock may be wrong: only the time since the tap is taken from
    /// it, counted back from the server's own. Throws when that can't be told.
    func createdEventId(calendarId: String, event: GCalEventInput, start: Date, askedAt: Date) async throws -> String? {
        let day: TimeInterval = 86_400
        let around = try await events(
            in: calendarId, from: start.addingTimeInterval(-day), to: start.addingTimeInterval(day), onlyDefault: true)
        let sinceAsked = Date().timeIntervalSince(askedAt)
        let own = try await ownAddress()
        for listed in around.items where listed.creator?.lowercased() == own && Self.isSame(listed.event, as: event) {
            guard let serverTime = around.serverTime, sinceAsked >= 0,
                  let created = listed.event.created.flatMap(Date.fromISO8601) else {
                throw GoogleAssistantError.unreadableAnswer
            }
            guard created >= serverTime.addingTimeInterval(-sinceAsked - Self.clockTolerance) else { continue }
            return listed.event.recurringEventId ?? listed.event.id
        }
        return nil
    }

    /// Google gives its times in whole seconds, and the phone's clock may be set in between.
    private static let clockTolerance: TimeInterval = 60

    private static func isSame(_ event: GCalEvent, as asked: GCalEventInput) -> Bool {
        func trimmed(_ text: String?) -> String { (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func isAt(_ time: GCalDateTime?, _ day: String?, _ instant: String?) -> Bool {
            if let day { return time?.date == day }
            return instant.flatMap(Date.fromISO8601) == time?.dateTime.flatMap(Date.fromISO8601)
        }
        return trimmed(event.summary) == trimmed(asked.summary)
            && isAt(event.start, asked.startDate, asked.startDateTime) && isAt(event.end, asked.endDate, asked.endDateTime)
    }

    // MARK: - Changes

    func createEvent(calendarId: String, event: GCalEventInput, sendUpdates: String) async throws -> GCalEvent {
        var arguments = Self.calendar(calendarId).merging(Self.texts(event)) { $1 }.merging(try Self.times(event)) { $1 }
        arguments["summary"] = .string(event.summary ?? "")
        arguments["attendees"] = event.attendees.map { .array($0.map { Self.guest($0.email, $0.name) }) }
        arguments["recurrenceData"] = event.recurrence.map { .array($0.map { .string($0) }) }
        // Google adds a video meeting of its own otherwise.
        arguments["addGoogleMeetUrl"] = .bool(false)
        arguments["notificationLevel"] = Self.notificationLevel(sendUpdates)
        return try await Self.event(write(.createEvent, arguments))
    }

    /// Sends only what changes. The event is read first where Google wants more than the edit gives.
    func updateEvent(calendarId: String, eventId: String, event: GCalEventInput, sendUpdates: String) async throws -> GCalEvent {
        try await update(calendarId: calendarId, eventId: eventId, event: event, stored: nil, sendUpdates: sendUpdates)
    }

    func updateOccurrence(
        calendarId: String, eventId: String, recurrenceId: String, recurrenceIdZone: TimeZone, event: GCalEventInput, sendUpdates: String
    ) async throws -> GCalEvent {
        if let changed = try await confirmedUpdate() { return changed }
        let stored = try await occurrence(
            calendarId: calendarId, eventId: eventId, recurrenceId: recurrenceId, recurrenceIdZone: recurrenceIdZone)
        guard let id = stored.id else { throw GoogleAssistantError.unreadableAnswer }
        return try await update(calendarId: calendarId, eventId: id, event: event, stored: stored, sendUpdates: sendUpdates)
    }

    /// The change the user has just confirmed. It goes out with the first request's values, so nothing is read for it.
    private func confirmedUpdate() async throws -> GCalEvent? {
        tapped == nil ? nil : try await Self.event(write(.updateEvent, [:]))
    }

    private func update(
        calendarId: String, eventId: String, event: GCalEventInput, stored: GCalEvent?, sendUpdates: String
    ) async throws -> GCalEvent {
        if let changed = try await confirmedUpdate() { return changed }
        try Self.refuseRuleChange(event)
        var arguments = Self.calendar(calendarId, event: eventId).merging(Self.texts(event)) { $1 }
        let givesStart = event.startDate != nil || event.startDateTime != nil
        let givesEnd = event.endDate != nil || event.endDateTime != nil
        var stored = stored
        if stored == nil, givesStart != givesEnd || event.attendeeChange?.clearAll == true {
            stored = try await getEvent(calendarId: calendarId, eventId: eventId)
        }
        if givesStart || givesEnd {
            // Google takes both sides. A new start alone keeps the length and a new end alone the start, as in every calendar.
            let whole = stored.map { GoogleCalendarProvider.mergeExistingEventWithPatch(existing: $0, patch: event) } ?? event
            arguments.merge(try Self.times(whole)) { $1 }
        }
        if let change = event.attendeeChange {
            let added = Set(change.adds.map { $0.email.lowercased() })
            var removed = change.removes
            if change.clearAll {
                removed = (stored?.attendees ?? [])
                    .filter { $0.organizer != true && $0.`self` != true }
                    .compactMap { $0.email?.lowercased() }
            }
            removed.removeAll(where: added.contains)
            if !change.adds.isEmpty { arguments["addedAttendees"] = .array(change.adds.map { Self.guest($0.email, $0.name) }) }
            if !removed.isEmpty { arguments["removedAttendeeEmails"] = .array(removed.map { .string($0) }) }
        }
        arguments["notificationLevel"] = Self.notificationLevel(sendUpdates)
        return try await Self.event(write(.updateEvent, arguments))
    }

    func deleteEvent(calendarId: String, eventId: String, sendUpdates: String) async throws {
        var arguments = Self.calendar(calendarId, event: eventId)
        arguments["notificationLevel"] = Self.notificationLevel(sendUpdates)
        _ = try await write(.deleteEvent, arguments)
    }

    /// Checked before the card only, on the series as the tool has just read it, so that it costs no call.
    func refuseSeriesWrite(calendarId: String, write: SeriesWrite) async throws {
        guard case .everyOccurrence(_, let series, let edit) = write else {
            throw CalendarProviderError.notSupported("TabMail can't change a repeating event from one date on in Google Calendar")
        }
        try Self.refuseRuleChange(edit)
        try GoogleCalendarProvider.refuseEveryOccurrenceMove(series: series, edit: edit, written: nil)
    }

    private static func refuseRuleChange(_ edit: GCalEventInput) throws {
        guard edit.recurrence == nil, edit.ruleDayMove == nil else {
            throw CalendarProviderError.notSupported("TabMail can't change how an event repeats in Google Calendar")
        }
    }

    func editResetsChangedOccurrences(_ event: GCalEvent, edit: GCalEventInput) -> Bool {
        GoogleCalendarProvider.resetsChangedOccurrences(event, edit: edit)
    }

    /// Google's own question about a new time of a whole series doesn't say that it resets the dates changed or
    /// deleted one by one (measured), so the app's card does, with how many there are in the coming year. The line
    /// stands without the number where it can't be told.
    func resetNote(_ note: String, calendarId: String, seriesId: String, series: GCalEvent) async -> String {
        let line = CalendarToolHelpers.exceptionsResetNote
        guard let count = try? await datesOnTheirOwn(calendarId: calendarId, seriesId: seriesId, series: series) else { return line }
        return "\(line) In the next 12 months: \(count)."
    }

    /// The dates of the coming year that the series' rule gives and the calendar doesn't show as the series has them.
    private func datesOnTheirOwn(calendarId: String, seriesId: String, series: GCalEvent) async throws -> Int? {
        let lines = series.recurrence ?? []
        guard lines.count == 1, let rule = lines.first, rule.uppercased().hasPrefix("RRULE:"),
              let zone = series.isAllDay ? .gmt : series.seriesZone else { return nil }
        func day(_ date: Date) -> RecurrenceTail.Day? {
            RecurrenceTail.Day(iso: FixedDateFormat.formatter("yyyy-MM-dd", timeZone: zone).string(from: date))
        }
        func day(_ time: GCalDateTime?) -> RecurrenceTail.Day? {
            if let date = time?.date { return RecurrenceTail.Day(iso: date) }
            return time?.dateTime.flatMap(Date.fromISO8601).flatMap(day)
        }
        let now = Date()
        guard let first = day(series.start), let today = day(now) else { return nil }
        let from = max(first, today)
        var end = today.adding(days: Self.countedDays)
        switch RecurrenceTail.lastDay(of: rule, seriesStart: first, zone: zone) {
        case .day(let last): end = min(end, last.adding(days: 1))
        case .none: break
        case .unreadable: return nil
        }
        guard from < end else { return 0 }
        guard let before = RecurrenceTail.occurrences(of: rule, seriesStart: first, before: from),
              let through = RecurrenceTail.occurrences(of: rule, seriesStart: first, before: end) else { return nil }
        let margin: TimeInterval = 2 * 86_400
        let listed = try await events(
            in: calendarId, from: now.addingTimeInterval(-margin),
            to: now.addingTimeInterval(Double(Self.countedDays) * 86_400 + margin), onlyDefault: false, limit: Self.mostCounted
        ).items.map(\.event)
        guard listed.count < Self.mostCounted else { return nil }
        let asInSeries = listed.filter { event in
            guard event.recurringEventId == seriesId, let place = day(event.originalStartTime) else { return false }
            return place >= from && place < end && !RecurrenceOccurrenceResolver.wasMoved(event)
                && event.summary == series.summary && event.location == series.location
                && event.description == series.description && Self.length(event) == Self.length(series)
        }
        return max(0, through - before - asInSeries.count)
    }

    private static func length(_ event: GCalEvent) -> TimeInterval? {
        guard let start = event.startDate, let end = event.endDate else { return nil }
        return end.timeIntervalSince(start)
    }

    private static let countedDays = 365
    /// Four of Google's pages: in a fuller calendar the card gives no number.
    private static let mostCounted = 4 * pageSize

    // MARK: - Calls

    private func read(_ tool: GoogleAssistantConnection.Tool, _ arguments: [String: JSONValue]) async throws -> GoogleAssistantConnection.Completed {
        do {
            return try await connection.call(tool, arguments: arguments, ask: askAboutRead)
        } catch let error as GoogleAssistantError {
            // The calendar itself may be gone: Google doesn't say which.
            if error == .eventNotFound || error == .toolFailed { forgetCalendars() }
            throw Self.asCalendarError(error)
        }
    }

    private func write(_ tool: GoogleAssistantConnection.Tool, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        do {
            if let tapped {
                guard tapped.open.tool == tool else { throw GoogleAssistantError.declined }
                return try await connection.answer(tapped.open, choice: tapped.choice).value
            }
            switch try await connection.start(tool, arguments: arguments) {
            case .completed(let completed): return completed.value
            case .asks(let open): throw GoogleAsks(open: open)
            }
        } catch let error as GoogleAssistantError {
            throw Self.asCalendarError(error)
        }
    }

    /// An event that isn't there is the calendar's own answer, which the queue and the tools already know.
    private static func asCalendarError(_ error: GoogleAssistantError) -> any Error {
        error == .eventNotFound ? GoogleCalendarError.eventNotFound : error
    }

    // MARK: - Google's form

    /// Google's own default is the main calendar.
    private static func calendar(_ id: String, event: String? = nil) -> [String: JSONValue] {
        var arguments: [String: JSONValue] = [:]
        if id != primary { arguments["calendarId"] = .string(id) }
        arguments["eventId"] = event.map { .string($0) }
        return arguments
    }

    /// The texts and the availability an input gives. An empty text clears the event's.
    private static func texts(_ event: GCalEventInput) -> [String: JSONValue] {
        var arguments: [String: JSONValue] = [:]
        arguments["summary"] = event.summary.map { .string($0) }
        arguments["location"] = event.location.map { .string($0) }
        arguments["description"] = event.description.map { .string($0) }
        arguments["availability"] = event.transparency.map { .string($0 == "transparent" ? "AVAILABILITY_FREE" : "AVAILABILITY_BUSY") }
        return arguments
    }

    /// Start and end, always together. A time goes out as the clock shows it in a zone named beside it: Google
    /// reads one without a zone in the calendar's own.
    private static func times(_ event: GCalEventInput) throws -> [String: JSONValue] {
        if let start = event.startDate, let end = event.endDate {
            return ["allDay": .bool(true), "startTime": .string("\(start)T00:00:00"), "endTime": .string("\(end)T00:00:00")]
        }
        guard let start = event.startDateTime.flatMap(Date.fromISO8601), let end = event.endDateTime.flatMap(Date.fromISO8601) else {
            throw CalendarProviderError.notSupported("this event has a time TabMail can't read, so nothing was changed")
        }
        let name = event.startTimeZone ?? event.endTimeZone
        let known = name.map { CalendarTimeZoneResolver.zone(named: $0, in: .none) } ?? .current
        guard let zone = known else {
            throw CalendarProviderError.unrecognizedTimeZone(consequence: "it did not change the event")
        }
        return ["allDay": .bool(false), "startTime": .string(localTime(start, in: zone)), "endTime": .string(localTime(end, in: zone)),
                "timeZone": .string(zone.identifier)]
    }

    private static func localTime(_ date: Date, in zone: TimeZone) -> String {
        FixedDateFormat.formatter("yyyy-MM-dd'T'HH:mm:ss", timeZone: zone).string(from: date)
    }

    private static func guest(_ email: String, _ name: String?) -> JSONValue {
        var guest: [String: JSONValue] = ["email": .string(email)]
        guest["displayName"] = name.map { .string($0) }
        return .dictionary(guest)
    }

    private static func notificationLevel(_ sendUpdates: String) -> JSONValue {
        switch sendUpdates {
        case "all": .string("ALL")
        case "externalOnly": .string("EXTERNAL_ONLY")
        default: .string("NONE")
        }
    }

    /// Google's server names an event's fields as its Calendar API does, but for free and busy.
    private static func event(_ value: JSONValue) throws -> GCalEvent {
        guard case .dictionary(var fields) = value else { throw GoogleAssistantError.unreadableAnswer }
        if case .string(let availability)? = fields["availability"] {
            fields["transparency"] = .string(availability == "AVAILABILITY_FREE" ? "transparent" : "opaque")
        }
        return try decode(.dictionary(fields))
    }

    /// A decoding error can quote the event, so it isn't passed on.
    private static func decode<T: Decodable>(_ value: JSONValue) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        } catch {
            throw GoogleAssistantError.unreadableAnswer
        }
    }
}
