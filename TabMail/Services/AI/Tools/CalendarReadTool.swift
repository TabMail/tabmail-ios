/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `calendar_read` tool matching TB addon's `calendar_read.js`.
/// Wrapper that delegates to CalendarSearchTool without a query string.
/// Returns a compact calendar summary grouped by date/calendar.
struct CalendarReadTool: AgentTool, Sendable {
    let name = "calendar_read"

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        let tz: TimeZone
        do { tz = try CalendarToolHelpers.resolveTimeZone(arguments) } catch let unknown as CalendarToolHelpers.UnknownReadTimeZone { return unknown.answer }
        let backends = try await CalendarProviderDispatch.resolveAll(for: invocation)
        guard !backends.isEmpty else {
            return CalendarProviderDispatch.notAvailableMessage
        }

        let (startDate, endDate) = CalendarToolHelpers.resolveDateRange(arguments, in: tz)

        let result = await CalendarToolHelpers.fetchEventsFromAllCalendars(
            backends: backends,
            timeMin: startDate,
            timeMax: endDate,
            query: nil,
            maxResults: 2500
        )

        let events = CalendarToolHelpers.withoutEventsOver(result.events, before: startDate, timeZone: tz)
        if events.isEmpty {
            if result.unread.isEmpty {
                return "No calendar events found in the requested date range."
            }
            return CalendarToolHelpers.withUnreadNote(
                "No calendar events found in the requested date range in the calendars that could be read.",
                unread: result.unread
            )
        }

        let seriesById = await CalendarToolHelpers.resolveMasterRecurrence(events: events, backends: backends)
        Task { await CalendarToolHelpers.cacheEventDetailsForPills(events, calendarNames: result.calendarNames) }
        let output = CalendarToolHelpers.withUnreadNote(
            CalendarToolHelpers.formatGroupedSummary(
                events, calendarNames: result.calendarNames, timeZone: tz, seriesById: seriesById, from: startDate),
            unread: result.unread
        )
        BackgroundSyncLogger.logDebug("[CalendarReadTool] Returning \(events.count) events tz=\(tz.identifier)")
        // Print the exact tool result the LLM will see, so we can tell whether
        // a "day appears empty" complaint is a tool bug (missing rows) or an
        // LLM rendering bug (rows present but not surfaced to the user).
        BackgroundSyncLogger.logDebug("[CalendarReadTool] tool_result (len=\(output.count))")
        return output
    }
}
