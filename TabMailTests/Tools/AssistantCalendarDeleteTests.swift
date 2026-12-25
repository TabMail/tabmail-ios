/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
import UIKit
@testable import TabMail

// A delete of the user's own meeting goes to Google first, whose question is then the only card (ADR-IOS-132).
// Everywhere else, and once Google has deleted without asking, the app's own card comes first.

@Suite("One tap deletes an event at Google", .serialized, .processGlobalState)
@MainActor
struct AssistantCalendarDeleteTests {
    typealias Switch = AssistantCalendarSwitchTests
    typealias Google = GoogleAssistantCalendarProviderTests
    typealias Confirmation = AgentToolRouter.ActionConfirmation

    nonisolated static let mine = #","organizer":{"email":"sam@example.com","self":true}"#
    /// The user and a room.
    nonisolated static let alone = mine
        + #","attendees":[{"email":"Sam@example.com"},{"email":"c_1@resource.calendar.google.com"}]"#
    nonisolated static let withGuest = mine + #","attendees":[{"email":"sam@example.com","self":true},{"email":"kim@example.com"}]"#

    /// Google's calendar with a meeting, `event-1`, and a series of three dates. A deleted event is gone.
    final class Calendar: Sendable {
        enum Delete: Sendable {
            case asks
            /// Deletes these at once and asks about the others.
            case unasked(Set<String>)
            /// The answer can't be read, and the event is gone or not.
            case lost(isGone: Bool)
            /// Asks something the app can't show.
            case unknownForm
        }

        let details: String
        let delete: Delete
        let gone = Mutex<Set<String>>([])

        init(_ delete: Delete = .asks, details: String = withGuest) {
            self.delete = delete
            self.details = details
        }

        private func event(_ id: String) -> String {
            guard id != Switch.series else { return Google.event(id, more: details + #","recurrence":["RRULE:FREQ=WEEKLY"]"#) }
            guard id.hasPrefix(Switch.series), let week = Int(id.suffix(1)) else { return Google.event(id, more: details) }
            let place = Google.start.addingTimeInterval(Double(week) * 7 * 86_400)
            return Google.event(id, start: place, more: details
                + #","recurringEventId":"\#(Switch.series)","originalStartTime":{"dateTime":"\#(Google.rfc3339(place))","timeZone":"\#(Google.zone.identifier)"}"#)
        }

        func answer(_ call: Google.Server.Call) -> String? {
            let id = if case .string(let id)? = call.arguments["eventId"] { id } else { "" }
            switch call.tool {
            case "get_event":
                return gone.withLock { $0.contains(id) } ? Google.gone : Google.content(event(id))
            case "list_events":
                let there = (0..<3).map { "\(Switch.series)_\($0)" }.filter { id in !gone.withLock { $0.contains(id) } }
                return Google.content(#"{"events":[\#(there.map(event).joined(separator: ","))]}"#)
            case "delete_event":
                if gone.withLock({ $0.contains(id) }) { return Google.gone }
                func isDeleted() -> String {
                    _ = gone.withLock { $0.insert(id) }
                    return Google.content("{}")
                }
                switch delete {
                case .asks: return call.allows ? isDeleted() : Google.question
                case .unasked(let ids): return call.allows || ids.contains(id) ? isDeleted() : Google.question
                case .lost(let isGone):
                    if isGone { _ = isDeleted() }
                    return #"{"resultType":"later"}"#
                case .unknownForm: return #"{"resultType":"input_required","inputRequests":{}}"#
                }
            default: return nil
            }
        }
    }

    static func with(
        _ name: String, _ calendar: Calendar, address: @escaping @Sendable () async throws -> String = { Google.me },
        _ body: (Switch.Fixture) async throws -> Void
    ) async throws {
        try await Switch.with("delete-\(name)", address: address, answers: { calendar.answer($0) }) { f in
            f.chat.isOpen = true
            Switch.confirm(f.chat)
            try await body(f)
        }
    }

    static func isNoted(_ f: Switch.Fixture) -> Bool { AssistantAsksFirst.holds(.calendar, accountId: f.id) }

    // MARK: - One card, one tap

    enum Kind: CaseIterable, Sendable {
        case meeting, date, series
        var event: String {
            switch self {
            case .meeting: "event-1"
            case .date: "\(Switch.series)_0"
            case .series: Switch.series
            }
        }
        var headline: String { self == .series ? "Deleted the whole series" : "Deleted this event" }
        var warning: [String] {
            switch self {
            case .meeting: []
            case .date: ["Only this date is deleted. The rest of the series stays."]
            case .series: ["Every date is deleted, past ones too."]
            }
        }
    }

    @Test("Google's question is the only card, with what Google doesn't say above it", arguments: Kind.allCases, [true, false])
    func oneTap(_ kind: Kind, hasGuest: Bool) async throws {
        let calendar = Calendar(details: hasGuest ? Self.withGuest : Self.alone)
        try await Self.with("one-\(kind)-\(hasGuest)", calendar) { f in
            let said = try await Switch.run(.delete, f, chat: f.chat, event: kind.event)
            #expect(said.contains("successfully"), "\(said)")
            #expect(f.chat.cards.count == 1)
            let card = try #require(f.chat.cards.first)
            #expect(card.question != nil && card.step == nil)
            #expect(Switch.shows(card) == [kind.headline, "The event was deleted."])
            #expect(card.warnings == kind.warning + (hasGuest ? ["Guests get an email."] : []))
            #expect(f.choices == ["ALLOW_ONCE"])
            #expect(f.server.sent.filter { $0.tool == "delete_event" }.map(\.arguments)
                == Array(repeating: ["eventId": .string(kind.event), "notificationLevel": .string("ALL")], count: 2))
            #expect(calendar.gone.withLock { $0 } == [kind.event])
            #expect(await f.ownCalls.isEmpty)
            #expect(try await Switch.isQueueEmpty(f))
            #expect(!Self.isNoted(f))
        }
    }

    @Test("The main calendar is known by the account's address too")
    func mainCalendarByAddress() async throws {
        try await Self.with("address", Calendar()) { f in
            _ = try await Switch.run(.delete, f, chat: f.chat, calendar: "Sam@example.com")
            #expect(f.chat.cards.map { $0.question != nil } == [true])
        }
    }

    enum Reason: CaseIterable, Sendable { case chatClosed, noted, otherCalendar, othersMeeting, noOrganizer, noAddress }

    @Test("The app's own card comes first where Google may not ask, or where nobody is there to answer", arguments: Reason.allCases)
    func ownCardFirst(_ reason: Reason) async throws {
        let details = switch reason {
        case .othersMeeting: #","organizer":{"email":"kim@example.com"}"#
        case .noOrganizer: ""
        default: Self.withGuest
        }
        try await Self.with("own-\(reason)", Calendar(details: details), address: {
            if reason == .noAddress { throw URLError(.timedOut) }
            return Google.me
        }) { f in
            f.chat.isOpen = reason != .chatClosed
            if reason == .noted { AssistantAsksFirst.fromNowOn(.calendar, accountId: f.id) }
            var writesBefore: Int?
            let tap = f.chat.onCard
            f.chat.onCard = { card in
                if writesBefore == nil { writesBefore = f.writes(.delete) }
                tap(card)
            }
            let said = try await Switch.run(.delete, f, chat: f.chat, calendar: reason == .otherCalendar ? "team@example.com" : "primary")
            #expect(said.contains("successfully"), "\(said)")
            #expect(writesBefore == 0, "sent before the tap")
            #expect(f.chat.cards.map { $0.question != nil } == [false, true])
            #expect(f.chat.cards.last.map(Switch.shows) == ["Deleted this event", "The event was deleted."])
        }
    }

    @Test("An event whose calendar the app has forgotten is looked for in the default one, and nothing is sent there before the tap",
          arguments: [Switch.Tool.delete, .deleteDates])
    func forgottenCalendar(_ tool: Switch.Tool) async throws {
        try await Self.with("forgotten-\(tool)", Calendar()) { f in
            UserDefaults.standard.set("team@example.com", forKey: CalendarProviderDispatch.preferredCalendarKey)
            var writesBefore: Int?
            let tap = f.chat.onCard
            f.chat.onCard = { card in
                if writesBefore == nil { writesBefore = f.writes(tool) }
                tap(card)
            }
            _ = try await Switch.run(tool, f, chat: f.chat, calendar: nil)
            #expect(writesBefore == 0, "sent before the tap")
            #expect(f.chat.cards.first.map { $0.question == nil } == true)
            let sent = f.server.sent.filter { $0.tool == "delete_event" }
            #expect(!sent.isEmpty && sent.allSatisfy { $0.arguments["calendarId"] == .string("team@example.com") }, "\(sent)")
        }
    }

    @Test("A calendar that isn't known is not the main one")
    func unknownCalendar() async throws {
        let server = Google.Server { _, _ in Google.content("{}") }
        defer { server.http.close() }
        let event = try JSONDecoder().decode(GCalEvent.self, from: Data(Google.event(more: Self.mine).utf8))
        #expect(await server.provider.isOwnMeeting(event, calendarId: "primary"))
        #expect(await !server.provider.isOwnMeeting(event, calendarId: nil))
    }

    @Test("With the app in the background nobody is there to answer")
    func inTheBackground() {
        let chat = Switch.Chat()
        chat.isOpen = true
        #expect(ConfirmedCalendarChange.isInFront(chat, app: .active) && ConfirmedCalendarChange.isInFront(chat, app: .inactive))
        #expect(!ConfirmedCalendarChange.isInFront(chat, app: .background))
        chat.isOpen = false
        #expect(!ConfirmedCalendarChange.isInFront(chat, app: .active))
    }

    @Test("Creating and changing show the app's own card first, also in an open chat", arguments: [Switch.Tool.create, .edit])
    func otherChanges(_ tool: Switch.Tool) async throws {
        try await Switch.with("open-\(tool)", asks: true) { f in
            f.chat.isOpen = true
            var writesBefore: Int?
            f.chat.onCard = { card in
                if writesBefore == nil { writesBefore = f.writes(tool) }
                guard let question = card.question else { return Switch.answer(card, true) }
                card.choose(question.choices[0])
            }
            _ = try await Switch.run(tool, f, chat: f.chat)
            #expect(writesBefore == 0)
            #expect(f.chat.cards.map { $0.question != nil } == [false, true])
        }
    }

    // MARK: - Google deletes without asking

    @Test("When Google deletes without asking, the chat says so, and from then on the app asks first", arguments: [true, false])
    func unasked(hasGuest: Bool) async throws {
        let calendar = Calendar(.unasked(["event-1"]), details: hasGuest ? Self.withGuest : Self.alone)
        try await Self.with("unasked-\(hasGuest)", calendar) { f in
            _ = try await Switch.run(.delete, f, chat: f.chat)
            #expect(f.chat.cards.count == 1)
            let notice = try #require(f.chat.cards.first)
            #expect(notice.question == nil && notice.responseState.responded)
            #expect(Switch.shows(notice) == [
                "Deleted this event", "Google deleted \"Planning\" without asking you." + (hasGuest ? " Its guests may have been emailed." : "")])
            #expect(Self.isNoted(f))
            #expect(!AssistantAsksFirst.holds(.mail, accountId: f.id))
            #expect(try await Switch.isQueueEmpty(f))

            _ = try await Switch.run(.delete, f, chat: f.chat, event: "\(Switch.series)_0")
            #expect(f.chat.cards.map { $0.question != nil } == [false, false, true])
        }
    }

    @Test("Of three dates, one that Google deletes without asking is the last: the app asks before the next")
    func secondOfThree() async throws {
        let calendar = Calendar(.unasked(["\(Switch.series)_1", "\(Switch.series)_2"]))
        try await Self.with("three", calendar) { f in
            let tap = f.chat.onCard
            var gone: [Int] = []
            f.chat.onCard = { card in
                gone.append(calendar.gone.withLock { $0.count })
                tap(card)
            }
            let said = try await Switch.run(.deleteDates, f, chat: f.chat, weeks: 3)
            #expect(said.components(separatedBy: ": deleted").count == 4, "\(said)")
            #expect(f.chat.cards.map { $0.question != nil } == [true, false, false])
            #expect(f.chat.cards.map { $0.step?.number } == [1, 2, nil])
            #expect(f.chat.cards.map { $0.step?.count } == [3, 3, nil])
            #expect(f.chat.cards.map { $0.calendarEvents.map(\.eventId) } == (0..<3).map { ["\(Switch.series)_\($0)"] })
            #expect(gone == [0, 2, 2], "the third was sent before the tap")
        }
    }

    @Test("The app's card speaks only of its own dates, not of those Google deleted before it")
    func ownCardAfterDeleted() async throws {
        try await Self.with("own-after", Calendar(.unasked(["\(Switch.series)_1"]))) { f in
            let tap = f.chat.onCard
            f.chat.onCard = { card in
                guard let question = card.question, card.calendarEvents.first?.eventId == "\(Switch.series)_2" else { return tap(card) }
                card.choose(question.choices[1])
            }
            let said = try await Switch.run(.deleteDates, f, chat: f.chat, weeks: 3)
            #expect(said.components(separatedBy: ": deleted").count == 3 && said.contains("NOT deleted"), "\(said)")
            #expect(f.chat.cards.map { $0.question != nil } == [true, false, false, true])
            #expect(f.chat.cards.suffix(2).map(Switch.shows) == [["Not deleted", "Nothing was changed."], ["Not deleted", "Nothing was changed."]])
        }
    }

    @Test("A lost answer sends nothing again: only the reading says whether it was made", arguments: [true, false])
    func lostAnswer(isGone: Bool) async throws {
        try await Self.with("lost-\(isGone)", Calendar(.lost(isGone: isGone))) { f in
            _ = try await Switch.run(.delete, f, chat: f.chat)
            #expect(f.chat.cards.map(Switch.shows) == [isGone
                ? ["Deleted this event", "Google deleted \"Planning\" without asking you. Its guests may have been emailed."]
                : ["Delete this event?", AccountManager.notShownYetReason]])
            #expect(Self.isNoted(f) == isGone)
            for _ in 0..<3 { await AccountManager.shared.drainCalendarQueue() }
            #expect(try await Switch.rows(f).map(\.failureKind) == (isGone ? [] : [.notShown]))
            #expect(Self.isNoted(f) == isGone)
            #expect(f.writes(.delete) == 1)
        }
    }

    @Test("A delete the app was closed on is read and never sent again", arguments: [true, false])
    func afterRestart(isGone: Bool) async throws {
        let calendar = Calendar()
        try await Self.with("restart-\(isGone)", calendar) { f in
            if isGone { _ = calendar.gone.withLock { $0.insert("event-1") } }
            var op = PendingCalendarOperation(
                operationType: .delete, accountId: f.id, eventId: "event-1", calendarId: "primary", arguments: [:], eventTitle: "Planning")
            op.markAsNew(isUnasked: true)
            let row = op
            try await f.pool.write { db in try PendingCalendarOperationQueries.addRow(db, row) }
            await AccountManager.shared.drainCalendarQueue()
            for _ in 0..<300 where try await Switch.rows(f).contains(where: { $0.failureKind == nil }) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(try await Switch.rows(f).map(\.failureKind) == [isGone ? .made : .notShown])
            #expect(f.writes(.delete) == 0)
            #expect(Self.isNoted(f) == isGone)
            let store = LateCalendarFailureStore()
            await store.reload()
            let line = try #require(store.failures.first { $0.id == row.id }?.bannerText)
            #expect(line.hasPrefix("Google deleted \"Planning\" without asking you.") == isGone, "\(line)")
        }
    }

    @Test("Only the queue marks a delete as sent before anybody was asked")
    func markIsTheQueues() {
        var op = PendingCalendarOperation(
            operationType: .delete, accountId: "a", eventId: "e", arguments: [PendingCalendarOperation.unaskedKey: .bool(true)])
        #expect(!op.isUnasked)
        op.markAsNew()
        #expect(!op.isUnasked)
        op.markAsNew(isUnasked: true)
        #expect(op.isUnasked && op.neverWaits)
    }

    // MARK: - Nothing is deleted

    enum Answer: CaseIterable, Sendable { case allow, refuse, stop }

    @Test("The app forgets the event's calendar with the event, and still knows it after a no", arguments: Answer.allCases)
    func stillKnown(_ answer: Answer) async throws {
        try await Self.with("known-\(answer)", Calendar()) { f in
            f.chat.onCard = { card in
                guard answer != .stop, let question = card.question else { return card.stop() }
                card.choose(question.choices[answer == .allow ? 0 : 1])
            }
            let translator = ChatIdTranslator.createIsolated()
            let said = try await Switch.run(.delete, f, chat: f.chat, translator: translator)
            #expect(said.contains(answer == .allow ? "successfully" : "cancelled"), "\(said)")
            #expect(try await Self.calendar(of: "event-1", f, translator) == (answer == .allow ? nil : "primary"))
        }
    }

    @Test("Of two dates, only the deleted one is forgotten")
    func oneForgotten() async throws {
        try await Self.with("one-forgotten", Calendar()) { f in
            f.chat.onCard = { card in
                guard let question = card.question else { return card.stop() }
                card.choose(question.choices[card.step?.number == 1 ? 0 : 1])
            }
            let translator = ChatIdTranslator.createIsolated(), dates = (0..<2).map { "\(Switch.series)_\($0)" }
            for date in dates { _ = try await Switch.number(date, f, translator) }
            let said = try await Switch.run(.deleteDates, f, chat: f.chat, translator: translator)
            #expect(said.components(separatedBy: ": deleted").count == 2, "\(said)")
            #expect(try await Self.calendar(of: dates[0], f, translator) == nil)
            #expect(try await Self.calendar(of: dates[1], f, translator) == "primary")
        }
    }

    private static func calendar(of event: String, _ f: Switch.Fixture, _ translator: ChatIdTranslator) async throws -> String? {
        let number = try #require(Int(try await Switch.number(event, f, translator, calendar: nil)))
        return await translator.resolveEventCalendarInfo(number)?.calendarId
    }

    @Test("\"Don't allow\" is for one date; Stop ends the request", arguments: [false, true])
    func refused(stops: Bool) async throws {
        let calendar = Calendar()
        try await Self.with("no-\(stops)", calendar) { f in
            f.chat.onCard = { card in
                guard !stops, let question = card.question else { return card.stop() }
                card.choose(question.choices[1])
            }
            let said = try await Switch.run(.deleteDates, f, chat: f.chat, weeks: 3)
            #expect(said.contains("cancelled") && said.contains("Nothing was changed."), "\(said)")
            #expect(f.chat.cards.map(Switch.says) == Array(repeating: "Nothing was changed.", count: stops ? 1 : 3))
            #expect(calendar.gone.withLock { $0.isEmpty })
            for _ in 0..<300 where !stops && f.choices.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(f.choices == (stops ? [] : ["DENY_ONCE", "DENY_ONCE", "DENY_ONCE"]))
            #expect(!Self.isNoted(f))
        }
    }

    @Test("A date deleted elsewhere while the first one's card is open: its own card says so in words, and the assistant hears the reason")
    func goneMeanwhile() async throws {
        let calendar = Calendar()
        try await Self.with("gone-meanwhile", calendar) { f in
            let tap = f.chat.onCard
            f.chat.onCard = { card in
                if card.step?.number == 1 { _ = calendar.gone.withLock { $0.insert("\(Switch.series)_1") } }
                tap(card)
            }
            let said = try await Switch.run(.deleteDates, f, chat: f.chat)
            #expect(said.components(separatedBy: ": deleted").count == 2, "\(said)")
            #expect(said.contains("event not found on server"), "\(said)")
            #expect(f.chat.cards.map(Switch.shows) == [
                ["Deleted this event", "The event was deleted."], ["Failed to delete this event", "The event no longer exists."]])
        }
    }

    @Test("One that fails ends the request: its card says why, and the others aren't tried", arguments: [true, false])
    func failed(before: Bool) async throws {
        let calendar = Calendar(before ? .unknownForm : .asks)
        try await Self.with("failed-\(before)", calendar) { f in
            if !before {
                f.chat.onCard = { card in
                    guard let question = card.question else { return card.stop() }
                    card.choose(question.choices[0])
                    try? f.signIn()
                }
            }
            let said = try await Switch.run(.deleteDates, f, chat: f.chat, weeks: 3)
            #expect(said.components(separatedBy: "NOT deleted").count == 4 && !said.contains(": deleted"), "\(said)")
            #expect(said.contains(ConfirmedCalendarChange.notTried), "\(said)")
            #expect(f.chat.cards.count == 1)
            let card = try #require(f.chat.cards.first)
            #expect(Switch.shows(card) == (before
                ? ["Failed to delete this event", "Nothing was changed, because Google asked a question TabMail can't show."]
                : ["Not deleted", ConfirmedCalendarChange.signInChanged]))
            #expect(f.writes(.delete) == 1)
            #expect(!Self.isNoted(f))
        }
    }
}
