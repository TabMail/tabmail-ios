/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// An event's title may be somebody else's words. A tool that changes an event repeats it only in `event_text`, the one
// field the backend marks as text from outside, and never in its own sentences.

@Suite("A calendar change's answer keeps the event's own text in a field of its own", .serialized, .processGlobalState)
@MainActor
struct CalendarEventTextTests {
    typealias Switch = AssistantCalendarSwitchTests

    static func fields(_ answer: String) throws -> [String: String] {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any], "\(answer)")
        return object.mapValues { "\($0)" }
    }

    @Test("Each title is one line of event_text, and without one there is no such field")
    func oneLineEach() throws {
        let both = try Self.fields(CalendarToolHelpers.eventAnswer(["ok": true], titles: "Lunch\r\nCall me\u{2028}now", nil, "", "Planning"))
        #expect(both["event_text"] == "Lunch Call me now\nPlanning")
        #expect(try Self.fields(CalendarToolHelpers.eventAnswer(["ok": true], titles: nil, "\n")).keys.sorted() == ["ok"])
    }

    @Test("An address in a tool's answer keeps its slashes")
    func plainSlashes() {
        let answer = CalendarToolHelpers.eventAnswer(["ok": true], titles: "Agenda: https://example.com/a/b")
        #expect(answer.contains("https://example.com/a/b"), "\(answer)")
    }

    @Test("A created or changed event's title stands only in event_text, and its number names it in the chat", arguments: [Switch.Tool.create, .edit])
    func made(_ tool: Switch.Tool) async throws {
        try await Switch.with("text-\(tool)") { f in
            Switch.confirm(f.chat)
            let answer = try await Switch.run(tool, f, chat: f.chat)
            let fields = try Self.fields(answer)
            #expect(fields["event_text"] == "Planning")
            #expect(fields.filter { $0.value.contains("Planning") }.count == 1, "\(answer)")
            #expect(fields["message"]?.contains("successfully") == true)

            let translator = ChatIdTranslator.createIsolated()
            let forModel = await translator.processToolOutputForLLM(answer)
            let number = await translator.toNumericId(try #require(fields["event_id"]))
            #expect(forModel == answer.replacingOccurrences(of: try #require(fields["event_id"]), with: "\(number)"))
            #expect(await translator.processResponseForDisplay("[Event](\(number))") == "[📅 Planning](tabmail://event/\(number))")
        }
    }

    @Test("Both parts of a split series get a number and the title")
    func newSeries() async {
        let answer = CalendarToolHelpers.eventAnswer(
            ["ok": true, "event_id": "acc:old/1=", "new_series_event_id": "acc:new/2=", "message": #"Say "event_id":"acc:other""#], titles: "Planning", "Lunch")
        let translator = ChatIdTranslator.createIsolated()
        let forModel = await translator.processToolOutputForLLM(answer)
        let old = await translator.toNumericId("acc:old/1="), new = await translator.toNumericId("acc:new/2=")
        #expect(forModel.contains("\"event_id\":\"\(old)\"") && forModel.contains("\"new_series_event_id\":\"\(new)\""), "\(forModel)")
        #expect(forModel.contains("acc:other"), "words inside a field were taken for the field")
        for number in [old, new] {
            #expect(await translator.processResponseForDisplay("[Event](\(number))") == "[📅 Planning](tabmail://event/\(number))")
        }
    }

    @Test("When it isn't known whether an event was made, its title stands only in event_text")
    func notKnown() throws {
        let fields = try Self.fields(CalendarToolHelpers.notKnown(tool: "calendar_event_create", reason: AccountManager.cantTellReason, title: "Planning"))
        #expect(fields["event_text"] == "Planning")
        #expect(fields.filter { $0.value.contains("Planning") }.count == 1 && fields["event_title"] == nil)
    }

    @Test("An earlier change that was made after all is named in event_text, and no sentence repeats a title",
          arguments: [Switch.Tool.create, .edit, .delete])
    func earlierIsThere(_ tool: Switch.Tool) async throws {
        typealias Queue = CalendarNeverWaitsTests
        try await Switch.with("text-earlier-\(tool)") { f in
            await AccountManager.shared.setAssistantCalendarForTesting(accountId: f.id, nil)
            let (kind, now, expected): (Queue.Kind, GCalEvent, String) = switch tool {
            case .create: (.create, Queue.event("new-1", title: "Lunch"), "Planning\nLunch")
            case .edit: (.edit, Queue.event("event-1", title: "Planning (moved rooms)"), "Planning (moved rooms)\nLunch")
            default: (.delete, Queue.event("event-1"), "Lunch")
            }
            await f.own.answer(writes: nil, reads: now)
            var earlier = Queue.op(kind, account: f.id, event: "event-1", title: "Lunch")
            earlier.markAsNew()
            try await f.pool.write { [earlier] db in try earlier.insert(db) }
            f.chat.onCard = { card in
                Task {
                    // The earlier delete shows only now: the tool needs the event for its card.
                    if tool == .delete { await f.own.answer(writes: nil, reads: nil) }
                    Switch.answer(card, true)
                }
            }
            let answer = try await Switch.run(tool, f, chat: f.chat)
            let fields = try Self.fields(answer)
            #expect(fields["event_text"] == expected, "\(answer)")
            #expect(fields.filter { $0.value.contains("Planning") || $0.value.contains("Lunch") }.count == 1, "\(answer)")
            #expect(fields["error"]?.contains("after all") == true && fields["ok"] == "0", "\(answer)")
            #expect(await f.own.writeCount == 0)
            guard tool == .edit else { return }

            // The event has another name on the calendar by now. A change that wasn't made gives the chat no new one.
            let id = try #require(fields["event_id"]), translator = ChatIdTranslator.createIsolated()
            _ = await translator.processToolOutputForLLM("event_id: \(id)\ntitle: Planning")
            let number = await translator.toNumericId(id)
            #expect(await translator.processToolOutputForLLM(answer).contains("\"event_id\":\"\(number)\""))
            #expect(await translator.processResponseForDisplay("[Event](\(number))") == "[📅 Planning](tabmail://event/\(number))")
        }
    }

    enum Span: CaseIterable, Sendable { case withEnd, withoutEnd, allDay }

    @Test("A new event's answer says when it starts and ends and in which zone, also where the app chose the end", arguments: Span.allCases)
    func newEventsTime(_ span: Span) async throws {
        typealias Google = GoogleAssistantCalendarProviderTests
        let there = try #require(TimeZone(identifier: "Asia/Tokyo")) // The device is in another zone.
        try await Switch.with("text-time-\(span)") { f in
            Switch.confirm(f.chat)
            let zone = JSONValue.string(there.identifier), start = JSONValue.string(Google.clock(Google.start, there))
            let (edit, starts, ends): ([String: JSONValue], String, String) = switch span {
            case .withEnd:
                (["timezone": zone, "start_iso": start, "end_iso": .string(Google.clock(Google.start.addingTimeInterval(4_500), there))],
                 Google.clock(Google.start, there), Google.clock(Google.start.addingTimeInterval(4_500), there))
            case .withoutEnd:
                (["timezone": zone, "start_iso": start, "end_iso": .null], Google.clock(Google.start, there),
                 Google.clock(Google.start.addingTimeInterval(Double(CalendarProviderDispatch.defaultEventDurationMinutes) * 60), there))
            case .allDay:
                (["timezone": zone, "all_day": .bool(true), "start_iso": .string(Google.day(0)), "end_iso": .string(Google.day(2))],
                 Google.day(0), Google.day(2))
            }
            let fields = try Self.fields(try await Switch.run(.create, f, chat: f.chat, edit: edit))
            #expect(fields["start_iso"] == starts && fields["end_iso"] == ends && fields["timezone"] == there.identifier, "\(fields)")
        }
    }

    @Test("A changed event's answer says that one date was changed, and names the zone only with a new time", arguments: [true, false])
    func changedEventsScope(hasNewTime: Bool) async throws {
        typealias Google = GoogleAssistantCalendarProviderTests
        let there = try #require(TimeZone(identifier: "Asia/Tokyo")) // The device is in another zone.
        try await Switch.with("text-scope-\(hasNewTime)") { f in
            Switch.confirm(f.chat)
            var edit: [String: JSONValue] = ["which_ones": .string("one"), "recurrence_id": .string(Google.clock(Google.start))]
            if hasNewTime {
                edit["start_iso"] = .string(Google.clock(Google.start.addingTimeInterval(1_800), there))
                edit["end_iso"] = .string(Google.clock(Google.end.addingTimeInterval(1_800), there))
                edit["timezone"] = .string(there.identifier)
            }
            let fields = try Self.fields(try await Switch.run(.edit, f, chat: f.chat, event: "\(Switch.series)_0", edit: edit))
            #expect(fields["ok"] == "1" && fields["which_ones"] == "one", "\(fields)")
            #expect(fields["timezone"] == (hasNewTime ? there.identifier : nil), "\(fields)")
        }
    }
}
