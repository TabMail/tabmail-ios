/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `calendar_search` tool matching TB addon's `calendar_search.js`.
/// Searches events by date range with query filtering.
/// Returns compact calendar summary grouped by date/calendar.
/// Supports pagination via `page_index` (matching TB v1.0.17).
struct CalendarSearchTool: AgentTool, Sendable {
    let name = "calendar_search"

    private enum Config {
        /// TB uses pageSize=100 (calendarPageSizeDefault=100 clamped by calendarPageSizeMax=100)
        static let eventsPerPage = 100
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        guard case .string(let query) = arguments["query"],
              !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            return #"{"error": "missing required 'query' string"}"#
        }

        var pageIndex = 1
        if let n = arguments["page_index"]?.wholeNumber { pageIndex = max(1, n) }
        else if case .double = arguments["page_index"] { return #"{"error": "page_index must be a whole number"}"# }

        let tz: TimeZone
        do { tz = try CalendarToolHelpers.resolveTimeZone(arguments) } catch let unknown as CalendarToolHelpers.UnknownReadTimeZone { return unknown.answer }
        let backends = try await CalendarProviderDispatch.resolveAll(for: invocation)
        guard !backends.isEmpty else {
            return CalendarProviderDispatch.notAvailableMessage
        }

        let (startDate, endDate) = CalendarToolHelpers.resolveDateRange(arguments, in: tz)
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)

        let result = await CalendarToolHelpers.fetchEventsFromAllCalendars(
            backends: backends,
            timeMin: startDate,
            timeMax: endDate,
            query: trimmedQuery,
            maxResults: 250
        )

        let events = CalendarToolHelpers.withoutEventsOver(result.events, before: startDate, timeZone: tz)
        if events.isEmpty {
            if result.unread.isEmpty {
                return "No calendar events found matching '\(trimmedQuery)' in the requested date range."
            }
            return CalendarToolHelpers.withUnreadNote(
                "No calendar events found matching '\(trimmedQuery)' in the requested date range in the calendars that could be read.",
                unread: result.unread
            )
        }

        // Google's `singleEvents=true` expansion returns each occurrence as its
        // own row with `recurrence` empty and `recurringEventId` set on the
        // instance. Resolve the master up-front (deduped, concurrent) so the
        // LLM sees the rule, its end included, on every line and can tell a
        // capped predecessor series from its open-ended successor — matches
        // TB's calendar_search behavior where the bridge always returns the rule.
        let seriesById = await CalendarToolHelpers.resolveMasterRecurrence(
            events: events, backends: backends
        )

        Task { await CalendarToolHelpers.cacheEventDetailsForPills(events, calendarNames: result.calendarNames) }
        // Every page carries the note: each page is its own tool result.
        return CalendarToolHelpers.withUnreadNote(
            paginateAndFormat(
                events: events, calendarNames: result.calendarNames,
                pageIndex: pageIndex, timeZone: tz, seriesById: seriesById, from: startDate
            ),
            unread: result.unread
        )
    }

    func paginateAndFormat(
        events: [(event: GCalEvent, accountId: String, calendarId: String, accessRole: String?)],
        calendarNames: [String: String], pageIndex: Int, timeZone: TimeZone? = nil,
        seriesById: [String: GCalEvent] = [:], from rangeStart: Date? = nil
    ) -> String {
        let totalEvents = events.count
        let totalPages = (totalEvents + Config.eventsPerPage - 1) / Config.eventsPerPage
        // Compare pages before computing an offset, so any whole-number `page_index` past the
        // end gets the beyond-the-last-page reply.
        guard pageIndex <= totalPages else {
            return "Page \(pageIndex) is beyond the last page (\(totalPages)). Total events: \(totalEvents)."
        }
        let startIdx = (pageIndex - 1) * Config.eventsPerPage
        let endIdx = min(startIdx + Config.eventsPerPage, totalEvents)

        let pageEvents = Array(events[startIdx..<endIdx])
        var output = CalendarToolHelpers.formatGroupedSummary(
            pageEvents, calendarNames: calendarNames, timeZone: timeZone,
            seriesById: seriesById, from: rangeStart
        )

        if totalPages > 1 {
            output += "\n\n--- Page \(pageIndex) of \(totalPages) (showing \(pageEvents.count) of \(totalEvents) events) ---"
        }

        BackgroundSyncLogger.logDebug("[CalendarSearchTool] Page \(pageIndex)/\(totalPages) (\(pageEvents.count) events) tz=\(timeZone?.identifier ?? "device")")
        BackgroundSyncLogger.logDebug("[CalendarSearchTool] tool_result (len=\(output.count))")
        return output
    }
}
