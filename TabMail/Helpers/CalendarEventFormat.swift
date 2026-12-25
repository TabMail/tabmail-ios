/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// How an event card writes an event's time and time zone: the agent's confirmation card and the
/// chat view's invite card read the same.
enum CalendarEventFormat {
    /// The zone `id` names (read through `CalendarTimeZoneResolver`, so a Windows name counts),
    /// else the device's.
    static func timeZone(id: String?) -> TimeZone {
        if let id, let resolved = CalendarTimeZoneResolver.zone(named: id, in: .none) { return resolved }
        return .current
    }

    /// The zone line of a card whose times are in `tz`, or nil when `tz` is `deviceZone` (the
    /// device's zone as the card is shown): like Google Calendar, a card names a zone only when it
    /// is not the user's own (#753). Every event card decides its zone line here. `date` is the
    /// event's start: the short name is the one in use then, not today's (#859).
    static func timeZoneLabel(_ tz: TimeZone, deviceZone: TimeZone, at date: Date) -> String? {
        if tz.identifier == deviceZone.identifier { return nil }
        return zoneName(tz, at: date)
    }

    /// "EDT (America/New_York)", or the identifier alone when it has no other abbreviation.
    private static func zoneName(_ tz: TimeZone, at date: Date) -> String {
        let abbr = tz.abbreviation(for: date) ?? tz.identifier
        // If abbreviation == identifier (rare), don't duplicate.
        if abbr == tz.identifier { return tz.identifier }
        return "\(abbr) (\(tz.identifier))"
    }

    /// The start's date and time and the end's time, with the end's date when it is another day in
    /// `tz` (#2124); for an all-day event the day, or the first and last day, with "(all day)". The
    /// zone is left out: the card shows it on its own line.
    ///
    /// An all-day event's `end` is the day after its last, as every calendar stores it.
    static func time(start: Date, end: Date, isAllDay: Bool, timeZone tz: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        func text(_ date: Date, _ day: DateFormatter.Style, _ time: DateFormatter.Style) -> String {
            let fmt = DateFormatter()
            fmt.dateStyle = day
            fmt.timeStyle = time
            fmt.timeZone = tz
            return fmt.string(from: date)
        }
        if isAllDay {
            let first = text(start, .medium, .none)
            guard let last = calendar.date(byAdding: .day, value: -1, to: end), last > start,
                  !calendar.isDate(last, inSameDayAs: start) else { return "\(first) (all day)" }
            return "\(first) – \(text(last, .medium, .none)) (all day)"
        }
        let sameDay = calendar.isDate(end, inSameDayAs: start)
        return "\(text(start, .medium, .short)) – \(text(end, sameDay ? .none : .medium, .short))"
    }
}
