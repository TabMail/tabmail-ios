/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

// The assistant can lose what the user wanted changed and still call `calendar_event_edit`. The user is then asked
// nothing, no calendar hears of it, and the assistant reads that nothing was changed and what it can give.

@Suite("An edit that names no change opens no card and sends nothing", .serialized, .processGlobalState)
@MainActor
struct CalendarEditNoChangeTests {
    typealias Switch = AssistantCalendarSwitchTests
    typealias Chat = GoogleQuestionCardTests.Chat

    private static func answer(_ output: String) throws -> (ok: Bool?, error: String) {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], "\(output)")
        return (json["ok"] as? Bool, try #require(json["error"] as? String, "\(output)"))
    }

    private static func edit(
        _ more: [String: JSONValue], account: String, event: String = "event-1", pool: DatabasePool, chat: Chat
    ) async throws -> String {
        chat.isOpen = true
        chat.onCard = { card in
            card.responseState.accepted = true
            card.responseState.responded = true
            card.onRespond(true)
        }
        let context = ToolContext(db: pool, translator: ChatIdTranslator.createIsolated())
        return try await CalendarEventEditTool(context: context).execute(
            arguments: ["event_id": .string(CompoundEventId.make(accountId: account, eventId: event))].merging(more) { $1 },
            invocation: ToolInvocation(uiSink: chat, sessionKey: "no-change-\(account)"))
    }

    private static func queued(_ pool: DatabasePool) async throws -> Int {
        try await pool.read { try PendingCalendarOperation.fetchCount($0) }
    }

    /// RED if the empty edit got as far as a card, the sign-in, or a call that counts at Google.
    @Test("At Google's server for assistants: nothing is asked and nothing is sent, signed in or not", arguments: [true, false])
    func google(signedIn: Bool) async throws {
        try await Switch.with("no-change", signedIn: signedIn, asks: true) { f in
            for more in [["which_ones": .string("every_one")], [:]] as [[String: JSONValue]] {
                let (ok, error) = try Self.answer(try await Self.edit(more, account: f.id, event: Switch.series, pool: f.pool, chat: f.chat))
                #expect(ok == false)
                #expect(error.hasPrefix("Nothing changed: "), "\(error)")
            }
            #expect(f.chat.cards.isEmpty)
            #expect(f.server.sent.isEmpty)
            #expect(await f.ownCalls.isEmpty)
            #expect(try await Self.queued(f.pool) == 0)
        }
    }

    @Test("In every other calendar: nothing is read, asked or queued; the same call with a new place is asked about",
          arguments: [AccountProvider.outlook, .icloud, .gmail])
    func others(provider: AccountProvider) async throws {
        let id = "no-change-\(UUID().uuidString.prefix(6))"
        let db = try CalendarQueueTestDatabase(accountId: id)
        defer { db.finish() }
        try await db.pool.write { db in
            var account = try #require(try Account.fetchOne(db, key: id))
            account.provider = provider
            try account.update(db)
        }
        let calendar = MockCalendarProvider(), manager = AccountManager.shared, chat = Chat()
        let start = Date().addingTimeInterval(86_400)
        await calendar.answer(writes: nil, reads: try JSONDecoder().decode(
            GCalEvent.self, from: Data(GoogleAssistantCalendarProviderTests.event(start: start).utf8)))
        let clientId = manager.assistantClientId, wasDemo = DemoModeStore.shared.isActive, wasConnected = NetworkMonitor.checkConnected()
        manager.assistantClientId = ""
        DemoModeStore.shared.isActive = false
        NetworkMonitor.setConnectedForTesting(true)
        await manager.registerCalendarProviderForTesting(accountId: id, provider: calendar)

        let (ok, error) = try Self.answer(try await Self.edit([:], account: id, pool: db.pool, chat: chat))
        let calls = await calendar.callLog, cards = chat.cards.count, rows = try await Self.queued(db.pool)
        _ = try await Self.edit(["location": .string("Room 2")], account: id, pool: db.pool, chat: chat)

        await manager.unregisterCalendarProviderForTesting(accountId: id)
        manager.assistantClientId = clientId
        DemoModeStore.shared.isActive = wasDemo
        NetworkMonitor.setConnectedForTesting(wasConnected)
        #expect(ok == false && error.hasPrefix("Nothing changed: "), "\(error)")
        #expect(calls.isEmpty && cards == 0 && rows == 0, "\(calls)")
        #expect(chat.cards.count == 1, "control: an edit with a change is asked about")
        #expect(chat.cards.first?.calendarEvents.first?.changes == ["location → Room 2"])
    }

    @Test("The answer lists every field that changes something, and repeats no name or value it was given")
    func names() throws {
        let given: [String: JSONValue] = [
            "event_id": .string("room seven"), "which_ones": .string("every_one"), "recurrence_id": .string("2099-01-01T10:00:00"), "timezone": .string("Asia/Tokyo"),
            "calendar_id": .string("primary"), "recurrence": .null, "new_time": .string("15:47"), "edit_scope": .string("whole"),
        ]
        let output = try #require(CalendarEventEditNoChange.answer(given))
        let (_, error) = try Self.answer(output)
        for field in ["title", "start_iso", "end_iso", "all_day", "location", "description", "transparency", "add_attendees", "remove_attendees", "exdates_add"] {
            #expect(error.contains(field), "\(field)")
        }
        for text in ["room seven", "new_time", "15:47", "edit_scope", "whole"] { #expect(!output.contains(text), "\(output)") }
    }

    @Test("Every field that changes something counts, also one that is cleared", arguments: [
        ("title", .string("Lunch")), ("start_iso", .string("2099-01-01T10:00:00")), ("end_iso", .string("2099-01-01T11:00:00")),
        ("all_day", .bool(false)), ("location", .string("")), ("description", .string("")), ("transparency", .string("free")),
        ("add_attendees", .array([.dictionary(["email": .string("ann@example.com")])])), ("remove_attendees", .array([.string("ann@example.com")])),
        ("exdates_add", .array([.string("2099-01-01T10:00:00")])), ("recurrence", .dictionary(["freq": .string("DAILY")])),
    ] as [(String, JSONValue)])
    func counts(field: String, value: JSONValue) {
        #expect(CalendarEventEditNoChange.answer(["event_id": .string("7"), field: value]) == nil)
    }

    @Test("A field without a value is no change", arguments: [
        ("start_iso", .null), ("start_iso", .int(15)), ("all_day", .null), ("add_attendees", .array([])), ("remove_attendees", .array([])),
        ("exdates_add", .array([])), ("recurrence", .null),
    ] as [(String, JSONValue)])
    func empty(field: String, value: JSONValue) {
        #expect(CalendarEventEditNoChange.answer(["event_id": .string("7"), field: value]) != nil)
    }
}
