/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

// Where the assistant has a server of its own for an account, every tool reaches that account there and nowhere
// else (ADR-IOS-132): with the sign-in the account's own calendar gets no request from a tool, without it neither
// gets one. Google's question about a change is shown to the user, and only their tap sends the change.

@Suite("The assistant's tools use the assistant's calendar and no other", .serialized, .processGlobalState)
@MainActor
struct AssistantCalendarSwitchTests {
    typealias Google = GoogleAssistantCalendarProviderTests
    typealias Confirmation = AgentToolRouter.ActionConfirmation
    typealias Chat = GoogleQuestionCardTests.Chat

    enum Tool: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case list, search, readById, readByTime, create, edit, delete, deleteDates
        var testDescription: String { rawValue }
        var isChange: Bool { [.create, .edit, .delete, .deleteDates].contains(self) }
        static let changes = allCases.filter(\.isChange)
        /// Google's tool that makes the change.
        var write: String {
            switch self {
            case .create: "create_event"
            case .edit: "update_event"
            default: "delete_event"
            }
        }
    }

    /// Everything a test needs: the account's own calendar, Google's server for assistants and the chat.
    struct Fixture {
        let id: String
        let own: MockCalendarProvider
        let server: Google.Server
        let chat: Chat
        let pool: DatabasePool
        var entry: String { ProviderCredentialStore.assistantEntry(id) }

        func signIn(scope: String? = nil) throws {
            try ProviderCredentialStore.shared.install(accountId: entry, tokens: .init(
                accessToken: "assistant-1", refreshToken: "assistant-refresh", expiresAt: Date().addingTimeInterval(3_600), scope: scope))
        }
        /// The choices sent to Google.
        var choices: [String] {
            server.http.recordedCalls().compactMap { call in
                let body = call.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
                return ["ALLOW_ONCE", "DENY_ONCE"].first { body.contains($0) }
            }
        }
        func writes(_ tool: Tool) -> Int { server.sent.count { $0.tool == tool.write } }
        var ownCalls: [String] { get async { await own.callLog } }
    }

    nonisolated static let series = "series-1"
    /// What the details of an event the user tapped hold. They are read from the account's own calendar.
    nonisolated static let onScreen = "Only on the screen"
    nonisolated static func occurrence(_ week: Int, start: Date? = nil, title: String = "Planning") -> String {
        let place = Google.start.addingTimeInterval(Double(week) * 7 * 86_400)
        return Google.event(
            "\(series)_\(week)", title: title, start: start ?? place,
            more: #","recurringEventId":"\#(series)","originalStartTime":{"dateTime":"\#(Google.rfc3339(place))","timeZone":"\#(Google.zone.identifier)"}"#)
    }

    /// Runs `body` on a Google account whose assistant has its own server. `asks`: Google asks about every change.
    static func with(
        _ name: String, signedIn: Bool = true, asks: Bool = false, seriesIsReadable: Bool = true,
        address: @escaping @Sendable () async throws -> String = { Google.me },
        answers: @escaping @Sendable (Google.Server.Call) -> String? = { _ in nil }, _ body: (Fixture) async throws -> Void
    ) async throws {
        let id = "assistant-switch-\(name)-\(UUID().uuidString.prefix(6))"
        let server = Google.Server { call, _ in
            if let answer = answers(call) { return answer }
            switch call.tool {
            case "list_calendars": return Google.content(#"{"calendars":[{"id":"sam@example.com","summary":"Sam"}]}"#)
            case "list_events": return Google.content(#"{"events":[\#(Google.event()),\#(occurrence(0)),\#(occurrence(1))]}"#)
            case "get_event" where call.arguments["eventId"] == .string("\(series)_0"): return Google.content(occurrence(0))
            case "get_event" where call.arguments["eventId"] == .string(series):
                guard seriesIsReadable else { return Google.failure("Try again later.") }
                return Google.content(Google.event(series, more: #","recurrence":["RRULE:FREQ=WEEKLY"]"#))
            case "get_event": return Google.content(Google.event())
            default: return asks && !call.isAnswer ? Google.question : Google.content(Google.event())
            }
        }
        let db = try CalendarQueueTestDatabase(accountId: id)
        let own = MockCalendarProvider()
        let fixture = Fixture(id: id, own: own, server: server, chat: Chat(), pool: db.pool)
        let manager = AccountManager.shared, defaults = UserDefaults.standard
        let keys = [CalendarProviderDispatch.preferredCalendarAccountKey, CalendarProviderDispatch.preferredGoogleAccountKey,
                    CalendarProviderDispatch.preferredCalendarKey, CalendarProviderDispatch.preferredGoogleCalendarKey]
        let preferences = keys.map { defaults.string(forKey: $0) }
        let wasDemo = DemoModeStore.shared.isActive, wasConnected = NetworkMonitor.checkConnected()
        // As in a build that has it: the app around the tests can connect the account once more meanwhile.
        let clientId = manager.assistantClientId
        manager.assistantClientId = "example-assistant"
        NetworkMonitor.setConnectedForTesting(true)
        DemoModeStore.shared.isActive = false
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.set(id, forKey: CalendarProviderDispatch.preferredCalendarAccountKey)

        var failure: Error?
        do {
            let account = try await db.pool.write { db in
                var account = try #require(try Account.fetchOne(db, key: id))
                account.provider = .gmail
                account.emailAddress = Google.me
                try account.update(db)
                return account
            }
            if signedIn { try fixture.signIn() }
            await manager.registerCalendarProviderForTesting(accountId: id, provider: own)
            await manager.setAssistantCalendarForTesting(accountId: id, AssistantCalendar(
                provider: GoogleAssistantCalendarProvider(
                    address: address,
                    connection: GoogleAssistantConnection(
                        accessToken: manager.makeAssistantAccessor(accountId: id) { _ in throw OAuthError.tokenExchangeFailed("invalid_grant") },
                        calls: GoogleAssistantCalls(accountId: id),
                        session: GoogleAssistantConnection.makeSession(server.http.session.configuration)),
                    askAboutRead: { _ in nil }),
                account: account))
            try await body(fixture)
        } catch { failure = error }

        manager.assistantClientId = clientId
        await manager.setAssistantCalendarForTesting(accountId: id, nil)
        await manager.unregisterCalendarProviderForTesting(accountId: id)
        await manager.clearAuthFailed(id)
        try? ProviderCredentialStore.shared.remove(accountId: id)
        AssistantSignInRequest.shared.forgetNotNow(accountId: id)
        AssistantAsksFirst.forget(accountId: id)
        GoogleAssistantCalls.forget(accountId: id)
        for (key, value) in zip(keys, preferences) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        DemoModeStore.shared.isActive = wasDemo
        NetworkMonitor.setConnectedForTesting(wasConnected)
        server.http.close()
        db.finish()
        if let failure { throw failure }
    }

    /// Runs `tool` as the assistant calls it, and gives what the assistant is told.
    /// `calendar`: where the app knows the event to be, nil when it doesn't. `edit`: more arguments for `.edit`.
    static func run(
        _ tool: Tool, _ f: Fixture, chat: Chat?, event: String = "event-1", weeks: Int = 2, calendar: String? = "primary",
        edit: [String: JSONValue] = [:], translator: ChatIdTranslator = ChatIdTranslator()
    ) async throws -> String {
        let context = ToolContext(db: f.pool, translator: translator, deviceZone: Google.zone)
        let invocation = ToolInvocation(uiSink: chat, sessionKey: "assistant-switch-\(f.id)")
        func number(_ event: String) async throws -> JSONValue {
            .string(try await Self.number(event, f, translator, calendar: calendar))
        }
        let range: [String: JSONValue] = [
            "from_date": .string(Google.day(-1)), "to_date": .string(Google.day(7)), "timezone": .string(Google.zone.identifier)]
        do {
            switch tool {
            case .list: return try await CalendarReadTool().execute(arguments: range, invocation: invocation)
            case .search:
                return try await CalendarSearchTool().execute(arguments: range.merging(["query": .string("Planning")]) { $1 }, invocation: invocation)
            case .readById:
                return try await CalendarEventReadTool(context: context).execute(
                    arguments: ["event_id": try await number(event)], invocation: invocation)
            case .readByTime:
                return try await CalendarEventReadTool(context: context).execute(
                    arguments: ["start_iso": .string(Google.clock(Google.start)), "timezone": .string(Google.zone.identifier)], invocation: invocation)
            case .create:
                return try await CalendarEventCreateTool(context: context).execute(arguments: [
                    "title": .string("Planning"), "start_iso": .string(Google.clock(Google.start)), "end_iso": .string(Google.clock(Google.end)),
                ].merging(edit) { $1 }, invocation: invocation)
            case .edit:
                return try await CalendarEventEditTool(context: context).execute(
                    arguments: ["event_id": try await number(event), "location": .string("Room 2")].merging(edit) { $1 }, invocation: invocation)
            case .delete:
                return try await CalendarEventDeleteTool(context: context).execute(
                    arguments: ["event_id": try await number(event), "which_ones": .string(event == series ? "every_one" : "one")], invocation: invocation)
            case .deleteDates:
                return try await CalendarEventEditTool(context: context).execute(arguments: [
                    "event_id": try await number(series), "timezone": .string(Google.zone.identifier),
                    "exdates_add": .array((0..<weeks).map { .string(Google.clock(Google.start.addingTimeInterval(Double($0) * 7 * 86_400))) }),
                ], invocation: invocation)
            }
        } catch let declined as ToolDeclinedError {
            return declined.output
        }
    }

    /// The number the assistant calls `event` by, with its details as the chat keeps them.
    static func number(_ event: String, _ f: Fixture, _ translator: ChatIdTranslator, calendar: String? = "primary") async throws -> String {
        let text = await translator.processToolOutputForLLM("event_id: \(CompoundEventId.make(accountId: f.id, eventId: event))")
        if let calendar {
            await translator.cacheEventDetail(
                realId: event, accountId: f.id, calendarId: calendar, calendarName: "Sam", title: onScreen, startDate: nil,
                endDate: nil, isAllDay: false, location: onScreen, notes: onScreen, attendees: [], isRecurring: false, recurrenceRule: nil,
                availability: "busy", htmlLink: nil, eventTimeZone: nil)
        }
        return try #require(CalDAVToolWire.eventIds(in: text).first, "\(text)")
    }

    /// Taps a button of the app's own card, as the card does.
    static func answer(_ card: Confirmation, _ accepted: Bool) {
        card.responseState.responded = true
        card.responseState.accepted = accepted
        card.onRespond(accepted)
    }

    /// Says yes to the app's cards and taps `choice` under Google's.
    static func confirm(_ chat: Chat, google choice: String = "ALLOW_ONCE") {
        chat.onCard = { card in
            // A card that only tells something has no buttons.
            guard !card.responseState.responded else { return }
            guard let question = card.question else { return answer(card, true) }
            if let tapped = question.choices.first(where: { $0.id == choice }) { card.choose(tapped) }
        }
    }

    static func rows(_ f: Fixture) async throws -> [PendingCalendarOperation] {
        try await f.pool.read { db in try PendingCalendarOperation.fetchAll(db) }
    }

    /// Whether the queue holds nothing. It deletes a row right after it has told the tool, so this waits for that.
    static func isQueueEmpty(_ f: Fixture) async throws -> Bool {
        for _ in 0..<300 {
            if try await rows(f).isEmpty { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    static func says(_ card: Confirmation) -> String { ActionConfirmationCard(confirmation: card).resultText }

    // MARK: - Which calendar

    @Test("The assistant's calendar goes by the address Google has for its sign-in, not by the one in the app's settings", arguments: [true, false])
    func googlesAddress(isReadable: Bool) async throws {
        let http = FakeHTTP.Scenario(), manager = AccountManager.shared, before = manager.assistantClientId
        defer { http.close(); manager.assistantClientId = before }
        manager.assistantClientId = "example-assistant"
        let tokens = Mutex<[String?]>([])
        http.register(path: "userinfo", method: "GET") { request in
            tokens.withLock { $0.append(request.header("Authorization")) }
            return .json(raw: isReadable ? #"{"email":"sam@example.com","id":"1001"}"# : #"{"error":"\#(Google.planted)"}"#)
        }
        var account = Account(emailAddress: "edited@example.com", displayName: "Sam", provider: .gmail)
        account.id = "assistant-switch-address-\(UUID().uuidString)"
        try ProviderCredentialStore.shared.install(accountId: ProviderCredentialStore.assistantEntry(account.id), tokens: .init(
            accessToken: "assistant-1", refreshToken: "assistant-refresh", expiresAt: Date().addingTimeInterval(3_600), scope: nil))
        await manager.connectGoogleCalendar(MockCalendarProvider(), for: account, service: OAuthService(tokenSession: http.session))
        let provider = try #require(await manager.assistantCalendars[account.id]).provider
        #expect(http.recordedCalls().isEmpty, "connecting asks Google nothing")
        do {
            #expect(try await provider.address() == "sam@example.com")
            #expect(isReadable)
        } catch {
            #expect(!isReadable && error as? GoogleAssistantError == .unreadableAnswer)
        }
        #expect(tokens.withLock { $0 } == ["Bearer assistant-1"])
        #expect(http.recordedCalls().map(\.url) == ["https://www.googleapis.com/oauth2/v2/userinfo"])
        await manager.setAssistantCalendarForTesting(accountId: account.id, nil)
        await manager.unregisterCalendarProviderForTesting(accountId: account.id)
        try? ProviderCredentialStore.shared.remove(accountId: account.id)
    }

    /// Its token reaches a request only through `GoogleAssistantConnection` (two fixed addresses, pinned in its own
    /// tests) and `OAuthService` (Google's sign-in, token and account pages).
    @Test("The assistant's token is read in three files only, and leaves them for Google's address question alone")
    func tokenStaysAtGoogle() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var users: [String: Set<String>] = [:], readsAccount = 0
        for folder in ["TabMail", "Shared", "TabMailNotificationService"] {
            let files = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                for name in ["makeAssistantAccessor(", "assistantEntry(", "refreshGoogleAssistantToken("] where source.contains(name) {
                    users[name, default: []].insert(file.lastPathComponent)
                }
                guard file.lastPathComponent == "AccountManagerAssistantCalendar.swift" else { continue }
                readsAccount = source.components(separatedBy: "accessToken(.").count - 1
            }
        }
        let own: Set = ["AccountManagerAssistantCalendar.swift", "AccountManagerAssistantSignIn.swift"]
        #expect(users["makeAssistantAccessor("] == own)
        #expect(users["assistantEntry("] == own.union(["ProviderCredentialStore.swift"]))
        #expect(users["refreshGoogleAssistantToken("] == ["AccountManagerAssistantCalendar.swift", "GoogleAuthService.swift"])
        #expect(readsAccount == 1, "only `googleAddress` takes the token out")
    }

    enum SignInEnd: CaseIterable, Sendable { case removed, refused, signedInAgain, demo }

    @Test("What Google said about the account ends with the sign-in, also when the answer comes later", arguments: SignInEnd.allCases, [false, true])
    func memoryEnds(_ end: SignInEnd, isLate: Bool) async throws {
        let asked = Mutex(0), whileAsked = Mutex<(@Sendable () async -> Void)?>(nil)
        try await Self.with("memory-\(end)-\(isLate)", address: {
            asked.withLock { $0 += 1 }
            await whileAsked.withLock { let once = $0; $0 = nil; return once }?()
            return Google.me
        }) { f in
            let manager = AccountManager.shared, id = f.id
            let finish: @Sendable () async -> Void = {
                switch end {
                case .removed: try? await manager.removeAssistantSignIn(accountId: id)
                case .refused:
                    _ = try? await manager.makeAssistantAccessor(accountId: id) { _ in throw OAuthError.tokenExchangeFailed("invalid_grant") }(.calendar, true)
                case .signedInAgain:
                    let google = await AssistantGoogleSignInTests.Google(tokens: AssistantGoogleSignInTests.tokens(scope: nil))
                    defer { google.http.close() }
                    guard let account = await manager.assistantCalendars[id]?.account else { return }
                    _ = try? await manager.signInAssistant(for: account, service: google.service, mailToken: { "mail-access" })
                case .demo:
                    try? await DemoModeService.shared.activate()
                    await DemoModeService.shared.exit()
                }
            }
            func list() async throws -> [String] {
                try await #require(await manager.assistantCalendars[id]).provider.listCalendars().map(\.id)
            }
            if isLate { whileAsked.withLock { $0 = finish } }
            _ = try await list()
            if !isLate {
                _ = try await list()
                #expect(asked.withLock { $0 } == 1 && f.server.sent.count == 1, "control: remembered until then")
                await finish()
            }
            if end == .signedInAgain {
                #expect(manager.assistantSignIn(accountId: id) != nil, "control: the new sign-in was kept")
            } else if end != .demo { #expect(manager.assistantSignIn(accountId: id) == nil) }
            if [.removed, .refused].contains(end) { try f.signIn() }
            #expect(try await list() == ["sam@example.com"], "as Google writes it in the list")
            #expect(asked.withLock { $0 } == 2)
            #expect(f.server.sent.count == 2)
        }
    }

    @Test("Only a Google account in a build with the assistant's client ID uses a server of its own",
          arguments: [AccountProvider.gmail, .outlook, .imap, .icloud, .caldav], ["", "example-assistant"])
    func accounts(_ provider: AccountProvider, clientId: String) {
        let manager = AccountManager.shared, before = manager.assistantClientId
        defer { manager.assistantClientId = before }
        manager.assistantClientId = clientId
        let account = Account(emailAddress: "sam@example.com", displayName: "Sam", provider: provider)
        #expect(manager.assistantUsesOwnServer(account) == (provider == .gmail && !clientId.isEmpty))
    }

    @Test("Connecting an account gives the assistant its calendar with the account's own, and disconnecting takes both", arguments: ["", "example-assistant"])
    func connecting(clientId: String) async throws {
        let manager = AccountManager.shared, before = manager.assistantClientId
        defer { manager.assistantClientId = before }
        manager.assistantClientId = clientId
        var account = Account(emailAddress: "sam@example.com", displayName: "Sam", provider: .gmail)
        account.id = "assistant-switch-connect-\(UUID().uuidString)"
        account.calendarOnly = true
        try await manager.connectAccount(account)
        #expect(await manager.calendarProviders[account.id] is GoogleCalendarProvider)
        let assistant = await manager.assistantCalendars[account.id]
        #expect((assistant != nil) == !clientId.isEmpty)
        if let assistant {
            #expect(assistant.provider.connection.calls.accountId == account.id, "its calls count for this account")
            #expect(await manager.calendar(ofChangeTo: account.id, neverWaits: true) is GoogleAssistantCalendarProvider)
        }
        // What an older version queued was confirmed for the account's own calendar.
        #expect(await manager.calendar(ofChangeTo: account.id, neverWaits: false) is GoogleCalendarProvider)

        await manager.disconnectAccount(account)
        #expect(await manager.calendarProviders[account.id] == nil)
        #expect(await manager.assistantCalendars[account.id] == nil)
        #expect(await manager.calendar(ofChangeTo: account.id, neverWaits: true) == nil)
    }

    @Test("With the sign-in every tool asks Google's server for assistants, and the account's own calendar gets no request", arguments: Tool.allCases)
    func signedIn(_ tool: Tool) async throws {
        try await Self.with("in-\(tool)") { f in
            Self.confirm(f.chat)
            let said = try await Self.run(tool, f, chat: f.chat)
            #expect(await f.ownCalls.isEmpty)
            #expect(!f.server.sent.isEmpty)
            #expect(!said.contains("\"error\"") && !said.contains("could not be read"), "\(said)")
            #expect(f.writes(tool) == (tool.isChange ? (tool == .deleteDates ? 2 : 1) : 0))
            #expect(f.chat.cards.count == (tool.isChange ? 1 : 0))
            #expect(!said.contains(Self.onScreen) && !"\(f.server.sent)".contains(Self.onScreen), "a tapped event's details left the screen")
            #expect(try await Self.isQueueEmpty(f))
            if !tool.isChange { #expect(said.contains("Planning"), "\(said)") }
        }
    }

    @Test("Without the sign-in neither calendar gets a request, and the assistant hears why", arguments: Tool.allCases, [true, false])
    func signedOut(_ tool: Tool, inChat: Bool) async throws {
        try await Self.with("out-\(tool)-\(inChat)", signedIn: false) { f in
            f.chat.onCard = { Self.answer($0, $0.signIn == nil) }
            let said = try await Self.run(tool, f, chat: inChat ? f.chat : nil)
            #expect(await f.ownCalls.isEmpty)
            #expect(f.server.sent.isEmpty)
            #expect(try await Self.isQueueEmpty(f))
            #expect(f.chat.cards.map(\.action) == (inChat ? [.assistantSignIn] : []))
            if tool.isChange {
                #expect(said.contains("The assistant isn't connected to Google Calendar. Nothing was changed."), "\(said)")
            } else {
                #expect(said.contains("the assistant isn't signed in to Google"), "\(said)")
            }
        }
    }

    @Test("A sign-in given in the chat lets the same request go on", arguments: [Tool.list, .create])
    func signsInFirst(_ tool: Tool) async throws {
        try await Self.with("first-\(tool)", signedIn: false) { f in
            let signIn: AssistantSignInRequest.SignIn = { _ in
                try f.signIn()
                return [.calendar, .mail]
            }
            let account = try #require(await AccountManager.shared.assistantCalendars[f.id]?.account)
            Self.confirm(f.chat)
            #expect(await AssistantSignInRequest.shared.ensure(.calendar, account: account, forChange: tool.isChange, via: f.chat, signIn: signIn))
            _ = try await Self.run(tool, f, chat: f.chat)
            #expect(!f.server.sent.isEmpty)
            #expect(f.chat.cards.map(\.action) == [.assistantSignIn] + (tool.isChange ? [.calendarEventCreate] : []))
        }
    }

    @Test("A list says how often an event repeats, from one read of its series, and that it repeats when that fails",
          arguments: [Tool.list, .search], [true, false])
    func listedSeries(_ tool: Tool, seriesIsReadable: Bool) async throws {
        try await Self.with("listed-\(tool)", seriesIsReadable: seriesIsReadable) { f in
            let said = try await Self.run(tool, f, chat: f.chat)
            let mark = seriesIsReadable ? #"Planning (↻ {"freq":"WEEKLY"})"# : "Planning (↻)\t"
            #expect(said.components(separatedBy: mark).count == 3, "\(said)")
            #expect(f.server.tools == ["list_calendars", "list_events", "get_event"])
        }
    }

    @Test("A series Google would ask the user about first isn't read: no question comes up, and nothing is answered",
          arguments: [Tool.list, .search, .readById, .readByTime])
    func noQuestionForARule(_ tool: Tool) async throws {
        let answers: @Sendable (Google.Server.Call) -> String? = {
            $0.tool == "get_event" && $0.arguments["eventId"] == .string(Self.series) ? Google.question : nil
        }
        try await Self.with("no-question-\(tool)", answers: answers) { f in
            // A question that comes up all the same is closed, so that the test ends and says so.
            f.chat.onCard = { $0.stop() }
            let said = try await Self.run(tool, f, chat: f.chat, event: "\(Self.series)_0")
            #expect(said.contains("Planning (↻)\t") || said.contains("recurring: yes"), "\(said)")
            #expect(!said.contains("freq"), "\(said)")
            #expect(f.chat.cards.isEmpty)
            #expect(f.server.sent.count { $0.arguments["eventId"] == .string(Self.series) } == 1 && f.choices.isEmpty)
        }
    }

    @Test("An opened date of a series says how often it repeats, and that it repeats when the series can't be read",
          arguments: [Tool.readById, .readByTime], [true, false])
    func openedDate(_ tool: Tool, seriesIsReadable: Bool) async throws {
        try await Self.with("opened-\(tool)", seriesIsReadable: seriesIsReadable) { f in
            let said = try await Self.run(tool, f, chat: f.chat, event: "\(Self.series)_0")
            // Read by time, the single event at the same time is shown too, and it doesn't repeat.
            #expect(said.components(separatedBy: "recurring: yes").count == 2, "\(said)")
            #expect(said.contains(#"recurrence: {"freq":"WEEKLY"}"#) == seriesIsReadable, "\(said)")
        }
    }

    // MARK: - What the app's card says after the tap

    enum Ending: String, CaseIterable, Sendable { case made, refused, lost }

    /// The card's heading and its line, as the user reads them.
    static func shows(_ card: Confirmation) -> [String] {
        let view = ActionConfirmationCard(confirmation: card)
        return [view.headerText, card.responseState.failureReason ?? view.resultText]
    }

    @Test("From the tap until it is known how it ended, the card says that Google is asked, and never that it was made",
          arguments: Tool.changes, Ending.allCases)
    func underWay(_ tool: Tool, _ ending: Ending) async throws {
        try await Self.with("under-way-\(tool)-\(ending)") { f in
            var question = "", atTheTap: [String] = []
            f.chat.onCard = { card in
                if ending != .made {
                    f.server.http.register(path: "calendarmcp.googleapis.com/mcp/v1", method: "POST") { _ in
                        .status(ending == .refused ? 400 : 503)
                    }
                }
                question = Self.shows(card)[0]
                Self.answer(card, true)
                atTheTap = Self.shows(card)
            }
            _ = try await Self.run(tool, f, chat: f.chat)
            #expect(question.hasSuffix("?") && atTheTap == [question, "Asking Google…"], "\(atTheTap)")
            let card = try #require(f.chat.cards.first)
            switch ending {
            case .made: #expect(card.responseState.outcome == nil && !Self.shows(card)[0].hasSuffix("?"), "\(Self.shows(card))")
            case .refused: #expect(card.responseState.failureReason != nil && Self.shows(card)[0].hasPrefix("Failed to "), "\(Self.shows(card))")
            case .lost where tool == .deleteDates:
                // The second one isn't sent while nobody knows about the first.
                #expect(Self.shows(card) == ["Delete not confirmed", "1 of 2 events was not deleted. 1 couldn't be confirmed."])
            case .lost: #expect(Self.shows(card) == [question, AccountManager.cantTellReason], "\(Self.shows(card))")
            }
        }
    }

    @Test("The card of an account with no server of its own for the assistant keeps its words", arguments: [Tool.create, .edit])
    func otherAccountsCard(_ tool: Tool) async throws {
        try await Self.with("own-card-\(tool)") { f in
            await AccountManager.shared.setAssistantCalendarForTesting(accountId: f.id, nil)
            await f.own.answer(writes: nil, reads: CalendarNeverWaitsTests.event("event-1"))
            await f.own.setCreateResult(CalendarNeverWaitsTests.event("event-1"))
            await f.own.setUpdateResult(CalendarNeverWaitsTests.event("event-1"))
            var atTheTap: String?
            f.chat.onCard = { card in
                Self.answer(card, true)
                atTheTap = card.responseState.outcome ?? "its own words"
            }
            _ = try await Self.run(tool, f, chat: f.chat)
            #expect(atTheTap == "its own words" && f.chat.cards.first?.responseState.outcome == nil)
            #expect(f.server.sent.isEmpty)
        }
    }

    @Test("A card tapped after its request was stopped says that nothing was changed", arguments: Tool.changes)
    func tappedTooLate(_ tool: Tool) async throws {
        try await Self.with("too-late-\(tool)") { f in
            let shown = Mutex(false)
            f.chat.onCard = { _ in shown.withLock { $0 = true } }
            let request = Task { try await Self.run(tool, f, chat: f.chat) }
            for _ in 0..<500 where !shown.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            let card = try #require(f.chat.cards.first)
            request.cancel()
            _ = try? await request.value
            Self.answer(card, true)
            #expect(Self.shows(card)[0].hasPrefix("Not ") && Self.says(card) == "Nothing was changed.", "\(Self.shows(card))")
            #expect(f.writes(tool) == 0)
        }
    }

    // MARK: - Google's question

    @Test("Google's question comes after the app's card, and the change is made with the tap", arguments: Tool.changes)
    func allowed(_ tool: Tool) async throws {
        try await Self.with("allow-\(tool)", asks: true) { f in
            Self.confirm(f.chat)
            let said = try await Self.run(tool, f, chat: f.chat)
            let count = tool == .deleteDates ? 2 : 1
            #expect(said.contains("successfully"), "\(said)")
            #expect(f.chat.cards.map { $0.question != nil } == [false] + Array(repeating: true, count: count))
            #expect(f.choices == Array(repeating: "ALLOW_ONCE", count: count))
            #expect(f.writes(tool) == 2 * count, "one question and one answer for each change")
            let google = try #require(f.chat.cards.last)
            #expect(google.calendarEvents.map(\.title) == ["Planning"])
            #expect(["The event was created.", "The event was changed.", "The event was deleted."].contains(Self.says(google)))
            #expect(f.chat.cards.first?.responseState.outcome == nil)
            #expect(f.chat.cards.allSatisfy { ["Created ", "Edited ", "Deleted "].contains(where: Self.shows($0)[0].hasPrefix) }, "\(f.chat.cards.map(Self.shows))")
            #expect(await f.ownCalls.isEmpty)
            #expect(try await Self.isQueueEmpty(f))
        }
    }

    @Test("A new or changed event is shown whole on the app's own card first; Google's card and the request to Google are about the same",
          arguments: [Tool.create, .edit], [true, false])
    func ownCardComesFirst(_ tool: Tool, accepts: Bool) async throws {
        try await Self.with("own-\(tool)-\(accepts)", asks: true) { f in
            Self.confirm(f.chat)
            if !accepts { f.chat.onCard = { Self.answer($0, false) } }
            let start = Google.start.addingTimeInterval(3_600), end = Google.end.addingTimeInterval(3_600)
            let guests = JSONValue.array([.dictionary(["email": .string("kim@example.com")])])
            _ = try await Self.run(tool, f, chat: f.chat, edit: [
                "title": .string("Review"), "description": .string("Bring the slides"), "start_iso": .string(Google.clock(start)),
                "end_iso": .string(Google.clock(end)), "timezone": .string(Google.zone.identifier),
                tool == .create ? "attendees" : "add_attendees": guests,
            ])
            #expect(f.chat.cards.map { $0.question != nil } == (accepts ? [false, true] : [false]))
            #expect(f.writes(tool) == (accepts ? 2 : 0), "nothing goes to Google before the yes")
            let shown = try #require(f.chat.cards.first?.calendarEvents.first)
            let asked = try #require(f.chat.cards.last?.calendarEvents.first)
            #expect("\(shown)" == "\(asked)", "title, times, changes, guests, notes and time zone")
            #expect(shown.notes == "Bring the slides" && shown.timeZoneId == Google.zone.identifier)
            #expect((shown.attendees + shown.changes).contains { $0.contains("kim@example.com") }, "\(shown)")
            if tool == .create {
                #expect(shown.title == "Review" && shown.startDate == start && shown.endDate == end)
            } else {
                // The card of a change shows the event as it is, and each new value in a line of its own.
                #expect(shown.changes.starts(with: ["title → Review", "start → \(Google.clock(start))", "end → \(Google.clock(end))"]), "\(shown.changes)")
            }
            guard accepts else { return }
            let sent = try #require(f.server.sent.first { $0.tool == tool.write }).arguments
            #expect(sent["summary"] == .string("Review") && sent["description"] == .string("Bring the slides"))
            #expect(sent["startTime"] == .string(Google.clock(start)) && sent["endTime"] == .string(Google.clock(end)))
            #expect(sent["timeZone"] == .string(Google.zone.identifier))
            #expect(sent[tool == .create ? "attendees" : "addedAttendees"] == guests)
        }
    }

    @Test("A moved event stays in its own time zone, unless another is named", arguments: ["event-1", Self.series], [nil, "America/New_York"])
    func movedEventKeepsItsZone(_ event: String, named: String?) async throws {
        let own = "America/Toronto"
        try await Self.with("own-zone-\(event)-\(named == nil)", answers: { call in
            guard call.tool == "get_event", case .string(let id)? = call.arguments["eventId"] else { return nil }
            let whole = id == Self.series ? Google.event(id, more: #","recurrence":["RRULE:FREQ=WEEKLY"]"#) : id == "event-1" ? Google.event() : Self.occurrence(0)
            return Google.content(whole.replacingOccurrences(of: Google.zone.identifier, with: own))
        }) { f in
            Self.confirm(f.chat)
            let clock = TimeZone(identifier: named ?? Google.zone.identifier)!, moved = Google.start.addingTimeInterval(3_600)
            var edit: [String: JSONValue] = [
                "start_iso": .string(EKEventStoreHelper.toNaiveISO(moved, timeZone: clock)), "end_iso": .string(EKEventStoreHelper.toNaiveISO(moved.addingTimeInterval(1_800), timeZone: clock)),
            ]
            if let named { edit["timezone"] = .string(named) }
            if event == Self.series { edit["which_ones"] = .string("every_one") }
            let said = try await Self.run(.edit, f, chat: f.chat, event: event, edit: edit)
            let sent = try #require(f.server.sent.first { $0.tool == "update_event" }, "\(said)").arguments
            #expect(sent["timeZone"] == .string(named ?? own), "\(sent)")
            #expect(sent["startTime"] == .string(EKEventStoreHelper.toNaiveISO(moved, timeZone: TimeZone(identifier: named ?? own)!)), "\(sent)")
        }
    }

    @Test("A series is not put in a time zone where it is on another date, and the answer says how to give it that time")
    func seriesOnAnotherDateInTheZoneNamed() async throws {
        let kiritimati = try #require(TimeZone(identifier: "Pacific/Kiritimati")), moved = Google.start.addingTimeInterval(3_600)
        let weekday = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"][Calendar(identifier: .gregorian).dateComponents(in: Google.zone, from: Google.start).weekday! - 1]
        try await Self.with("other-date", answers: { call in
            guard call.tool == "get_event", call.arguments["eventId"] == .string(Self.series) else { return nil }
            return Google.content(Google.event(Self.series, more: #","recurrence":["RRULE:FREQ=WEEKLY;BYDAY=\#(weekday)"]"#))
        }) { f in
            Self.confirm(f.chat)
            let start = EKEventStoreHelper.toNaiveISO(moved, timeZone: kiritimati)
            #expect(start.prefix(10) != EKEventStoreHelper.toNaiveISO(moved, timeZone: Google.zone).prefix(10))
            let said = try await Self.run(.edit, f, chat: f.chat, event: Self.series, edit: [
                "start_iso": .string(start), "timezone": .string(kiritimati.identifier), "which_ones": .string("every_one"),
            ])
            #expect(said.contains(CalendarSeriesScope.otherDateInNamedZone(kiritimati, own: Google.zone)), "\(said)")
            #expect(!f.server.sent.contains { $0.tool == "update_event" }, "\(f.server.sent)")
        }
    }

    @Test("A new time for every meeting is not taken from one that was moved by hand")
    func seriesNamedAtAMovedMeeting() async throws {
        let place = Google.start.addingTimeInterval(7 * 86_400), now = place.addingTimeInterval(7_200)
        let moved = Self.occurrence(1, start: now)
        try await Self.with("moved-meeting", answers: { call in
            call.tool == "list_events" ? Google.content(#"{"events":[\#(Self.occurrence(0)),\#(moved)]}"#) : nil
        }) { f in
            Self.confirm(f.chat)
            let said = try await Self.run(.edit, f, chat: f.chat, event: Self.series, edit: [
                "recurrence_id": .string(Google.clock(now)), "which_ones": .string("every_one"),
                "start_iso": .string(Google.clock(now.addingTimeInterval(3_600))), "end_iso": .string(Google.clock(now.addingTimeInterval(5_400))),
            ])
            #expect(said.contains(CalendarSeriesScope.namesMovedOccurrence(place: Google.clock(place))), "\(said)")
            #expect(f.chat.cards.isEmpty && !f.server.sent.contains { $0.tool == "update_event" }, "\(f.server.sent)")
        }
    }

    @Test("\"Don't allow\" changes nothing, and Google hears it once", arguments: Tool.changes)
    func refused(_ tool: Tool) async throws {
        try await Self.with("deny-\(tool)", asks: true) { f in
            Self.confirm(f.chat, google: "DENY_ONCE")
            let said = try await Self.run(tool, f, chat: f.chat)
            let count = tool == .deleteDates ? 2 : 1
            #expect(said.contains("Nothing was changed.") && said.contains("cancelled"), "\(said)")
            #expect(f.chat.cards.map(Self.says) == Array(repeating: "Nothing was changed.", count: count + 1))
            #expect(f.chat.cards.allSatisfy { Self.shows($0)[0].hasPrefix("Not ") }, "\(f.chat.cards.map(Self.shows))")
            for _ in 0..<300 where f.choices.count < count { try await Task.sleep(for: .milliseconds(10)) }
            #expect(f.choices == Array(repeating: "DENY_ONCE", count: count))
            #expect(try await Self.isQueueEmpty(f))
        }
    }

    @Test("When the answer to \"Allow once\" is lost, both cards go on asking, and say that it can't be told; after a refusal both say so",
          arguments: [503, 400])
    func failsAfterTheTap(status: Int) async throws {
        try await Self.with("after-tap-\(status)", asks: true) { f in
            f.chat.onCard = { card in
                guard let question = card.question else { return Self.answer(card, true) }
                f.server.http.register(path: "calendarmcp.googleapis.com/mcp/v1", method: "POST") { _ in .status(status) }
                card.choose(question.choices[0])
            }
            _ = try await Self.run(.create, f, chat: f.chat)
            try #require(f.chat.cards.count == 2)
            let shown = f.chat.cards.map(Self.shows)
            if status == 503 {
                #expect(shown == Array(repeating: ["Create this event?", AccountManager.cantTellReason], count: 2))
            } else {
                #expect(shown[0][0] == "Failed to create this event" && shown[1] == ["Not created", "Nothing was changed."], "\(shown)")
            }
        }
    }

    @Test("A change that can't be queued after the tap is told as not made on the card that was tapped", arguments: [false, true])
    func notQueued(atGoogle: Bool) async throws {
        try await Self.with("not-queued-\(atGoogle)", asks: true) { f in
            let pool = f.pool
            f.chat.onCard = { card in
                if (card.question != nil) == atGoogle {
                    do {
                        try pool.write { db in
                            try db.execute(sql: """
                                CREATE TRIGGER refuse_calendar_rows BEFORE INSERT ON pendingCalendarOperation
                                BEGIN SELECT RAISE(ABORT, 'test: the row is refused'); END
                                """)
                        }
                    } catch { Issue.record(error) }
                }
                if let question = card.question { card.choose(question.choices[0]) } else { Self.answer(card, true) }
            }
            _ = try? await Self.run(.create, f, chat: f.chat)
            #expect(f.chat.cards.count == (atGoogle ? 2 : 1))
            #expect(f.chat.cards.last.map(Self.shows) == ["Not created", "Nothing was changed."])
            #expect(f.writes(.create) == (atGoogle ? 1 : 0), "only the request Google asked about went out")
        }
    }

    @Test("Of two dates, the one the user allows is deleted and the other is named as not deleted")
    func oneOfTwo() async throws {
        try await Self.with("one-of-two", asks: true) { f in
            let asked = Mutex(0)
            f.chat.onCard = { card in
                guard let question = card.question else { return Self.answer(card, true) }
                let first = asked.withLock { $0 += 1; return $0 == 1 }
                card.choose(question.choices[first ? 0 : 1])
            }
            let said = try await Self.run(.deleteDates, f, chat: f.chat)
            #expect(said.contains(": deleted") && said.contains("NOT deleted (the user said no, or gave no answer)"), "\(said)")
            #expect(Self.shows(try #require(f.chat.cards.first)) == ["Deleted 1 of 2 events", "1 of 2 events was deleted. 1 was not deleted."],
                    "the user's no is no failure")
        }
    }

    /// How the deletes of one card ended, in its order.
    enum End: Sendable {
        case deleted, declined, refused, gone, fullMailbox, open
        var outcome: CalendarOpOutcome {
            switch self {
            case .deleted: .success(createdRealId: nil)
            case .declined: .declined
            case .refused: .permanentFailure(reason: "Exchange Calendar HTTP 400 (ErrorInvalidRequest)", onCard: "The calendar refused the change.")
            case .gone: .permanentFailure(reason: "event not found on server", onCard: "The event no longer exists.")
            case .fullMailbox: .permanentFailure(reason: "Nothing was changed. The mailbox is full.")
            case .open: .unknown(reason: AccountManager.notShownYetReason)
            }
        }
    }

    @Test("The card for several dates counts how its deletes ended, and gives the calendar's own reason once", arguments: [
        ([End.deleted, .refused, .open], "Deleted 1 of 3 events",
         "1 of 3 events was deleted. 1 was not deleted. 1 couldn't be confirmed. The calendar refused the change."),
        ([.deleted, .deleted, .declined], "Deleted 2 of 3 events", "2 of 3 events were deleted. 1 was not deleted."),
        ([.deleted, .refused, .refused], "Deleted 1 of 3 events",
         "1 of 3 events was deleted. 2 were not deleted. The calendar refused the change."),
        ([.deleted, .fullMailbox], "Deleted 1 of 2 events", "1 of 2 events was deleted. 1 was not deleted."),
        ([.deleted, .open], "Deleted 1 of 2 events", "1 of 2 events was deleted. 1 couldn't be confirmed."),
        ([.declined, .open, .open], "Delete not confirmed", "1 of 3 events was not deleted. 2 couldn't be confirmed."),
        ([.declined, .gone], "Not deleted", "The events were not deleted. The event no longer exists."),
        ([.refused, .refused], "Failed to delete 2 events", "The calendar refused the change."),
        ([.refused, .gone], "Failed to delete 2 events", "The calendar refused the change. The event no longer exists."),
        ([.fullMailbox, .fullMailbox], "Failed to delete 2 events", "Nothing was changed. The mailbox is full."),
        ([.open, .open], "Delete 2 events?", AccountManager.notShownYetReason),
    ] as [([End], String, String)])
    func countOnTheCard(ends: [End], heading: String, text: String) async throws {
        let chat = Chat()
        chat.onCard = { Self.answer($0, true) }
        let event = Confirmation.CalendarEventDetail(
            eventId: "event-1", calendarId: "primary", title: "Planning", startDate: Google.start, endDate: Google.end, isAllDay: false)
        let (_, state) = await Confirmation.awaitConfirmation(
            action: .calendarEventDelete, calendarEvents: ends.map { _ in event }, via: chat)
        ConfirmedCalendarChange.tell(state, ends.map(\.outcome))
        #expect(Self.shows(try #require(chat.cards.first)) == [heading, text])
    }

    enum Interruption: CaseIterable, Sendable { case stopped, signedOut, otherSignIn, removedFromAccount }

    @Test("A tap on \"Allow once\" sends nothing when the request or the sign-in it belongs to is gone", arguments: Interruption.allCases)
    func interrupted(_ interruption: Interruption) async throws {
        try await Self.with("gone-\(interruption)", asks: true) { f in
            let running = Mutex<Task<String, Error>?>(nil)
            f.chat.onCard = { card in
                guard let question = card.question else { return Self.answer(card, true) }
                card.choose(question.choices[0])
                switch interruption {
                case .stopped: running.withLock { $0?.cancel() }
                case .signedOut: try? ProviderCredentialStore.shared.removeAssistantSignIn(accountId: f.id)
                case .otherSignIn: try? f.signIn()
                case .removedFromAccount: try? ProviderCredentialStore.shared.remove(accountId: f.id)
                }
            }
            let task = Task { try await Self.run(.create, f, chat: f.chat) }
            running.withLock { $0 = task }
            let said = try await task.value
            #expect(f.choices.isEmpty)
            #expect(said.contains("Nothing was changed"), "\(said)")
            let google = try #require(f.chat.cards.last)
            #expect(google.question != nil)
            #expect(Self.shows(google)[0] == "Not created" && Self.says(google).hasPrefix("Nothing was changed"), "\(Self.shows(google))")
            #expect(try await Self.isQueueEmpty(f))
        }
    }

    @Test("Google's open question and the user's choice are never written down")
    func neverStored() async throws {
        try await Self.with("stored", asks: true) { f in
            let connection = try #require(await AccountManager.shared.assistantCalendars[f.id]?.provider.connection)
            guard case .asks(let open) = try await connection.start(.createEvent, arguments: [:]) else {
                Issue.record("Google didn't ask")
                return
            }
            let seen = Mutex<[String]>([])
            let pool = f.pool
            f.server.http.register(path: "calendarmcp.googleapis.com/mcp/v1", method: "POST") { _ in
                let rows = (try? pool.read { db in try PendingCalendarOperation.fetchAll(db).map { "\($0)" } }) ?? []
                seen.withLock { $0 += rows }
                return .status(503)
            }
            let op = CalendarNeverWaitsTests.op(.create, account: f.id)
            _ = try await AccountManager.shared.makeCalendarChanges([op], timeoutSeconds: 1, send: .answer(open, choice: "ALLOW_ONCE"))
            let rows = seen.withLock { $0 } + (try await Self.rows(f).map { "\($0)" })
            #expect(!rows.isEmpty, "control: the change is a row while it is sent")
            #expect(!rows.contains { $0.contains("state-1") || $0.contains("ALLOW_ONCE") })
        }
    }

    @Test("A question that comes when nobody waits any more ends the change as not made")
    func askedTooLate() async throws {
        try await Self.with("late", asks: true) { f in
            try await AccountManager.shared.queueCalendarOperations([CalendarNeverWaitsTests.op(.create, account: f.id)])
            await AccountManager.shared.drainCalendarQueue()
            for _ in 0..<300 where try await Self.rows(f).contains(where: { $0.failureKind == nil }) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(try await Self.rows(f).map(\.failureKind) == [.notShown])
            #expect(f.choices.isEmpty)
        }
    }

    // MARK: - Errors

    @Test("What each error means for a change", arguments: [
        (GoogleAssistantError.signInNeeded, true, false), (.permissionMissing(.calendar), true, false), (.declined, true, true),
        (.cannotAsk, true, true), (.refused(400), true, true), (.refused(403), true, true), (.refused(429), true, false),
        (.refused(-32602), true, true), (.refused(408), false, false), (.refused(409), false, false), (.refused(500), false, false),
        (.refused(-32603), false, false), (.usedUp(.calendar, until: Date()), true, false), (.toolFailed, false, true), (.unreadableAnswer, false, true),
    ])
    func errors(_ error: GoogleAssistantError, nothingChanged: Bool, lasting: Bool) {
        let ended = AccountManager.nothingChanged(error)
        #expect((ended != nil) == nothingChanged)
        #expect(ended?.reason.hasPrefix("Nothing was changed") != false)
        #expect(error.isLasting == lasting)
        if error == .refused(429) { #expect(ended?.reason == "Nothing was changed, because Google takes no more requests from TabMail right now.") }
    }

    @Test("A change that can't be read back for good ends at the second reading; one that may still be read waits", arguments: [true, false])
    func unreadable(lasting: Bool) async throws {
        try await Self.with("unreadable-\(lasting)") { f in
            f.server.http.register(path: "calendarmcp.googleapis.com/mcp/v1", method: "POST") { _ in
                lasting ? .json(raw: #"{"jsonrpc":"2.0","id":1,"result":\#(Google.failure("Something went wrong"))}"#) : .status(503)
            }
            let outcome = try await AccountManager.shared.makeCalendarChanges([CalendarNeverWaitsTests.op(.delete, account: f.id)], timeoutSeconds: 1)
            #expect(outcome.allSatisfy(CalendarNeverWaitsTests.isUnknown), "\(outcome)")
            for _ in 0..<3 { await AccountManager.shared.drainCalendarQueue() }
            #expect(try await Self.rows(f).map(\.failureKind) == [lasting ? .unclear : nil])
            #expect(f.server.http.recordedCalls().count { String(decoding: $0.body ?? Data(), as: UTF8.self).contains("delete_event") } == 1)
        }
    }

    @Test("When Google doesn't give the account's address, a new event whose answer was lost can't be told, and is sent once")
    func noAddressAfterALostAnswer() async throws {
        try await Self.with("no-address", address: { throw GoogleAssistantError.unreadableAnswer }) { f in
            f.server.http.register(path: "calendarmcp.googleapis.com/mcp/v1", method: "POST") { request in
                let body = String(decoding: request.body ?? Data(), as: UTF8.self)
                if body.contains("create_event") { return .status(503) }
                return .json(raw: #"{"jsonrpc":"2.0","id":1,"result":\#(Google.content(#"{"events":[]}"#))}"#)
            }
            let outcome = try await AccountManager.shared.makeCalendarChanges([CalendarNeverWaitsTests.op(.create, account: f.id)], timeoutSeconds: 1)
            #expect(outcome.allSatisfy(CalendarNeverWaitsTests.isUnknown), "\(outcome)")
            for _ in 0..<3 { await AccountManager.shared.drainCalendarQueue() }
            #expect(try await Self.rows(f).map(\.failureKind) == [.unclear], "never as not made")
            #expect(f.server.http.recordedCalls().count { String(decoding: $0.body ?? Data(), as: UTF8.self).contains("create_event") } == 1)
        }
    }

    // MARK: - A new time for a whole series

    @Test("The card says how many dates a new time of the whole series resets")
    func resetNote() async throws {
        let weeks = [Self.occurrence(0), Self.occurrence(1), Self.occurrence(2, title: "Planning (moved)"),
                     Self.occurrence(3, start: Google.start.addingTimeInterval(3 * 7 * 86_400 + 3_600))]
        let server = Google.Server { _, _ in Google.content(#"{"events":[\#(weeks.joined(separator: ",")),\#(Google.event())]}"#) }
        defer { server.http.close() }
        func series(_ recurrence: String) throws -> GCalEvent {
            try JSONDecoder().decode(GCalEvent.self, from: Data(Google.event(Self.series, more: #","recurrence":\#(recurrence)"#).utf8))
        }
        func note(_ recurrence: String) async throws -> String {
            await server.provider.resetNote("other", calendarId: "primary", seriesId: Self.series, series: try series(recurrence))
        }
        let line = CalendarToolHelpers.exceptionsResetNote
        // Six dates by the rule: two as the series has them, two changed, two deleted.
        #expect(try await note(#"["RRULE:FREQ=WEEKLY;COUNT=6"]"#) == line + " In the next 12 months: 4.")
        #expect(server.tools == ["list_events"])
        // Not to be counted from one rule: the line stands without a number, and nothing is asked.
        #expect(try await note(#"["RRULE:FREQ=WEEKLY;COUNT=6","EXDATE;VALUE=DATE:20300101"]"#) == line)
        #expect(server.tools == ["list_events"])
        #expect(await MockCalendarProvider().resetNote("other", calendarId: "primary", seriesId: "x", series: try series("[]")) == "other")
    }

    @Test("The edit tool's card has that number", arguments: [false, true])
    func resetNoteOnTheCard(becomesAllDay: Bool) async throws {
        try await Self.with("reset-\(becomesAllDay)") { f in
            var changes: [String] = []
            f.chat.onCard = { card in
                changes = card.calendarEvents.flatMap(\.changes)
                Self.answer(card, false)
            }
            var edit: [String: JSONValue] = ["which_ones": .string("every_one"), "timezone": .string(Google.zone.identifier)]
            if becomesAllDay {
                edit["all_day"] = .bool(true)
                edit["start_iso"] = .string(Google.day(0))
                edit["end_iso"] = .string(Google.day(1))
            } else {
                edit["start_iso"] = .string(Google.clock(Google.start.addingTimeInterval(1_800)))
                edit["end_iso"] = .string(Google.clock(Google.end.addingTimeInterval(1_800)))
            }
            let said = try await Self.run(.edit, f, chat: f.chat, event: Self.series, edit: edit)
            #expect(changes.contains { $0.hasPrefix(CalendarToolHelpers.exceptionsResetNote + " In the next 12 months: ") }, "\(changes) \(said)")
            #expect(f.writes(.edit) == 0)
        }
    }

    @Test("Opening the choice of calendars in Settings makes the assistant read the list again")
    func settingsReadTheListAgain() async throws {
        try await Self.with("picker") { f in
            func reads() -> Int { f.server.tools.count { $0 == "list_calendars" } }
            let provider = try #require(await AccountManager.shared.assistantCalendars[f.id]).provider
            for _ in 0..<2 { _ = try await provider.listCalendars() }
            #expect(reads() == 1)
            await CalendarPickerModel(resolveBackends: { [] }).loadData()
            _ = try await provider.listCalendars()
            #expect(reads() == 2)
        }
    }

    // MARK: - Source

    /// The account's own calendars are for what the user does without the assistant. Two uses in the tools' folder
    /// are that: the choice in the dispatcher, and the details of an event the user taps.
    @Test("No tool takes a calendar past the dispatcher, or the details of an event the user tapped")
    func source() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TabMail/Services/AI/Tools")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && !$0.lastPathComponent.hasPrefix("CalendarProviderDispatch") }
        #expect(files.contains { $0.lastPathComponent == "CalendarEventCreateTool.swift" }, "control: the folder is the tools'")
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for past in [".calendarProviders", "CalendarProviderDispatch.resolve()", "CalendarProviderDispatch.resolve(db:", "CalendarProviderDispatch.resolveAll()",
                         "makeCalendarChanges(", ".resolveEventDetail("] {
                #expect(!code.contains(past), "\(file.lastPathComponent) uses \(past)")
            }
        }
    }
}
