/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The question the user answers before the assistant changes or deletes every occurrence of a
/// repeating event, past ones too. The app decides that it was asked, not the assistant, and asks
/// also when the user already said "all of them". The confirmation card still comes after it.
///
/// Whether it was asked is read from the rows of the chat (`isAnswered`), never from a stored
/// marker: a new chat, a rewind or an app restart loses the rows, and the user is asked again.
struct CalendarSeriesQuestion: Equatable {
    /// The account and the series, so an answer about one series never opens another.
    let series: String

    /// Nil for an event that does not repeat: `event`, read as `eventId`, is neither a series nor
    /// one occurrence of one.
    init?(event: GCalEvent, eventId: String, accountId: String) {
        if let series = event.recurringEventId, !series.isEmpty, series != eventId {
            self.series = CompoundEventId.make(accountId: accountId, eventId: series)
        } else if !(event.recurrence ?? []).isEmpty {
            series = CompoundEventId.make(accountId: accountId, eventId: eventId)
        } else {
            return nil
        }
    }

    /// The line the app writes into the chat above the assistant's question. The row that holds it
    /// names the series (`ChatMessage.asksAboutSeries`).
    static let chatLine = "Nothing was changed yet."

    /// What the assistant is told to do.
    static let ask =
        "this event repeats, and TabMail needs the user's answer first, also when they already said all of them. Ask \"Just this one, or all of them, past ones too?\" in their language, with a question mark, and wait for their answer before you call again. Then pass which_ones 'one' with recurrence_id (the occurrence's start_iso as calendar_event_read shows it), or 'every_one'"

    /// Whether the chat of `invocation` holds the user's answer. Without a chat there is none.
    func isAnswered(_ invocation: ToolInvocation) async -> Bool {
        await invocation.uiSink?.seriesQuestionAnswered(series) ?? false
    }

    /// Whether `rows` hold, in this order, the app's line for `series`, a question of the assistant
    /// and a message of the user, with no confirmation card for that series since the line. Only
    /// the newest line counts, and a card uses its answer up.
    static func isAnswered(_ series: String, in rows: [ChatMessage]) -> Bool {
        guard let line = rows.lastIndex(where: { $0.asksAboutSeries.contains(series) }) else { return false }
        let since = rows[(line + 1)...]
        let hasCard = since.contains { row in
            row.actionConfirmation?.calendarEvents.contains { $0.series == series } == true
        }
        guard !hasCard, let question = since.firstIndex(where: { $0.role == .agent && isQuestion($0.content) }) else {
            return false
        }
        return since[question...].contains { $0.role == .user }
    }

    /// Whether `text` holds a question mark: Latin, full-width, Arabic, Armenian or Ethiopic. Greek
    /// writes it as a semicolon, so that one counts only in a text with Greek letters.
    private static func isQuestion(_ text: String) -> Bool {
        if text.contains(where: { "?\u{FF1F}\u{061F}\u{055E}\u{1367}".contains($0) }) { return true }
        return text.contains(";") && text.unicodeScalars.contains {
            (0x0370...0x03FF).contains($0.value) && $0.properties.isAlphabetic
        }
    }

    /// Hold the call of `tool` back: the app's line in the chat, and the tool's answer, which tells
    /// the assistant to ask.
    func hold(tool: String, eventId: String, invocation: ToolInvocation) async -> String {
        BackgroundSyncLogger.logDebug("[CalendarSeriesQuestion] \(tool) waits for the user's answer")
        await invocation.uiSink?.deliverSeriesQuestion(series)
        return ToolJSON.string(from: [
            "ok": false,
            "error": "\(tool) failed: \(Self.ask). Nothing was changed yet.",
            "event_id": eventId,
        ] as [String: Any])
    }
}
