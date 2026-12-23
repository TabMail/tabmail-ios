/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// What the assistant can't do to a calendar event, on any calendar: change or delete a series from
/// one date on, and set or change how an existing event repeats, another day and another end of the
/// series included. The edit and delete tools refuse it before the confirmation card and the queue,
/// so nothing is written, and the app says "Nothing was changed." in the chat itself.
///
/// The tools still take these requests (`which_ones` "from_a_date_on", `recurrence`): the assistant
/// names what the user asked for and is refused, instead of picking "every_one", which would change
/// past meetings too.
///
/// A change of this kind that an earlier version queued is still finished by the queue.
enum CalendarSeriesRefusal: Equatable {
    /// A change or a delete of one meeting and every later one.
    case fromOneDateOn
    /// A repeat rule for an existing event, or another date for a whole series.
    case repeatPattern

    /// The line the app writes into the chat, whatever the assistant says.
    static let chatLine = "Nothing was changed."

    /// Whether an edit gives a repeat rule, which is refused on every event before anything is read.
    static func givesRepeatRule(_ arguments: [String: JSONValue]) -> Bool {
        switch arguments["recurrence"] {
        case .none, .null?: false
        default: true
        }
    }

    /// Refuse the call of `tool`: the app's line in the chat, and the tool's answer, which gives
    /// the assistant the sentence for the user and keeps it from doing the same another way.
    func refuse(tool: String, eventId: String, provider: (any CalendarProvider)?, invocation: ToolInvocation) async -> String {
        BackgroundSyncLogger.logDebug("[CalendarSeriesRefusal] \(tool) refused: \(self)")
        await invocation.uiSink?.deliverNote(Self.chatLine)
        return ToolJSON.string(from: [
            "ok": false,
            "error": "\(tool) failed: \(reason(calendar: provider?.calendarAppName ?? Self.unnamedCalendar)) Nothing was changed. Do NOT do it another way: not every one, no single dates one by one, no new event.",
            "event_id": eventId,
        ] as [String: Any])
    }

    /// What a calendar without a name of its own is called (`CalendarProvider.calendarAppName`).
    static let unnamedCalendar = "your calendar app"

    private func reason(calendar: String) -> String {
        switch self {
        case .fromOneDateOn:
            "TabMail can't change or delete a series from one date on. Tell the user: \"I can't change a series from one date on, so nothing was changed. I can change only the meeting on <the date they named>, or the whole series, past ones too. You can also do it in \(calendar).\" Then wait for their answer."
        case .repeatPattern:
            "TabMail can't make an existing event repeat, change when a series repeats (another day included), or set when it ends. Tell the user the one they asked for, for example: \"I can't change when a series repeats, so nothing was changed. You can do it in \(calendar).\""
        }
    }
}
