/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Shared helpers for calendar tools — date range resolution, output formatting,
/// and argument parsing. Matches TB addon's calendar output format.
enum CalendarToolHelpers {

    // MARK: - Queued Changes

    /// How long a calendar tool waits for the change it queued before it reads the calendar.
    static let outcomeWaitSeconds: Double = 10

    /// What `tool` answers without a connection, before any lookup and without a card; nil with one.
    static func notConnected(tool: String) -> String? {
        guard !NetworkMonitor.checkConnected() else { return nil }
        return ToolJSON.string(from: [
            "ok": false,
            "error": "\(tool) failed: \(AccountManager.notConnectedReason) Tell the user that nothing was changed.",
        ] as [String: Any])
    }

    /// What a calendar tool answers when it isn't known whether its change was made.
    static func notKnown(tool: String, reason: String, title: String?) -> String {
        eventAnswer([
            "ok": false,
            "not_confirmed": true,
            "message": "\(reason) Tell the user exactly that: not that it was made, and not that it failed. Don't call \(tool) again for it unless the user asks.",
        ], titles: title)
    }

    /// What a tool that changes an event answers when the answer names it. Others may have written the event's title, so
    /// it stands only in `event_text`, one line for each event: the backend puts the source line on that field, and on
    /// no other (`readableEventAnswer`). `event_id` and `new_series_event_id` are the event of the first line.
    static func eventAnswer(_ own: [String: Any], titles: String?...) -> String {
        let lines = titles.compactMap { $0?.split(whereSeparator: \.isNewline).joined(separator: " ") }.filter { !$0.isEmpty }
        return ToolJSON.string(from: lines.isEmpty ? own : own.merging(["event_text": lines.joined(separator: "\n")]) { $1 })
    }

    // MARK: - Timezone Resolution

    /// Resolve the `timezone` argument for a READ (`CalendarTimeZoneResolver`: an IANA or Windows
    /// name), or the device's zone when there is none. A zone the resolver does not recognize is
    /// refused, naming it, before anything is read: read in the device's zone, the assistant would
    /// take the times for the zone it asked for (#773). An event whose own stored zone is unknown is
    /// still read. A write resolves the argument with `resolveWriteTimeZone` instead.
    static func resolveTimeZone(_ arguments: [String: JSONValue]) throws -> TimeZone {
        guard let tzId = stringArgOpt(arguments, "timezone"), !tzId.isEmpty else { return .current }
        guard let tz = CalendarTimeZoneResolver.zone(named: tzId, in: .none) else { throw UnknownReadTimeZone(name: tzId) }
        return tz
    }

    /// A read's `timezone` that names no zone (`resolveTimeZone`).
    struct UnknownReadTimeZone: Error {
        let name: String
        /// What the read tool answers.
        var answer: String {
            ToolJSON.string(from: ["error": "The time zone \"\(name)\" is not recognized, so nothing was read. Name the zone by its IANA name (e.g. 'America/Los_Angeles') and call the tool again, or leave timezone out for the user's own time zone."])
        }
    }

    /// Resolve the `timezone` argument for a WRITE: the zone the argument names, or `deviceZone`
    /// when there is none. A zone the resolver does not recognize is refused (`notSupported`, naming
    /// the zone) instead of being replaced by the device's zone, which would write every time in the
    /// edit at the wrong instant. `consequence` says what was therefore not done; `remedy`, when
    /// given, replaces the default advice that follows it.
    ///
    /// A write tool passes the device zone it snapshotted at its start (`ToolContext.deviceZone`)
    /// and queues that zone in the arguments (`stampingZone`), so the queue's drain finds a
    /// `timezone` and never reads the device's zone at the drain (#753). Only a row queued before
    /// that stamp existed reaches the drain without one, and is read in the device's zone then, as
    /// it always was.
    static func resolveWriteTimeZone(_ arguments: [String: JSONValue], deviceZone: TimeZone = .current, consequence: String, remedy: String? = nil) throws -> TimeZone {
        guard let tzId = stringArgOpt(arguments, "timezone"), !tzId.isEmpty else { return deviceZone }
        guard let tz = CalendarTimeZoneResolver.zone(named: tzId, in: .none) else {
            if let remedy { throw CalendarProviderError.unrecognizedTimeZone(given: tzId, consequence: consequence, remedy: remedy) }
            throw CalendarProviderError.unrecognizedTimeZone(given: tzId, consequence: consequence)
        }
        return tz
    }

    /// `arguments` naming the zone its naive times are in: when the assistant gave no `timezone`
    /// (none, or an empty one, as `resolveWriteTimeZone` reads it), `zone`, the device zone the
    /// tool snapshotted at its start and showed on the card, by its identifier. A `timezone` the
    /// assistant gave is kept as given; the drain resolves it as the tool did. Nothing else
    /// changes: the times stay naive, an all-day date stays a date. So a queued write is drained
    /// in the zone its card showed, whatever the device's zone is at the drain (#753).
    static func stampingZone(_ arguments: [String: JSONValue], _ zone: TimeZone) -> [String: JSONValue] {
        if let given = stringArgOpt(arguments, "timezone"), !given.isEmpty { return arguments }
        var stamped = arguments
        stamped["timezone"] = .string(zone.identifier)
        return stamped
    }

    /// The queued argument saying that an edit leaves the event in its own time zone.
    static let keepsOwnZoneKey = "keeps_own_timezone"

    /// `arguments` saying whether the edit leaves the event in its own time zone: nobody named one
    /// for a new start, or its calendar would not store it (`CalendarProvider.keepsOwnZone`). Its new
    /// times are still read in `timezone`, as its card shows them; `CalendarSeriesScope.writeInput`
    /// then writes the same moments in the event's own zone, so its other guests, and a series'
    /// later meetings when clocks change, go on by the clock they had.
    static func stampingOwnZone(_ arguments: [String: JSONValue], keeps: Bool) -> [String: JSONValue] {
        var stamped = arguments
        stamped[keepsOwnZoneKey] = .bool(keeps)
        return stamped
    }

    /// Whether an edit leaves the event in its own time zone (`stampingOwnZone`). Nil for one queued
    /// before that stamp existed, which is written as it was: in the zone of its times.
    static func keepsOwnZone(_ arguments: [String: JSONValue]) -> Bool? { boolArg(arguments, keepsOwnZoneKey) }

    /// The queued argument naming the zone an edit's `recurrence_id` is read in (#794).
    static let recurrenceIdZoneKey = "recurrence_id_timezone"

    /// `arguments` naming the zone their `recurrence_id` is read in: `deviceZone`, the zone the read
    /// tools print an occurrence's start in, whatever `timezone` the edit names for its new times.
    /// `recurrence_id` is an identifier copied from read output, so it is read where it was
    /// printed, as the Thunderbird add-on reads it (`occurrenceNamedBy`, in the user's zone). Set
    /// by the edit tool, so the drain reads the `recurrence_id` in the zone its card did (#753).
    static func stampingRecurrenceIdZone(_ arguments: [String: JSONValue], _ deviceZone: TimeZone) -> [String: JSONValue] {
        var stamped = arguments
        stamped[recurrenceIdZoneKey] = .string(deviceZone.identifier)
        return stamped
    }

    /// The zone a queued edit's `recurrence_id` is read in (`stampingRecurrenceIdZone`). A row
    /// queued before that stamp existed has none, and is read in `editZone`, as it was queued.
    static func recurrenceIdZone(_ arguments: [String: JSONValue], editZone: TimeZone) throws -> TimeZone {
        guard let id = stringArgOpt(arguments, recurrenceIdZoneKey), !id.isEmpty else { return editZone }
        guard let zone = CalendarTimeZoneResolver.zone(named: id, in: .none) else {
            throw CalendarProviderError.unrecognizedTimeZone(consequence: "it did not change the event")
        }
        return zone
    }

    // MARK: - Date Range Resolution (matching TB's resolveDateRange)

    /// Resolve from_date/to_date arguments into a (startDate, endDate) tuple.
    /// Naive ISO strings are read in `tz`.
    ///
    /// **Date-only `to_date` is inclusive.** If the LLM passes
    /// `to_date=2026-04-30` (no time component), the user means "include
    /// events on April 30", so we bump the upper bound to start-of-next-day
    /// (May 1 00:00 in the resolved tz, also when the clocks change on April 30) — Google's `events.list` returns
    /// events with `start < timeMax`, so this makes April 30 events visible.
    /// A full datetime `to_date=2026-04-30T15:00:00` is used verbatim.
    /// Mirrors `EmailSearchTool`'s date-only handling.
    /// `tz` is the zone the tool resolved from the same arguments (`resolveTimeZone`).
    static func resolveDateRange(_ arguments: [String: JSONValue], in tz: TimeZone) -> (Date, Date) {
        let fromArg = stringArg(arguments, "from_date")
        let toArg = stringArg(arguments, "to_date")
        // When the caller supplied a non-empty `query` but no explicit dates,
        // they are searching by name and almost certainly want to find the
        // event regardless of when it occurs. A 1-day window is wrong here:
        // it caused the LLM to miss the second half of a split series and
        // tell the user "this event ends" when in fact a successor series
        // existed for later occurrences. Widen to past-30d through next-365d
        // for name searches; the no-query (overview) path keeps the original
        // tight window so an unsolicited summary doesn't return a year of
        // entries.
        let queryArg = stringArg(arguments, "query")
        let hasQuery = !queryArg.isEmpty
        var cal = Calendar.current
        cal.timeZone = tz
        let today = cal.startOfDay(for: Date())
        // A day on, not 24 hours: the day the clocks change is an hour shorter or longer. A whole day ends at the
        // next one's first moment: where the clocks go forward at midnight it begins at 01:00.
        func nextDay(_ date: Date) -> Date {
            let next = cal.date(byAdding: .day, value: 1, to: date) ?? date
            return cal.startOfDay(for: date) == date ? cal.startOfDay(for: next) : next
        }

        let startDate: Date
        if !fromArg.isEmpty, let parsed = EKEventStoreHelper.parseNaiveISO(fromArg, timeZone: tz) {
            startDate = parsed
        } else {
            startDate = hasQuery ? today.addingTimeInterval(-30 * 86400) : today
        }

        let endDate: Date
        if !toArg.isEmpty, let parsed = EKEventStoreHelper.parseNaiveISO(toArg, timeZone: tz) {
            // Date-only "YYYY-MM-DD" → inclusive end-of-day (+1 day).
            let isDateOnly = (toArg.count == 10 && !toArg.contains("T"))
            endDate = isDateOnly ? nextDay(parsed) : parsed
        } else if hasQuery {
            // Name search default: 1 year forward from today (not from
            // startDate, which may be 30d in the past). Anchor on today so
            // back/forward windows are symmetric around "now".
            endDate = today.addingTimeInterval(365 * 86400)
        } else {
            endDate = nextDay(startDate)
        }

        return (startDate, endDate)
    }

    // MARK: - Argument Helpers

    static func stringArg(_ args: [String: JSONValue], _ key: String) -> String {
        if case .string(let s) = args[key] { return s.trimmingCharacters(in: .whitespaces) }
        return ""
    }

    static func stringArgOpt(_ args: [String: JSONValue], _ key: String) -> String? {
        if case .string(let s) = args[key] { return s.trimmingCharacters(in: .whitespaces) }
        return nil
    }

    static func boolArg(_ args: [String: JSONValue], _ key: String) -> Bool? {
        if case .bool(let b) = args[key] { return b }
        return nil
    }

    // MARK: - Multi-Calendar Fetch

    /// Fetch events from ALL calendars across ALL accounts.
    /// Returns event tuples with account/calendar provenance + the parent
    /// calendar's accessRole, plus a calendar name lookup. accessRole is the
    /// Google-style string ("owner" / "writer" / "reader" / "freeBusyReader");
    /// nil for providers that don't model the concept (CalDAV/Exchange).
    /// A failing account or calendar does not block the others. Each one whose
    /// listing failed (`listCalendars` for an account, `listEvents` for a
    /// calendar, including an Outlook listing past its page cap) is named in
    /// `unread` (`unreadAccountLabel` / `unreadCalendarLabel`, sorted), so the
    /// tools report it as not read instead of as a calendar with no events
    /// (#1293). Nothing is retried. `maxResults` is per-calendar
    /// (CalendarSearchTool=250, the other two=2500).
    /// The one place that decides which events are in `timeMin` to `timeMax`: each calendar is asked
    /// once, for `allDayMargin` more, and `isInRange` keeps the events of the range (#2200).
    /// `timeZone` is the zone the range was given in; its days place the all-day events.
    static func fetchEventsFromAllCalendars(
        backends: [(provider: any CalendarProvider, account: Account)],
        timeMin: Date,
        timeMax: Date,
        timeZone: TimeZone,
        query: String?,
        singleEvents: Bool = true,
        maxResults: Int = 250,
        orderBy: String = "startTime"
    ) async -> (events: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)], calendarNames: [String: String], unread: [String]) {
        var allEvents: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] = []
        var calendarNames: [String: String] = [:]
        var allUnread: [String] = []

        await withTaskGroup(of: ([(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)], [String: String], [String]).self) { group in
            for backend in backends {
                let provider = backend.provider
                let accountId = backend.account.id
                let accountEmail = backend.account.emailAddress
                group.addTask {
                    var events: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] = []
                    var names: [String: String] = [:]
                    var unread: [String] = []
                    BackgroundSyncLogger.logDebug("[CalendarToolHelpers] account=\(accountId) provider=\(type(of: provider)) listCalendars starting")
                    do {
                        let allCalendars = try await provider.listCalendars()
                        // No calendar's id in a log: the main one's is the account's address.
                        BackgroundSyncLogger.logDebug("[CalendarToolHelpers] account=\(accountId) listCalendars returned \(allCalendars.count)")
                        if DebugModeManager.isLoggingEnabled() {
                            for cal in allCalendars {
                                BackgroundSyncLogger.logDebug("[CalendarToolHelpers]   account=\(accountId) cal name len=\(cal.summary?.count ?? 0) primary=\(cal.primary == true) selected=\(cal.selected.map(String.init(describing:)) ?? "nil") accessRole=\(cal.accessRole ?? "?")")
                            }
                        }
                        // Resolve visibility per calendar: user override (from
                        // `CalendarVisibilityStore`) wins, otherwise we honor
                        // the provider's `selected` flag. Google's UI flag is
                        // normalized in `GoogleCalendarProvider.listCalendars`
                        // (nil → false). CalDAV/Exchange leave nil → visible.
                        let calendars = allCalendars.filter { cal in
                            if !CalendarVisibilityStore.isVisible(cal, accountId: accountId) {
                                if DebugModeManager.isLoggingEnabled() {
                                    let why = CalendarVisibilityStore.reason(cal, accountId: accountId).rawValue
                                    BackgroundSyncLogger.logDebug("[CalendarToolHelpers] SKIP calendar name len=\(cal.summary?.count ?? 0) acct=\(accountId) reason=\(why)")
                                }
                                return false
                            }
                            return true
                        }
                        BackgroundSyncLogger.logDebug("[CalendarToolHelpers] account=\(accountId) iterating \(calendars.count) calendars (after selected filter)")
                        for calendar in calendars {
                            let nameKey = CompoundEventId.make(accountId: accountId, eventId: calendar.id)
                            names[nameKey] = calendar.summary ?? calendar.id
                            do {
                                let calEvents = try await provider.listEvents(
                                    calendarId: calendar.id,
                                    timeMin: timeMin.addingTimeInterval(-Self.allDayMargin),
                                    timeMax: timeMax.addingTimeInterval(Self.allDayMargin),
                                    query: query,
                                    singleEvents: singleEvents,
                                    maxResults: maxResults,
                                    orderBy: orderBy
                                ).filter { Self.isInRange($0, from: timeMin, to: timeMax, timeZone: timeZone) }
                                if DebugModeManager.isLoggingEnabled() {
                                    let emptyCount = calEvents.filter { ($0.summary?.isEmpty ?? true) }.count
                                    BackgroundSyncLogger.logDebug("[CalendarToolHelpers] account=\(accountId) calendar main=\(calendar.primary == true) (name len=\(calendar.summary?.count ?? 0)) → \(calEvents.count) events (\(emptyCount) empty-title)")
                                }
                                for event in calEvents {
                                    if (event.summary?.isEmpty ?? true) {
                                        BackgroundSyncLogger.logDebug("[CalendarToolHelpers]   EMPTY id=\(event.id ?? "?") on calendar main=\(calendar.primary == true) accessRole=\(calendar.accessRole ?? "?") attendees=\(event.attendees?.count ?? 0) locLen=\(event.location?.count ?? 0) status=\(event.status ?? "?") eventType=\(event.eventType ?? "?") iCalUID=\(event.iCalUID ?? "?") visibility=\(event.visibility ?? "?")")
                                    }
                                    events.append((event: event, accountId: accountId, calendarId: calendar.id, accessRole: event.calendarAccessRole ?? calendar.accessRole))
                                }
                            } catch {
                                BackgroundSyncLogger.logDebug("[CalendarToolHelpers] listEvents FAILED for calendar main=\(calendar.primary == true) acct=\(accountId): \(error.textFreeSummary)")
                                unread.append(Self.unreadCalendarLabel(calendar, accountEmail: accountEmail) + Self.reason(error))
                            }
                        }
                    } catch {
                        BackgroundSyncLogger.logDebug("[CalendarToolHelpers] listCalendars FAILED for account=\(accountId): \(error.textFreeSummary)")
                        unread.append(Self.unreadAccountLabel(accountEmail, because: error))
                    }
                    return (events, names, unread)
                }
            }
            for await (events, names, unread) in group {
                allEvents.append(contentsOf: events)
                calendarNames.merge(names) { _, new in new }
                allUnread.append(contentsOf: unread)
            }
        }

        allEvents.sort { ($0.event.startDate ?? .distantPast) < ($1.event.startDate ?? .distantPast) }
        allUnread.sort()
        BackgroundSyncLogger.logDebug("[CalendarToolHelpers] fetchEventsFromAllCalendars: \(allEvents.count) events from \(backends.count) accounts, \(calendarNames.count) calendars, \(allUnread.count) not read")
        return (allEvents, calendarNames, allUnread)
    }

    // MARK: - Calendars that could not be read (#1293)

    /// How a calendar whose events could not be listed is named in a tool's result.
    static func unreadCalendarLabel(_ calendar: GCalCalendar, accountEmail: String) -> String {
        "\"\(calendar.summary ?? calendar.id)\" (\(accountEmail))"
    }

    /// How an account whose calendars could not be listed is named in a tool's result.
    static func unreadAccountLabel(_ accountEmail: String, because error: (any Error)? = nil) -> String {
        "every calendar of \(accountEmail)" + reason(error)
    }

    /// Why the assistant's own Google calendar couldn't be read: the user can often do something about it.
    private static func reason(_ error: (any Error)?) -> String {
        (error as? GoogleAssistantError)?.errorDescription.map { " (\($0))" } ?? ""
    }

    /// What a tool answers when it can't read the event it was to change. The assistant's own Google calendar often says
    /// why, and looking the event up once more wouldn't help then. `eventId` is the ID as the assistant gave it.
    static func eventNotRead(tool: String, eventId: String, because error: (any Error)?) -> String {
        if let error = error as? GoogleAssistantError, error != .toolFailed, let reason = error.errorDescription {
            return "\(tool) failed: nothing was changed, because \(reason). Tell the user that."
        }
        return "\(tool) failed: could not find event with id '\(eventId)'. The id may be wrong or the event may have been deleted. Call calendar_event_read or calendar_search to look up the correct event, then retry."
    }

    /// `output`, followed by the calendars that could not be read when there are any,
    /// so the assistant tells the user rather than reading their absence as no events.
    static func withUnreadNote(_ output: String, unread: [String]) -> String {
        guard !unread.isEmpty else { return output }
        return output + "\n\n" + "These calendars could not be read, so their events are not listed: "
            + unread.joined(separator: "; ")
            + ". Tell the user they could not be read; do not say they have no events."
    }

    /// How many series of one account are read at once for a list. Outlook allows four requests at a time for one
    /// mailbox (ADR-IOS-103).
    static let seriesReadsAtOnce = 4

    /// The series of the repeating events in a list, by id, each with its rule, start and zone (its `until` is read
    /// against them, `CalendarRecurrenceFormat.fields`). Google and Outlook list single dates without the rule, and
    /// the assistant needs it to tell a weekly event from a monthly one and a series that ends from its successor.
    ///
    /// One read for each series, `seriesReadsAtOnce` at a time for each account. A series that can't be read, or
    /// has no rule, is left out: its rows then only say that the event repeats.
    static func resolveMasterRecurrence(
        events: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)],
        backends: [(provider: any CalendarProvider, account: Account)]
    ) async -> [String: GCalEvent] {
        // By account, each series with a calendar that shows it.
        var wanted: [String: [String: String]] = [:]
        for entry in events {
            guard let seriesId = entry.event.recurringEventId, !seriesId.isEmpty else { continue }
            // A row that carries its series' rule (CalDAV, ADR-IOS-108) shows that one, and a busy time shows none.
            if entry.accessRole == freeBusyAccessRole { continue }
            if entry.event.recurrence?.contains(where: CalendarRecurrenceFormat.isRuleLine) == true { continue }
            wanted[entry.accountId, default: [:]][seriesId] = wanted[entry.accountId]?[seriesId] ?? entry.calendarId
        }
        let found = await withTaskGroup(of: [String: GCalEvent].self) { accounts in
            for backend in backends {
                guard let series = wanted[backend.account.id] else { continue }
                accounts.addTask { await readSeries(series, provider: backend.provider) }
            }
            return await accounts.reduce(into: [String: GCalEvent]()) { $0.merge($1) { first, _ in first } }
        }
        BackgroundSyncLogger.logDebug("[CalendarToolHelpers] resolveMasterRecurrence: \(found.count) of \(wanted.values.map(\.count).reduce(0, +)) series have a rule")
        return found
    }

    /// Reads one account's `series` (the calendar of each by its id), `seriesReadsAtOnce` at a time. After Stop no other
    /// one starts: a call would be counted (`GoogleAssistantCalls`) that never goes out.
    private static func readSeries(_ series: [String: String], provider: any CalendarProvider) async -> [String: GCalEvent] {
        await withTaskGroup(of: (id: String, series: GCalEvent?).self) { group in
            var waiting = series.makeIterator()
            func readNext() {
                guard let next = waiting.next() else { return }
                _ = group.addTaskUnlessCancelled { (next.key, await readSeries(next.key, calendarId: next.value, provider: provider)) }
            }
            for _ in 0..<seriesReadsAtOnce { readNext() }
            var found: [String: GCalEvent] = [:]
            for await read in group {
                if read.series?.recurrence?.contains(where: CalendarRecurrenceFormat.isRuleLine) == true { found[read.id] = read.series }
                readNext()
            }
            return found
        }
    }

    /// One series, read for its rule only, or nil. A list can hold many of them, so a calendar that would ask the
    /// user first isn't read.
    private static func readSeries(_ id: String, calendarId: String, provider: any CalendarProvider) async -> GCalEvent? {
        do {
            return try await provider.withoutQuestions().getEvent(calendarId: calendarId, eventId: id)
        } catch {
            BackgroundSyncLogger.logDebug("[CalendarToolHelpers] series \(id) not read: \(error.textFreeSummary)")
            return nil
        }
    }

    /// The series of an opened event that doesn't carry its rule. A series that can't be read is the event itself: it
    /// repeats, and how often isn't known. Nil for any other event.
    static func seriesOfOpened(_ event: GCalEvent, calendarId: String, provider: any CalendarProvider) async -> GCalEvent? {
        guard event.recurrence?.isEmpty != false, let seriesId = event.recurringEventId, !seriesId.isEmpty else { return nil }
        return await readSeries(seriesId, calendarId: calendarId, provider: provider) ?? event
    }

    // MARK: - GCalEvent Formatting (Google Calendar API)

    /// Free/busy access role marker: events from a `freeBusyReader` calendar
    /// have all details server-stripped (no title, no description, no
    /// attendees). They mean "this person is busy here" and we render them
    /// distinctively so the agent doesn't try to act on them like real
    /// titled events.
    static let freeBusyAccessRole = "freeBusyReader"

    /// What a grouped-summary row says about a repeating event whose occurrences
    /// the provider could not work out (`GCalEvent.occurrencesNotListed`): the row
    /// is the whole series, shown at its first date, and its occurrences are missing
    /// from the listing. Must not contain ")" (see the recurrence marker).
    static let occurrencesNotListedNote =
        "repeating event, its occurrences are not listed: TabMail couldn't work them out, so the series is shown once, on its first date"

    /// Cleanup helper for the free/busy "Source: …" label. Email-style
    /// calendar ids ("alice@example.com") get reduced to the local-part.
    /// Falls through verbatim for non-email shapes ("primary", group ids).
    static func freeBusyDisplayName(calendarName: String?, calendarId: String) -> String {
        let raw = (calendarName?.isEmpty == false ? calendarName! : calendarId)
        if let at = raw.firstIndex(of: "@") {
            return String(raw[..<at])
        }
        return raw
    }

    /// Format event tuples into grouped output by date. Emits compound event_id (accountId:rawEventId).
    /// Events from `freeBusyReader` calendars render as "Busy — <calname>"
    /// instead of the title (Google strips titles on those calendars).
    static func formatGroupedSummary(
        _ events: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)],
        calendarNames: [String: String] = [:],
        timeZone: TimeZone? = nil,
        seriesById: [String: GCalEvent] = [:],
        from rangeStart: Date? = nil
    ) -> String {
        struct DayEntry {
            let prettyDate: String
            let line: String
            let isAllDay: Bool
            let sortDate: Date
        }

        let tz = timeZone ?? .current
        let firstDay = rangeStart.map { EKEventStoreHelper.dayKey($0, timeZone: tz) }
        var dayGroups: [String: [DayEntry]] = [:]
        var dayOrder: [String] = []
        var seenDays = Set<String>()

        for entry in events {
            // An all-day DATE is frame-free (#166): key and label its day from the
            // provider's own digits, never from `startDate`. That accessor parses
            // `start.date` as DEVICE-local midnight, which (a) re-keyed in a display
            // zone west of the device lands the row under the previous day's header
            // — the same defect `formatDetailedEvent` closed with `allDayNaiveISO` —
            // and (b) does not exist at all when the DEVICE zone has no midnight on
            // that date, so an all-day row must not be gated on it.
            let allDayDigits: String? = entry.event.isAllDay
                ? entry.event.start?.date.map { String($0.prefix(10)) }
                : nil
            let headerAnchor: Date
            if let digits = allDayDigits {
                // Fail closed on digits the anchor cannot place: falling back to
                // the device instant would hand the group a previous-day header
                // and mislabel every timed row sharing it.
                guard let anchor = Self.allDayAnchor(digits, timeZone: tz) else { continue }
                headerAnchor = anchor
            } else {
                guard let start = entry.event.startDate else { continue }
                headerAnchor = start
            }
            // One key encoding for every row: the anchor already sits on the
            // all-day date in the display zone, so it goes through the same
            // formatter as timed rows (raw provider digits would not match a
            // locale that formats with non-ASCII numerals).
            let startDay = EKEventStoreHelper.dayKey(headerAnchor, timeZone: tz)
            let lastDay = Self.lastDay(of: entry.event, startingOn: startDay, timeZone: tz)
            // An event already under way stands on the first requested day (#2196). A series listed
            // once because its occurrences are not known keeps its own first date.
            var dk = startDay
            var headerDate = headerAnchor
            if let rangeStart, let firstDay, startDay < firstDay, entry.event.occurrencesNotListed != true {
                dk = firstDay
                headerDate = rangeStart
            }

            let isFreeBusy = (entry.accessRole == Self.freeBusyAccessRole)
            // Suppress recur/free marks on freeBusy rows: the title is already
            // "Busy — …", and Google strips both fields server-side, but if
            // partial data ever leaks through we don't want "Busy — X (↻) [free]".
            // Show the rule on recurring entries, in the fields the create and
            // edit tools take (`CalendarRecurrenceFormat`, #552), so the LLM can
            // see its end and reason about which_ones. Two sources, in priority:
            //   1. `entry.event.recurrence` — populated when the API returned the
            //      master directly (e.g. singleEvents=false), or on a CalDAV
            //      occurrence row, which carries its series' rule.
            //   2. `seriesById[recurringEventId]` — populated by the caller
            //      via `resolveMasterRecurrence` for instances Google or Outlook
            //      expanded out of a recurring master. Without this, every line for the
            //      "Weekly sync" series would carry only `(↻)` — no UNTIL info.
            // Match TB parity: TB's bridge always has access to the master's rule
            // because Lightning's recurrenceInfo lives on the parent item.
            let recurMark: String = {
                if isFreeBusy { return "" }
                let rule = CalendarRecurrenceFormat.fields(entry.event.recurrence, series: entry.event, zone: tz)
                // A series whose occurrences the provider could not work out is
                // listed once, at its first date (CalDAV, ADR-IOS-108). Saying so is
                // what keeps that date from reading as an occurrence. No ")" inside
                // the marker: the pill title strips "(↻" up to the first ")".
                if entry.event.occurrencesNotListed == true {
                    let shown = rule?.json ?? entry.event.recurrence?.first ?? ""
                    return " (↻ \(shown); \(Self.occurrencesNotListedNote))"
                }
                if let rule { return " (↻ \(rule.json))" }
                if let masterId = entry.event.recurringEventId, let master = seriesById[masterId],
                   let rule = CalendarRecurrenceFormat.fields(master.recurrence, series: master, zone: tz) {
                    return " (↻ \(rule.json))"
                }
                // Fallback: instance from a recurring master we couldn't enrich,
                // or some other recurrence path. Show the marker so the LLM at
                // least knows the entry is part of a series.
                if entry.event.recurringEventId != nil { return " (↻)" }
                if let recArr = entry.event.recurrence, !recArr.isEmpty { return " (↻)" }
                return ""
            }()
            let busyMark = (!isFreeBusy && entry.event.transparency == "transparent") ? " [free]" : ""

            // An event over several days names the days it begins and ends, in the Thunderbird
            // add-on's words (`calendar_search.js`), so its row is never read as one day's.
            let timeRange: String
            if entry.event.isAllDay {
                timeRange = lastDay == startDay ? "All day" : "All day, \(startDay) to \(lastDay)"
            } else if let endDate = entry.event.endDate, lastDay != startDay {
                let endDay = EKEventStoreHelper.dayKey(endDate, timeZone: tz)
                timeRange = "\(startDay) \(Self.formatHourWithCue(headerAnchor, timeZone: tz)) - \(endDay) \(Self.formatHourWithCue(endDate, timeZone: tz))"
            } else if let endDate = entry.event.endDate {
                timeRange = "\(Self.formatHourWithCue(headerAnchor, timeZone: tz)) - \(Self.formatHourWithCue(endDate, timeZone: tz))"
            } else {
                timeRange = EKEventStoreHelper.toNaiveISO(headerAnchor, timeZone: tz)
            }

            let title: String
            if isFreeBusy {
                let calNameKey = CompoundEventId.make(accountId: entry.accountId, eventId: entry.calendarId)
                let display = Self.freeBusyDisplayName(calendarName: calendarNames[calNameKey], calendarId: entry.calendarId)
                title = "Busy — \(display)"
            } else {
                title = (entry.event.summary ?? "").isEmpty ? "(No title)" : entry.event.summary!
            }
            let rawEventId = entry.event.id ?? ""
            let eventIdOutput = entry.accountId.isEmpty ? rawEventId : CompoundEventId.make(accountId: entry.accountId, eventId: rawEventId)
            let line = "\(timeRange): \(title)\(recurMark)\(busyMark)\tevent_id: \(eventIdOutput)"

            let dayEntry = DayEntry(
                prettyDate: EKEventStoreHelper.prettyDate(headerDate, timeZone: tz),
                line: line,
                isAllDay: entry.event.isAllDay,
                sortDate: headerAnchor
            )
            dayGroups[dk, default: []].append(dayEntry)

            if !seenDays.contains(dk) {
                seenDays.insert(dk)
                dayOrder.append(dk)
            }
        }

        dayOrder.sort()

        var output: [String] = []
        for dk in dayOrder {
            guard var entries = dayGroups[dk], !entries.isEmpty else { continue }
            // All-day rows lead the day; an event under way sorts by the time it began.
            entries.sort { $0.isAllDay == $1.isAllDay ? $0.sortDate < $1.sortDate : $0.isAllDay }
            var lines: [String] = []
            lines.append("date: \(entries[0].prettyDate)")
            lines.append("timezone: \(tz.identifier)")
            for entry in entries {
                lines.append(entry.line)
            }
            output.append(lines.joined(separator: "\n"))
        }

        return output.joined(separator: "\n\n")
    }

    /// The last day `event`, which begins on `startDay`, covers in `timeZone`, as a `dayKey`: the day
    /// before an all-day event's exclusive end date, or the day of a timed event's last second, so
    /// one that ends at midnight does not reach into the next day.
    private static func lastDay(of event: GCalEvent, startingOn startDay: String, timeZone: TimeZone) -> String {
        let last: String
        if event.isAllDay {
            guard let end = event.end?.date, let endDay = allDayAnchor(String(end.prefix(10)), timeZone: .gmt) else { return startDay }
            last = EKEventStoreHelper.dayKey(endDay.addingTimeInterval(-1), timeZone: .gmt)
        } else {
            guard let end = event.endDate else { return startDay }
            last = EKEventStoreHelper.dayKey(end.addingTimeInterval(-1), timeZone: timeZone)
        }
        return max(startDay, last)
    }

    /// How much more than the asked range each calendar is asked for, on either side. A calendar
    /// places an all-day event's dates in a zone of its own (Outlook and CalDAV: UTC), as much as a
    /// day from the listing's, and one stored without a length only at the first moment of its date.
    private static let allDayMargin: TimeInterval = 2 * 24 * 60 * 60

    /// Whether `event` is in the range asked for: a timed one by its instants (one without a length
    /// at its start), an all-day one by its own dates against the days of `timeZone` the range is on.
    /// A series listed once because its occurrences are not known is, and so is an event whose start
    /// can't be read.
    private static func isInRange(_ event: GCalEvent, from: Date, to: Date, timeZone: TimeZone) -> Bool {
        if event.occurrencesNotListed == true { return true }
        guard event.isAllDay else {
            guard let start = event.startDate else { return true }
            return start < to && (start >= from || (event.endDate ?? start) > from)
        }
        guard let startDay = event.start?.date.map({ String($0.prefix(10)) }) else { return true }
        return startDay <= EKEventStoreHelper.dayKey(to.addingTimeInterval(-1), timeZone: timeZone)
            && lastDay(of: event, startingOn: startDay, timeZone: timeZone) >= EKEventStoreHelper.dayKey(from, timeZone: timeZone)
    }

    /// Explicit 12-hour cue for a timed grouped-summary entry — `"5 a.m."`,
    /// `"5:30 p.m."`, `"12 a.m."` for midnight, `"12 p.m."` for noon. Locale-
    /// independent by construction (hand-built from calendar components, not
    /// `DateFormatter`'s `h a`, whose meridiem symbols vary per locale). Must
    /// stay byte-for-byte aligned with TB `formatTwelveHourCue` in
    /// `chat/tools/calendar_search.js` (#99 / TB #31).
    static func twelveHourCue(_ date: Date, timeZone: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute], from: date)
        let hours24 = comps.hour ?? 0
        let minutes = comps.minute ?? 0
        let meridiem = hours24 < 12 ? "a.m." : "p.m."
        let h12 = hours24 % 12 == 0 ? 12 : hours24 % 12
        let mm = minutes == 0 ? "" : ":" + String(format: "%02d", minutes)
        return "\(h12)\(mm) \(meridiem)"
    }

    /// `"05:00 (5 a.m.)"` — the 24-hour value stays the primary token (the
    /// `timezone:` header still governs it); the parenthetical exists because
    /// the LLM has misread bare 24-hour ranges as the wrong half of the day.
    static func formatHourWithCue(_ date: Date, timeZone: TimeZone) -> String {
        let fmt = FixedDateFormat.formatter("HH:mm", timeZone: timeZone)
        return "\(fmt.string(from: date)) (\(twelveHourCue(date, timeZone: timeZone)))"
    }

    /// The first instant of a provider `yyyy-MM-dd` all-day date **in the
    /// display zone**, so the day header and sort position follow the date's
    /// own digits rather than the device-local instant `GCalEvent.startDate`
    /// produces. Built from calendar components, not parsed as "00:00:00":
    /// zones that spring forward AT midnight (Havana, Santiago, Asunción…) have
    /// no midnight on the transition day and a wall-clock parse returns nil.
    static func allDayAnchor(_ dayDigits: String, timeZone: TimeZone) -> Date? {
        let parts = dayDigits.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let anchor = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        // A zone that skipped the whole civil date (Samoa, 2011-12-30) yields
        // the next day here; that is not this date, so there is no anchor.
        let back = cal.dateComponents([.year, .month, .day], from: anchor)
        guard back.year == parts[0], back.month == parts[1], back.day == parts[2] else { return nil }
        return anchor
    }

    /// Legacy overload for callers that don't yet have account/calendar context.
    static func formatGroupedSummary(gcalEvents: [GCalEvent], timeZone: TimeZone? = nil) -> String {
        let tuples: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] =
            gcalEvents.map { (event: $0, accountId: "", calendarId: "", accessRole: nil) }
        return formatGroupedSummary(tuples, timeZone: timeZone)
    }

    /// Render a provider `DATE` value (`yyyy-MM-dd`, RFC 5545 §3.3.4) as the
    /// naive ISO shape the tool output uses, **without any zone conversion**.
    ///
    /// A calendar DATE has no timezone. Parsing one into a `Date` fixes it to
    /// midnight in whatever zone the parser was configured with, and rendering
    /// that instant in any other zone moves it onto an adjacent day — which is
    /// how an all-day `recurrence_id` comes to name the wrong occurrence. The
    /// provider's own digits are the whole of the value; this only appends the
    /// `T00:00:00` the output shape expects.
    static func allDayNaiveISO(_ providerDate: String) -> String {
        "\(String(providerDate.prefix(10)))T00:00:00"
    }

    /// Format a single GCalEvent with full details (same output as EKEvent version).
    /// `accountId` is used to build compound event_id for translator mapping.
    /// `accessRole` (when "freeBusyReader") swaps the title for "Busy — …" and
    /// suppresses the title-only and details lines that don't exist for those
    /// events. `timeZone` controls which timezone the start_iso/end_iso are
    /// formatted in (nil = device).
    /// `series`: what `seriesOfOpened` found, for a date of a series that doesn't carry its rule.
    static func formatDetailedEvent(_ event: GCalEvent, series: GCalEvent? = nil, accountId: String = "", calendarId: String = "", accessRole: String? = nil, calendarName: String? = nil, timeZone: TimeZone? = nil) -> String {
        let tz = timeZone ?? .current
        var lines: [String] = []
        let eventIdOutput = accountId.isEmpty ? (event.id ?? "") : CompoundEventId.make(accountId: accountId, eventId: event.id ?? "")
        lines.append("event_id: \(eventIdOutput)")
        let isFreeBusy = (accessRole == Self.freeBusyAccessRole)
        if isFreeBusy {
            let display = Self.freeBusyDisplayName(calendarName: calendarName, calendarId: calendarId)
            lines.append("title: Busy — \(display)")
        } else {
            lines.append("title: \((event.summary ?? "").isEmpty ? "(No title)" : event.summary!)")
        }

        // 🚨 AN ALL-DAY DATE IS FRAME-FREE, SO IT IS NEVER RUN THROUGH A ZONE
        // CONVERSION. RFC 5545's `DATE` value type carries no zone at all, and
        // Google/Graph both hand it to us as a bare `yyyy-MM-dd` in `start.date`.
        //
        // ⚠️ UNTIL ROUND 18d THIS BRANCH DID NOT EXIST, and the all-day path ran
        // the same route as the timed one: `GCalEvent.parseDateOnly` parses
        // `start.date` in `.current` — the DEVICE zone — and `toNaiveISO` then
        // re-rendered that instant in `tz`, the resolved DISPLAY zone. Whenever
        // the display zone is west of the device zone the rendered wall clock
        // falls back past midnight and **`start_iso` names the PREVIOUS DAY**.
        // (East shifts the same way once the gap reaches 24 h.)
        //
        // That was not cosmetic. `CalendarEventEditTool` documents `recurrence_id`
        // as "the `start_iso` of the target occurrence", and
        // `RecurrenceOccurrenceResolver`'s rule 3 matches an all-day candidate on
        // its literal `dateOnly` against `recurrenceId.prefix(10)`. So on an
        // all-day DAILY series the shifted date answers to the PRECEDING
        // occurrence, which `updateOccurrence` then `PATCH`es with
        // `sendUpdates: "all"` — a C3 wrong-target mutation whose invitations
        // cannot be recalled. On `splitSeries` it caps the master a day early,
        // and that cap `PUT` is an irreversible-family write with only a
        // compensating rollback.
        //
        // ⚠️ WHAT BREAKS THE OTHER WAY (`MIS-026`). The alternative was to emit a
        // bare `2026-05-20` for an all-day event. It is arguably more honest —
        // there is no time — but it changes the SHAPE of `start_iso` for every
        // all-day event for every user, at the end of an audit train, on a key
        // the tool schemas describe as a naive ISO8601 date-time. Appending
        // `T00:00:00` to the provider's own date is byte-identical to today's
        // output whenever the display zone equals the device zone (the
        // overwhelmingly common case), so only the frame error changes hands.
        // Both forms resolve identically downstream — `prefix(10)` is what every
        // consumer reads (`RecurrenceOccurrenceResolver.select`/`.windowCenter`,
        // `GoogleCalendarProvider.googleUntilString`,
        // `CalDAVProvider.icsDateValue`) — so the narrower change is the
        // right one.
        if event.isAllDay, let startDay = event.start?.date {
            lines.append("start_iso: \(Self.allDayNaiveISO(startDay))")
            if let endDay = event.end?.date {
                lines.append("end_iso: \(Self.allDayNaiveISO(endDay))")
            } else if let end = event.endDate {
                // Mixed shape (all-day start, timed end). Nothing frame-free to
                // preserve on the end side, so it keeps the display rendering.
                lines.append("end_iso: \(EKEventStoreHelper.toNaiveISO(end, timeZone: tz))")
            }
        } else {
            if let start = event.startDate {
                lines.append("start_iso: \(EKEventStoreHelper.toNaiveISO(start, timeZone: tz))")
            }
            if let end = event.endDate {
                lines.append("end_iso: \(EKEventStoreHelper.toNaiveISO(end, timeZone: tz))")
            }
        }
        // 🚨 `timezone:` NAMES THE ZONE `start_iso`/`end_iso` ARE EXPRESSED IN,
        // AND NOTHING ELSE. It is `tz` — the resolved display zone — because that
        // is what `toNaiveISO` was just handed.
        //
        // ⚠️ ONE STATED EXCEPTION, added with the all-day branch above: for an
        // ALL-DAY event the ISO values are expressed in NO zone, because a
        // calendar DATE has none. `timezone:` then names only the display zone
        // the rest of the output uses, and `all_day: yes` two lines below is what
        // tells the agent the date is absolute. It is deliberately still emitted
        // rather than suppressed: dropping a key for one event shape is a wider
        // output change than the frame fix needs, and the value is harmless
        // because the date it labels is the same in every zone.
        //
        // ⚠️ THIS LINE READ `storedTz.isEmpty ? tz.identifier : storedTz` UNTIL
        // ROUND 18, i.e. it emitted the PROVIDER'S stored zone next to values
        // formatted in the DISPLAY zone whenever the two differed. A Vancouver
        // device reading a Tokyo event therefore produced a self-contradictory
        // pair — a Vancouver wall clock labelled `timezone: Asia/Tokyo` — which
        // names an instant 16 hours from the real one. The old comment
        // ("Either way the agent gets an unambiguous IANA id") was true of the
        // ID and false of the PAIR, which is the whole of the bug.
        //
        // The other three emitters of this key already meant the display zone —
        // `formatGroupedSummary` (`timezone: \(tz.identifier)`),
        // `CalendarEventCreateTool` and `CalendarEventEditTool` (both
        // `timezone: \(resolvedTz.identifier)`) — so this was the odd one out,
        // not the convention.
        //
        // The stored zone is NOT dropped: it is genuinely needed for
        // provider-local wall times and DST reasoning, so it moves to its own
        // key rather than being discarded. Byte-identical to shipped
        // `07a4bb703` before this change; the defect ships today.
        lines.append("timezone: \(tz.identifier)")
        let storedTz = (event.start?.timeZone?.isEmpty == false ? event.start?.timeZone : event.end?.timeZone) ?? ""
        if !storedTz.isEmpty {
            lines.append("event_timezone: \(storedTz)")
        }
        lines.append("all_day: \(event.isAllDay ? "yes" : "no")")
        lines.append("availability: \(event.transparency == "transparent" ? "free" : "busy")")

        // For freeBusy events, suppress every detail block. Google strips them
        // server-side; if any partial data ever leaks through, rendering it
        // under a "Busy" title would mislead the agent.
        if !isFreeBusy {
            // The rule in the fields the create and edit tools take (#552); the series' excluded
            // and added dates, which a rule write keeps, each on its own line as stored.
            if let series = event.recurrence?.isEmpty == false ? event : series {
                let recurrence = series.recurrence ?? []
                lines.append("recurring: yes")
                if let rule = CalendarRecurrenceFormat.fields(recurrence, series: series, zone: tz) {
                    lines.append(CalendarRecurrenceFormat.readLine(rule))
                }
                lines.append(contentsOf: recurrence.filter { !CalendarRecurrenceFormat.isRuleLine($0) })
            }

            if let loc = event.location, !loc.isEmpty {
                lines.append("Location: \(loc)")
            }
            if let org = event.organizer {
                let name = org.displayName ?? ""
                let email = org.email ?? ""
                if !name.isEmpty || !email.isEmpty {
                    let display = !email.isEmpty ? "\(name) <\(email)>" : name
                    lines.append("Organizer: \(display)")
                }
            }

            if let attendees = event.attendees, !attendees.isEmpty {
                lines.append("attendees:")
                for a in attendees {
                    let name = a.displayName ?? ""
                    let email = a.email ?? ""
                    var parts: [String] = []
                    if !name.isEmpty { parts.append(name) }
                    if !email.isEmpty { parts.append("<\(email)>") }
                    let status = (a.responseStatus ?? "").uppercased()
                    let base = parts.joined(separator: " ")
                    lines.append("- \(!status.isEmpty ? "\(base) (\(status))" : base)")
                }
            }

            if let desc = event.description, !desc.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("description: \(desc)")
            }
            if let conferenceUrl = event.conferenceUrl, !conferenceUrl.isEmpty {
                lines.append("conference_url: \(conferenceUrl)")
            }

            if let link = event.htmlLink, !link.isEmpty {
                lines.append("link: \(link)")
            }
        } else {
            lines.append("note: read-only free/busy block — no other details available; cannot be edited or deleted.")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Notes for Pills

    /// The notes an event pill's popover shows: the event's join link, when it has one, on the first
    /// line, then its description. The description of an online meeting is its notes alone (the join
    /// section is `conferenceUrl`), and the popover's notes are where the user copies a meeting link
    /// from. First, so the popover's line limit never hides it.
    static func eventPillNotes(from event: GCalEvent) -> String? {
        guard let link = event.conferenceUrl, !link.isEmpty else { return event.description }
        guard let notes = event.description, !notes.isEmpty else { return "Join: \(link)" }
        return "Join: \(link)\n\(notes)"
    }

    // MARK: - Attendee Parsing for Pills

    /// Build `[EventPillAttendee]` from a provider event's attendee list.
    /// Drops attendees with no email. Used by every event-detail cache site so
    /// the pill popover shows attendees without a separate live re-fetch.
    static func eventPillAttendees(from event: GCalEvent) -> [EventPillAttendee] {
        (event.attendees ?? []).compactMap { att -> EventPillAttendee? in
            guard let email = att.email, !email.isEmpty else { return nil }
            return EventPillAttendee(
                email: email,
                name: att.displayName,
                status: att.responseStatus ?? "needsAction"
            )
        }
    }

    /// Build `[EventPillAttendee]` from raw `calendar_event_create` tool arguments.
    /// Accepts `[{ "email": "...", "name": "..." }]` or `["bare@email.com"]`,
    /// matching `buildGCalEventInput`. A freshly-created event has no responses
    /// yet, so every attendee is `needsAction`. Lets a created event's pill show
    /// its invitees before the create has drained to the provider.
    static func eventPillAttendees(fromArguments arguments: [String: JSONValue]) -> [EventPillAttendee] {
        guard case .array(let arr) = arguments["attendees"] else { return [] }
        return arr.compactMap { item -> EventPillAttendee? in
            if case .dictionary(let dict) = item,
               case .string(let email) = dict["email"], !email.isEmpty {
                let name: String? = if case .string(let n) = dict["name"], !n.isEmpty { n } else { nil }
                return EventPillAttendee(email: email, name: name, status: "needsAction")
            }
            if case .string(let email) = item, !email.isEmpty {
                return EventPillAttendee(email: email, name: nil, status: "needsAction")
            }
            return nil
        }
    }

    /// A value as a calendar confirmation card shows it: as one line, as the Thunderbird add-on's card
    /// does (`cardLine`). A run of white space, line breaks, control characters and direction marks is
    /// one space.
    static func cardLine(_ value: String) -> String {
        value.unicodeScalars.split { scalar in
            scalar.properties.isWhitespace || scalar.properties.generalCategory == .control || scalar.properties.isBidiControl
                || scalar == "\u{FEFF}"
        }.map { String($0) }.joined(separator: " ")
    }

    /// A guest as a calendar confirmation card names them: the name and always the address, on one line.
    static func cardGuest(email: String, name: String?) -> String {
        let address = stripMailto(cardLine(email))
        let name = cardLine(name ?? "")
        return name.isEmpty ? address : "\(name) <\(address)>"
    }

    // MARK: - Event Detail Caching for Pills

    /// Cache structured event details in ChatIdTranslator for pill popover display.
    /// Called by search/read tools that produce event output with account/calendar context.
    /// `calendarNames` is keyed by compound "accountId:calendarId" to avoid cross-account collision.
    /// For events on `freeBusyReader` calendars, the title is rewritten to
    /// "Busy — <calname>" so a [Event](N) pill tap shows the same label the
    /// agent already saw, instead of "(No title)".
    static func cacheEventDetailsForPills(
        _ events: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)],
        calendarNames: [String: String] = [:],
        translator: any ChatIdTranslating = ChatIdTranslator.shared
    ) async {
        for entry in events {
            guard let eventId = entry.event.id, !eventId.isEmpty else { continue }
            let attendees = eventPillAttendees(from: entry.event)
            let calNameKey = CompoundEventId.make(accountId: entry.accountId, eventId: entry.calendarId)
            let calendarName = calendarNames[calNameKey]
            // Prefer the start.timeZone (Google's authoritative event tz); fall
            // back to end.timeZone if start is missing it. Empty string treated as nil.
            let storedTz: String? = {
                if let tz = entry.event.start?.timeZone, !tz.isEmpty { return tz }
                if let tz = entry.event.end?.timeZone, !tz.isEmpty { return tz }
                return nil
            }()
            let isFreeBusy = (entry.accessRole == Self.freeBusyAccessRole)
            let title: String
            if isFreeBusy {
                let display = freeBusyDisplayName(calendarName: calendarName, calendarId: entry.calendarId)
                title = "Busy — \(display)"
            } else {
                title = (entry.event.summary ?? "").isEmpty ? "(No title)" : entry.event.summary!
            }
            let rrule = (entry.event.recurrence ?? []).first(where: { $0.uppercased().hasPrefix("RRULE:") })
            await translator.cacheEventDetail(
                realId: eventId,
                accountId: entry.accountId,
                calendarId: entry.calendarId,
                calendarName: calendarName,
                title: title,
                startDate: entry.event.startDate,
                endDate: entry.event.endDate,
                isAllDay: entry.event.isAllDay,
                location: isFreeBusy ? nil : entry.event.location,
                notes: isFreeBusy ? nil : eventPillNotes(from: entry.event),
                attendees: isFreeBusy ? [] : attendees,
                isRecurring: !(entry.event.recurrence ?? []).isEmpty,
                recurrenceRule: isFreeBusy ? nil : rrule,
                availability: entry.event.transparency == "transparent" ? "free" : "busy",
                htmlLink: isFreeBusy ? nil : entry.event.htmlLink,
                eventTimeZone: storedTz
            )
        }
    }

    /// Legacy overload for callers that don't yet have account/calendar context.
    /// Will be removed once all tools are updated to use the tuple-based version.
    static func cacheEventDetailsForPills(
        _ events: [GCalEvent],
        accountId: String = "",
        calendarId: String = "",
        calendarName: String? = nil,
        translator: any ChatIdTranslating = ChatIdTranslator.shared
    ) async {
        let tuples: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)] =
            events.map { (event: $0, accountId: accountId, calendarId: calendarId, accessRole: nil) }
        let calendarNames: [String: String]
        if !accountId.isEmpty, !calendarId.isEmpty, let name = calendarName {
            calendarNames = [CompoundEventId.make(accountId: accountId, eventId: calendarId): name]
        } else {
            calendarNames = [:]
        }
        await cacheEventDetailsForPills(tuples, calendarNames: calendarNames, translator: translator)
    }

    // MARK: - Error Classification

    /// Check if an error indicates "event not found" (404 or equivalent).
    /// Same pattern as AccountManager.isCalendarNotFoundError.
    static func isEventNotFoundError(_ error: Error) -> Bool {
        if case GoogleCalendarError.httpError(404, _) = error { return true }
        if case GoogleCalendarError.eventNotFound = error { return true }
        if case ExchangeCalendarError.httpError(404, _) = error { return true }
        if case ExchangeCalendarError.eventNotFound = error { return true }
        if case CalDAVError.notFound = error { return true }
        return false
    }

    /// Build a `GCalEventInput` from tool arguments.
    ///
    /// Throws `CalendarProviderError.notSupported` when a recurrence `interval` or `count` is
    /// present but is not a whole number of 1 or more (see `recurrenceNumber`), and when a start or
    /// end can't be read (`unreadableTime`): a calendar would leave it out or refuse it.
    static func buildGCalEventInput(_ arguments: [String: JSONValue], isAllDay: Bool?) throws -> GCalEventInput {
        let resolvedTz = try resolveWriteTimeZone(arguments, consequence: "it did not write the event")
        let tz = resolvedTz.identifier
        var input = GCalEventInput()

        if let title = stringArgOpt(arguments, "title") { input.summary = title }
        if let loc = stringArgOpt(arguments, "location") { input.location = loc }
        if let desc = stringArgOpt(arguments, "description") { input.description = desc }

        // Transparency
        if let transparency = stringArgOpt(arguments, "transparency") {
            input.transparency = transparency.lowercased() == "free" ? "transparent" : "opaque"
        }

        if let reason = unreadableTime(arguments, in: resolvedTz, allDay: isAllDay == true) {
            throw CalendarProviderError.notSupported(reason)
        }
        // Start
        if let startIso = stringArgOpt(arguments, "start_iso") {
            if isAllDay == true {
                input.startDate = toolAllDayDate(startIso)
            } else {
                input.startDateTime = toRFC3339(startIso, timeZone: resolvedTz)
                input.startTimeZone = tz
            }
        }

        // End
        if let endIso = stringArgOpt(arguments, "end_iso") {
            if isAllDay == true {
                input.endDate = toolAllDayDate(endIso)
            } else {
                input.endDateTime = toRFC3339(endIso, timeZone: resolvedTz)
                input.endTimeZone = tz
            }
        }

        // Attendees
        if case .array(let arr) = arguments["attendees"] {
            input.attendees = arr.compactMap { item -> (email: String, name: String?)? in
                if case .dictionary(let dict) = item,
                   case .string(let email) = dict["email"], !email.isEmpty {
                    let name: String? = if case .string(let n) = dict["name"], !n.isEmpty { n } else { nil }
                    return (email: email, name: name)
                }
                if case .string(let email) = item, !email.isEmpty {
                    return (email: email, name: nil)
                }
                return nil
            }
        }
        // An edit's guest change (`add_attendees` / `remove_attendees`), carried as a change for
        // each provider's write to apply to the guests of every item it covers (#620).
        input.attendeeChange = AttendeeChange(arguments: arguments)

        // Recurrence
        //
        // `freq` and `until` are model-supplied strings that get interpolated into a structured RRULE
        // line, which cannot be run through the ICS text escaper (that would corrupt the `;` and `,`
        // separators the rule depends on). FREQ is a closed token set in RFC 5545, so validate it
        // instead of escaping it: an unrecognised value is refused (`recurrenceFreq`) rather than
        // emitting a rule built from arbitrary text. `GCalEventInputICS.sanitizeICSLine` is the backstop that
        // stops any residue from splitting the line into a second ICS property.
        //
        // The day fields (byDay, byMonthDay, byMonth, wkst) are written too, each token validated
        // (`recurrenceDayParts`); an invalid one is refused, never dropped (#513).
        if case .dictionary(let rec) = arguments["recurrence"],
           let freq = try Self.recurrenceFreq(rec) {
            var rrule = "RRULE:FREQ=\(freq)"
            if let n = try Self.recurrenceNumber(rec, "interval"), n > 1 { rrule += ";INTERVAL=\(n)" }
            if let count = try Self.recurrenceNumber(rec, "count") { rrule += ";COUNT=\(count)" }
            // `allDay:`/`zone:` are not decoration — UNTIL's value type is dictated by the
            // DTSTART this same builder emits (RFC 5545 §3.3.10), and the naive→UTC conversion
            // needs the event's zone to name an instant at all. Both are already resolved above
            // for start/end. An invalid `until` is refused, never dropped (`recurrenceUntil`).
            else if let normalizedUntil = try Self.recurrenceUntil(rec, allDay: isAllDay == true, zone: resolvedTz) {
                rrule += ";UNTIL=\(normalizedUntil)"
            }
            for part in try Self.recurrenceDayParts(rec, freq: freq) { rrule += ";\(part)" }
            input.recurrence = [rrule]
        }

        return input
    }

    /// The fields a `recurrence` argument takes, each read by a function below.
    private static let recurrenceFields = ["freq", "interval", "count", "until", "byDay", "byMonthDay", "byMonth", "wkst"]

    /// The `FREQ` of a `recurrence` argument, or nil when it sets no rule (no `freq` and no other
    /// field). A `freq` that is not one of RFC 5545's tokens, or other fields without a `freq`,
    /// is refused (`notSupported`) naming the field and the value, so it is never dropped. So is a
    /// field the tools do not have: left out, the series would repeat more often than asked (#685).
    static func recurrenceFreq(_ rec: [String: JSONValue]) throws -> String? {
        // `other` is what the read tools show for a stored rule's parts the fields cannot express
        // (`CalendarRecurrenceFormat`). It is never written: passed back, it would be dropped and
        // the series saved without those parts (#552).
        if let other = rec["other"], !isNullArgument(other) {
            throw CalendarProviderError.notSupported(
                "recurrence.other has an invalid value \(Self.shownRecurrenceValue(other)): these parts of a stored rule can't be written. On an edit, omit recurrence to keep the stored rule; to create such a series, tell the user to create it in the calendar app")
        }
        if let unknown = rec.filter({ !recurrenceFields.contains($0.key) && !isNullArgument($0.value) }).min(by: { $0.key < $1.key }) {
            throw CalendarProviderError.notSupported(
                "recurrence.\(unknown.key) (\(Self.shownRecurrenceValue(unknown.value))) is not a field of this tool: it takes \(recurrenceFields.joined(separator: ", ")). If the repeat can't be said in these, tell the user to create it in the calendar app")
        }
        guard let value = rec["freq"], !isNullArgument(value) else {
            if rec.values.allSatisfy(isNullArgument) { return nil }
            throw CalendarProviderError.notSupported("recurrence.freq is missing: give one of DAILY, WEEKLY, MONTHLY, YEARLY")
        }
        guard case .string(let raw) = value, let freq = validatedRRuleFreq(raw) else {
            throw CalendarProviderError.notSupported(
                "recurrence.freq has an invalid value \(Self.shownRecurrenceValue(value)): one of DAILY, WEEKLY, MONTHLY, YEARLY")
        }
        return freq
    }

    /// RFC 5545 weekday codes, in `Calendar.weekday` order (Sunday first).
    static let rruleWeekdays = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    /// One `BYDAY` token: an optional signed position (1 to 53) and a weekday code.
    struct RRuleWeekdayNum: Equatable {
        let ordinal: Int?
        let weekday: String

        /// Parses `MO`, `2TU`, `+1WE`, `-1FR` (any letter case); nil for anything else.
        init?(_ raw: String) {
            let token = raw.uppercased()
            guard token.count >= 2, CalendarToolHelpers.rruleWeekdays.contains(String(token.suffix(2))) else { return nil }
            weekday = String(token.suffix(2))
            let prefix = token.dropLast(2)
            if prefix.isEmpty { ordinal = nil; return }
            let digits = prefix.first == "+" || prefix.first == "-" ? prefix.dropFirst() : prefix[...]
            guard (1...2).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(digits), (1...53).contains(n) else { return nil }
            ordinal = prefix.first == "-" ? -n : n
        }

        var token: String { (ordinal.map(String.init) ?? "") + weekday }
    }

    /// The RRULE parts for a `recurrence` argument's day fields, in RFC 5545 form:
    /// `BYDAY` (`byDay`), `BYMONTHDAY` (`byMonthDay`), `BYMONTH` (`byMonth`) and `WKST` (`wkst`).
    /// An absent, null or empty field writes nothing. Every token is validated, and a value outside
    /// its field's form, or a combination RFC 5545 forbids (a position in `byDay` outside MONTHLY and
    /// YEARLY, `byMonthDay` with WEEKLY), is refused (`notSupported`) naming the field and the value.
    /// The confirmation card (`recurrenceSummary`) and the builder both read the fields through this,
    /// so a value the builder would refuse is refused before the card.
    static func recurrenceDayParts(_ rec: [String: JSONValue], freq: String) throws -> [String] {
        var parts: [String] = []
        let days = try recurrenceList(rec, "byDay", allowed: "day codes MO..SU, optionally with a position such as 2TU or -1FR") { value -> String? in
            guard case .string(let raw) = value, let day = RRuleWeekdayNum(raw) else { return nil }
            return day.token
        }
        if !days.isEmpty {
            if freq != "MONTHLY", freq != "YEARLY", let numbered = days.first(where: { RRuleWeekdayNum($0)?.ordinal != nil }) {
                throw CalendarProviderError.notSupported(
                    "recurrence.byDay has an invalid value \"\(numbered)\": a position such as 1MO or -1FR is allowed only with freq MONTHLY or YEARLY")
            }
            parts.append("BYDAY=\(days.joined(separator: ","))")
        }
        let monthDays = try recurrenceList(rec, "byMonthDay", allowed: "integers from 1 to 31 or -31 to -1") { value -> String? in
            guard let n = value.wholeNumber, n != 0, (-31...31).contains(n) else { return nil }
            return String(n)
        }
        if !monthDays.isEmpty {
            if freq == "WEEKLY" {
                throw CalendarProviderError.notSupported(
                    "recurrence.byMonthDay has an invalid value [\(monthDays.joined(separator: ","))]: days of the month are not allowed with freq WEEKLY")
            }
            parts.append("BYMONTHDAY=\(monthDays.joined(separator: ","))")
        }
        let months = try recurrenceList(rec, "byMonth", allowed: "integers from 1 to 12") { value -> String? in
            guard let n = value.wholeNumber, (1...12).contains(n) else { return nil }
            return String(n)
        }
        if !months.isEmpty { parts.append("BYMONTH=\(months.joined(separator: ","))") }
        if let value = rec["wkst"], !isNullArgument(value) {
            guard case .string(let raw) = value, rruleWeekdays.contains(raw.uppercased()) else {
                throw CalendarProviderError.notSupported(
                    "recurrence.wkst has an invalid value \(Self.shownRecurrenceValue(value)): one of MO, TU, WE, TH, FR, SA, SU")
            }
            parts.append("WKST=\(raw.uppercased())")
        }
        return parts
    }

    /// The canonical tokens of a list-valued recurrence field, or `[]` when it is absent or null.
    /// A value that is not a list, or an element `token` rejects, is refused naming the field and
    /// the value.
    private static func recurrenceList(
        _ rec: [String: JSONValue], _ key: String, allowed: String, token: (JSONValue) -> String?
    ) throws -> [String] {
        guard let value = rec[key], !isNullArgument(value) else { return [] }
        guard case .array(let elements) = value else {
            throw CalendarProviderError.notSupported(
                "recurrence.\(key) has an invalid value \(shownRecurrenceValue(value)): a list of \(allowed)")
        }
        return try elements.map { element in
            guard let t = token(element) else {
                throw CalendarProviderError.notSupported(
                    "recurrence.\(key) has an invalid value \(shownRecurrenceValue(element)): \(allowed)")
            }
            return t
        }
    }

    private static func isNullArgument(_ value: JSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }

    /// A tool argument as a refusal quotes it: a string in quotes, anything else as JSON.
    private static func shownRecurrenceValue(_ value: JSONValue) -> String {
        if case .string(let s) = value { return "\"\(s)\"" }
        guard let data = try? JSONEncoder().encode(value) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The rule a `recurrence` argument writes, without its end (`COUNT` or `UNTIL`), for asking a
    /// provider before the confirmation card whether it can hold it
    /// (`CalendarProvider.recurrenceRuleRefusal`). Nil when the arguments set no rule. Throws the
    /// builder's refusals for an invalid field.
    static func recurrenceRuleShape(_ arguments: [String: JSONValue]) throws -> String? {
        guard case .dictionary(let rec) = arguments["recurrence"], let freq = try recurrenceFreq(rec) else { return nil }
        var rrule = "RRULE:FREQ=\(freq)"
        if let n = try recurrenceNumber(rec, "interval"), n > 1 { rrule += ";INTERVAL=\(n)" }
        for part in try recurrenceDayParts(rec, freq: freq) { rrule += ";\(part)" }
        return rrule
    }

    /// Why `provider` cannot hold the rule the arguments write, or nil: asked before the
    /// confirmation card, so a rule the provider would have to change is refused with nothing sent.
    /// Throws the builder's refusals for an invalid field.
    static func recurrenceProviderRefusal(_ arguments: [String: JSONValue], provider: (any CalendarProvider)?) throws -> String? {
        guard let provider, let rule = try recurrenceRuleShape(arguments) else { return nil }
        return provider.recurrenceRuleRefusal(rule)
    }

    /// A recurrence `interval` or `count` from the tool arguments: nil when absent or null, the
    /// value when it is a whole number of 1 or more. Any other value is refused, never dropped:
    /// dropping `count` would save a finite series as an endless one.
    static func recurrenceNumber(_ rec: [String: JSONValue], _ key: String) throws -> Int? {
        guard let value = rec[key] else { return nil }
        if case .null = value { return nil }
        guard let n = value.wholeNumber, n >= 1 else {
            throw CalendarProviderError.notSupported("recurrence.\(key) must be a whole number of 1 or more")
        }
        return n
    }

    /// A recurrence `until` as the RRULE `UNTIL` value (`validatedRRuleUntil`), or nil when it is
    /// absent or null. A value that is not a string, or that `validatedRRuleUntil` cannot read (a
    /// malformed or impossible date or time), is refused (`notSupported`) naming the field and the
    /// value, never dropped: dropping it would save a bounded series as an endless one.
    ///
    /// The confirmation card (`recurrenceSummary`) asks with `allDay: false` in UTC, the strictest
    /// reading (it checks the time too, and has no zone gap), so a value the builder would refuse is
    /// refused before the card, except a naive until inside a DST gap in the event's zone, which only
    /// the builder refuses (at the queue, nothing written); an all-day event's out-of-range time,
    /// which the builder would only drop, is refused there too.
    static func recurrenceUntil(_ rec: [String: JSONValue], allDay: Bool, zone: TimeZone) throws -> String? {
        guard let value = rec["until"], !isNullArgument(value) else { return nil }
        guard case .string(let raw) = value, let until = validatedRRuleUntil(raw, allDay: allDay, zone: zone) else {
            throw CalendarProviderError.notSupported(
                "recurrence.until has an invalid value \(shownRecurrenceValue(value)): a date such as 2027-12-31 or a date and time such as 2027-12-31T17:00:00")
        }
        return until
    }

    /// The confirmation-card text for a `recurrence` argument (`every 2 weeks on Monday, Wednesday
    /// (5 times)`), or nil when there is none. Reads every field through the builder's own readers
    /// (`recurrenceFreq`, `recurrenceNumber`, `recurrenceDayParts`), so it throws on the same values
    /// the builder refuses and a tool can refuse the call before its card is shown, and it names the
    /// days the builder writes.
    static func recurrenceSummary(_ arguments: [String: JSONValue]) throws -> String? {
        guard case .dictionary(let rec) = arguments["recurrence"], let freq = try recurrenceFreq(rec) else { return nil }
        let interval = try recurrenceNumber(rec, "interval")
        let days = try recurrenceDayParts(rec, freq: freq)
        let count = try recurrenceNumber(rec, "count")
        var until: String?
        if count == nil, try recurrenceUntil(rec, allDay: false, zone: TimeZone(identifier: "UTC") ?? .gmt) != nil,
           case .string(let given) = rec["until"] { until = given }
        return recurrenceText(freq: freq, interval: interval, dayParts: days, count: count, until: until)
    }

    /// A rule in the confirmation card's words, from its parts: `every 2 weeks on Monday,
    /// Wednesday (5 times)`. `count` wins over `until`, as in the builder. The one wording for a
    /// rule given as arguments (`recurrenceSummary`) and a stored one (`storedRecurrenceSummary`).
    /// The frequency and interval are the event popover's phrase (`recurrenceIntervalPhrase`); a
    /// frequency it does not name (hourly and finer) keeps the token (`every 2 hourly`).
    private static func recurrenceText(freq: String, interval: Int?, dayParts: [String], count: Int?, until: String?) -> String {
        var desc: String
        if let phrase = recurrenceIntervalPhrase(freq: freq, interval: interval ?? 1) {
            desc = phrase
        } else {
            desc = freq.lowercased()
            if let n = interval, n > 1 { desc = "every \(n) \(desc)" }
        }
        if let text = recurrenceDaysText(dayParts) { desc += " \(text)" }
        if let count { desc += " (\(count) times)" }
        else if let until { desc += " (until \(until))" }
        return desc
    }

    /// A rule's frequency and interval in words: `weekly`, `every 2 weeks`; nil for a frequency
    /// other than DAILY, WEEKLY, MONTHLY or YEARLY. The one phrase for the chat's event popover
    /// (`popoverRecurrenceLine`) and both calendar confirmation cards (`recurrenceText`). Moved
    /// unchanged from the popover's `describeRecurrence` (#639).
    static func recurrenceIntervalPhrase(freq: String, interval: Int) -> String? {
        let singular: String
        let plural: String
        switch freq {
        case "DAILY": (singular, plural) = ("daily", "days")
        case "WEEKLY": (singular, plural) = ("weekly", "weeks")
        case "MONTHLY": (singular, plural) = ("monthly", "months")
        case "YEARLY": (singular, plural) = ("yearly", "years")
        default: return nil
        }
        if interval <= 1 { return singular }
        return "every \(interval) \(plural)"
    }

    /// Render an `RRULE:...` as user-friendly prose ("Repeats weekly",
    /// "Repeats every 2 months") for the event popover. Falls back to the generic
    /// "Recurring" badge when the rule is absent or its FREQ isn't recognized.
    /// Moved from the popover (`EventPillPopover.describeRecurrence`), output unchanged (#639).
    static func popoverRecurrenceLine(_ rrule: String?) -> String {
        guard let rrule, !rrule.isEmpty else { return "Recurring" }
        let upper = rrule.uppercased()
        let body = upper.hasPrefix("RRULE:") ? String(upper.dropFirst("RRULE:".count)) : upper
        var freq: String?
        var interval = 1
        for part in body.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "FREQ": freq = String(kv[1])
            case "INTERVAL": interval = Int(kv[1]) ?? 1
            default: break
            }
        }
        guard let freq, let phrase = recurrenceIntervalPhrase(freq: freq, interval: interval) else { return "Recurring" }
        return "Repeats \(phrase)"
    }

    /// The stored repeat rule of `series` in the card's words, as `recurrenceSummary` words a rule
    /// given as arguments; nil when the words would not say when it repeats: no rule, dates of its
    /// own beside it (`RDATE`), a further rule, or a part the fields can't express (#704). Reads the
    /// rule as the read tools show it (`CalendarRecurrenceFormat.fields`), in the device's zone, as
    /// the card shows the event's dates.
    static func storedRecurrenceSummary(_ series: GCalEvent) -> String? {
        let lines = series.recurrence ?? []
        guard lines.allSatisfy({ CalendarRecurrenceFormat.isRuleLine($0) || $0.uppercased().hasPrefix("EXDATE") }),
              let rule = CalendarRecurrenceFormat.fields(lines, series: series, zone: .current),
              rule.other.isEmpty, let freq = rule.freq else { return nil }
        var dayParts: [String] = []
        if let days = rule.byDay { dayParts.append("BYDAY=\(days.joined(separator: ","))") }
        if let days = rule.byMonthDay { dayParts.append("BYMONTHDAY=\(days.map(String.init).joined(separator: ","))") }
        if let months = rule.byMonth { dayParts.append("BYMONTH=\(months.map(String.init).joined(separator: ","))") }
        if let wkst = rule.wkst { dayParts.append("WKST=\(wkst)") }
        return recurrenceText(freq: freq, interval: rule.interval, dayParts: dayParts, count: rule.count, until: rule.until)
    }

    /// The confirmation card's line for a delete that removes a repeating series, every occurrence
    /// of it, in Google Calendar's words (#639).
    static let seriesDeleteNote = "Repeating event: every occurrence will be deleted, past ones too"

    /// The edit card's line for a change of every occurrence of a series.
    static let everyOccurrenceNote = "scope → every occurrence, past ones too"

    /// The delete card's line for one occurrence of a repeating event (#639). True on every
    /// provider: Google, Outlook and CalDAV delete only that occurrence (CalDAV with an `EXDATE`
    /// written into the series, ADR-IOS-108), and where CalDAV can't it refuses with nothing
    /// deleted, so either way the rest of the series stays.
    static let occurrenceDeleteNote = "One occurrence of a repeating event; the rest of the series stays."

    /// The delete card's lines for an occurrence of `series` and every later one
    /// (`delete_scope` "this_and_following"), in the Thunderbird add-on's words: the series is cut
    /// at the occurrence's place, so one moved from it shows both times (`moved`), then the
    /// series' rule in words when it can be stated.
    static func followingDeleteLines(series: GCalEvent, moved: CalendarSeriesScope.FollowingDelete.Moved?) -> [String] {
        let note = moved.map {
            "This and every later occurrence will be deleted (from \($0.now), originally \($0.originally)); earlier ones stay."
        } ?? "This and every later occurrence will be deleted; earlier ones stay."
        guard let rule = storedRecurrenceSummary(series) else { return [note] }
        return [note, "Repeats \(rule)"]
    }

    /// The queued argument naming where a delete of an occurrence and every later one ends the
    /// series (`CalendarSeriesScope.FollowingDelete.cut`), read in the zone `recurrenceIdZoneKey`
    /// names. Set by the delete tool before its card; the drain ends the series there
    /// (`CalendarProvider.endSeries`) and reads nothing else of the delete.
    static let deleteCutKey = "delete_cut_at"

    /// The queued argument naming the version of the event a delete's card showed
    /// (`GCalEvent.storedVersion`). Set by the delete tool, sent with the delete (#539).
    static let deleteVersionKey = "delete_version"

    /// The delete card's lines for `event`, read before the card. An occurrence names its series in
    /// `recurringEventId` on every provider (a CalDAV occurrence may also carry the series' rule),
    /// and deleting it by its own id does not delete the series: `occurrenceDeleteNote`. A repeating
    /// series itself (a repeat rule and no series it belongs to): `seriesDeleteNote` and its rule in
    /// words (`storedRecurrenceSummary`). Anything else: none.
    static func seriesDeleteLines(_ event: GCalEvent) -> [String] {
        if event.recurringEventId?.isEmpty == false { return [occurrenceDeleteNote] }
        guard let recurrence = event.recurrence, !recurrence.isEmpty else { return [] }
        guard let rule = storedRecurrenceSummary(event) else { return [seriesDeleteNote] }
        return [seriesDeleteNote, "Repeats \(rule)"]
    }

    /// The confirmation-card line for a whole-series edit that resets the occurrences changed one
    /// by one (`CalendarProvider.editResetsChangedOccurrences`): Outlook resets a series' deleted
    /// and moved occurrences when its rule, start or end changes (#423, measured), and other
    /// calendars may when its rule does.
    static let ruleChangeResetNote = "Occurrences you changed individually may be reset."
    /// The confirmation-card line for an edit of every occurrence that moves the series' last date
    /// earlier (`CalendarSeriesEndRemoval`, #718): how many meetings after the new last date it
    /// removes, or all of them when the series had no end. Shown on every calendar, beside a reset
    /// note where there is one.
    static func seriesEndRemovalNote(_ removal: SeriesEndRemoval) -> String {
        guard let count = removal.count else { return "All meetings after \(removal.after) are removed." }
        return count == 1
            ? "1 meeting after \(removal.after) is removed."
            : "\(count) meetings after \(removal.after) are removed."
    }
    /// The card's note for an edit that resets every exception it covers: a whole series moved to
    /// another day with its rule's days, or a split whose new part moves its start or changes its
    /// rule (`SplitCarry.mode`, #563). The calendar resets them, as Google Calendar and Outlook do
    /// (measured).
    /// The confirmation-card line for an edit that resets every occurrence changed or deleted on
    /// its own: a move of a series to other days, a change between all-day and timed of a
    /// repeating series or of a split's new part (as Google Calendar's "All events" and the
    /// Thunderbird add-on reset them), and a split that resets the occurrences after it (#563).
    static let exceptionsResetNote = "Occurrences you changed or deleted individually are reset: a deleted one comes back, and a changed one loses its change."
    /// Whether `edit` changes an event between all-day and timed: a time for an all-day event, or a
    /// date for a timed one. Each calendar's write and its card answer from this.
    static func editChangesKind(_ edit: GCalEventInput, storedIsAllDay: Bool) -> Bool {
        storedIsAllDay
            ? edit.startDateTime != nil || edit.endDateTime != nil
            : edit.startDate != nil || edit.endDate != nil
    }
    /// The days a rule's day parts name, in words for the confirmation card: `on Monday, Wednesday`,
    /// `on the first Monday`, `on day 1, day 15`, `on the last day`, `in March`, `week starts Monday`. Nil when there are none.
    private static func recurrenceDaysText(_ parts: [String]) -> String? {
        let names = ["SU": "Sunday", "MO": "Monday", "TU": "Tuesday", "WE": "Wednesday",
                     "TH": "Thursday", "FR": "Friday", "SA": "Saturday"]
        let months = ["January", "February", "March", "April", "May", "June", "July",
                      "August", "September", "October", "November", "December"]
        func position(_ n: Int) -> String {
            let words = ["first", "second", "third", "fourth", "fifth"]
            let word = (1...words.count).contains(abs(n)) ? words[abs(n) - 1] : "\(abs(n))th"
            if n == -1 { return "last" }
            return n < 0 ? "\(word) to last" : word
        }
        var phrases: [String] = []
        for part in parts {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            let values = kv[1].split(separator: ",").map(String.init)
            switch kv[0] {
            case "BYDAY":
                let days = values.compactMap(RRuleWeekdayNum.init).map { day in
                    day.ordinal.map { "the \(position($0)) \(names[day.weekday] ?? day.weekday)" } ?? (names[day.weekday] ?? day.weekday)
                }
                phrases.append("on \(days.joined(separator: ", "))")
            case "BYMONTHDAY":
                let days = values.compactMap(Int.init).map { $0 < 0 ? "the \(position($0)) day" : "day \($0)" }
                phrases.append("on \(days.joined(separator: ", "))")
            case "BYMONTH":
                // A stored rule is not validated as the arguments are, so a month out of range is
                // left out rather than read past the list.
                let named = values.compactMap(Int.init).filter { months.indices.contains($0 - 1) }.map { months[$0 - 1] }
                if !named.isEmpty { phrases.append("in \(named.joined(separator: ", "))") }
            case "WKST":
                phrases.append("week starts \(names[kv[1]] ?? kv[1])")
            default:
                continue
            }
        }
        return phrases.isEmpty ? nil : phrases.joined(separator: " ")
    }

    /// Could `buildGCalEventInput(arguments:isAllDay:)` emit an `UNTIL` for these arguments?
    ///
    /// **COULD, not WOULD — deliberately WIDER than the producer.** It mirrors the producer's branch
    /// conditions but never asks whether `validatedRRuleUntil` will accept the value, so
    /// `recurrence: {freq: "DAILY", until: "tomorrow"}` answers true while the producer emits no UNTIL
    /// at all — one wasted `getEvent`. Matching the producer EXACTLY needs `isAllDay`, because only its
    /// all-day arm tolerates an invalid TIME portion, and `isAllDay` is what the guarded fetch exists to
    /// discover. Narrowing PARTWAY does not: `validatedRRuleUntil` runs its shape parse and
    /// `rruleUntilDateIsInRange` BEFORE `if allDay`. Nobody has. "Cannot be narrowed" (2026-08-12) was
    /// too strong.
    ///
    /// The `isAllDay` a caller passes decides the UNTIL's VALUE TYPE (RFC 5545 §3.3.10), so an edit
    /// that does not restate `all_day` has to learn it from the event before it can build a legal
    /// rule — and learning it costs a `getEvent`. This predicate is the UNTIL half of that fetch's
    /// gate (the other half is a `start_iso`/`end_iso` the edit gives, which the same flag renders;
    /// see the `.edit` case): it answers "is an UNTIL actually at stake here?" and nothing else.
    ///
    /// It MIRRORS the recurrence branch of `buildGCalEventInput` deliberately, in the same order and
    /// on the same cases, because a predicate that disagrees with the producer it guards is worse
    /// than no predicate: too narrow and the fetch is skipped on an edit that does emit an UNTIL
    /// (the defect returns, silently); too wide and edits pay a round trip for nothing. The three
    /// conditions are therefore not independent choices — each one is a line of that branch:
    ///
    ///   1. a `recurrence` dictionary with a `freq` `validatedRRuleFreq` accepts — without it the
    ///      producer emits no `RRULE` at all, so there is no UNTIL and no value type to match;
    ///   2. **no numeric `count`** — the producer's `if/else if/else if` chain gives COUNT priority,
    ///      so a rule carrying COUNT never reaches its UNTIL branch. Any other present `count` (a
    ///      string, a fraction) makes the producer throw (`recurrenceNumber`), so no rule is built
    ///      and the answer here does not matter;
    ///   3. an `until` STRING — the only input the UNTIL branch reads.
    ///
    /// Whether that string survives `validatedRRuleUntil` is not asked (see the headline). A dropped
    /// clause is harmless on the update path and NOT on the split path — see `validatedRRuleUntil` on
    /// what an omitted UNTIL costs a `this_and_following` successor. (Since 2026-11-10 an invalid
    /// `until` is refused, not dropped, so a true answer for one costs only the wasted `getEvent`.)
    static func recurrenceUntilIsAtStake(_ arguments: [String: JSONValue]) -> Bool {
        guard case .dictionary(let rec) = arguments["recurrence"],
              case .string(let rawFreq) = rec["freq"],
              Self.validatedRRuleFreq(rawFreq) != nil else { return false }
        if case .int = rec["count"] { return false }
        if case .double = rec["count"] { return false }
        if case .string = rec["until"] { return true }
        return false
    }

    /// Why an all-day edit's `end_iso` cannot be written, or nil when it can.
    ///
    /// An all-day end is EXCLUSIVE (the day after the last day; RFC 5545 §3.6.1, and Google's and
    /// Graph's `end.date`), so an end on or before the start is a zero-length or inverted event.
    /// Compared by DATE, the `prefix(10)` `buildGCalEventInput` writes for an all-day start and end:
    /// the end is `end_iso`'s date, the start is `start_iso`'s date or, when the edit gives only an
    /// end, `targetStartDate`: the date of the start the edit keeps (the event's stored start, or for
    /// one occurrence or a split the occurrence's own date; the caller decides which). On iOS an edit
    /// that gives only an end keeps its start on every provider, so an end on or before that start
    /// is refused here rather than written as an inverted event. Nil, never a refusal, when `allDay`
    /// is not true, when the edit gives no `end_iso` (a start alone keeps the event's length), or
    /// when there is no start to compare against.
    static func allDayEditEndRefusal(_ arguments: [String: JSONValue], allDay: Bool?, targetStartDate: String?) -> String? {
        guard allDay == true, let endIso = stringArgOpt(arguments, "end_iso") else { return nil }
        guard let startDay = stringArgOpt(arguments, "start_iso").map({ String($0.prefix(10)) }) ?? targetStartDate.map({ String($0.prefix(10)) })
        else { return nil }
        guard String(endIso.prefix(10)) <= startDay else { return nil }
        return "this is an all-day event, so its end_iso is the day after its last day and must be later than start_iso. Ask the user how many days it should last, or whether it should \(allDayOrTimedQuestion)"
    }

    /// Why an edit of an all-day event cannot be written, or nil: the one rule the edit tool applies
    /// before its confirmation card (so the assistant can ask the user first) and the queue applies
    /// again before the write. The kind is `all_day` when the edit states it, else the stored
    /// event's (`storedStart`, nil when the event was not read). A time of day is refused only for a
    /// kind taken from the stored event (`allDayEditTimeRefusal`). The end is compared with
    /// `start_iso`, else with the start the edit keeps: the stored start on `all`, the occurrence's
    /// own date on `this_only` and `this_and_following` (`allDayEditEndRefusal`): `recurrence_id`'s,
    /// or on `this_only` the day the occurrence starts on now (`occurrenceStartDay`), which differs
    /// when the occurrence was moved on its own and which the caller reads when
    /// `needsOccurrenceStartDay` says the rule depends on it.
    ///
    /// First, a change between all-day and timed needs both a start and an end: a stated `all_day`
    /// of the other kind than the stored event's, or than the occurrence the edit names
    /// (`namedOccurrenceStart`, one changed on its own to the other kind), without both `start_iso`
    /// and `end_iso`, is refused. The patch carries the kind only in its start and end, so with
    /// neither no provider would change anything and the edit would report success with the event
    /// as it was; with one, the side left out would keep the old kind, which no provider can write
    /// as one event. The dates are not derived from the stored ones: a timed event made all-day can
    /// span other days, and one made timed needs the time and length the user wants, so the
    /// assistant asks. The Thunderbird add-on refuses the same edits (`kindChangeTimesError`). On
    /// `this_only` the caller passes the occurrence's own start as `storedStart`, since the edit
    /// changes that occurrence's kind. Only a known kind is compared; with both nil this check
    /// does not guess.
    static func allDayEditRefusal(_ arguments: [String: JSONValue], storedStart: GCalDateTime?, scope: String, recurrenceId: String?, occurrenceStartDay: String? = nil, namedOccurrenceStart: GCalDateTime? = nil) -> String? {
        let stated = boolArg(arguments, "all_day")
        if let stated, [storedStart, namedOccurrenceStart].contains(where: { $0.map { stated != ($0.date != nil) } ?? false }),
           stringArgOpt(arguments, "start_iso") == nil || stringArgOpt(arguments, "end_iso") == nil {
            return allDayKindChangeNeedsTimesRefusal
        }
        guard stated ?? (storedStart?.date != nil) else { return nil }
        if stated == nil, let reason = allDayEditTimeRefusal(arguments) { return reason }
        let targetStartDate: String?
        switch scope {
        case "this_only": targetStartDate = occurrenceStartDay ?? recurrenceId.map { String($0.prefix(10)) }
        case "this_and_following": targetStartDate = recurrenceId.map { String($0.prefix(10)) }
        case "all": targetStartDate = storedStart.flatMap { $0.date ?? $0.dateTime.map { String($0.prefix(10)) } }
        default: targetStartDate = nil
        }
        return allDayEditEndRefusal(arguments, allDay: true, targetStartDate: targetStartDate)
    }

    /// True when `allDayEditRefusal` compares the edit's end with the start one occurrence keeps:
    /// a `this_only` edit of an all-day event that gives an end and no start. The occurrence may
    /// have been moved on its own, so its start is read from the provider (`occurrenceStartDay`).
    /// True does not mean the end rule decides: with `all_day` left out, `allDayEditRefusal`
    /// refuses a time of day first (`allDayEditTimeRefusal`), and the day read is then unused.
    static func needsOccurrenceStartDay(_ arguments: [String: JSONValue], storedStart: GCalDateTime?, scope: String) -> Bool {
        guard scope == "this_only", boolArg(arguments, "all_day") ?? (storedStart?.date != nil) else { return false }
        return stringArgOpt(arguments, "end_iso") != nil && stringArgOpt(arguments, "start_iso") == nil
    }

    /// Why an edit that leaves `all_day` out cannot give an all-day event these times, or nil.
    ///
    /// A `start_iso` or `end_iso` with a time of day, for an event stored all-day, could mean a timed
    /// event at that time or that date all day. Neither is a safe guess, so the edit is refused and the
    /// assistant is told to ask the user which. A date alone, or at midnight (the shape
    /// `formatDetailedEvent` prints for an all-day date, `…T00:00:00`), names no time of day. The
    /// caller asks only when `all_day` is absent and the stored event is all-day: a stated
    /// `all_day: true` keeps the date as stated, and `all_day: false` converts the event.
    static func allDayEditTimeRefusal(_ arguments: [String: JSONValue]) -> String? {
        let times = ["start_iso", "end_iso"].compactMap { stringArgOpt(arguments, $0) }
        guard times.contains(where: namesTimeOfDay) else { return nil }
        return "this is an all-day event, and the edit gives a time of day without all_day. Ask the user whether it should stay all-day (dates only, with end_iso the day after its last day) or \(allDayOrTimedQuestion)"
    }

    /// Why an edit that states `all_day` of the other kind, without both a start and an end, cannot be written.
    private static let allDayKindChangeNeedsTimesRefusal =
        "to change this event between all-day and timed, give its new start_iso and end_iso as well as all_day: the change needs both times (for all-day, start_iso is the first day and end_iso the day after the last day), then retry. If you are not sure of the times or dates, ask the user"

    /// The second half of both all-day refusals: the timed alternative the assistant offers the user.
    private static let allDayOrTimedQuestion =
        "become a timed event (all_day: false, with the start time and how long it lasts), then retry with their answer"

    /// Whether a naive ISO value names a time of day: its hour, minute or second is not zero. A
    /// date alone, or a date at midnight, names none. Only the clock is read (`HH:MM[:SS]`), so an
    /// offset or fraction after it is not taken for a time.
    static func namesTimeOfDay(_ iso: String) -> Bool {
        guard let t = iso.firstIndex(where: { $0 == "T" || $0 == " " }) else { return false }
        let clock = iso[iso.index(after: t)...].prefix { $0.isNumber || $0 == ":" }
        return clock.contains { $0.isNumber && $0 != "0" }
    }

    /// RFC 5545 `FREQ` is a closed token set. Returns the canonical token, or nil if unrecognised.
    ///
    /// Validated rather than escaped because an RRULE is structured: passing it through the ICS text
    /// escaper would escape the `;` and `,` that separate its own parts. The builder refuses a
    /// value this returns nil for (`recurrenceFreq`), naming it, rather than dropping the rule (#513).
    /// See `GCalEventInputICS.sanitizeICSLine` for why an unvalidated value is dangerous.
    static func validatedRRuleFreq(_ raw: String) -> String? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let legal: Set<String> = ["SECONDLY", "MINUTELY", "HOURLY", "DAILY", "WEEKLY", "MONTHLY", "YEARLY"]
        return legal.contains(token) ? token : nil
    }

    /// Normalise a model-supplied RRULE `UNTIL` to the value type RFC 5545 §3.3.10 requires.
    ///
    /// **UNTIL's value type is not free — it is dictated by DTSTART.** §3.3.10: `UNTIL` MUST have the
    /// same value type as `DTSTART`; if `DTSTART` is a date with local time AND A TIME ZONE REFERENCE,
    /// or a date with UTC time, then `UNTIL` MUST be a date with UTC time. A floating `UNTIL` is legal
    /// only against a floating `DTSTART`.
    ///
    /// This function can emit exactly two of the three forms §3.3.10 recognises, selected by `allDay`:
    ///
    ///   - all-day  → bare DATE `YYYYMMDD`
    ///   - timed    → UTC DATE-TIME `YYYYMMDDTHHMMSSZ`
    ///
    /// ⚠️ **`allDay` IS THE CALLER'S CLAIM ABOUT THE DTSTART THIS UPDATE WILL LAND, AND THIS COMMENT
    /// USED TO DESCRIBE THE WRONG PRODUCER.** It said the value type is *"decided by the EVENT, not by
    /// how the model spelled its input"*, and justified that by enumerating what
    /// `GCalEventInputICS.veventLines` emits. That is a claim about the CREATE path, where the same
    /// arguments produce both the DTSTART and the UNTIL, so the two cannot disagree. On the EDIT path
    /// they can and did: `mergePatchIntoICS` leaves the server's `DTSTART` alone when the patch carries
    /// no start, so the value type came from the tool argument while the DTSTART came from the
    /// resource. `AccountManagerCalendarQueue`'s `.edit` case now resolves an absent `all_day` from the
    /// resource itself before calling this, which is what makes the sentence true again — but only for
    /// an ABSENT `all_day`. An `all_day` the model states explicitly is taken at its word, because
    /// stating it is how a timed event is converted to all-day and vice versa; a model that states it
    /// while changing nothing else can still produce a mismatched pair.
    ///
    /// ⚠️ **WHAT `nil` COSTS ON THE SPLIT PATH (history: no longer reachable since 2026-11-10, when
    /// `recurrenceUntil` began refusing a nil here instead of dropping the clause).** Returning nil drops the `UNTIL` clause while
    /// `buildGCalEventInput` still assigns a non-empty `input.recurrence` (`RRULE:FREQ=…`, plus any
    /// INTERVAL — a numeric COUNT takes an earlier `else if` and cannot coexist with an UNTIL). On
    /// `edit_scope: "this_and_following"`, `CalDAVProvider.seriesSplitResources` writes a non-empty
    /// `patch.recurrence` over the new part's rule (`RecurrenceTail.newSeriesRule(from: originalRRule, …)`),
    /// so the new part is written **unbounded**, carrying only the patch's rule parts, and the cap `PUT` that follows it
    /// is irreversible wire operation #6 (ADR-IOS-106: new part first, no rollback). The 2026-08-12 range check did not create that path but moved
    /// out-of-range dates onto it, from emitted-verbatim (all-day and already-UTC arms) or
    /// silently-rolled (naive arm) to nil. So a NEW rejection here is not free: weigh it against an
    /// unbounded successor, which one further edit can re-cap.
    ///
    /// The third form is the one this function cannot emit at all: `CalDAVProvider.MasterDTStartKind`
    /// models `.floating` (`DTSTART:20260520T170000`, no TZID and no `Z`), and §3.3.10 wants a
    /// FLOATING `UNTIL` against a floating DTSTART. Both outputs above are wrong for that master —
    /// the timed one emits UTC against a floating DTSTART. Not handled, and not claimed to be
    /// impossible: `allDay` is a `Bool`, so there is no value a caller could pass to ask for it.
    ///
    /// ⚠️ TWO WRONG ANSWERS, and this function shipped each of them in turn. Appending `Z` to a naive
    /// value (the original) keeps the value type legal but REINTERPRETS the instant, moving the end of
    /// the series by the user's offset — eight hours early at UTC−8, enough to drop the final
    /// occurrence. Preserving the naive form instead (commit 82a0eda8b, this file's previous version)
    /// fixes the instant and breaks the VALUE TYPE, emitting a floating `UNTIL` against a zoned or UTC
    /// `DTSTART` — which a strict server may reject outright. The invariant has two halves and a fix
    /// that satisfies one by violating the other has not converged; it has moved. Both halves are
    /// checked in `untilIsValidated`.
    ///
    /// The naive → UTC conversion is deliberately NOT
    /// `GoogleCalendarProvider.googleUntilString(beforeNaiveISO:allDay:zone:)` despite the obvious
    /// resemblance: that function subtracts one second (one day for all-day) because it caps a series
    /// STRICTLY BEFORE a split point. `UNTIL` here is the user's own INCLUSIVE end ("repeat until Dec
    /// 31"), so borrowing it would silently shorten every series by a second.
    ///
    /// A date-only input on a timed event is read as the END OF THAT DAY in the event's zone. Reading
    /// it as midnight would drop every occurrence on the day the user named, and returning nil would
    /// leave the series unbounded, which is worse than either.
    ///
    /// Anything unparseable returns nil. **Superseded (2026-11-10):** the builder no longer omits the
    /// UNTIL clause on nil; `recurrenceUntil` refuses the call naming the field and the value, before
    /// the confirmation card, so nothing is written. The previous choice, kept as history: "the UNTIL
    /// clause is omitted — an unbounded recurrence, deliberately preferred over emitting arbitrary
    /// text into a structured rule, and visible and editable by the user." Refusing keeps the first
    /// half (no arbitrary text in the rule) without the unbounded series. **"Unparseable" means both halves**: the SHAPE check below, and the
    /// numeric field RANGES in `rruleUntilDateIsInRange` / `rruleUntilTimeIsInRange`. This sentence
    /// claimed both while the function checked only the shape; those two helpers carry the measured
    /// list of out-of-range values every arm used to emit, and one of them was a silent three-day
    /// roll rather than a visible rejection.
    static func validatedRRuleUntil(_ raw: String, allDay: Bool, zone: TimeZone) -> String? {
        let compact = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .uppercased()
        let isNumeric: (String) -> Bool = { $0.allSatisfy { $0.isASCII && $0.isNumber } }

        // Parse the input into (date, optional time, whether it declared UTC). Shape check first, so no
        // arbitrary text can reach the rule regardless of what the conversion below does.
        var datePart = ""
        var timePart: String?
        var inputIsUTC = false
        if compact.count == 8, isNumeric(compact) {
            datePart = compact
        } else {
            let scalars = Array(compact)
            guard scalars.count == 15 || scalars.count == 16,
                  scalars[8] == "T",
                  scalars.count == 15 || scalars[15] == "Z" else { return nil }
            let d = String(scalars[0..<8])
            let t = String(scalars[9..<15])
            guard isNumeric(d), isNumeric(t) else { return nil }
            datePart = d
            timePart = t
            inputIsUTC = scalars.count == 16
        }

        // VALUE-RANGE CHECK. The block above proves the SHAPE (8 or 6 ASCII digits in the right
        // slots); it says nothing about whether those digits name a real instant, and until this
        // guard existed all three arms below returned out-of-range values. Each arm validates
        // exactly the fields it emits, which is why this is two guards rather than one: the all-day
        // arm keeps its documented behaviour of dropping a supplied time rather than rejecting the
        // date the user meant.
        guard Self.rruleUntilDateIsInRange(datePart) else { return nil }

        // All-day: DTSTART is `VALUE=DATE`, so UNTIL must be a bare DATE. A supplied time is dropped
        // rather than rejected — the date is the part the user meant.
        if allDay { return datePart }

        if let timePart, !Self.rruleUntilTimeIsInRange(timePart) { return nil }

        // Timed: UNTIL must be UTC. Already UTC ⇒ emit as-is.
        if inputIsUTC, let timePart { return "\(datePart)T\(timePart)Z" }

        // Naive (or date-only) ⇒ read it in the event's zone and render the same instant in UTC.
        //
        // `locale` is `en_US_POSIX` and `calendar` is explicitly Gregorian because the parse must be
        // frame-independent: a device on a non-Gregorian calendar or a locale with non-ASCII digits
        // would otherwise fail to read a wire-format string it produced itself.
        //
        // ⚠️ The assignment ORDER of `calendar` and `timeZone` is NOT load-bearing, and an earlier
        // version of this comment claimed it was. The theory was that setting `DateFormatter.calendar`
        // also adopts that calendar's time zone (a fresh `Calendar(identifier: .gregorian)` carries the
        // DEVICE zone), silently discarding the event's zone. That is false for `DateFormatter`: it
        // keeps its own `timeZone` override, and a standalone check produced the identical instant with
        // `timeZone` assigned first and last. The theory was invented to explain a failing assertion
        // whose real cause was on the TEST side — a hardcoded UTC−8 offset for a named zone whose
        // tzdata on the build host sits at UTC−7 year-round (see `untilIsValidated`). Do not reinstate
        // the ordering claim, and do not treat this ordering as a guard.
        let naive = timePart.map { "\(datePart)T\($0)" } ?? "\(datePart)T235959"
        let inFmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss", timeZone: zone)
        guard let instant = inFmt.date(from: naive) else { return nil }
        let outFmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss'Z'", timeZone: .gmt)
        return outFmt.string(from: instant)
    }

    /// Is a compact `YYYYMMDD` a date that exists? Callers have already proved eight ASCII digits.
    ///
    /// ⚠️ **This is the check the doc comment's *"anything unparseable returns nil"* promised and did
    /// not do**, and every case below is measured, not supposed:
    ///
    ///   - **All-day arm** — returned `20261340`, `00000000`, `99999999`, `20261232` and `20260229`
    ///     (2026 is not a leap year) verbatim, straight into the emitted `RRULE`.
    ///   - **Already-UTC arm** — returned `20261340T120000Z` and `00000000T000000Z`.
    ///   - **Naive arm** — the worse one, and a regression introduced when the naive→UTC conversion
    ///     was added: `DateFormatter` REJECTS month 13 and day 32 but silently ROLLS an out-of-range
    ///     day within a real month, so `20260230` became `20260303T075959Z` and `20260231` became
    ///     `20260304T075959Z`. A wrong instant up to three days out, accepted silently, where the
    ///     previous version returned the value verbatim and a strict server rejected it VISIBLY.
    ///
    /// Written out here rather than delegated to `DateFormatter` because the formatter is wrong in
    /// both directions for this job: too lenient on the day (it rolls), and too strict on the second
    /// (see `rruleUntilTimeIsInRange`).
    private static func rruleUntilDateIsInRange(_ date: String) -> Bool {
        guard date.count == 8,
              let year = Int(date.prefix(4)),
              let month = Int(date.dropFirst(4).prefix(2)),
              let day = Int(date.suffix(2)),
              (1...12).contains(month) else { return false }
        return day >= 1 && day <= Self.gregorianDaysInMonth(month: month, year: year)
    }

    /// Is a compact `HHMMSS` a time RFC 5545 permits? Callers have already proved six ASCII digits.
    ///
    /// **Second `60` is deliberately legal.** RFC 5545 §3.3.12's `time` production is
    /// `time-hour time-minute time-second [Z]` with `time-second = 2DIGIT ;00-60`, i.e. a positive
    /// leap second is a valid wire value. `DateFormatter` refuses it, which is the second reason this
    /// range check is hand-written: delegating would reject a value the spec permits.
    ///
    /// Only the already-UTC arm can carry a leap second through, because that arm emits its input
    /// unchanged. The naive arm still returns nil for `T235960` — measured — because it must parse
    /// the value into an instant before it can re-render it in UTC, and that parse is the
    /// `DateFormatter` one. That is pre-existing behaviour this guard neither creates nor widens.
    ///
    /// The reachable input: `until: "2016-12-31T15:59:60"` with `allDay: false` in a UTC−8 zone is the
    /// LOCAL spelling of the real 2016 positive leap second (`1483228800`), a legal RFC 5545 value this
    /// range check accepts and the naive arm then drops — omitting the `UNTIL`, leaving it unbounded.
    private static func rruleUntilTimeIsInRange(_ time: String) -> Bool {
        guard time.count == 6,
              let hour = Int(time.prefix(2)),
              let minute = Int(time.dropFirst(2).prefix(2)),
              let second = Int(time.suffix(2)) else { return false }
        return (0...23).contains(hour) && (0...59).contains(minute) && (0...60).contains(second)
    }

    /// Days in `month` (1–12) of `year` in the proleptic Gregorian calendar, leap-year-correct.
    /// Deliberately arithmetic rather than `Calendar.range(of:in:for:)`: this runs inside a wire-format
    /// validator that must not depend on the device's current calendar or locale.
    private static func gregorianDaysInMonth(month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        default:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            return isLeap ? 29 : 28
        }
    }

    /// A tool start or end as RFC 3339 in `timeZone`: the instant `toolInstant` reads, spelled with
    /// `timeZone`'s offset, so the wall time before the offset is the wall time in the zone the
    /// value is labelled with. Every later reader (the Graph write, the end of a start-only move,
    /// a weekly rule's weekday, the CalDAV lines) then reads the same instant. nil for a value in no
    /// form `toolInstant` reads, which the builder refuses (`unreadableTime`).
    private static func toRFC3339(_ iso: String, timeZone: TimeZone) -> String? {
        toolInstant(iso, timeZone: timeZone)?.iso8601String(timeZone: timeZone)
    }

    /// The instant a calendar tool's `start_iso` or `end_iso` names. The tools ask for a wall time
    /// without an offset, read in `timeZone` (the edit's `timezone`, else the device's), with or
    /// without seconds, or a date alone (midnight there). A value spelled with a UTC offset or `Z`
    /// (`…Z`, `…+00:00`, `….000Z`, with or without seconds) names the instant it spells, as Google
    /// Calendar reads it, whatever the label. nil for any other form.
    ///
    /// `allDay`: an all-day value is a plain calendar date with no zone, so it is the date as
    /// spelled (`toolAllDayDate`), at midnight in `timeZone`, never the day an offset's instant
    /// falls on there.
    static func toolInstant(_ iso: String, timeZone: TimeZone, allDay: Bool = false) -> Date? {
        if allDay {
            return FixedDateFormat.formatter("yyyy-MM-dd", timeZone: timeZone).date(from: toolAllDayDate(iso))
        }
        for format in toolWallTimeFormats {
            if let date = FixedDateFormat.formatter(format, timeZone: timeZone).date(from: iso) { return date }
        }
        if let date = Date.fromISO8601(iso) { return date }
        return FixedDateFormat.formatter("yyyy-MM-dd'T'HH:mmXXXXX", timeZone: timeZone).date(from: iso)
    }

    /// The calendar date an all-day `start_iso` or `end_iso` spells: the date itself, or the first
    /// ten characters of a date-time, whatever offset follows.
    static func toolAllDayDate(_ iso: String) -> String { String(iso.prefix(10)) }

    /// `arguments` without an empty start, end or availability, nor an empty one of `more`: an assistant
    /// fills a field it has nothing for with "". An empty location or description clears it and stays.
    static func leavingOutEmpty(_ arguments: [String: JSONValue], _ more: String...) -> [String: JSONValue] {
        arguments.filter { !(["start_iso", "end_iso", "transparency"] + more).contains($0.key) || stringArgOpt(arguments, $0.key) != "" }
    }

    /// Why a `start_iso` or `end_iso` given can't be written, or nil: `toolInstant` reads no date in it
    /// for an all-day event, or no time for a timed one. The value is not repeated.
    static func unreadableTime(_ arguments: [String: JSONValue], in zone: TimeZone, allDay: Bool) -> String? {
        let unread = ["start_iso", "end_iso"].first { key in
            stringArgOpt(arguments, key).map { toolInstant($0, timeZone: zone, allDay: allDay) == nil } ?? false
        }
        return unread.map { "\($0) is not a \(allDay ? "date" : "time") TabMail can read (give it as \(allDay ? "yyyy-MM-dd" : "yyyy-MM-ddTHH:mm:ss"))" }
    }

    /// Why a timed `start_iso` or `end_iso` can't be written: it names no instant in `zone`
    /// (`toolInstant` reads none of the forms the tools take); nil when each one given names an
    /// instant, or the edit is stated all-day (a date has no time). A wall time a clock change
    /// skips is read (Foundation reads it as the instant an hour on), so it is not refused here.
    /// Asked before the event is read, so only of a value with a time part: whether any other is a
    /// date or a time depends on the event's kind, and the builder refuses it before the card.
    static func unreadableWallTime(_ arguments: [String: JSONValue], in zone: TimeZone) -> String? {
        if case .bool(true) = arguments["all_day"] { return nil }
        let withTime = arguments.filter { stringArg(arguments, $0.key).contains("T") }
        return unreadableTime(withTime, in: zone, allDay: false).map { "\($0)." }
    }

    /// The offset-free forms `toolInstant` reads in the label's zone, longest first.
    private static let toolWallTimeFormats = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"]

    // MARK: - Attendee Delta (calendar_event_edit-v1.5.21)

    /// Parse an `add_attendees`-shaped argument into a list of (email, name) tuples.
    /// Accepts `[{ "email": "...", "name": "..." }]` (canonical), `[{ "email": "..." }]`,
    /// or `["bare@email.com"]`. Empty/missing emails are dropped.
    static func parseAttendeeAdds(_ value: JSONValue?) -> [(email: String, name: String?)] {
        guard case .array(let arr) = value else { return [] }
        return arr.compactMap { item -> (email: String, name: String?)? in
            if case .dictionary(let dict) = item,
               case .string(let rawEmail) = dict["email"] {
                let email = stripMailto(rawEmail).trimmingCharacters(in: .whitespaces)
                guard !email.isEmpty, email != "*" else { return nil }
                let name: String? = if case .string(let n) = dict["name"], !n.isEmpty { n } else { nil }
                return (email: email, name: name)
            }
            if case .string(let rawEmail) = item {
                let email = stripMailto(rawEmail).trimmingCharacters(in: .whitespaces)
                guard !email.isEmpty, email != "*" else { return nil }
                return (email: email, name: nil)
            }
            return nil
        }
    }

    /// Parse a `remove_attendees`-shaped argument into a list of emails (or `"*"` literal
    /// for clear-all). Accepts `[{ "email": "..." }]` or `["bare@email.com"]`. Only `"*"` itself
    /// is clear-all: `mailto:*` names nobody and is dropped, as the Thunderbird add-on reads it.
    static func parseAttendeeRemoves(_ value: JSONValue?) -> [String] {
        guard case .array(let arr) = value else { return [] }
        return arr.compactMap { item -> String? in
            let raw: String
            if case .dictionary(let dict) = item, case .string(let email) = dict["email"] {
                raw = email
            } else if case .string(let email) = item {
                raw = email
            } else {
                return nil
            }
            if raw.trimmingCharacters(in: .whitespacesAndNewlines) == "*" { return "*" }
            let address = stripMailto(raw).trimmingCharacters(in: .whitespaces)
            return address.isEmpty || address == "*" ? nil : address
        }
    }

    /// Strip every `mailto:` prefix from an email-shaped string (in any letter case, repeated or
    /// spaced as in `mailto: mailto:a@example.com`). Provider attendee lists (especially TB /
    /// CalDAV) sometimes carry the URI form, and a model can copy it more than once.
    static func stripMailto(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespaces)
        while trimmed.lowercased().hasPrefix("mailto:") {
            trimmed = String(trimmed.dropFirst("mailto:".count)).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }
}
