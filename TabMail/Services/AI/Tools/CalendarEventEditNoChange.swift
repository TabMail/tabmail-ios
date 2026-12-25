/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A `calendar_event_edit` that names nothing to change, as when the assistant lost the new time. The Thunderbird
/// add-on says "Nothing changed" too. Here it is an error, so that the assistant gives what is missing.
enum CalendarEventEditNoChange {
    private static let texts = ["title", "start_iso", "end_iso", "location", "description", "transparency"]
    private static let changes = texts + ["all_day", "add_attendees", "remove_attendees", "exdates_add"]

    /// The answer when `arguments` change nothing, else nil. Read from the arguments alone, so nothing is read or asked.
    /// It never repeats a field name or value it was given: either can be a stranger's text.
    static func answer(_ arguments: [String: JSONValue]) -> String? {
        guard !texts.contains(where: { CalendarToolHelpers.stringArgOpt(arguments, $0) != nil }),
              CalendarToolHelpers.boolArg(arguments, "all_day") == nil, AttendeeChange(arguments: arguments) == nil,
              !CalendarEventEditExdates.isRequested(arguments), !CalendarSeriesRefusal.givesRepeatRule(arguments) else { return nil }
        return ToolJSON.string(from: [
            "ok": false,
            "error": "Nothing changed: this edit names no change, so nothing was written and no confirmation was shown. "
                + "Give at least one of \(changes.joined(separator: ", ")) and call calendar_event_edit again.",
        ] as [String: Any])
    }
}
