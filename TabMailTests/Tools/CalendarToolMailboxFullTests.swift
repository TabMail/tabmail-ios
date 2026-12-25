/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

// A calendar change the user confirmed is made now or not at all (ADR-IOS-133). Refused because the
// Outlook mailbox is full, it is told as not made, with the reason (#865), and is not sent once there is
// space. Each case runs the real tool, confirmed, against the real queue, the real
// `ExchangeCalendarProvider` and the fake Graph calendar.

/// Confirms every card, as a tap on it does, and keeps it.
@MainActor
private final class ConfirmEveryCard: AgentUISink {
    var cards: [ActionConfirmationCard] = []
    // The user has answered: these tests are about what comes after.
    func seriesQuestionAnswered(_ series: String) -> Bool { true }
    nonisolated init() {}
    func deliverConfirmation(_ confirmation: AgentToolRouter.ActionConfirmation) {
        cards.append(ActionConfirmationCard(confirmation: confirmation))
        confirmation.responseState.accepted = true
        confirmation.responseState.responded = true
        confirmation.onRespond(true)
    }
}

@Suite("A calendar tool says how its change ended, and nothing is sent later (#865)", .serialized, .processGlobalState)
struct CalendarToolMailboxFullTests {

    enum Tool: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case create, edit, delete

        var testDescription: String { rawValue }

        /// The fake's name for the write the mailbox refuses.
        var refused: String {
            switch self {
            case .create: "POST"
            case .edit: "PATCH"
            case .delete: "DELETE"
            }
        }
    }

    private static let preferenceKeys = [
        CalendarProviderDispatch.preferredCalendarAccountKey,
        CalendarProviderDispatch.preferredGoogleAccountKey,
        CalendarProviderDispatch.preferredCalendarKey,
        CalendarProviderDispatch.preferredGoogleCalendarKey,
    ]

    /// Runs `tool` on the Outlook account `account` as its preferred calendar, confirmed, and
    /// returns what it told the model.
    private static func run(_ tool: Tool, account: String, pool: DatabasePool, sink: ConfirmEveryCard) async throws -> String {
        let invocation = ToolInvocation(uiSink: sink, sessionKey: "mailbox-full-\(account)")
        if tool == .create {
            let start = Date().addingTimeInterval(3 * 86_400)
            let zone = TimeZone.current
            return try await CalendarEventCreateTool(context: ToolContext(db: pool, translator: MockChatIdTranslator(), deviceZone: zone))
                .execute(arguments: [
                    "title": .string("Planning"),
                    "start_iso": .string(EKEventStoreHelper.toNaiveISO(start, timeZone: zone)),
                    "end_iso": .string(EKEventStoreHelper.toNaiveISO(start.addingTimeInterval(3_600), timeZone: zone)),
                ], invocation: invocation)
        }
        // The model names the event by the number a listing gave it.
        let translator = ChatIdTranslator.createIsolated()
        let forModel = await translator.processToolOutputForLLM("event_id: \(CompoundEventId.make(accountId: account, eventId: "ev-1"))")
        let numericId = try #require(CalDAVToolWire.eventIds(in: forModel).first.flatMap { Int($0) }, "no numeric id: \(forModel)")
        await translator.cacheEventDetail(
            realId: "ev-1", accountId: account, calendarId: "primary", calendarName: "Calendar",
            title: "Planning", startDate: nil, endDate: nil, isAllDay: false,
            location: nil, notes: nil, attendees: [], isRecurring: false, recurrenceRule: nil,
            availability: "busy", htmlLink: nil, eventTimeZone: nil)
        let context = ToolContext(db: pool, translator: translator, deviceZone: .current)
        if tool == .edit {
            return try await CalendarEventEditTool(context: context).execute(
                arguments: ["event_id": .string(String(numericId)), "title": .string("Planning (moved rooms)")], invocation: invocation)
        }
        return try await CalendarEventDeleteTool(context: context).execute(
            arguments: ["event_id": .string(String(numericId))], invocation: invocation)
    }

    /// Installs a fresh database holding the Outlook account `account`, registers a provider talking
    /// to `graph` as its preferred calendar, runs `body`, then restores every global it touched.
    private static func withOutlook(
        _ account: String, graph: FakeGraphCalendar, _ body: (FakeHTTP.Scenario, DatabasePool) async throws -> Void
    ) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        graph.install(on: http)
        let provider = ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session)
        let db = try CalendarQueueTestDatabase(accountId: account)
        let defaults = UserDefaults.standard
        let priorPreferences = preferenceKeys.map { defaults.string(forKey: $0) }
        let priorDemoActive = await MainActor.run { DemoModeStore.shared.isActive }
        await AccountManager.shared.registerCalendarProviderForTesting(accountId: account, provider: provider)
        await MainActor.run { DemoModeStore.shared.isActive = false }
        for key in preferenceKeys { defaults.removeObject(forKey: key) }
        defaults.set(account, forKey: CalendarProviderDispatch.preferredCalendarAccountKey)
        var failure: Error?
        do {
            try await body(http, db.pool)
        } catch {
            failure = error
        }
        for (key, value) in zip(preferenceKeys, priorPreferences) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        await MainActor.run { DemoModeStore.shared.isActive = priorDemoActive }
        await AccountManager.shared.clearAuthFailed(account)
        await AccountManager.shared.unregisterCalendarProviderForTesting(accountId: account)
        db.finish()
        if let failure { throw failure }
    }

    @Test("a refused change is told as not made and is never sent later; one whose end is not known is told as that",
          arguments: Tool.allCases, [true, false])
    func resultSaysHowItEnded(_ tool: Tool, mailboxFull: Bool) async throws {
        let account = "tool-full-\(tool.rawValue)-\(mailboxFull)"
        let graph = FakeGraphCalendar([GraphFixture.event(id: "ev-1", online: false)])
        try await Self.withOutlook(account, graph: graph) { http, pool in
            // Graph refuses the write for a full mailbox, or with a 409, which leaves open whether it was made.
            if mailboxFull {
                graph.refuseWrites([tool.refused], code: FakeGraphCalendar.mailboxFullCode)
            } else {
                graph.refuseWrites([tool.refused], status: 409, code: "ErrorIrresolvableConflict")
            }
            let sink = ConfirmEveryCard()
            let out = try await Self.run(tool, account: account, pool: pool, sink: sink)
            #expect(out.contains("Nothing was changed. Your Outlook mailbox is full.") == mailboxFull, "\(out)")
            #expect(out.contains(AccountManager.notShownYetReason) != mailboxFull, "\(out)")
            #expect(!out.contains("successfully"), "\(out)")
            // The card never says that the event was created, edited or deleted.
            let said = await MainActor.run { sink.cards.map { [$0.headerText, $0.resultText, $0.confirmation.responseState.failureReason ?? ""] } }
            let verb = tool.rawValue.capitalized
            if mailboxFull {
                #expect(said.map(\.first) == ["Failed to \(tool.rawValue) this event"], "\(said)")
                #expect(said.first?.last?.hasPrefix("Nothing was changed.") == true, "\(said)")
            } else {
                #expect(said == [["\(verb) this event?", AccountManager.notShownYetReason, ""]], "\(said)")
            }

            let writes = { http.servedCallSequence().filter { !$0.hasPrefix("GET") }.count }
            let sent = writes()
            graph.acceptWrites()
            await AccountManager.shared.drainCalendarQueue()
            await AccountManager.shared.drainCalendarQueue()
            #expect(writes() == sent, "the change was sent later: \(http.servedCallSequence())")
            if mailboxFull { #expect(try await CalendarNeverWaitsTests.waitUntilSeen(pool)) }
            let rows = try await pool.read { db in try PendingCalendarOperation.fetchAll(db) }
            #expect(rows.map(\.failureKind) == [mailboxFull ? .mailboxFull : .notShown], "\(rows.map(\.argumentsJSON))")
            #expect(rows.first?.failureSeen == mailboxFull, "told in the chat and in the inbox, or in neither")
        }
    }

    @Test("The calendar's refusal reads as a sentence on the card, and the assistant gets the server's code", arguments: Tool.allCases)
    func refusalInWords(_ tool: Tool) async throws {
        let graph = FakeGraphCalendar([GraphFixture.event(id: "ev-1", online: false)])
        try await Self.withOutlook("tool-refused-\(tool.rawValue)", graph: graph) { _, pool in
            graph.refuseWrites([tool.refused], status: 400, code: "ErrorInvalidRequest")
            let sink = ConfirmEveryCard()
            let out = try await Self.run(tool, account: "tool-refused-\(tool.rawValue)", pool: pool, sink: sink)
            #expect(out.contains("Exchange Calendar HTTP 400"), "\(out)")
            let said = await MainActor.run { sink.cards.map { [$0.headerText, $0.confirmation.responseState.failureReason ?? ""] } }
            #expect(said == [["Failed to \(tool.rawValue) this event", "The calendar refused the change."]])
        }
    }

    @Test("An event that is gone, and a calendar that is gone when an event is made, are each told so", arguments: Tool.allCases)
    func goneInWords(_ tool: Tool) async throws {
        let graph = FakeGraphCalendar([GraphFixture.event(id: "ev-1", online: false)])
        try await Self.withOutlook("tool-gone-\(tool.rawValue)", graph: graph) { _, pool in
            graph.refuseWrites([tool.refused], status: 404, code: "ErrorItemNotFound")
            let sink = ConfirmEveryCard()
            let out = try await Self.run(tool, account: "tool-gone-\(tool.rawValue)", pool: pool, sink: sink)
            #expect(out.contains("not found"), "\(out)")
            let said = await MainActor.run { sink.cards.map { [$0.headerText, $0.confirmation.responseState.failureReason ?? ""] } }
            #expect(said == [["Failed to \(tool.rawValue) this event", tool == .create ? "The calendar refused the change." : "The event no longer exists."]])
        }
    }

    @Test("without a connection a tool says that nothing was changed, before any card or request", arguments: Tool.allCases)
    func offline(_ tool: Tool) async throws {
        let account = "tool-offline-\(tool.rawValue)"
        try await Self.withOutlook(account, graph: FakeGraphCalendar([GraphFixture.event(id: "ev-1", online: false)])) { http, pool in
            let wasConnected = NetworkMonitor.checkConnected()
            NetworkMonitor.setConnectedForTesting(false)
            defer { NetworkMonitor.setConnectedForTesting(wasConnected) }
            let sink = ConfirmEveryCard()
            let out = try await Self.run(tool, account: account, pool: pool, sink: sink)
            #expect(out.contains(AccountManager.notConnectedReason) && out.contains("\"ok\":false"), "\(out)")
            #expect(await sink.cards.isEmpty)
            #expect(http.servedCallSequence().isEmpty)
            #expect(try await pool.read { db in try PendingCalendarOperation.fetchCount(db) } == 0)
        }
    }
}
