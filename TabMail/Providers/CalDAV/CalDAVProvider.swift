/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// CalDAV calendar provider conforming to CalendarProvider protocol.
/// Uses CalDAVClient for HTTP operations and ICSParser for response parsing.
actor CalDAVProvider: CalendarProvider {
    /// `CalendarProvider.movesAddedDatesWithSeries`: yes. A split's new part moved off its cut
    /// moves its `RDATE` values by the same amount (`shiftSeriesAnchoredValues`, #558, #894).
    static let movesAddedDatesWithSeries = true

    /// One occurrence is written in its series' zone, whatever zone the edit names.
    nonisolated func keepsOwnZone(repeats: Bool, scope: String) -> Bool { scope == "this_only" }

    /// A CalDAV edit replaces only the master's RRULE line, with the edit's own, and keeps the
    /// rest of the series as stored; so the rule changes when the edit's RRULE differs from the
    /// stored one (`GoogleCalendarProvider.canonicalRRULE`), and an edit with none changes nothing.
    /// A change between all-day and timed resets the changed occurrences when the resource holds
    /// a series (`kindChangeResetsChangedOccurrences`, the write's own decision), read from the
    /// resource with the event (`GCalEvent.holdsSeries`).
    nonisolated func editResetsChangedOccurrences(_ event: GCalEvent, edit: GCalEventInput) -> Bool {
        if CalendarToolHelpers.editChangesKind(edit, storedIsAllDay: event.start?.date != nil) {
            return Self.kindChangeResetsChangedOccurrences(
                storedIsAllDay: event.start?.date != nil, holdsSeries: event.holdsSeries == true, edit: edit)
        }
        func rule(_ lines: [String]?) -> String? {
            lines?.first { $0.uppercased().hasPrefix("RRULE:") }.map(GoogleCalendarProvider.canonicalRRULE)
        }
        guard let edited = rule(edit.recurrence) else { return false }
        return edited != rule(event.recurrence)
    }

    /// CalDAV's rules for a move to another day (`CalendarProvider.dayMovedRules`), from the stored
    /// resource as the write reads it: its RRULE turned for an edit of every occurrence, or the new
    /// part's (`splitRules`, at the slot `splitSeries` checks) turned for a split, as
    /// `mergePatchIntoICS` turns the one RRULE it writes.
    func dayMovedRules(calendarId: String, eventId: String, series: GCalEvent, scope: String, recurrenceId: String?,
                       zone: TimeZone, move: RecurrenceDayShift.Move) async throws -> [String] {
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let (data, _) = try await client.get(url: try resolveEventURL(seriesHref, calendarId: calendarId))
        guard let masterICS = String(data: data, encoding: .utf8), let stored = Self.extractRRule(from: masterICS) else {
            throw CalendarProviderError.notSupported("the repeating event's rule could not be read, so its days can't be moved with it")
        }
        guard scope == "this_and_following" else { return [try RecurrenceDayShift.shifted(stored, by: move)] }
        guard let recurrenceId else { throw CalendarProviderError.notSupported(CalendarSeriesScope.seriesNotRead) }
        let point = try Self.splitPoint(
            masterICS: masterICS, href: seriesHref, key: occurrenceKey, recurrenceId: recurrenceId, zone: zone)
        guard let slot = point.slot else { throw CalendarProviderError.notSupported(SplitCarry.pastEndRuleRefusal) }
        let rules = try Self.splitRules(masterICS: masterICS, slot: slot, recurrenceId: recurrenceId, recurrenceIdZone: zone,
                                        zones: point.zones)
        return [try RecurrenceDayShift.shifted(rules.newRule, by: move)]
    }

    /// CalDAV's split cut (`CalendarProvider.splitCut`): `splitPoint`'s, from the stored resource
    /// as `splitSeries` reads it.
    func splitCut(calendarId: String, eventId: String, recurrenceId: String, zone: TimeZone) async throws -> SplitCarry.Cut {
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let (data, _) = try await client.get(url: try resolveEventURL(seriesHref, calendarId: calendarId))
        guard let masterICS = String(data: data, encoding: .utf8), !masterICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }
        return try Self.splitPoint(masterICS: masterICS, href: seriesHref, key: occurrenceKey, recurrenceId: recurrenceId, zone: zone).cut
    }

    private let client: CalDAVClient
    private let calendarHomeURL: URL
    private let serverBaseURL: URL

    private nonisolated var isICloud: Bool { serverBaseURL.host?.contains("icloud.com") == true }

    nonisolated var calendarAppName: String { isICloud ? "iCloud Calendar" : CalendarSeriesRefusal.unnamedCalendar }

    /// iCloud's, also for an iCloud calendar added on its own, whose account is a plain CalDAV one (#702).
    nonisolated var passwordName: String? { isICloud ? AccountProvider.icloud.passwordName : nil }

    /// Cached ETag per resource URL for update conflict detection.
    private var etagCache: [String: String] = [:]

    /// The user's own organizer address (`ownOrganizerHref`), once a lookup has found one, for this
    /// provider's lifetime. In memory only; a new provider (reconnect, Update Password) asks again.
    private var advertisedOrganizer: String?

    init(client: CalDAVClient, calendarHomeURL: URL, serverBaseURL: URL) {
        self.client = client
        self.calendarHomeURL = calendarHomeURL
        self.serverBaseURL = serverBaseURL
    }

    // MARK: - CalendarProvider

    func listCalendars() async throws -> [GCalCalendar] {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"
                    xmlns:cs="http://calendarserver.org/ns/"
                    xmlns:a="http://apple.com/ns/ical/">
          <d:prop>
            <d:displayname/>
            <d:resourcetype/>
            <cs:getctag/>
            <d:current-user-privilege-set/>
            <a:calendar-color/>
            <c:supported-calendar-component-set/>
            <a:calendar-order/>
          </d:prop>
        </d:propfind>
        """

        let (data, _) = try await client.propfind(url: calendarHomeURL, body: body, depth: 1)
        let responses = try MultistatusParser.parse(data: data)

        struct CalEntry {
            let cal: GCalCalendar
            let order: Int
        }

        var entries: [CalEntry] = []

        for resp in responses {
            // Skip the calendar-home-set itself (only include calendar collections)
            guard resp.resourceType.contains("calendar") else { continue }
            // Skip non-calendar collections (e.g., outbox, notifications)
            if resp.resourceType.contains("schedule-outbox") || resp.resourceType.contains("schedule-inbox") { continue }

            // Skip VTODO-only collections (e.g., iCloud Reminders)
            let components = resp.supportedComponents
            if !components.isEmpty && !components.contains("VEVENT") {
                BackgroundSyncLogger.logDebug("[CalDAV] Skipping non-VEVENT collection: \(resp.href) (components: \(components))")
                continue
            }

            let isWritable = resp.properties["writable"] == "true"
            let isShared = resp.resourceType.contains("shared")
            let accessRole = isWritable && !isShared ? "owner" : "reader"
            let color = resp.properties["calendar-color"]
            let order = resp.properties["calendar-order"].flatMap { Int($0) } ?? Int.max

            entries.append(CalEntry(
                cal: GCalCalendar(
                    id: resp.href,
                    summary: resp.properties["displayname"],
                    primary: false,
                    accessRole: accessRole,
                    backgroundColor: color,
                    selected: nil
                ),
                order: order
            ))
        }

        // Sort: writable first (by calendar-order), then read-only (by calendar-order)
        entries.sort { a, b in
            let aWritable = a.cal.accessRole == "owner"
            let bWritable = b.cal.accessRole == "owner"
            if aWritable != bWritable { return aWritable }
            return a.order < b.order
        }

        // Mark the first writable calendar as primary (lowest calendar-order)
        var calendars = entries.map(\.cal)
        if let primaryIdx = calendars.firstIndex(where: { $0.accessRole == "owner" }) {
            calendars[primaryIdx] = GCalCalendar(
                id: calendars[primaryIdx].id,
                summary: calendars[primaryIdx].summary,
                primary: true,
                accessRole: calendars[primaryIdx].accessRole,
                backgroundColor: calendars[primaryIdx].backgroundColor,
                selected: calendars[primaryIdx].selected
            )
        }

        BackgroundSyncLogger.logDebug("[CalDAV] Listed \(calendars.count) calendars (\(calendars.filter { $0.accessRole == "owner" }.count) writable)")
        return calendars
    }

    func primaryCalendarId() async throws -> String {
        let calendars = try await listCalendars()
        if let primary = calendars.first(where: { $0.primary == true }) {
            return primary.id
        }
        // Fall back to first writable calendar
        if let writable = calendars.first(where: { $0.accessRole == "owner" }) {
            return writable.id
        }
        throw CalDAVError.noWritableCalendar
    }

    func listEvents(
        calendarId: String,
        timeMin: Date?,
        timeMax: Date?,
        query: String?,
        singleEvents: Bool,
        maxResults: Int,
        orderBy: String
    ) async throws -> [GCalEvent] {
        let calURL = try resolveURL(calendarId)

        // Build inner VEVENT filter parts — RFC 4791 allows combining time-range + prop-filter (ANDed)
        var innerParts = ""
        if let timeMin, let timeMax {
            innerParts += "<c:time-range start=\"\(formatUTCCalDAV(timeMin))\" end=\"\(formatUTCCalDAV(timeMax))\"/>\n"
        } else if let timeMin {
            innerParts += "<c:time-range start=\"\(formatUTCCalDAV(timeMin))\"/>\n"
        } else if let timeMax {
            innerParts += "<c:time-range end=\"\(formatUTCCalDAV(timeMax))\"/>\n"
        }
        if let query, !query.isEmpty {
            innerParts += """
            <c:prop-filter name="SUMMARY">
              <c:text-match collation="i;unicode-casemap" negate-condition="no">\(escapeXML(query))</c:text-match>
            </c:prop-filter>
            """
        }

        let filterXML: String
        if innerParts.isEmpty {
            filterXML = """
            <c:comp-filter name="VCALENDAR">
              <c:comp-filter name="VEVENT"/>
            </c:comp-filter>
            """
        } else {
            filterXML = """
            <c:comp-filter name="VCALENDAR">
              <c:comp-filter name="VEVENT">
                \(innerParts)
              </c:comp-filter>
            </c:comp-filter>
            """
        }

        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
          <d:prop>
            <d:getetag/>
            <c:calendar-data/>
          </d:prop>
          <c:filter>
            \(filterXML)
          </c:filter>
        </c:calendar-query>
        """

        let (data, _) = try await client.report(url: calURL, body: body)
        let responses = try MultistatusParser.parse(data: data)

        var events: [GCalEvent] = []
        for resp in responses {
            guard let icsText = resp.calendarData, !icsText.isEmpty else { continue }
            // One row per occurrence in the range, as Google and Outlook list a
            // repeating event (ADR-IOS-108).
            let parsed = CalDAVOccurrences.listing(
                icsText: icsText, href: resp.href, timeMin: timeMin, timeMax: timeMax)
            // Cache ETags for later updates
            if let etag = resp.etag {
                etagCache[resp.href] = etag
            }
            events.append(contentsOf: parsed)
        }

        // Filter out cancelled events
        events = events.filter { $0.status != "cancelled" }

        // Post-fetch sort
        events.sort { a, b in
            let aDate = a.startDate ?? .distantPast
            let bDate = b.startDate ?? .distantPast
            return aDate < bDate
        }

        // Post-fetch trim
        if events.count > maxResults {
            events = Array(events.prefix(maxResults))
        }

        BackgroundSyncLogger.logDebug("[CalDAV] listEvents: \(events.count) events")
        return events
    }

    /// A series id reads the series (its first date, with its rule); an occurrence id a
    /// listing gave (`CalDAVOccurrences.OccurrenceId`) reads that one occurrence, as a
    /// listing shows it, and throws `notFound` when the series no longer has it.
    ///
    /// A resource that holds only changed occurrences, with no series VEVENT (an invitation to
    /// single occurrences of someone else's series), has no series to read by its own id: that
    /// is the final answer `CalendarProviderError.seriesNotInThisCalendar`, the same
    /// on every read, never a parse error (#720). A resource with no VEVENT at all stays a
    /// `parseError`.
    func getEvent(calendarId: String, eventId: String) async throws -> GCalEvent {
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let eventURL = try resolveEventURL(seriesHref, calendarId: calendarId)

        let (data, response) = try await client.get(url: eventURL)
        guard let icsText = String(data: data, encoding: .utf8), !icsText.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }

        let etag = response.value(forHTTPHeaderField: "ETag")
        if let etag {
            etagCache[seriesHref] = etag
        }

        if let occurrenceKey {
            guard let occurrence = CalDAVOccurrences.occurrence(key: occurrenceKey, icsText: icsText, href: seriesHref) else {
                throw CalDAVError.notFound
            }
            return occurrence
        }
        let events = ICSParser.parse(icsText: icsText, resourceHref: seriesHref, etag: etag)
        guard var event = events.first else {
            if CalDAVOccurrences.holdsOnlyChangedOccurrences(icsText: icsText, href: seriesHref) {
                throw CalendarProviderError.seriesNotInThisCalendar
            }
            throw CalDAVError.parseError("No VEVENT found in \(eventId)")
        }
        // What the write decides a change of kind from (`kindChangeResetsChangedOccurrences`).
        event.holdsSeries = Self.holdsSeries(icsText)
        // A weak ETag never matches `If-Match` (RFC 9110 13.1.1), so it can't guard a delete.
        event.storedVersion = etag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
        return event
    }

    /// CalDAV deletes an occurrence with an `EXDATE` on the series, which `recurrence` already
    /// gives; another client may instead keep it as a `RECURRENCE-ID` VEVENT whose status is
    /// `CANCELLED` (RFC 5545 §3.8.1.11). Those are read from the resource, each by its
    /// `RECURRENCE-ID`. Throws when the resource or a place can't be read.
    func deletedOccurrencePlaces(calendarId: String, seriesId: String, series: GCalEvent) async throws -> [GCalDateTime] {
        let (seriesHref, _) = try CalDAVOccurrences.OccurrenceId.split(seriesId)
        let (data, _) = try await client.get(url: try resolveEventURL(seriesHref, calendarId: calendarId))
        guard let icsText = String(data: data, encoding: .utf8), !icsText.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(seriesId)")
        }
        return try ICSParser.components(icsText: icsText, resourceHref: seriesHref)
            .filter { $0.recurrenceId != nil && $0.event.status?.lowercased() == "cancelled" }
            .map { component in
                guard let rid = component.recurrenceId, let place = ICSParser.occurrencePlace(rid, zones: component.zones) else {
                    throw CalDAVError.parseError("A cancelled occurrence of \(seriesId) has a RECURRENCE-ID that can't be read")
                }
                return place
            }
    }

    func createEvent(
        calendarId: String,
        event: GCalEventInput,
        sendUpdates: String
    ) async throws -> GCalEvent {
        // Use pre-generated event.id for idempotent retries (same filename → If-None-Match:* catches duplicates)
        let uid = event.id ?? UUID().uuidString
        let filename = "\(uid).ics"
        let calURL = try resolveURL(calendarId)
        let eventURL = calURL.appendingPathComponent(filename)

        let icsBody = event.toICS(uid: uid)
        // CREATE ONLY on purpose — see the pre-generated-id comment above: the
        // 412 from `If-None-Match: *` is what makes an idempotent retry land on
        // the same resource instead of duplicating the event.
        try await putEvent(url: eventURL, body: icsBody, precondition: .ifNoneMatchAny)

        // Fetch back the created event to return it
        let href = eventURL.path
        return GCalEvent(
            id: href,
            summary: event.summary,
            location: event.location,
            description: event.description,
            start: nil,
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: event.recurrence,
            transparency: event.transparency,
            status: "confirmed",
            htmlLink: nil,
            created: nil,
            updated: nil
        )
    }

    /// The file `createEvent` writes for `event`.
    func createdEventId(calendarId: String, event: GCalEventInput, start: Date, askedAt: Date) async throws -> String? {
        guard let clientId = event.id else { return nil }
        let path = try resolveURL(calendarId).appendingPathComponent("\(clientId).ics").path
        return try await eventExists(calendarId: calendarId, eventId: path) ? path : nil
    }

    func updateEvent(
        calendarId: String,
        eventId: String,
        event: GCalEventInput,
        sendUpdates: String
    ) async throws -> GCalEvent {
        // The edit of the whole event: edit_scope "all", which is also the scope an edit
        // given no recurrence_id gets. An occurrence id a listing gave is refused here, before
        // any request, so nothing is written (ADR-IOS-108): the assistant was shown, and the
        // user confirmed, ONE occurrence, and on CalDAV the whole event is the series, every
        // occurrence. One occurrence alone is `updateOccurrence` (edit_scope this_only); a
        // whole-series change made from one of its occurrences is not supported yet. The
        // series id edits the series, as it always has.
        if try CalDAVOccurrences.OccurrenceId.split(eventId).key != nil {
            throw CalendarProviderError.notSupported(
                "This event_id names one occurrence of a repeating event, so nothing was changed. To change this occurrence, call calendar_event_edit again with which_ones 'one' and recurrence_id set to the start_iso listed for it. Changing the whole series of a repeating CalDAV event from one of its occurrences is not supported yet, so ask the user to make that change in their calendar app.")
        }
        let eventURL = try resolveEventURL(eventId, calendarId: calendarId)

        // CalDAV PUT is a FULL-RESOURCE replace, not a PATCH — sending only the
        // patched fields wipes DTSTART/SUMMARY/VTIMEZONE/etc. (iCloud rejects
        // the resulting malformed VEVENT with 403; lax servers silently
        // corrupt). GET the existing ICS, surgically apply the patch to its
        // master VEVENT, then PUT the merged result.
        let (data, getResponse) = try await client.get(url: eventURL)
        guard let existingICS = String(data: data, encoding: .utf8), !existingICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }
        let etag = getResponse.value(forHTTPHeaderField: "ETag")

        // The stored resource's zone context, read once for every zone this write resolves.
        let zones = CalendarTimeZoneContext(calendarText: existingICS)
        // A change of the series' length reaches its changed occurrences too, in the same PUT (#718);
        // so does an earlier end of its rule, which drops those placed after the new last date.
        let mergedICS = try Self.earlierEndResource(
            storedICS: existingICS,
            merged: try Self.wholeSeriesResource(
                storedICS: existingICS, merged: try Self.mergePatchIntoICS(existingICS, patch: event, zones: zones),
                patch: event, zones: zones),
            patch: event, zones: zones)
        // No ETag ⇒ `.unconditional`, NEVER `.ifNoneMatchAny`. The GET above
        // returned a non-empty body for this exact URL, so the resource
        // PROVABLY exists; `If-None-Match: *` asserts it does NOT, which
        // contradicts what we just observed and is a guaranteed 412 rather than
        // a conservative choice. RFC 4791 says servers SHOULD return an ETag,
        // not MUST, and `CalendarSetupView.connectCalDAV()` accepts an
        // arbitrary user-entered server URL — so the no-ETag branch is reachable
        // and is not an iCloud-only hypothetical. `splitSeries`' cap PUT follows
        // the same rule.
        try await putEvent(
            url: eventURL, body: mergedICS,
            precondition: etag.map(CalDAVPutPrecondition.ifMatch) ?? .unconditional)

        // Clear cached ETag (it changed)
        etagCache.removeValue(forKey: eventId)

        return GCalEvent(
            id: eventId,
            summary: event.summary,
            location: event.location,
            description: event.description,
            start: nil,
            end: nil,
            attendees: nil,
            organizer: nil,
            recurrence: event.recurrence,
            transparency: event.transparency,
            status: "confirmed",
            htmlLink: nil,
            created: nil,
            updated: nil
        )
    }

    func deleteEvent(calendarId: String, eventId: String, sendUpdates: String) async throws {
        try await deleteEvent(calendarId: calendarId, eventId: eventId, version: nil, sendUpdates: sendUpdates)
    }

    func deleteEvent(calendarId: String, eventId: String, version: String?, sendUpdates: String) async throws {
        // An occurrence id never reaches a WebDAV DELETE: that removes the whole resource,
        // which holds every occurrence of the series (ADR-IOS-108). One occurrence is removed
        // by an EXDATE written into the series (`deleteOccurrence`).
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        if let occurrenceKey {
            try await deleteOccurrence(calendarId: calendarId, seriesHref: seriesHref, key: occurrenceKey)
            return
        }
        let eventURL = try resolveEventURL(eventId, calendarId: calendarId)
        do {
            _ = try await client.delete(url: eventURL, ifMatch: version)
        } catch CalDAVError.preconditionFailed {
            // Also what a server may answer when nothing is there any more, for instance after a delete
            // whose answer was lost: this read then throws `notFound`, and the user is told the event is gone.
            _ = try await client.get(url: eventURL)
            throw CalendarProviderError.notSupported(
                "The event was changed after this card was shown, so nothing was deleted. Ask again to delete it as it is now")
        }
        etagCache.removeValue(forKey: eventId)
        BackgroundSyncLogger.logDebug("[CalDAV] Deleted event \(eventId)")
    }

    /// Delete one occurrence of a repeating event, as Google Calendar deletes one: the rest of
    /// the series stays. GET the series' resource, check that it has the occurrence now
    /// (`CalDAVOccurrences.deletion`, one parse of the resource), then
    /// ONE PUT of the resource with an EXDATE at the occurrence's place in the series and the
    /// occurrence's changed copy removed (`occurrenceDeletedResource`), conditional on the GET's
    /// ETag. A 412 is thrown as `preconditionFailed`, as every other conditional CalDAV write
    /// throws it. The PUT is an irreversible wire operation (memory 102): it removes the
    /// changed copy's content with no per-item recovery, so nothing is written unless the
    /// occurrence is found, and unless the resource it builds no longer has that occurrence
    /// and still has the series and every other changed occurrence, compared by what each
    /// VEVENT is (`CalDAVOccurrences.requireDeletedAlone`).
    private func deleteOccurrence(calendarId: String, seriesHref: String, key: String) async throws {
        let eventURL = try resolveEventURL(seriesHref, calendarId: calendarId)
        let (data, getResponse) = try await client.get(url: eventURL)
        guard let storedICS = String(data: data, encoding: .utf8), !storedICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(seriesHref)")
        }
        let etag = getResponse.value(forHTTPHeaderField: "ETag")

        let deletion = try CalDAVOccurrences.deletion(icsText: storedICS, href: seriesHref, key: key)
        // The occurrence's place is read as an instant in UTC, which has no wall time a change
        // of UTC offset skips or repeats; `recurrenceIdInMasterFrame` writes it in the series'
        // own frame, and leaves an all-day date or a floating wall time as it is.
        guard let slotInSeriesFrame = try Self.recurrenceIdInMasterFrame(
            deletion.slotInUTC, declaredZone: .gmt, kind: Self.masterDTStartKind(from: storedICS), zones: deletion.zones,
            zoneRefusal: .occurrenceDelete
        ) else {
            throw CalendarProviderError.notSupported(
                "This occurrence's place in the repeating event can't be written in the event's timezone, so it was not deleted. Nothing was deleted. The user can delete it in their calendar app.")
        }
        let updatedICS = try Self.occurrenceDeletedResource(
            storedICS: storedICS, deletion: deletion, slotNaive: slotInSeriesFrame)
        // The series and every other changed occurrence must still be there, by what each VEVENT
        // is, and the series must no longer read the occurrence.
        try CalDAVOccurrences.requireDeletedAlone(deletion, updatedICS: updatedICS, href: seriesHref)
        // No ETag ⇒ `.unconditional`, as every CalDAV write of a resource the GET above proved
        // exists (see `updateEvent`). Through `putEvent`, as every CalDAV PUT: a series with guests
        // and no organizer gets one (ADR-IOS-109), and a lookup that fails writes nothing.
        try await putEvent(
            url: eventURL, body: updatedICS,
            precondition: etag.map(CalDAVPutPrecondition.ifMatch) ?? .unconditional)
        etagCache.removeValue(forKey: seriesHref)
        BackgroundSyncLogger.logDebug("[CalDAV] Deleted occurrence \(key) of \(seriesHref)")
    }

    /// The day an all-day occurrence starts on now. CalDAV addresses an occurrence by its original
    /// slot (`RECURRENCE-ID`), so one moved on its own is read from the resource: its override's own
    /// `DTSTART` (`CalDAVProvider.occurrenceStartDay(storedICS:recurrenceIdNaive:)`).
    ///
    /// An occurrence id a listing gave addresses its series' resource, and the occurrence is the
    /// one `updateOccurrence` would change: the same `CalDAVOccurrences.scopedEditSlot` check,
    /// in the same frame (`recurrenceIdKind`), so the day checked is the day that edit writes.
    func occurrenceStartDay(
        calendarId: String,
        eventId: String,
        recurrenceId: String,
        recurrenceIdZone: TimeZone
    ) async throws -> String? {
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let eventURL = try resolveEventURL(seriesHref, calendarId: calendarId)
        let (data, _) = try await client.get(url: eventURL)
        guard let ics = String(data: data, encoding: .utf8), !ics.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }
        let slot = try CalDAVOccurrences.scopedEditSlot(
            icsText: ics, href: seriesHref, key: occurrenceKey,
            recurrenceId: recurrenceId, zone: recurrenceIdZone, forSplit: false)
        let kind = Self.recurrenceIdKind(from: ics)
        guard let rid = try Self.recurrenceIdInMasterFrame(
            slot, declaredZone: recurrenceIdZone, kind: kind, zones: CalendarTimeZoneContext(calendarText: ics)
        ) else {
            throw CalendarProviderError.notSupported(
                "Could not express recurrence_id '\(recurrenceId)' (\(recurrenceIdZone.identifier)) in this event's timezone."
            )
        }
        return Self.occurrenceStartDay(storedICS: ics, recurrenceIdNaive: rid)
    }

    /// The occurrence an edit names (`CalendarProvider.occurrence`), read with nothing written:
    /// the one `updateOccurrence` would change and `splitSeries` would split at, by their own
    /// check made as `updateOccurrence` makes it (`CalDAVOccurrences.scopedEdit`, with what it
    /// refuses: a stored zone TabMail does not recognize, an occurrence id whose key names another
    /// occurrence, and the rest), as a listing shows it, with its place in the series
    /// (`originalStartTime`, from its key). An occurrence moved from its place is found here; only
    /// `splitSeries`' own check refuses a split at one.
    func occurrence(
        calendarId: String,
        eventId: String,
        recurrenceId: String,
        recurrenceIdZone: TimeZone
    ) async throws -> GCalEvent {
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let eventURL = try resolveEventURL(seriesHref, calendarId: calendarId)
        let (data, _) = try await client.get(url: eventURL)
        guard let ics = String(data: data, encoding: .utf8), !ics.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }
        let named = try CalDAVOccurrences.scopedEdit(
            icsText: ics, href: seriesHref, key: occurrenceKey,
            recurrenceId: recurrenceId, zone: recurrenceIdZone, forSplit: false)
        guard let found = CalDAVOccurrences.occurrence(key: named.key, icsText: ics, href: seriesHref) else {
            throw CalDAVError.notFound
        }
        return found
    }

    /// Single-occurrence override (this_only). CalDAV represents overrides as
    /// additional VEVENT blocks in the SAME .ics resource sharing the master's
    /// UID, distinguished by a RECURRENCE-ID property. We GET the resource,
    /// splice (or replace) an override VEVENT, PUT it back atomically.
    func updateOccurrence(
        calendarId: String,
        eventId: String,
        recurrenceId: String,
        recurrenceIdZone: TimeZone,
        event: GCalEventInput,
        sendUpdates: String
    ) async throws -> GCalEvent {
        // An occurrence id addresses its series' resource, and its key names the occurrence.
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let eventURL = try resolveEventURL(seriesHref, calendarId: calendarId)

        // 1. GET current ICS + ETag
        let (data, getResponse) = try await client.get(url: eventURL)
        guard let masterICS = String(data: data, encoding: .utf8), !masterICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }
        let etag = getResponse.value(forHTTPHeaderField: "ETag")

        // The occurrence this edit changes: one the resource has now, or nothing is written
        // (`CalDAVOccurrences.scopedEditSlot`, the same check `splitSeries` makes). In a
        // resource that holds only changed occurrences it is one of them, named by its id.
        let slot = try CalDAVOccurrences.scopedEditSlot(
            icsText: masterICS, href: seriesHref, key: occurrenceKey,
            recurrenceId: recurrenceId, zone: recurrenceIdZone, forSplit: false)

        // 2. The override: a copy of the occurrence as it stands (its existing override, else the
        //    series' VEVENT) with the patch applied (`occurrenceOverrideResource`), spliced into the
        //    resource in place of any override for the same occurrence.
        //    The slot is a wall clock in `recurrenceIdZone` (the operation's declared
        //    timezone, device by default). RFC 5545 requires
        //    RECURRENCE-ID to be expressed in the master's own frame — convert
        //    through the absolute instant. See `recurrenceIdInMasterFrame`. A resource
        //    with no series gives that frame through its overrides' own RECURRENCE-ID
        //    (`recurrenceIdKind`).
        //    The splice MUST use that SAME converted value: it decides whether an
        //    existing override is "the same occurrence", so comparing against a
        //    differently-framed string appends a duplicate VEVENT sharing
        //    UID+RECURRENCE-ID instead of replacing it — a malformed resource
        //    servers resolve nondeterministically.
        // The stored resource's zone context, read once for every zone this write resolves.
        let zones = CalendarTimeZoneContext(calendarText: masterICS)
        let frameKind = Self.recurrenceIdKind(from: masterICS)
        guard let masterFrameRecurrenceId = try Self.recurrenceIdInMasterFrame(
            slot, declaredZone: recurrenceIdZone, kind: frameKind, zones: zones
        ) else {
            throw CalendarProviderError.notSupported(
                "Could not express recurrence_id '\(recurrenceId)' (\(recurrenceIdZone.identifier)) in this event's timezone — refusing to write an override that may name a different occurrence."
            )
        }
        let updatedICS = try Self.occurrenceOverrideResource(
            storedICS: masterICS, recurrenceIdNaive: masterFrameRecurrenceId, patch: event, now: Date(), zones: zones
        )

        // 3. PUT back — atomic at the CalDAV resource level (one HTTP call).
        //    No ETag ⇒ `.unconditional`: step 1's GET proved this resource
        //    exists (we spliced the override into the body it returned), so
        //    `If-None-Match: *` would assert the opposite of what we observed.
        try await putEvent(
            url: eventURL, body: updatedICS,
            precondition: etag.map(CalDAVPutPrecondition.ifMatch) ?? .unconditional)
        etagCache.removeValue(forKey: seriesHref)

        return GCalEvent(
            id: eventId, summary: event.summary, location: event.location,
            description: event.description, start: nil, end: nil, attendees: nil,
            organizer: nil, recurrence: nil, transparency: event.transparency,
            status: "confirmed", htmlLink: nil, created: nil, updated: nil
        )
    }

    /// Series split (this_and_following). Both resources are built from the
    /// stored series first (`seriesSplitResources`): the series capped before
    /// the split, and the new part as a copy of the series re-anchored at the
    /// split with the patch applied. Then the new part is created as a NEW .ics
    /// and only after that is the capped series PUT back over the existing one.
    ///
    /// **Create first, cap last.** The cap removes the series' occurrences after
    /// the split, and with them the changed occurrences and extra dates that the
    /// new part takes over. Written first, a cap whose response is lost leaves a
    /// series that no longer holds them, and the retry copies the new part from
    /// that series, so they are gone for good. Written last, the new part already
    /// holds them, and every interruption leaves at worst both parts showing the
    /// later occurrences until the retry writes the cap. Between the two writes
    /// `record` keeps the `SplitRecord`, so a retry after a failed or lost cap
    /// writes the cap alone (`finishSplit`) and never writes the new part again
    /// (#601). A retry that runs the split again (the record was not kept) finds
    /// its own new part (a 412 on the create-only PUT whose resource carries our
    /// UID) and goes on to record and cap. A failed cap is rethrown and nothing
    /// is rolled back.
    func splitSeries(
        calendarId: String,
        eventId: String,
        recurrenceId: String,
        recurrenceIdZone: TimeZone,
        patch: GCalEventInput,
        sendUpdates: String,
        record: SplitRecorder
    ) async throws -> GCalEvent? {
        // Everything the split writes, read and worked out before its first write (`splitPlan`,
        // the plan the edit's card checks too).
        let plan: SplitPlan
        switch try await splitPlan(
            calendarId: calendarId, eventId: eventId, recurrenceId: recurrenceId, recurrenceIdZone: recurrenceIdZone, patch: patch) {
        case .shown(let shown):
            _ = try await editShown(shown)
            return nil
        case .split(let split):
            plan = split
        }
        let seriesHref = plan.seriesHref, eventURL = plan.eventURL, etag = plan.etag, slot = plan.slot
        let namedStart = plan.namedStart, namedPlace = plan.namedPlace, patch = plan.patch
        let newUid = plan.newUid, resources = plan.resources
        // Both bodies get their organizer (`withOrganizer`) before anything is written, so a lookup
        // that fails here leaves the series untouched. `putEvent` runs the same step again on each:
        // a body that has its organizer passes unchanged with no request, but when the server
        // advertises no address nothing is cached, so each PUT looks it up again and one can fail
        // between the two PUTs. The new part is then written and the series not capped yet; the
        // retry reaches the cap through the create-only 412 and `successorIsOurs` (ADR-IOS-106).
        let newPart = try await withOrganizer(resources.newPart)
        let cappedSeries = try await withOrganizer(resources.cappedSeries)
        // The new part read the way a listing reads it, so the caller gets the
        // series it will see. Read BEFORE any write: a part we cannot read back
        // is refused with nothing written.
        let calURL = try resolveURL(calendarId)
        let newEventURL = calURL.appendingPathComponent("\(newUid).ics")
        guard let created = ICSParser.parse(icsText: newPart, resourceHref: newEventURL.path, etag: nil).first else {
            throw CalendarProviderError.notSupported("The new part of the repeating event could not be built, so it was not split.")
        }

        // 3. Create the new part at its own .ics resource, CREATE-ONLY
        //    (`.ifNoneMatchAny`): a retry never overwrites a new part the user may
        //    have edited since.
        do {
            try await putEvent(url: newEventURL, body: newPart, precondition: .ifNoneMatchAny)
        } catch CalDAVError.preconditionFailed {
            // 412: something already occupies the DETERMINISTIC new-part URL. The
            // likely cause is a retry: an earlier attempt created the new part and
            // its response, or its cap, never completed. Only POSITIVE evidence
            // that the resource is the new part THIS split derives (its ICS
            // carries our deterministic UID) lets the split go on to the cap. A
            // probe that throws, 404s, or finds another UID rethrows the 412 with
            // nothing written; absence of evidence never becomes permission.
            //
            // The new-part PUT itself stays `.ifNoneMatchAny`. Widening it to an
            // overwrite would silently replace a series the user may have edited;
            // that direction is deliberately held (`MIS-026`).
            guard await Self.successorIsOurs(client: client, url: newEventURL, uid: newUid) else {
                throw CalDAVError.preconditionFailed
            }
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[CalDAV] splitSeries: new part \(newUid) already exists and is ours — going on to the cap")
            }
        }

        // 4. Keep the record before the cap: a retry after this point writes the cap alone.
        // The carry was made in the create itself (`seriesSplitResources`), so the record's mode
        // and fields are only what the other calendars keep.
        try await record(SplitRecord(
            seriesId: seriesHref, newPartId: newEventURL.path, splitAt: slot,
            mode: resources.mode, fields: SplitCarry.fields(of: patch),
            namedPlace: SplitCarry.key(namedPlace), namedStart: SplitCarry.key(namedStart)))

        // 5. PUT the capped series back. No ETag ⇒ `.unconditional`: step 1's GET
        //    proved the series resource exists (its ICS is what we just capped),
        //    so `If-None-Match: *` would assert the opposite. With an ETag, a
        //    concurrent edit since the GET 412s and the retry caps the series as
        //    it now stands; the new part already exists, so nothing the series held at
        //    the split's read is lost. A change another client made to the later
        //    occurrences after that read is not on the new part and the cap removes it.
        etagCache.removeValue(forKey: seriesHref)
        try await putEvent(
            url: eventURL, body: cappedSeries,
            precondition: etag.map(CalDAVPutPrecondition.ifMatch) ?? .unconditional)

        return created
    }

    /// What a split of `eventId` at `recurrenceId` (read in `recurrenceIdZone`) with `patch`
    /// writes, read and worked out before anything is written: the split's own (`SplitPlan`), or,
    /// named at an occurrence moved past the series' last place, the series' resource with the
    /// edit over each override shown (`ShownPlan`). Throws, with nothing written, everything the
    /// split refuses before its first write but the organizer lookup (`withOrganizer`, which only
    /// fails when the server does not answer). The one plan `splitSeries` writes and the edit's
    /// card checks (`refuseSeriesWrite`).
    private func splitPlan(
        calendarId: String, eventId: String, recurrenceId: String, recurrenceIdZone: TimeZone, patch: GCalEventInput
    ) async throws -> SplitPlanned {
        // An occurrence id addresses its series' resource, and its key names the occurrence.
        // The split's new part is named from the series' href and the checked slot whichever
        // id the edit was given, so a retry and the same split asked for through the series
        // id land on one resource.
        let (seriesHref, occurrenceKey) = try CalDAVOccurrences.OccurrenceId.split(eventId)
        let eventURL = try resolveEventURL(seriesHref, calendarId: calendarId)

        // 1. GET master ICS + ETag
        let (data, getResponse) = try await client.get(url: eventURL)
        guard let masterICS = String(data: data, encoding: .utf8), !masterICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(eventId)")
        }
        let etag = getResponse.value(forHTTPHeaderField: "ETag")

        // The occurrence the split starts at: one the series has, or nothing is written
        // (`CalDAVOccurrences.scopedEditSlot`, the same check `updateOccurrence` makes). Where
        // the series ends is left to `RecurrenceTail.newSeriesRule` below.
        // The split cuts the series in calendar order (owner rule, 2026-11-12): at the first place
        // at or after where the occurrence named starts now (`SplitCarry.cut`), so it and every
        // occurrence shown after it change, and none shown before it does. Each time the edit
        // gives moves the new part as far from the cut as it moves the occurrence named
        // (`SplitCarry.partEdit`).
        let point = try Self.splitPoint(
            masterICS: masterICS, href: seriesHref, key: occurrenceKey, recurrenceId: recurrenceId, zone: recurrenceIdZone)
        let zones = point.zones
        guard let slot = point.slot, case .at(let cutTime) = point.cut else {
            return .shown(try Self.shownPlan(
                url: eventURL, storedICS: masterICS, etag: etag, href: seriesHref, patch: patch,
                namedStart: point.namedStart, shownFrom: point.shownFrom, zones: zones))
        }
        // A cut on a date added outside the repeat pattern (`RDATE`) would start the new part off
        // the rule it keeps, so it would lose meetings or make some up: refused before anything is
        // written, in #880's words (#894; full support is #881).
        switch point.cutsAtAddedDate {
        case nil: throw CalendarProviderError.notSupported(Self.splitPointUnreadable)
        case true?: throw CalendarProviderError.notSupported(CalendarProviderError.addedDatesReason)
        case false?: break
        }
        let namedStart = point.namedStart, namedPlace = point.namedPlace, namedInstants = point.namedInstants
        guard let patch = SplitCarry.partEdit(patch, namedStart: namedStart, cut: cutTime, zone: point.seriesZone) else {
            throw CalendarProviderError.notSupported(Self.splitPointUnreadable)
        }

        // 2. The capped series' rule and the new part's (`splitRules`), worked out before the cap
        //    PUT in step 3, so a split the series cannot take is refused with nothing written.
        let rules = try Self.splitRules(masterICS: masterICS, slot: slot, recurrenceId: recurrenceId,
                                        recurrenceIdZone: recurrenceIdZone, zones: zones)
        let (masterFrameRecurrenceId, newSeriesRRule, cappedRRule) =
            (rules.masterFrameRecurrenceId, rules.newRule, rules.cappedRule)
        // Both resources are built from the STORED series before anything is
        // written (`seriesSplitResources`): the new part is a copy of the series
        // re-anchored at the split, so it keeps every property the series has.
        // A series that can't be split safely is refused here, with nothing to
        // roll back.
        //
        // The UID/filename is DETERMINISTIC (derived from master id +
        // recurrence_id) so a retry after a lost ACK on the successor PUT below
        // re-targets the SAME resource instead of creating a duplicate series at
        // a fresh random URL.
        let newUid = GoogleCalendarProvider.deterministicSplitEventId(masterId: seriesHref, recurrenceId: slot)
        let resources = try Self.seriesSplitResources(
            storedICS: masterICS, slotNaiveISO: masterFrameRecurrenceId,
            cappedRRule: cappedRRule, newRRule: newSeriesRRule, newUid: newUid, patch: patch, now: Date(), zones: zones,
            named: namedInstants)
        // A new part moved off its cut keeps its added dates where they were on a calendar that
        // does not move them with it (#894): CalDAV moves them, so this refuses nothing here; it is
        // the one check every split plan makes, decided by the calendar's capability.
        let newPart = ICSParser.parse(icsText: resources.newPart, resourceHref: eventURL.path, etag: nil).first
        try Self.refuseAddedDatesLeftBehind(
            moves: SplitCarry.startMoves(from: cutTime, to: newPart?.start), recurrence: Self.masterTopLevelLines(resources.newPart),
            isAllDay: newPart?.isAllDay ?? false, zones: zones,
            unreadable: "The new part of the repeating event could not be built, so it was not split.")
        return .split(SplitPlan(
            seriesHref: seriesHref, eventURL: eventURL, etag: etag, slot: slot, namedStart: namedStart,
            namedPlace: namedPlace, patch: patch, newUid: newUid, resources: resources))
    }

    /// What `splitPlan` worked out: a split, or the edit of the overrides shown past the series'
    /// last place.
    private enum SplitPlanned {
        case split(SplitPlan)
        case shown(ShownPlan)
    }

    /// A split as `splitPlan` worked it out, before anything is written: the series' resource
    /// (`seriesHref` at `eventURL`, under `etag`), the checked `slot`, the occurrence named
    /// (`namedStart`, `namedPlace`), the edit moved to the cut (`patch`), and the new part's UID
    /// and both resources as built from the stored series.
    private struct SplitPlan {
        let seriesHref: String
        let eventURL: URL
        let etag: String?
        let slot: String
        let namedStart: GCalDateTime
        let namedPlace: GCalDateTime
        let patch: GCalEventInput
        let newUid: String
        let resources: SeriesSplitResources
    }

    /// An edit past the series' last place as `editShown` writes it: the series' resource
    /// (`href` at `url`, under `etag`) as it is written back (`edited`).
    private struct ShownPlan {
        let url: URL
        let etag: String?
        let href: String
        let edited: String
    }

    /// `CalendarProvider.refuseSeriesWrite`. A split runs its write's plan (`splitPlan`). An edit of
    /// every occurrence and a delete of an occurrence and every later one plan nothing a card
    /// could check before their read: no request.
    func refuseSeriesWrite(calendarId: String, write: SeriesWrite) async throws {
        guard case .split(let eventId, let recurrenceId, let zone, let edit) = write else { return }
        _ = try await splitPlan(calendarId: calendarId, eventId: eventId, recurrenceId: recurrenceId, recurrenceIdZone: zone, patch: edit)
    }

    static let splitPointUnreadable = "where the occurrence named falls in its series can't be read, so the series can't be split at it"

    /// Where a split of the stored series `masterICS` named at `recurrenceId` (read in `zone`)
    /// cuts it: the one computation `splitSeries` writes and the card shows (`dayMovedRules`).
    struct SplitPoint {
        /// The resource's zone context, its floating times read in the operation's zone.
        let zones: CalendarTimeZoneContext
        let namedStart: GCalDateTime
        let namedPlace: GCalDateTime
        /// The occurrence named's start and place as instants (`instants`).
        let namedInstants: (start: Date, place: Date)
        var shownFrom: Date { namedInstants.start }
        let cut: SplitCarry.Cut
        /// The split's slot, a naive wall clock in `zone` (nil past the series' end).
        let slot: String?
        /// The zone the series' places are wall clocks in: its start's, else the operation's.
        let seriesZone: TimeZone
        /// Whether the cut is a date added outside the series' rule (`SplitCarry.cutsAtAddedDate`,
        /// #894), nil when that can't be read.
        let cutsAtAddedDate: Bool?
    }

    /// The split point (`SplitPoint`) of `masterICS`: the occurrence named is the one
    /// `CalDAVOccurrences.scopedEdit` checks, and the cut is the first place of the series at or
    /// after where it starts now (`SplitCarry.cut`, the series' RDATE lines included). Floating
    /// times are read in `zone`, the zone the operation runs in, not the device's at the drain.
    static func splitPoint(
        masterICS: String, href: String, key: String?, recurrenceId: String, zone: TimeZone
    ) throws -> SplitPoint {
        let (namedKey, placeSlot) = try CalDAVOccurrences.scopedEdit(
            icsText: masterICS, href: href, key: key, recurrenceId: recurrenceId, zone: zone, forSplit: true)
        let zones = CalendarTimeZoneContext(calendarText: masterICS).readingFloating(in: zone)
        let unreadable = CalendarProviderError.notSupported(splitPointUnreadable)
        guard let named = CalDAVOccurrences.occurrence(key: namedKey, icsText: masterICS, href: href, floatingZone: zone),
              let namedStart = named.start, let namedPlace = named.originalStartTime ?? named.start,
              let series = ICSParser.components(icsText: masterICS, resourceHref: href, floatingZone: zone)
                  .first(where: { $0.recurrenceId == nil }),
              let startLine = masterTopLevelLines(masterICS).first(where: { icsProperty($0)?.name == "DTSTART" }) else {
            throw unreadable
        }
        let seriesZone = try seriesStartZone(startLine, zones: zones) ?? zone
        let rdates = masterTopLevelLines(masterICS).filter { icsProperty($0)?.name == "RDATE" }
        guard let cut = SplitCarry.cut(named: named, series: series.event, rdates: rdates, zone: seriesZone, zones: zones),
              let namedInstants = instants(start: namedStart, place: namedPlace, zone: zone) else { throw unreadable }
        var slot: String?
        if case .at(let cutTime) = cut {
            guard let at = RecurrenceOccurrenceResolver.wasMoved(named)
                ? SplitCarry.naive(of: cutTime, recurrenceId: recurrenceId, zone: zone) : placeSlot else { throw unreadable }
            slot = at
        }
        let onAddedDate = SplitCarry.cutsAtAddedDate(cut, series: series.event, rdates: rdates, zone: seriesZone, zones: zones)
        return SplitPoint(
            zones: zones, namedStart: namedStart, namedPlace: namedPlace, namedInstants: namedInstants, cut: cut, slot: slot,
            seriesZone: seriesZone, cutsAtAddedDate: onAddedDate)
    }

    /// The instants `start` and `place` name, as `parseICSDateTime` reads a resource's times: a
    /// date as its UTC midnight, a time as its instant. Nil when either can't be read.
    static func instants(start: GCalDateTime, place: GCalDateTime, zone: TimeZone) -> (start: Date, place: Date)? {
        func instant(_ time: GCalDateTime) -> Date? {
            if let date = time.date { return GoogleCalendarProvider.splitInstant(naiveISO: String(date.prefix(10)), allDay: true, zone: zone) }
            return time.dateTime.flatMap(Date.fromISO8601)
        }
        guard let s = instant(start), let p = instant(place) else { return nil }
        return (s, p)
    }

    /// A "this and following" edit at an occurrence moved past the series' last place
    /// (`SplitCarry.Cut.pastEnd`): no new part and no cap; the series' resource is written back
    /// with the edit over each override shown from the one named on (`editOverrides`), under its
    /// ETag. An edit of the rule is refused: no part is left to take it.
    private func editShown(_ shown: ShownPlan) async throws -> GCalEvent {
        etagCache.removeValue(forKey: shown.href)
        try await putEvent(url: shown.url, body: shown.edited, precondition: shown.etag.map(CalDAVPutPrecondition.ifMatch) ?? .unconditional)
        guard let event = ICSParser.parse(icsText: shown.edited, resourceHref: shown.url.path, etag: nil).first else {
            throw CalDAVError.parseError("The changed event \(shown.href) can't be read back")
        }
        return event
    }

    /// `editShown`'s resource, worked out with nothing written: an edit of the rule is refused,
    /// and so is one whose times can't be read.
    private static func shownPlan(
        url: URL, storedICS: String, etag: String?, href: String, patch: GCalEventInput,
        namedStart: GCalDateTime, shownFrom: Date, zones: CalendarTimeZoneContext
    ) throws -> ShownPlan {
        guard patch.recurrence == nil, patch.ruleDayMove == nil else {
            throw CalendarProviderError.notSupported(SplitCarry.pastEndRuleRefusal)
        }
        guard let moved = SplitCarry.moved(by: patch, start: namedStart) else {
            throw CalendarProviderError.notSupported("the new time can't be read, so the occurrences were not changed")
        }
        let edited = try pastEndResource(
            storedICS: storedICS, patch: patch, shownFrom: shownFrom, shift: moved.shift, length: moved.length, zones: zones)
        return ShownPlan(url: url, etag: etag, href: href, edited: edited)
    }

    /// Whether the resource at `eventId` (a `SplitRecord.newPartId`, the new part's path, which
    /// this client chose) is still there: false when the server answers 404 or 410. Any other
    /// failure is thrown.
    func eventExists(calendarId: String, eventId: String) async throws -> Bool {
        let url = try resolveEventURL(eventId, calendarId: calendarId)
        do {
            _ = try await client.get(url: url)
            return true
        } catch CalDAVError.notFound {
            return false
        } catch CalDAVError.httpError(410, _) {
            return false
        }
    }

    /// The cap of the split `record` names, written alone (`CalendarProvider.finishSplit`), by
    /// `endSeries`: the series' half `seriesSplitResources` builds (`cappedSeriesResource`), worked
    /// out from the series as it is now and PUT under its ETag, and nothing when the series already
    /// ends before the split. `record.splitAt` is the checked slot `splitSeries` split at, read in
    /// `zone`. The overrides the capped series keeps that are shown from the occurrence named on get
    /// the edit where they are, read from the new part as it is now (`splitOccurrenceEdit`). CalDAV has
    /// no `sendUpdates`, and a split writes the guest change with the new part, so `guests` is unused.
    func finishSplit(calendarId: String, record: SplitRecord, zone: TimeZone, guests: AttendeeChange?) async throws {
        try await endSeries(calendarId: calendarId, seriesId: record.seriesId, before: record.splitAt, zone: zone, finishing: record)
    }

    /// The edit a split's finish gives the overrides the capped series keeps that are shown from
    /// the occurrence named on (`finishSplit`), read from the new part `record` names as it is now,
    /// from the split's slot instant `slotInstant`; a floating new part is read in `zone`.
    private func splitOccurrenceEdit(calendarId: String, record: SplitRecord, zone: TimeZone, slotInstant: Date) async throws -> OccurrenceEdit {
        let (partData, _) = try await client.get(url: try resolveEventURL(record.newPartId, calendarId: calendarId))
        guard let partICS = String(data: partData, encoding: .utf8), !partICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(record.newPartId)")
        }
        let shownFrom = try record.namedStart.flatMap(SplitCarry.time).map { start -> Date in
            guard let instant = Self.instants(start: start, place: start, zone: zone)?.start else {
                throw CalendarProviderError.notSupported("Can't finish this change to the repeating event: where it starts can't be read. Check the event's later occurrences in your calendar app.")
            }
            return instant
        } ?? slotInstant
        return try Self.occurrenceEdit(
            fields: record.fields, from: partICS, slotInstant: slotInstant, shownFrom: shownFrom,
            zones: CalendarTimeZoneContext(calendarText: partICS).readingFloating(in: zone))
    }

    /// End the series `seriesId` just before `slot` (`CalendarProvider.endSeries`), its place in
    /// the series read in `zone`: the series' half `seriesSplitResources` builds
    /// (`cappedSeriesResource`: its changed occurrences and excluded or added dates before `slot`
    /// kept, those at or after it dropped), worked out from the series as it is now and PUT under
    /// its ETag, and nothing when the series already ends before `slot`. The PUT is irreversible
    /// (memory 102). CalDAV has no `sendUpdates`, so it is unused.
    func endSeries(calendarId: String, seriesId: String, before slot: String, zone: TimeZone, sendUpdates: String) async throws {
        try await endSeries(calendarId: calendarId, seriesId: seriesId, before: slot, zone: zone, finishing: nil)
    }

    /// `endSeries` for a delete of an occurrence and every later one (`finishing` nil) and for the
    /// finish of the split `finishing` names (`splitOccurrenceEdit` gives the overrides shown from
    /// the occurrence named on their edit). A floating series is read in `zone`, the operation's.
    private func endSeries(
        calendarId: String, seriesId: String, before slot: String, zone: TimeZone,
        finishing record: SplitRecord?
    ) async throws {
        let eventURL = try resolveEventURL(seriesId, calendarId: calendarId)
        let (data, getResponse) = try await client.get(url: eventURL)
        guard let storedICS = String(data: data, encoding: .utf8), !storedICS.isEmpty else {
            throw CalDAVError.parseError("Empty response for event \(seriesId)")
        }
        let etag = getResponse.value(forHTTPHeaderField: "ETag")
        guard let originalRRule = Self.extractRRule(from: storedICS) else {
            throw CalendarProviderError.notSupported("Can't finish this change to the repeating event: it no longer repeats. Check the event in your calendar app.")
        }
        guard let untilValue = GoogleCalendarProvider.googleUntilString(
            beforeNaiveISO: slot, allDay: Self.icsIsAllDay(storedICS), zone: zone) else {
            throw CalendarProviderError.notSupported("Invalid recurrence_id '\(slot)' — expected naive ISO8601 (e.g. '2026-05-20T17:00:00').")
        }
        // Floating times are read in the operation's zone, as a split's first attempt read them
        // (`splitPoint`), so its retry sorts the occurrences around the named one as it did, and a
        // delete cuts where its card showed.
        let zones = CalendarTimeZoneContext(calendarText: storedICS).readingFloating(in: zone)
        guard let masterFrameSlot = try Self.recurrenceIdInMasterFrame(
            slot, declaredZone: zone, kind: Self.masterDTStartKind(from: storedICS), zones: zones
        ) else {
            throw CalendarProviderError.notSupported(
                "Could not express recurrence_id '\(slot)' (\(zone.identifier)) in this event's timezone — refusing to finish a split at an occurrence we cannot name.")
        }
        if try RecurrenceTail.endsBeforeSplit(
            originalRRule, seriesStart: Self.masterDTStartDay(from: storedICS),
            split: RecurrenceTail.Day(iso: masterFrameSlot), capUntil: untilValue) {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[CalDAV] endSeries: series \(seriesId) already ends before \(slot) — nothing to write")
            }
            return
        }
        let cappedRRule = GoogleCalendarProvider.replaceOrAppendUntil(in: originalRRule, untilValue: untilValue)
        let slotInstant = try Self.splitSlot(storedICS: storedICS, slotNaiveISO: masterFrameSlot, zones: zones).instant
        var occurrenceEdit: OccurrenceEdit?
        if let record {
            occurrenceEdit = try await splitOccurrenceEdit(calendarId: calendarId, record: record, zone: zone, slotInstant: slotInstant)
        }
        let cappedSeries = try Self.cappedSeriesResource(
            storedICS: storedICS, slotInstant: slotInstant, cappedRRule: cappedRRule, zones: zones, edit: occurrenceEdit)
        etagCache.removeValue(forKey: seriesId)
        try await putEvent(
            url: eventURL, body: cappedSeries,
            precondition: etag.map(CalDAVPutPrecondition.ifMatch) ?? .unconditional)
    }

    /// Every CalDAV event write: the final body gets its organizer (`withOrganizer`), then it is PUT.
    /// The only caller of `client.put` (`CalDAVOrganizerStepTests.onePutCallSite`).
    private func putEvent(url: URL, body: String, precondition: CalDAVPutPrecondition) async throws {
        let body = try await withOrganizer(body)
        _ = try await client.put(url: url, body: body, precondition: precondition)
    }

    /// `ics` with every VEVENT that has guests and no organizer given one (`organized`). The user's
    /// own address is looked up only when the resource needs it (`needsOwnAddress`).
    private func withOrganizer(_ ics: String) async throws -> String {
        let own = Self.needsOwnAddress(ics) ? try await ownOrganizerHref() : nil
        return Self.organized(ics, own: own)
    }

    /// The address the server advertises for the user (`organizerHref` over `advertisedAddresses`),
    /// looked up when a write needs it. Only an address found is kept (`advertisedOrganizer`). None
    /// advertised is not kept, nor is an error (rethrown): an answer that only reads as none (a
    /// transient refusal, an error page served as a success) then costs one write, and the next
    /// write that needs the address asks again.
    private func ownOrganizerHref() async throws -> String? {
        if let cached = advertisedOrganizer { return cached }
        let advertised = try await Self.advertisedAddresses(client: client, serverURL: serverBaseURL)
        let href = Self.organizerHref(advertised: advertised, signIn: client.username)
        if let href { advertisedOrganizer = href }
        return href
    }

    /// POSITIVE evidence that the resource now occupying `url` is the successor
    /// series THIS split derived — i.e. the server serves it and its master
    /// VEVENT carries `uid`, the deterministic id built from
    /// (master id, recurrence id).
    ///
    /// Every other outcome answers `false`: a throw, a 404, a body that will not
    /// decode, a body with no master UID, or a UID that is somebody else's. The
    /// caller treats `false` as "not ours" and stops with nothing written, so a
    /// probe outage can never manufacture a success. Deliberately `async` but not `throws` for that
    /// reason: there is no error path a caller could widen.
    ///
    /// The URL match alone is NOT sufficient. `newEventURL` is a path we chose,
    /// so an unrelated resource could sit there (a user-created `.ics`, a
    /// server that reuses hrefs). The UID inside the body is the only thing that
    /// says the *content* is ours, and content ownership is what "the split
    /// already happened" actually claims.
    private static func successorIsOurs(client: CalDAVClient, url: URL, uid: String) async -> Bool {
        do {
            let (data, _) = try await client.get(url: url)
            guard let ics = String(data: data, encoding: .utf8), !ics.isEmpty else { return false }
            return Self.extractUID(from: ics) == uid
        } catch {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[CalDAV] splitSeries: successor probe failed for \(url.path), not treated as ours. error=\(error)")
            }
            return false
        }
    }

    // MARK: - ICS Helpers (recurring edits)

    /// Pull the UID line from the MASTER VEVENT. Scoped via `masterTopLevelLines`
    /// so a VTIMEZONE, an override block or an alarm's own UID (RFC 9074) can't shadow it.
    static func extractUID(from ics: String) -> String? {
        for line in Self.masterTopLevelLines(ics) {
            if line.hasPrefix("UID:") {
                return String(line.dropFirst("UID:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Pull the RRULE line (full text, incl. the `RRULE:` prefix) from the
    /// MASTER VEVENT. Scoped so a VTIMEZONE's DST RRULE can't be returned.
    static func extractRRule(from ics: String) -> String? {
        for line in Self.masterTopLevelLines(ics) {
            if line.hasPrefix("RRULE:") { return line }
        }
        return nil
    }

    /// A split's two rules, from the stored series `masterICS` and the occurrence's checked `slot`
    /// (`CalDAVOccurrences.scopedEditSlot`): the slot in the series' own frame, the series' rule
    /// capped just before it, and the new part's rule, ending where the series did
    /// (`RecurrenceTail.newSeriesRule`), its days counted in the series' own frame. The one
    /// computation `splitSeries` writes and the card shows (`dayMovedRules`).
    static func splitRules(
        masterICS: String, slot: String, recurrenceId: String, recurrenceIdZone: TimeZone, zones: CalendarTimeZoneContext
    ) throws -> (masterFrameRecurrenceId: String, newRule: String, cappedRule: String) {
        // The original RRULE, to build the capped variant and the new-series RRULE (the original
        // end carried over).
        guard let originalRRule = Self.extractRRule(from: masterICS) else {
            throw CalendarProviderError.notSupported("Master event has no RRULE; can't split.")
        }
        // RFC 5545 §3.3.10: the UNTIL value type must match DTSTART's. If the
        // master's DTSTART is a bare DATE (all-day), UNTIL must be a bare DATE.
        let masterIsAllDay = Self.icsIsAllDay(masterICS)
        // The cap is an ABSOLUTE boundary (RFC 5545 UNTIL is UTC for a timed
        // DTSTART), so it is computed from the declared frame directly — no
        // conversion, the instant is the instant.
        guard let untilValue = GoogleCalendarProvider.googleUntilString(beforeNaiveISO: slot, allDay: masterIsAllDay, zone: recurrenceIdZone) else {
            throw CalendarProviderError.notSupported("Invalid recurrence_id '\(recurrenceId)' — expected naive ISO8601 (e.g. '2026-05-20T17:00:00').")
        }
        // The new series' DTSTART, by contrast, is a WALL CLOCK the successor
        // resource carries in the master's frame, so it must be handed a
        // master-frame value AND the frame that value is now in. Capping in one
        // frame while starting the successor in another is how a split
        // duplicates or drops the boundary occurrence.
        //
        // `seriesSplitResources` writes this master-frame value straight into the
        // new part's DTSTART, in the master's own value type and TZID, so it is
        // never read back in another frame. (The successor used to be rebuilt
        // from fields, and a `.utc` master's value was re-read in the device
        // zone, which moved the successor's start by the device's UTC offset
        // while `untilValue` above stayed on the correct instant.)
        let masterKindForSplit = Self.masterDTStartKind(from: masterICS)
        guard let masterFrameRecurrenceId = try Self.recurrenceIdInMasterFrame(
            slot, declaredZone: recurrenceIdZone, kind: masterKindForSplit, zones: zones
        ) else {
            throw CalendarProviderError.notSupported(
                "Could not express recurrence_id '\(recurrenceId)' (\(recurrenceIdZone.identifier)) in this event's timezone — refusing to split a series at an occurrence we cannot name."
            )
        }
        // The new series ends where the original one did: the same UNTIL, or
        // what is left of its COUNT. Worked out before the split's cap PUT,
        // so a split the series cannot take (it already ends before the
        // split, or its COUNT cannot be counted) is refused with nothing written.
        // A patch that brings its own recurrence is still written as given
        // (`seriesSplitResources` applies it over this one), but the check runs all the same:
        // it is also what stops the cap from moving the end of a series that
        // already ended before the split.
        let newSeriesRRule = try RecurrenceTail.newSeriesRule(
            from: originalRRule,
            seriesStart: Self.masterDTStartDay(from: masterICS),
            split: RecurrenceTail.Day(iso: masterFrameRecurrenceId),
            capUntil: untilValue)
        let cappedRRule = GoogleCalendarProvider.replaceOrAppendUntil(in: originalRRule, untilValue: untilValue)
        return (masterFrameRecurrenceId, newSeriesRRule, cappedRRule)
    }

    /// The MASTER VEVENT's DTSTART day as written, which is the day in the
    /// frame its RRULE expands in (its TZID, UTC for a `Z` value, or floating).
    /// Scoped like `icsIsAllDay` so a VTIMEZONE's DTSTART can't stand in for it.
    static func masterDTStartDay(from ics: String) -> RecurrenceTail.Day? {
        for line in Self.masterTopLevelLines(ics) {
            guard line.uppercased().hasPrefix("DTSTART"), let colonIdx = line.firstIndex(of: ":") else { continue }
            let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            return RecurrenceTail.Day(ical: value)
        }
        return nil
    }

    /// True when the MASTER VEVENT's DTSTART is a bare DATE (all-day event).
    /// RFC 5545: `DTSTART;VALUE=DATE:20260520` or a bare 8-digit value with no
    /// `T`. Scoped to the master VEVENT so a VTIMEZONE's `DTSTART:…T020000`
    /// can't mislead the check.
    static func icsIsAllDay(_ ics: String) -> Bool {
        for line in Self.masterTopLevelLines(ics) {
            guard line.hasPrefix("DTSTART") else { continue }
            guard let colonIdx = line.firstIndex(of: ":") else { return false }
            if ICSValueType.statesDate(line[..<colonIdx]) { return true }
            // Bare form: "DTSTART:20260520" (8 digits, no T after the colon).
            let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            return value.count == 8 && !value.contains("T")
        }
        return false
    }

    /// How the master VEVENT's DTSTART expresses its value. Drives the form an
    /// occurrence override (RECURRENCE-ID + DTSTART) and a split's new series
    /// must use so they match the master — RFC 5545 §3.8.4.4 requires
    /// RECURRENCE-ID to share the master DTSTART's value type.
    enum MasterDTStartKind: Equatable {
        case allDay              // DTSTART;VALUE=DATE:20260520
        case utc                 // DTSTART:20260520T170000Z
        case floating            // DTSTART:20260520T170000
        case zoned(String)       // DTSTART;TZID=America/Vancouver:20260520T170000
    }

    /// Classify the master VEVENT's DTSTART. Scoped via `masterTopLevelLines` so
    /// a leading VTIMEZONE's own DTSTART can't be mistaken for the event's.
    static func masterDTStartKind(from ics: String) -> MasterDTStartKind {
        for line in Self.masterTopLevelLines(ics) where line.uppercased().hasPrefix("DTSTART") {
            return valueKind(ofLine: line)
        }
        return .floating
    }

    /// The frame a resource's RECURRENCE-IDs are written in: its series VEVENT's DTSTART
    /// (`masterDTStartKind`). A resource that holds only changed occurrences (an invitation to
    /// single occurrences, RFC 4791 §4.1) has no series VEVENT, and gives the frame through its
    /// overrides' own RECURRENCE-ID: RFC 5545 §3.8.4.4 writes every RECURRENCE-ID of one event in
    /// its series' DTSTART value type and zone, so the first one names it for all. A resource that
    /// breaks that rule fails closed: the converted value names none of its overrides, and with no
    /// series to copy a new one from, `occurrenceOverrideResource` writes nothing.
    static func recurrenceIdKind(from ics: String) -> MasterDTStartKind {
        guard Self.masterTopLevelLines(ics).isEmpty,
              let recurrenceId = Self.icsLines(ics).first(where: { $0.uppercased().hasPrefix("RECURRENCE-ID") }) else {
            return masterDTStartKind(from: ics)
        }
        return valueKind(ofLine: recurrenceId)
    }

    /// How a date-time property line (`DTSTART`, `RECURRENCE-ID`) expresses its value.
    static func valueKind(ofLine line: String) -> MasterDTStartKind {
        guard let colonIdx = line.firstIndex(of: ":") else { return .floating }
        let params = line[..<colonIdx].split(separator: ";").dropFirst()  // skip the property name
        let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        // All-day: a VALUE=DATE param, or a bare 8-digit value with no time.
        if ICSValueType.statesDate(line[..<colonIdx])
            || (value.count == 8 && !value.contains("T")) {
            return .allDay
        }
        // Zoned: a TZID= parameter.
        for p in params where p.uppercased().hasPrefix("TZID=") {
            let tzid = String(p.dropFirst("TZID=".count))
            if !tzid.isEmpty { return .zoned(tzid) }
        }
        // UTC when the value carries a trailing Z; otherwise floating.
        return value.uppercased().hasSuffix("Z") ? .utc : .floating
    }

    /// Split an ICS resource into LOGICAL lines, performing RFC 5545 line
    /// unfolding first. Continuation lines (starting with a space or tab) are
    /// stitched onto the prior line, then the result is split on LF.
    /// Without unfolding, a long DESCRIPTION/LOCATION would be silently
    /// truncated when extracted (because the bytes past column 75 are on the
    /// next physical line). Tolerates CRLF and bare LF.
    static func icsLines(_ ics: String) -> [String] {
        ics
            .replacingOccurrences(of: "\r\n ", with: "")
            .replacingOccurrences(of: "\r\n\t", with: "")
            .replacingOccurrences(of: "\n ", with: "")
            .replacingOccurrences(of: "\n\t", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
    }

    /// Split ICS into PHYSICAL lines, normalizing CRLF and bare-LF endings but
    /// WITHOUT RFC 5545 unfolding. `replaceRRule`/`spliceOrReplaceOverride`
    /// rewrite the resource and must preserve its folded structure for a clean
    /// round-trip — they only need the line endings normalized so a server that
    /// emits bare `\n` (valid per RFC 5545 §3.1) isn't treated as one giant line.
    static func physicalICSLines(_ ics: String) -> [String] {
        ics.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    /// Replace the MASTER VEVENT's RRULE line with `newRRule`, keeping the rest
    /// of the resource untouched.
    ///
    /// CRITICAL: scoped to the master VEVENT (the first `BEGIN:VEVENT…END:VEVENT`
    /// with no `RECURRENCE-ID`). A naive "replace the first `RRULE:` in the
    /// resource" scan would clobber a leading `VTIMEZONE` block's DST rule —
    /// `STANDARD`/`DAYLIGHT` subcomponents carry their OWN `RRULE` — corrupting
    /// the calendar's timezone definition and leaving the event's recurrence
    /// untouched. CalDAV resources almost always lead with a VTIMEZONE, so the
    /// old whole-resource scan was reliably wrong on real servers.
    static func replaceRRule(in ics: String, newRRule: String) -> String {
        // Sanitized for the same reason as `replaceOrAppendInMasterVEvent`: this inserts a
        // caller-supplied property line into a resource we PUT, and CRLF is the property separator.
        let newRRule = GCalEventInput.sanitizeICSLine(newRRule)
        let lines = Self.physicalICSLines(ics)
        var output: [String] = []
        var replaced = false
        var i = 0
        while i < lines.count {
            guard Self.isMarker(lines[i], "BEGIN:VEVENT"), !replaced else {
                output.append(lines[i]); i += 1; continue
            }
            // Buffer the whole VEVENT block — we can't tell master from
            // override until we've seen (or not seen) a RECURRENCE-ID line.
            var block: [String] = [lines[i]]
            var hasRecurrenceId = false
            i += 1
            while i < lines.count && !Self.isMarker(lines[i], "END:VEVENT") {
                if lines[i].hasPrefix("RECURRENCE-ID") { hasRecurrenceId = true }
                block.append(lines[i])
                i += 1
            }
            if i < lines.count { block.append(lines[i]); i += 1 }  // END:VEVENT
            // Master VEVENT (no RECURRENCE-ID) → replace its RRULE line.
            if !hasRecurrenceId {
                var rewritten: [String] = []
                var j = 0
                while j < block.count {
                    let line = block[j]
                    if !replaced && line.hasPrefix("RRULE:") {
                        rewritten.append(newRRule)
                        replaced = true
                        j += 1
                        // Drop any folded continuation lines belonging to the
                        // old RRULE (RFC 5545 §3.1: a long logical line is split
                        // across physical lines, continuations begin with a
                        // space or tab). Leaving them would orphan the old
                        // RRULE's tail onto `newRRule` when a parser unfolds.
                        while j < block.count,
                              let first = block[j].first, first == " " || first == "\t" {
                            j += 1
                        }
                        continue
                    }
                    rewritten.append(line)
                    j += 1
                }
                block = rewritten
            }
            output.append(contentsOf: block)
        }
        return output.joined(separator: "\r\n")
    }

    // MARK: - PATCH merge

    /// Apply a partial patch to an existing CalDAV resource. CalDAV PUT is a
    /// full-resource replace — sending a freshly-built ICS containing only the
    /// patched fields produces a VEVENT with no DTSTART/SUMMARY/etc., which
    /// strict servers (iCloud) reject with 403 and lax ones silently corrupt.
    /// This merge surgically writes the patched fields into the MASTER VEVENT
    /// of the existing ICS, leaving VTIMEZONE, ORGANIZER, RECURRENCE-ID
    /// overrides, and every other field untouched — except that a patch which
    /// moves the series' start also moves every value tied to it (EXDATE,
    /// RDATE, an UNTIL the patch did not write, each override's
    /// RECURRENCE-ID, and the DTEND when the patch gives no end; see
    /// `shiftSeriesAnchoredValues`). Throws, before any
    /// write, when one of those values cannot be moved correctly. The
    /// patch's guest change is the exception to "master only": it reaches
    /// every VEVENT of the resource, each from its own attendees, a changed
    /// occurrence as the series' difference (`applyAttendeeChange`, #620).
    ///
    /// Also applied to the copies a split and a one-occurrence edit make
    /// (`seriesSplitResources`, `occurrenceOverrideResource`), so the patch
    /// lands on them exactly as it lands on the series: a split's new part
    /// whose start the edit moves takes its excluded and added dates, its
    /// UNTIL and its changed occurrences' RECURRENCE-IDs along (a start of
    /// their own stays where the user put it). An override is merged without its
    /// RECURRENCE-ID and holds no dates or rule, so it has nothing to move.
    ///
    /// `zones` is the zone context of the stored resource the write started from. Throws the
    /// zone refusal when a start or end has to be worked out in a zone TabMail does not
    /// recognize.
    ///
    /// A patch whose start or end is of the other kind than the stored event's
    /// (a time for an all-day event, a date for a timed one) is the user turning
    /// the event into the other kind. It is either written in full or refused,
    /// never dropped: see `kindToWrite`.
    static func mergePatchIntoICS(
        _ ics: String, patch: GCalEventInput, zones: CalendarTimeZoneContext
    ) throws -> String {
        var result = ics

        if let summary = patch.summary, !summary.isEmpty {
            result = replaceOrAppendInMasterVEvent(
                in: result, propertyKey: "SUMMARY",
                newLine: "SUMMARY:\(escapeICSText(summary))"
            )
        }
        if let location = patch.location {
            if location.isEmpty {
                result = removeFromMasterVEvent(in: result, propertyKey: "LOCATION")
            } else {
                result = replaceOrAppendInMasterVEvent(
                    in: result, propertyKey: "LOCATION",
                    newLine: "LOCATION:\(escapeICSText(location))"
                )
            }
        }
        if let description = patch.description {
            if description.isEmpty {
                result = removeFromMasterVEvent(in: result, propertyKey: "DESCRIPTION")
            } else {
                result = replaceOrAppendInMasterVEvent(
                    in: result, propertyKey: "DESCRIPTION",
                    newLine: "DESCRIPTION:\(escapeICSText(description))"
                )
            }
        }
        if let transparency = patch.transparency {
            result = replaceOrAppendInMasterVEvent(
                in: result, propertyKey: "TRANSP",
                newLine: "TRANSP:\(transparency.uppercased())"
            )
        }
        // A move to another day with no rule given turns the days the stored rule names
        // (`RecurrenceDayShift`): the series' own on an edit of every occurrence, the new part's on a
        // split (its end already carried over by `RecurrenceTail.newSeriesRule`).
        let patchedRRule = try patch.recurrence?.first(where: { $0.uppercased().hasPrefix("RRULE:") })
            ?? patch.ruleDayMove.flatMap { move in try extractRRule(from: result).map { try RecurrenceDayShift.shifted($0, by: move) } }
        if let rrule = patchedRRule {
            // A move to another day that changes the rule resets every exception, as Google
            // Calendar does (measured): its changed occurrences (override VEVENTs) and deleted ones
            // (EXDATE) go, so a deleted occurrence comes back on its new day and a changed one's
            // edit is dropped.
            if patch.recurrence == nil, patch.ruleDayMove != nil,
               extractRRule(from: result).map(GoogleCalendarProvider.canonicalRRULE) != GoogleCalendarProvider.canonicalRRULE(rrule) {
                result = rewriteVEvents(in: result) { block, isSeries in
                    isSeries ? rewriteTopLevel(block) { _, name in name == "EXDATE" ? [] : nil } : nil
                }
            }
            // `replaceRRule` handles the existing-RRULE case AND the
            // master-has-no-RRULE case via its replaceOrAppendInMaster fallback.
            if extractRRule(from: result) != nil {
                result = replaceRRule(in: result, newRRule: rrule)
            } else {
                result = replaceOrAppendInMasterVEvent(
                    in: result, propertyKey: "RRULE", newLine: rrule
                )
            }
        }
        // DTSTART / DTEND — re-emit in the master's existing value type
        // (all-day / zoned / utc / floating) so RFC 5545 §3.8.4.4 is preserved,
        // unless the patch turns the event into the other kind.
        let storedKind = masterDTStartKind(from: result)
        let kind = try kindToWrite(stored: storedKind, patch: patch)
        // An event made timed is written in one zone, the start's: its end is the same
        // instant read in that zone, so the resource needs one VTIMEZONE.
        var times = patch
        if kind != storedKind, kind != .allDay { times.endTimeZone = times.startTimeZone }
        let patchedEnd = try formatDTLine(name: "DTEND", patch: times, isStart: false, kind: kind, zones: zones)
        if kind != storedKind {
            // The event changes kind: both lines are written in the new kind (the
            // end below), and a DURATION, which is in the old one, goes. One line
            // of each kind is not a valid event, so a start or end missing, or not
            // readable in the new kind, refuses the edit.
            guard let dtstart = try formatDTLine(name: "DTSTART", patch: times, isStart: true, kind: kind, zones: zones),
                  patchedEnd != nil else {
                throw CalendarProviderError.notSupported(Self.kindChangeNeedsBothMessage)
            }
            if case .zoned(let tzid) = kind {
                result = try addingVTimeZone(named: tzid, to: result)
            }
            // A series changes kind as a whole, as Google Calendar's "All events" and the
            // Thunderbird add-on change it: every occurrence changed or deleted on its own is
            // reset (the edit's card says so), and what stays tied to the start's value type
            // (RFC 5545 §3.3.10 UNTIL, §3.8.5.2 RDATE) is written in the new one.
            // iOS converts UNTIL and RDATE, and Thunderbird refuses them today (see
            // tabmail-thunderbird #442); only the reset matches the add-on.
            if kindChangeResetsChangedOccurrences(
                storedIsAllDay: storedKind == .allDay, holdsSeries: holdsSeries(result), edit: patch) {
                result = rewriteVEvents(in: result) { block, isSeries in
                    isSeries ? rewriteTopLevel(block) { _, name in name == "EXDATE" ? [] : nil } : nil
                }
                result = try convertingSeriesValues(
                    in: result, from: storedKind, to: kind, newStart: dtstart, zones: zones)
            }
            result = removeFromMasterVEvent(in: result, propertyKey: "DURATION")
            result = replaceOrAppendInMasterVEvent(in: result, propertyKey: "DTSTART", newLine: dtstart)
        } else if let dtstart = try formatDTLine(name: "DTSTART", patch: patch, isStart: true, kind: kind, zones: zones) {
            let oldStart = try masterStartWallTime(in: result)
            result = replaceOrAppendInMasterVEvent(in: result, propertyKey: "DTSTART", newLine: dtstart)
            // Moving the start moves everything RFC 5545 ties to it. An RRULE
            // the patch wrote was written for the new start, so its UNTIL stays.
            // A start moved with no end moves the existing DTEND by the same
            // shift, so the event keeps its length, as Google and Outlook do;
            // an end the patch gives is written below instead.
            if let oldStart, let newStart = try masterStartWallTime(in: result), newStart != oldStart {
                result = try shiftSeriesAnchoredValues(
                    in: result, by: SeriesStartShift(old: oldStart, new: newStart, zones: zones),
                    moveUntil: patchedRRule == nil, moveEnd: patchedEnd == nil)
            }
        }
        if let dtend = patchedEnd {
            result = replaceOrAppendInMasterVEvent(in: result, propertyKey: "DTEND", newLine: dtend)
        }
        if let change = patch.attendeeChange {
            result = applyAttendeeChange(change, in: result)
        }
        return result
    }

    static let kindChangeNeedsBothMessage =
        "To change this event between all-day and timed, give both its new start and its new end, each as a date or a date and time. Nothing was changed."
    static let kindChangeNeedsZoneMessage =
        "To make this event timed, its new times need a time zone, and none was given. Nothing was changed."

    /// The value type the merge writes `DTSTART` / `DTEND` in. It is the stored
    /// event's, unless the patch gives a start or end of the other kind: a time
    /// for an all-day event (the user is making it timed) or a date for a timed
    /// one (making it all-day). `formatDTLine` cannot express such a value in
    /// the stored kind, so writing in it would leave the event as it was while
    /// the edit reported success. The merge then writes both the start and the
    /// end in the new kind, and refuses when the patch does not give both: one
    /// line of each kind is not a valid event.
    ///
    /// An event made timed is written in the zone of the edit's times, as its
    /// create would be and as the Thunderbird add-on writes it (the zone the
    /// edit names, else the user's own, which the edit tool snapshots at its
    /// start and the queue keeps, `stampingZone`): a series keeps its time of
    /// day across that zone's clock changes. UTC itself is written as UTC.
    static func kindToWrite(stored: MasterDTStartKind, patch: GCalEventInput) throws -> MasterDTStartKind {
        guard CalendarToolHelpers.editChangesKind(patch, storedIsAllDay: stored == .allDay) else { return stored }
        if stored != .allDay { return .allDay }
        guard let name = patch.startTimeZone ?? patch.endTimeZone, !name.isEmpty,
              let zone = CalendarTimeZoneResolver.zone(named: name, in: .none) else {
            throw CalendarProviderError.notSupported(kindChangeNeedsZoneMessage)
        }
        return zone.secondsFromGMT() == 0 && zone.nextDaylightSavingTimeTransition == nil
            && ["UTC", "GMT", "Etc/UTC", "Etc/GMT"].contains(zone.identifier) ? .utc : .zoned(zone.identifier)
    }

    /// THE decision whether a change between all-day and timed resets the occurrences changed or
    /// deleted on their own: it does when the edit changes the kind and the resource holds a series
    /// (`holdsSeries`). The write (`mergePatchIntoICS`) and the edit's card
    /// (`editResetsChangedOccurrences`) both take it here, so the two cannot differ.
    nonisolated static func kindChangeResetsChangedOccurrences(
        storedIsAllDay: Bool, holdsSeries: Bool, edit: GCalEventInput
    ) -> Bool {
        holdsSeries && CalendarToolHelpers.editChangesKind(edit, storedIsAllDay: storedIsAllDay)
    }

    /// Whether the resource holds a series: its VEVENT has a rule, added or deleted dates, or
    /// the resource holds an occurrence changed on its own (a VEVENT with a RECURRENCE-ID).
    static func holdsSeries(_ ics: String) -> Bool {
        masterTopLevelLines(ics).contains { ["RRULE", "RDATE", "EXDATE"].contains(icsProperty($0)?.name ?? "") }
            || veventBlocks(icsUnits(ics)).contains(where: isOverride)
    }

    /// `ics` with its series' UNTIL and added dates (RDATE) in the value type of `new`, the kind
    /// the series is changing to from `old` (RFC 5545 §3.3.10: UNTIL takes DTSTART's value type;
    /// §3.8.5.2: an RDATE names an occurrence's start). The series keeps its last day and each
    /// added date:
    /// - made all-day, an UNTIL time becomes the date it falls on in the series' own zone (the
    ///   zone its occurrences are listed in), and an added time becomes the date it starts on
    ///   there; an added period becomes the date it starts on, and takes the series' length, as
    ///   every reset occurrence does;
    /// - made timed, an UNTIL date becomes the end of that day in the series' new zone, in UTC
    ///   (`CalendarToolHelpers.validatedRRuleUntil`, the edit's own UNTIL), and an added date
    ///   starts at the new start's time of day in that zone (`newStart`, its DTSTART line).
    /// A value already of the new type (an UNTIL the edit wrote with its rule) is kept. A value
    /// that can't be read throws, before anything is written.
    static func convertingSeriesValues(
        in ics: String, from old: MasterDTStartKind, to new: MasterDTStartKind, newStart: String,
        zones: CalendarTimeZoneContext
    ) throws -> String {
        let unreadable = CalendarProviderError.notSupported(
            "The repeating event's end date or added dates can't be read, so it can't be changed between all-day and timed. Nothing was changed.")
        // The zone the series' occurrences are listed in before the change: a floating series'
        // wall times are their own dates.
        let oldZone: TimeZone?
        switch old {
        case .zoned(let tzid):
            guard let zone = CalendarTimeZoneResolver.zone(named: tzid, in: zones) else { throw unreadable }
            oldZone = zone
        case .utc: oldZone = .gmt
        case .floating, .allDay: oldZone = nil
        }
        // The date a timed value falls on in the series' own zone, as `YYYYMMDD`.
        func day(of value: String, params: String) throws -> String {
            let upper = value.uppercased()
            if upper.count == 8 {
                guard let date = storedDate(upper) else { throw unreadable }
                return date
            }
            guard upper.count >= 15, upper.dropFirst(8).first == "T" else { throw unreadable }
            let digits = String(upper.prefix(8))
            let tzid = ICSParser.extractTZID(params)
            let valueZone: TimeZone?
            if upper.hasSuffix("Z") {
                valueZone = .gmt
            } else if let tzid {
                guard let zone = CalendarTimeZoneResolver.zone(named: tzid, in: zones) else { throw unreadable }
                valueZone = zone
            } else {
                valueZone = nil
            }
            guard let valueZone, let target = oldZone, valueZone.identifier != target.identifier else { return digits }
            let inFmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss", timeZone: valueZone)
            guard let instant = inFmt.date(from: String(upper.prefix(15))) else { throw unreadable }
            return FixedDateFormat.formatter("yyyyMMdd", timeZone: target).string(from: instant)
        }

        switch new {
        case .allDay:
            return try rewriteVEvents(in: ics) { block, isSeries in
                guard isSeries else { return block }
                return try rewriteTopLevel(block) { unit, name in
                    guard let property = icsProperty(unit.text) else { return nil }
                    switch name {
                    case "RRULE":
                        guard let until = untilValue(of: property.value), until.count != 8 else { return nil }
                        let date = try day(of: until, params: "")
                        return ["RRULE:\(GoogleCalendarProvider.replaceOrAppendUntil(in: property.value, untilValue: date))"]
                    case "RDATE":
                        let dates = try property.value.split(separator: ",").map { value in
                            try day(of: String(value.split(separator: "/").first ?? value), params: property.params)
                        }
                        return ["RDATE;VALUE=DATE:\(dates.joined(separator: ","))"]
                    default:
                        return nil
                    }
                }
            }
        case .zoned, .utc:
            guard let start = icsProperty(newStart), start.value.count >= 15,
                  let zone = CalendarTimeZoneResolver.zone(named: ICSParser.extractTZID(start.params) ?? "UTC", in: .none) else {
                throw unreadable
            }
            let timeOfDay = String(start.value.uppercased().dropFirst(8).prefix(7))
            let suffix = start.value.uppercased().hasSuffix("Z") ? "Z" : ""
            let params = start.params.split(separator: ";").filter { $0.uppercased().hasPrefix("TZID=") }
                .map { ";\($0)" }.joined()
            return try rewriteVEvents(in: ics) { block, isSeries in
                guard isSeries else { return block }
                return try rewriteTopLevel(block) { unit, name in
                    guard let property = icsProperty(unit.text) else { return nil }
                    switch name {
                    case "RRULE":
                        guard let until = untilValue(of: property.value), until.count == 8 else { return nil }
                        guard let timed = CalendarToolHelpers.validatedRRuleUntil(until, allDay: false, zone: zone) else { throw unreadable }
                        return ["RRULE:\(GoogleCalendarProvider.replaceOrAppendUntil(in: property.value, untilValue: timed))"]
                    case "RDATE":
                        let starts = try property.value.split(separator: ",").map { value in
                            guard let date = storedDate(String(value)) else { throw unreadable }
                            return "\(date)\(timeOfDay)\(suffix)"
                        }
                        return ["RDATE\(params):\(starts.joined(separator: ","))"]
                    default:
                        return nil
                    }
                }
            }
        case .floating:
            return ics
        }
    }

    /// A stored RFC 5545 DATE value (§3.3.4) as written, or nil when it is not one: exactly eight
    /// ASCII digits naming a real day, `yyyyMMdd` in the Gregorian calendar. The one reader of an
    /// added date (RDATE) a series changed between all-day and timed keeps, in either direction.
    static func storedDate(_ value: String) -> String? {
        guard value.count == 8, value.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let format = FixedDateFormat.formatter("yyyyMMdd", timeZone: .gmt)
        guard let day = format.date(from: value), format.string(from: day) == value else { return nil }
        return value
    }

    /// The UNTIL value of an RRULE value, or nil when it has none.
    private static func untilValue(of rule: String) -> String? {
        rule.split(separator: ";").first { $0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("UNTIL=") }
            .map { String($0.trimmingCharacters(in: .whitespaces).dropFirst("UNTIL=".count)) }
    }

    /// `ics` with a VTIMEZONE for `tzid` ahead of its first VEVENT, unless one of its
    /// VTIMEZONEs already defines that TZID. RFC 5545 §3.2.19: a TZID parameter names a
    /// VTIMEZONE of the same calendar.
    static func addingVTimeZone(named tzid: String, to ics: String) throws -> String {
        var inZone = false
        for line in icsLines(ics) {
            let upper = line.uppercased().trimmingCharacters(in: .whitespaces)
            if upper == "BEGIN:VTIMEZONE" { inZone = true } else if upper == "END:VTIMEZONE" { inZone = false }
            if inZone, let property = icsProperty(line), property.name == "TZID",
               property.value.trimmingCharacters(in: .whitespaces) == tzid {
                return ics
            }
        }
        guard let zone = CalendarTimeZoneResolver.zone(named: tzid, in: .none),
              let block = VTimeZoneBuilder.vtimezone(for: zone) else {
            throw CalendarProviderError.notSupported(
                "The event's time zone can't be written to this calendar. Nothing was changed.")
        }
        let physical = physicalICSLines(ics)
        guard let at = physical.firstIndex(where: { isMarker($0, "BEGIN:VEVENT") }) else { return ics }
        var out = physical
        out.insert(contentsOf: block, at: at)
        return out.joined(separator: "\r\n")
    }

    /// Replace the MASTER VEVENT's own property named `propertyKey` (the first one, with its folded
    /// continuation lines) with `newLine`, or insert `newLine` among its properties when it has none.
    /// Only the VEVENT's own properties count: an alarm's `DESCRIPTION` or `SUMMARY` is never taken
    /// for the event's.
    static func replaceOrAppendInMasterVEvent(in ics: String, propertyKey: String, newLine: String) -> String {
        // Sanitized HERE rather than at each caller, because this is the single point every
        // caller-supplied property line enters an ICS resource we then PUT. A value carrying CRLF
        // would otherwise become an extra property (see `GCalEventInput.sanitizeICSLine`). Today's
        // callers happen to be safe — SUMMARY/LOCATION/DESCRIPTION pass through `escapeICSText`,
        // TRANSP is normalized at the tool boundary, and RRULE is validated there — but that is a
        // property of the current call sites, not of this function, and the next caller inherits the
        // guard for free.
        let newLine = GCalEventInput.sanitizeICSLine(newLine)
        return rewriteMasterVEvent(in: ics) { block in
            var replaced = false
            let out = rewriteTopLevel(block) { _, name in
                guard name == propertyKey, !replaced else { return nil }
                replaced = true
                return [newLine]
            }
            return replaced ? out : insertBeforeSubcomponents(out, lines: [newLine])
        }
    }

    /// Remove the MASTER VEVENT's own property named `propertyKey` (the first one, with its folded
    /// continuation lines). Used to clear LOCATION/DESCRIPTION when the patch passes an empty string,
    /// and to drop a DURATION an explicit end replaces. An alarm's properties are never touched.
    static func removeFromMasterVEvent(in ics: String, propertyKey: String) -> String {
        rewriteMasterVEvent(in: ics) { block in
            var removed = false
            return rewriteTopLevel(block) { _, name in
                guard name == propertyKey, !removed else { return nil }
                removed = true
                return []
            }
        }
    }

    /// The resource with an edit's guest change applied to every VEVENT in it, each from its own
    /// attendees (#620). The series VEVENT gets the change itself. Each changed occurrence gets the
    /// series' resulting difference (`AttendeeChange.seriesDifference`) on its own guests, as Google
    /// Calendar and Outlook carry a series' guest change to its changed occurrences (measured; see
    /// `AttendeeChange`): a guest an occurrence added on its own stays, and one it dropped on its
    /// own is invited back only when the series gains them. A cancelled occurrence is changed like
    /// any other, as the Thunderbird add-on changes it. A resource with no series VEVENT (only
    /// changed occurrences) has no series to take a difference from: each VEVENT gets the change
    /// itself. A VEVENT the change leaves as it was goes back byte for byte.
    ///
    /// Every caller that writes one item merges it on its own, as the series VEVENT of a resource
    /// of one (`occurrenceOverrideResource`), so it gets the change itself. A whole-series write
    /// (`updateEvent`) and a split's new part (`seriesSplitResources`, a whole-series write for the
    /// changed occurrences it carries, as on Google) give the changed occurrences the difference.
    ///
    /// An attendee who stays keeps their own line: role, answer, RSVP and every other parameter the
    /// server holds, and so does one whose address is not `mailto:` (#607). Rewriting it would reset
    /// all of them for everyone each time one attendee is added or removed. A new attendee is asked
    /// (`PARTSTAT=NEEDS-ACTION;RSVP=TRUE`) and is written where the attendees were, or else ahead of
    /// any nested component (RFC 5545 puts a VEVENT's properties before its alarms). No ORGANIZER is
    /// written here: `putEvent` adds the one a VEVENT with attendees needs (ADR-IOS-109).
    static func applyAttendeeChange(_ change: AttendeeChange, in ics: String) -> String {
        let address: (ICSUnit) -> String? = { icsProperty($0.text).flatMap { mailtoAddress($0.value) } }
        // Sanitized for the same reason as `GCalEventInput.toICS`: `cn` and the address are
        // model-supplied (an attendee name or address from tool arguments) and are interpolated
        // with only a quote swap, so a CRLF in either would split this into an extra ICS property
        // the CalDAV server honours — an injected ATTENDEE has the server mail the invitation to
        // an address the user never typed.
        //
        // Only the lines generated HERE are sanitized. The surrounding lines came from the server's
        // own ICS via `physicalICSLines`, which has already split on real line breaks, so there is
        // nothing left in them to strip and rewriting them would risk altering a value the server
        // round-trips.
        let make: (AttendeeChange.Add) -> ICSUnit = { add in
            let cn = (add.name ?? add.email).replacingOccurrences(of: "\"", with: "'")
            let line = GCalEventInput.sanitizeICSLine(
                "ATTENDEE;CN=\"\(cn)\";ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:\(add.email)")
            return ICSUnit(physical: [line], text: line)
        }
        let occurrenceChange = veventBlocks(icsUnits(ics)).first(where: { !isOverride($0) }).map { series -> AttendeeChange in
            let own = ownAttendees(series)
            return change.seriesDifference(before: own, after: change.apply(to: own, address: address, make: make),
                                           address: address)
        } ?? change
        var counts: [String] = []
        let result = rewriteVEvents(in: ics) { block, isSeries in
            let own = ownAttendees(block)
            let after = (isSeries ? change : occurrenceChange).apply(to: own, address: address, make: make)
            counts.append("\(own.count)->\(after.count)")
            guard after.map(\.text) != own.map(\.text) else { return block }
            return replacingAttendees(in: block, with: after)
        }
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[CalDAV] applyAttendeeChange: \(counts.count) VEVENTs, guests before->after \(counts.joined(separator: ", "))")
        }
        return result
    }

    /// The VEVENT's own `ATTENDEE` lines (not an alarm's), in order.
    private static func ownAttendees(_ block: [ICSUnit]) -> [ICSUnit] {
        topLevel(block).filter { icsProperty($0.text)?.name == "ATTENDEE" }
    }

    /// The VEVENT with its own attendee lines replaced by `attendees`, written where the first one
    /// was, or ahead of any nested component when it had none.
    private static func replacingAttendees(in block: [ICSUnit], with attendees: [ICSUnit]) -> [ICSUnit] {
        var rest: [ICSUnit] = []
        var insertAt: Int?
        var depth = 0
        for unit in block {
            let upper = unit.text.uppercased()
            if upper.hasPrefix("BEGIN:") { depth += 1 } else if upper.hasPrefix("END:") { depth -= 1 }
            if depth == 1, icsProperty(unit.text)?.name == "ATTENDEE" {
                if insertAt == nil { insertAt = rest.count }
                continue
            }
            rest.append(unit)
        }
        // No attendees before: every line is new (a single physical line), and goes ahead of any
        // nested component.
        guard let insertAt else {
            return insertBeforeSubcomponents(rest, lines: attendees.map(\.text))
        }
        rest.insert(contentsOf: attendees, at: insertAt)
        return rest
    }

    /// Build a DTSTART / DTEND line for the merge path, re-using the master's
    /// existing value type so the line we substitute in keeps the same form
    /// (all-day / zoned / utc / floating). Throws the zone refusal when the zone the line is
    /// written in is one TabMail does not recognize: its wall clock could not be worked out.
    private static func formatDTLine(
        name: String, patch: GCalEventInput, isStart: Bool, kind: MasterDTStartKind, zones: CalendarTimeZoneContext
    ) throws -> String? {
        if case .allDay = kind {
            let date = isStart ? patch.startDate : patch.endDate
            if let d = date {
                return "\(name);VALUE=DATE:\(d.replacingOccurrences(of: "-", with: ""))"
            }
            return nil
        }
        let iso = isStart ? patch.startDateTime : patch.endDateTime
        guard let iso, let date = Date.fromISO8601(iso) else { return nil }
        let tzid = isStart ? patch.startTimeZone : patch.endTimeZone
        switch kind {
        case .allDay:
            return nil // handled above
        case .zoned(let masterTz):
            let chosenTz = tzid?.isEmpty == false ? tzid! : masterTz
            let lineZone = try zone(forTZID: chosenTz, zones: zones)
            // An edit naming the event's own zone by another name (the IANA name of a stored
            // Windows name) keeps the TZID as stored: the resource's VTIMEZONE is for that TZID.
            let sameZone = chosenTz != masterTz
                && CalendarTimeZoneResolver.zone(named: masterTz, in: zones)?.identifier == lineZone.identifier
            let writtenTz = sameZone ? masterTz : chosenTz
            let fmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss", timeZone: lineZone)
            return "\(name);TZID=\(writtenTz):\(fmt.string(from: date))"
        case .utc:
            let fmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss'Z'", timeZone: .gmt)
            return "\(name):\(fmt.string(from: date))"
        case .floating:
            // A floating time is a wall clock with no zone: it is written as the wall clock the
            // edit gave, which is its time in the zone the edit names (its label, which
            // `buildGCalEventInput` sets on every timed value), never in the device's zone at the
            // write, which may not be the zone the card showed (#753).
            guard let tzid, !tzid.isEmpty else {
                throw CalendarProviderError.notSupported(Self.floatingWriteNeedsZoneMessage)
            }
            let fmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss", timeZone: try zone(forTZID: tzid, zones: zones))
            return "\(name):\(fmt.string(from: date))"
        }
    }

    static let floatingWriteNeedsZoneMessage =
        "This event's times have no time zone, and the change does not say which zone its new times are in, so TabMail can't work out their wall clock. Nothing was changed."

    /// RFC 5545 §3.3.11 text-value escape (`\` `;` `,` `\n`). Matches the impl
    /// in `GCalEventInput.toICS` — duplicated here because that file's
    /// version is private; calling sites are local so the duplication is
    /// cheap and prevents the `GCalEventInput` extension from leaking helpers.
    private static func escapeICSText(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Re-express the caller's naive `recurrence_id` in the frame the master's
    /// DTSTART uses, so `RECURRENCE-ID` names the occurrence the caller meant.
    ///
    /// 🚨 **THE INPUT IS NOT IN THE MASTER'S ZONE — IT NEVER WAS.** Until
    /// 2026-08-07 the occurrence-override builder compacted the naive digits VERBATIM and
    /// stapled the master's `TZID` onto them, and the split's successor builder parsed the
    /// same string in the master's zone, both on the documented premise that "the
    /// naive recurrence_id is the occurrence's wall-clock time IN THE MASTER'S
    /// ZONE". That premise is false at the mint site:
    /// `CalendarToolHelpers.formatDetailedEvent` renders `start_iso` in
    /// `timezone ?? .current` — the DEVICE zone by default — and round 18 added a
    /// separate `event_timezone` field precisely because the two are different
    /// things. So for any series whose master zone differs from the device zone,
    /// CalDAV was writing an override keyed to a wall clock no occurrence has:
    /// at best an orphan override the user never sees take effect, at worst one
    /// that collides with a DIFFERENT real occurrence. Converting through the
    /// absolute instant is what makes CalDAV agree with Google and Exchange about
    /// what one `recurrence_id` means.
    ///
    /// Identity in the overwhelmingly common case (declared zone == master zone,
    /// or the value carries no time), so this is not a behaviour change for the
    /// single-timezone user.
    ///
    /// Returns nil when the value cannot be re-expressed; callers MUST fail closed
    /// rather than fall back to the raw digits, which is the pre-fix behaviour and
    /// the defect itself. Throws the zone refusal (`zoneRefusal`) when the master's TZID
    /// is a zone TabMail does not recognize; `zones` is the master resource's zone context.
    static func recurrenceIdInMasterFrame(
        _ recurrenceId: String,
        declaredZone: TimeZone,
        kind: MasterDTStartKind,
        zones: CalendarTimeZoneContext,
        zoneRefusal: ZoneRefusal = .change
    ) throws -> String? {
        switch kind {
        case .allDay:
            // A calendar DATE has no zone. Shifting one by a UTC offset is how
            // you land on the adjacent day's occurrence.
            return recurrenceId
        case .floating:
            // RFC 5545 floating time is "local wherever the viewer is", so there
            // is no target frame to convert INTO. The declared wall clock is the
            // best available reading; inventing an offset would be worse.
            return recurrenceId
        case .utc:
            return RecurrenceOccurrenceResolver.renderNaive(
                recurrenceId, from: declaredZone, to: TimeZone(identifier: "UTC") ?? declaredZone
            )
        case .zoned(let tzid):
            let masterZone = try zone(forTZID: tzid, zones: zones, refusal: zoneRefusal)
            return RecurrenceOccurrenceResolver.renderNaive(recurrenceId, from: declaredZone, to: masterZone)
        }
    }

    /// Insert an override VEVENT into a CalDAV ICS resource. If the resource
    /// already has an override for the same RECURRENCE-ID, replace it; otherwise
    /// append the new override before END:VCALENDAR.
    static func spliceOrReplaceOverride(ics: String, recurrenceId: String, kind: MasterDTStartKind, newOverrideBlock: String) -> String {
        let lines = Self.physicalICSLines(ics)
        var output: [String] = []
        var i = 0
        var spliced = false

        while i < lines.count {
            let line = lines[i]
            if Self.isMarker(line, "BEGIN:VEVENT") {
                // Collect this VEVENT into `block` so we can decide whether to keep it.
                var block: [String] = [line]
                var blockRecurId: String? = nil
                i += 1
                while i < lines.count && !Self.isMarker(lines[i], "END:VEVENT") {
                    block.append(lines[i])
                    if lines[i].hasPrefix("RECURRENCE-ID") {
                        // Normalize RECURRENCE-ID value (strip params + parse).
                        let valuePart = lines[i].components(separatedBy: ":").last ?? ""
                        blockRecurId = valuePart.trimmingCharacters(in: .whitespaces)
                    }
                    i += 1
                }
                if i < lines.count { block.append(lines[i]) /* END:VEVENT */; i += 1 }

                // If this block IS an override for the target recurrence_id, drop it
                // and emit our new override instead.
                if let bid = blockRecurId, Self.recurrenceIdsMatch(bid, recurrenceId, allDay: kind == .allDay) {
                    output.append(newOverrideBlock)
                    spliced = true
                } else {
                    output.append(contentsOf: block)
                }
                continue
            }
            if Self.isMarker(line, "END:VCALENDAR") && !spliced {
                // No matching override existed — append ours before END:VCALENDAR.
                output.append(newOverrideBlock)
                spliced = true
            }
            output.append(line)
            i += 1
        }
        return output.joined(separator: "\r\n")
    }

    /// Compare two RECURRENCE-ID values for equality, tolerating naive-ISO vs
    /// compact-ICS formats (`2026-05-20T17:00:00` ↔ `20260520T170000`) and a
    /// trailing UTC `Z`. Uses EXACT equality after normalization — an earlier
    /// prefix-match here could false-positive (`20260520T17` "matches"
    /// `20260520T170000`), which would splice an override onto the wrong
    /// occurrence and corrupt the .ics resource.
    ///
    /// `allDay` relaxes the comparison to the DATE portion only. For an all-day
    /// master every RECURRENCE-ID is date-valued, but the caller-supplied
    /// `recurrence_id` may still carry a midnight time (`2026-05-20T00:00:00`)
    /// while the spliced override emitted a bare date (`20260520`). Comparing
    /// on the date alone makes the second edit of the same occurrence REPLACE
    /// its override instead of appending a duplicate — two VEVENTs sharing a
    /// UID+RECURRENCE-ID is a malformed resource that servers reject or resolve
    /// nondeterministically.
    static func recurrenceIdsMatch(_ a: String, _ b: String, allDay: Bool = false) -> Bool {
        let normalize = { (s: String) -> String in
            var t = s.replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespaces)
            // Tolerate the UTC suffix: `20260520T170000Z` ↔ `20260520T170000`.
            if t.hasSuffix("Z") { t = String(t.dropLast()) }
            if allDay { t = String(t.prefix(8)) }
            return t
        }
        return normalize(a) == normalize(b)
    }

    /// Parse the MASTER VEVENT's `DTSTART` plus **either** `DTEND` **or**
    /// `DURATION` (RFC 5545 §3.6.1 makes them alternatives, and forbids both in
    /// one VEVENT) and return the duration in seconds. With neither, the end is
    /// the one §3.6.1 implies (`ICSParser.impliedEndValue`): an all-day start lasts
    /// one day, and a timed start lasts no time, which is refused like any
    /// non-positive length. Returns nil if the start is missing/unparseable or no
    /// positive length can be recovered. Scoped to
    /// the master VEVENT so a VTIMEZONE's own `DTSTART:…T020000` lines can't be
    /// mistaken for the event's.
    ///
    /// ⚠️ The `DURATION` arm is not a nicety. This function read `DTEND` only
    /// until 2026-08-06, so an ordinary recurring master written by any other
    /// client as `DTSTART` + `DURATION:PT1H` returned nil,
    /// the split's successor builder threw, and — because the throw was classified by
    /// no terminal arm — the account's whole calendar lane wedged. Reuses
    /// `ICSParser.addDuration`, the tree's existing ISO-8601 duration parser,
    /// rather than adding a second grammar.
    ///
    /// `zones` is the resource's zone context. Throws the zone refusal when a
    /// start or end is in a zone TabMail does not recognize.
    static func extractMasterDuration(from ics: String, zones: CalendarTimeZoneContext) throws -> TimeInterval? {
        var startDate: Date?
        var startLine: String?
        var endDate: Date?
        var durationValue: String?
        var hasEndOrDuration = false
        // The VEVENT's own lines only: a repeating alarm's `DURATION` is not the event's length.
        for line in masterTopLevelLines(ics) {
            if line.hasPrefix("DTSTART") {
                startDate = try parseICSDateTime(line, zones: zones)
                startLine = line
            } else if line.hasPrefix("DTEND") {
                hasEndOrDuration = true
                endDate = try parseICSDateTime(line, zones: zones)
            } else if line.hasPrefix("DURATION") {
                hasEndOrDuration = true
                guard let colonIdx = line.firstIndex(of: ":") else { continue }
                durationValue = String(line[line.index(after: colonIdx)...])
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        guard let s = startDate else { return nil }
        // Neither line at all: the end RFC 5545 implies. An end line that can't be read stays a refusal.
        if !hasEndOrDuration, let start = startLine.flatMap(icsProperty),
           let end = ICSParser.impliedEndValue(dtstartParams: start.params, dtstartValue: start.value) {
            endDate = try parseICSDateTime("DTEND\(start.params):\(end)", zones: zones)
        }
        // DTEND wins when present. A non-conforming resource carrying both then
        // keeps the pre-existing reading rather than silently changing meaning.
        if let e = endDate {
            guard e > s else { return nil }
            return e.timeIntervalSince(s)
        }
        guard let raw = durationValue,
              let e = ICSParser.addDuration(raw, to: s), e > s else { return nil }
        return e.timeIntervalSince(s)
    }

    /// Parse an ICS DTSTART/DTEND line into an absolute `Date`. Handles three
    /// forms: floating UTC (`DTSTART:20260520T170000Z`), TZID-qualified
    /// (`DTSTART;TZID=America/Los_Angeles:20260520T170000`), and date-only
    /// all-day (`DTSTART;VALUE=DATE:20260520` or `DTSTART:20260520`).
    /// Returns nil on any parse failure so callers can decide how to handle it.
    /// `zones` is the zone context of the resource the line is in (`.none` for a
    /// line from no resource). Throws the zone refusal for a TZID TabMail
    /// does not recognize.
    static func parseICSDateTime(_ line: String, zones: CalendarTimeZoneContext) throws -> Date? {
        guard let colonIdx = line.firstIndex(of: ":") else { return nil }
        let header = String(line[..<colonIdx])  // e.g. "DTSTART;TZID=America/Los_Angeles"
        let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)

        // Date-only (all-day) — emits midnight in the resource's effective tz.
        // ICS all-day uses VALUE=DATE; fall back on a bare 8-digit value too.
        let isDateOnly = ICSValueType.statesDate(header)
            || (value.count == 8 && !value.contains("T"))
        if isDateOnly {
            // All-day events are tz-agnostic at the data layer; interpret in
            // UTC for stable duration math.
            let fmt = FixedDateFormat.formatter("yyyyMMdd", timeZone: .gmt)
            return fmt.date(from: value)
        }

        // UTC zulu form.
        if value.hasSuffix("Z") {
            let fmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss'Z'", timeZone: .gmt)
            return fmt.date(from: value)
        }

        // TZID-qualified, or floating (no TZID).
        let tzid = extractTZID(from: header)
        let resolvedZone: TimeZone
        if let tzid {
            // A TZID TabMail does not recognize is refused rather than read in
            // the device timezone — a wrong absolute instant here would corrupt
            // `extractMasterDuration` (the new series would get a duration off
            // by the timezone offset) and every value written from it.
            resolvedZone = try zone(forTZID: tzid, zones: zones)
        } else {
            // No TZID → RFC 5545 "floating time": read in the zone the context gives (the
            // device's unless the operation gives its own).
            resolvedZone = zones.floating
        }
        let fmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss", timeZone: resolvedZone)
        return fmt.date(from: value)
    }

    /// What a refusal of a zone TabMail does not recognize tells the user
    /// (`CalendarProviderError.unrecognizedTimeZone`): what was not done, and what to do instead.
    struct ZoneRefusal {
        let consequence: String
        let remedy: String

        /// Every write that changes an event.
        static let change = ZoneRefusal(
            consequence: "it did not change the event", remedy: "Change the time in your calendar app instead.")
        /// The delete of one occurrence (`deleteOccurrence`), on each route that needs the zone.
        static let occurrenceDelete = ZoneRefusal(
            consequence: "it can't delete one occurrence of it. Nothing was deleted",
            remedy: "The user can delete it in their calendar app.")
    }

    /// The zone a TZID names in a CalDAV resource whose zone context is `zones`,
    /// through `CalendarTimeZoneResolver`. Every CalDAV write that needs a stored
    /// zone reads it here, so a zone TabMail does not recognize is refused the same
    /// way on each: nothing is written, and the message says what was not done
    /// (`refusal`).
    static func zone(forTZID tzid: String, zones: CalendarTimeZoneContext, refusal: ZoneRefusal = .change) throws -> TimeZone {
        guard let zone = CalendarTimeZoneResolver.zone(named: tzid, in: zones) else {
            BackgroundSyncLogger.logDebug("[CalDAV] unrecognized TZID — refusing to guess")
            throw CalendarProviderError.unrecognizedTimeZone(consequence: refusal.consequence, remedy: refusal.remedy)
        }
        return zone
    }

    /// Extract `TZID=Foo/Bar` from an ICS property header. Returns nil if no
    /// TZID parameter is present. Param order is unspecified in RFC 5545, so
    /// scan all `;`-separated parts.
    private static func extractTZID(from header: String) -> String? {
        for part in header.split(separator: ";") {
            let p = String(part)
            if p.uppercased().hasPrefix("TZID=") {
                return String(p.dropFirst("TZID=".count))
            }
        }
        return nil
    }

    // MARK: - Helpers

    /// Resolve a short or full eventId to its full URL using the calendar path.
    /// Short IDs (no `/`) come from the create flow (e.g., `tmXXX`). These must be
    /// resolved as `calendarURL/tmXXX.ics` — the same way createEvent builds the URL.
    /// Full hrefs (containing `/`) come from listEvents and are resolved normally.
    ///
    /// An id that still carries a `#` is refused: a URL drops its fragment from the request,
    /// so an occurrence id (`CalDAVOccurrences.OccurrenceId`) would address its whole
    /// series' resource. Every caller splits an occurrence id into its series href first.
    private func resolveEventURL(_ eventId: String, calendarId: String) throws -> URL {
        guard !eventId.contains(CalDAVOccurrences.OccurrenceId.separator) else {
            throw CalendarProviderError.notSupported(
                "'\(eventId)' names one occurrence of a repeating event, not a calendar resource; refusing to send a request for the whole series")
        }
        if eventId.contains("/") {
            return try resolveURL(eventId)
        }
        // Short ID — build URL the same way createEvent does: calendar + id.ics
        let calURL = try resolveURL(calendarId)
        let filename = eventId.hasSuffix(".ics") ? eventId : "\(eventId).ics"
        return calURL.appendingPathComponent(filename)
    }

    /// Resolve a calendarId or eventId (which is a path) to a full URL.
    /// Resolves against calendarHomeURL (not serverBaseURL) because iCloud redirects
    /// caldav.icloud.com → pXX-caldav.icloud.com. The calendarHomeURL has the correct
    /// post-redirect host. Using serverBaseURL would hit the pre-redirect host, and
    /// URLSession's 301/302 handling changes REPORT/PUT/DELETE to GET (losing the body).
    ///
    /// 🚨 **R13-U1 — ORIGIN CONTAINMENT. The returned URL's origin is checked, not
    /// assumed.** `CalDAVClient.setAuthHeader` attaches `Authorization: Basic …`
    /// UNCONDITIONALLY, with no host check (only an address that is not https is refused), so whatever
    /// origin this function returns is an origin the account's password is sent to.
    /// Two shapes reach here from a string this actor did not mint:
    ///   * an absolute `http(s)://…` — returned VERBATIM by the branch below; and
    ///   * an RFC 3986 **network-path reference** (`//host/path`), which is not
    ///     caught by the `hasPrefix` test yet takes its **authority from the string**
    ///     when resolved against a base, so `//attacker.example/x` resolves to
    ///     `https://attacker.example/x`.
    /// Both are reachable with an agent-authored `event_id`: the three calendar
    /// tools accept a non-numeric `event_id` verbatim (see the note in
    /// `CalendarEventReadTool`), and `resolveEventURL` routes anything containing
    /// `/` straight here.
    ///
    /// The check is **scheme + host + port only, never path**. Path containment
    /// would be wrong: on iCloud a calendar shared by another user lives under the
    /// OWNER's principal path (`/<their-id>/calendars/…`), outside our
    /// `calendarHomeURL`, and rejecting that would break shared calendars. Both
    /// configured origins are accepted because `calendarHomeURL` is the
    /// post-redirect host and a server may still hand back hrefs on the
    /// pre-redirect `serverBaseURL` host; both come from account configuration and
    /// neither is agent-authored.
    ///
    /// ⚠️ MIRROR IMAGE, deliberately avoided: this does NOT reject an id merely for
    /// being unfamiliar, and it does NOT normalize or rewrite the URL. Rewriting a
    /// foreign origin to ours would send the request somewhere the caller did not
    /// name; silently dropping it would lose the intention. It throws
    /// `CalendarProviderError.notSupported`, which `isCalendarUnsupportedError`
    /// already claims as a terminal drain arm — the same disposition
    /// `73be05616` gave its three other unexecutable-op guards. A request that can
    /// never be issued safely can never become issuable by retrying it.
    private func resolveURL(_ path: String) throws -> URL {
        let resolved: URL
        if path.hasPrefix("http://") || path.hasPrefix("https://"),
           let url = URL(string: path) {
            resolved = url
        } else if let url = URL(string: path, relativeTo: calendarHomeURL)?.absoluteURL {
            // Resolve against calendarHomeURL (has correct post-redirect host for iCloud)
            resolved = url
        } else {
            resolved = calendarHomeURL.appendingPathComponent(path)
        }

        guard Self.sameOrigin(resolved, calendarHomeURL) || Self.sameOrigin(resolved, serverBaseURL) else {
            throw CalendarProviderError.notSupported(
                "CalDAV path '\(path)' resolves to a different origin than this account's calendar server; refusing to send the account credential there")
        }
        return resolved
    }

    /// Scheme + host + port equality, with the default port filled in so
    /// `https://h/x` and `https://h:443/x` compare equal. Host and scheme compare
    /// case-insensitively per RFC 3986 §3.1/§3.2.2.
    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func port(_ url: URL) -> Int? {
            if let p = url.port { return p }
            switch url.scheme?.lowercased() {
            case "https": return 443
            case "http": return 80
            default: return nil
            }
        }
        guard let lHost = lhs.host?.lowercased(), let rHost = rhs.host?.lowercased(), lHost == rHost else { return false }
        guard lhs.scheme?.lowercased() == rhs.scheme?.lowercased() else { return false }
        return port(lhs) == port(rhs)
    }

    /// Format date as CalDAV UTC: YYYYMMDDTHHMMSSZ
    private func formatUTCCalDAV(_ date: Date) -> String {
        let fmt = FixedDateFormat.formatter("yyyyMMdd'T'HHmmss'Z'", timeZone: .gmt)
        return fmt.string(from: date)
    }

    /// Escape XML special characters.
    private func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
