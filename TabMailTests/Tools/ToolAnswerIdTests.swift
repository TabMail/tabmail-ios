/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import Foundation
import Synchronization
import Testing
@testable import TabMail

/// The assistant knows an email, an event, a contact and a template by a number (`ChatIdTranslator`). A tool's answer
/// names it by that number too.
@Suite("Tool answers name an item by its number", .serialized, .processGlobalState)
struct ToolAnswerIdTests {
    /// Every tool of the app that can be given the number of an email, an event, a contact or a template: a new one in
    /// these families is called too, and needs its argument for the number in `goneItem`. The ones left out are given none.
    static let tools = ToolRegistry.makeDefaultTools().map(\.name).filter { name in
        ["email_", "attachment_", "calendar_event_", "contacts_", "template_"].contains { name.hasPrefix($0) }
            && !["email_search", "email_compose", "calendar_event_create", "contacts_add", "contacts_search", "template_create",
                 "template_search"].contains(name)
    }

    /// The app's own tool; the address book and the template marketplace answer without the device and the network.
    private static func tool(_ name: String) -> (any AgentTool)? {
        let gone: @Sendable (String) throws -> CNContact = { _ in throw CNError(.recordDoesNotExist) }
        switch name {
        case "contacts_delete":
            var tool = ContactDeleteTool()
            tool.requestAccess = { true }
            tool.fetch = gone
            return tool
        case "contacts_edit":
            var tool = ContactEditTool()
            tool.requestAccess = { true }
            tool.fetch = gone
            return tool
        case "template_read":
            var tool = TemplateReadTool()
            tool.validToken = { .noSession }
            return tool
        case "template_download":
            return TemplateDownloadTool(fetch: { _ in .failure("Marketplace returned error: 404") })
        default:
            return ToolRegistry.makeDefaultTools().first { $0.name == name }
        }
    }

    @Test("The answer for an item that is gone names it by its number only", arguments: tools)
    func goneItem(_ name: String) async throws {
        await DemoModeStore.shared._resetForTests()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: directory) }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let parts = ["account-of-the-item", "Folder of the item", "item-4711"]
        let number = await ChatIdTranslator.shared.toNumericId(
            MessageIdentity.headerId(accountId: parts[0], folderPath: parts[1], messageId: parts[2]))
        let tool = try #require(Self.tool(name))

        let output = try await tool.execute(
            arguments: ["unique_id": .int(number), "unique_ids": .array([.int(number)]), "event_id": .string("\(number)"),
                        "contact_id": .string("\(number)"), "template_id": .int(number), "enabled": .bool(true),
                        "name": .string("New name"), "title": .string("New title"), "request": .string("Say Friday works")],
            invocation: .noninteractive)
        let answer = await ChatIdTranslator.shared.processToolOutputForLLM(output)

        #expect(!answer.isEmpty, "control: the tool answers")
        for part in parts {
            #expect(!answer.contains(part), "\(name): \(answer)")
        }
        if ["email_reply", "email_forward", "calendar_event_edit", "calendar_event_delete"].contains(name) {
            let named = answer.contains("id \(number) ") || answer.contains("id '\(number)'")
            #expect(named, "\(answer)")
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
    }

    /// A template tool whose answer names the template, and where the template is.
    enum NamesATemplate: String, CaseIterable, Sendable {
        case read, readInMarketplace, edit, toggle, share

        @MainActor
        func run(_ number: JSONValue) async throws -> String {
            let found = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            switch self {
            case .read, .readInMarketplace:
                var tool = TemplateReadTool()
                tool.validToken = { .success("test-token") }
                tool.send = { _ in (Data(#"{"template":{"name":"Thanks","instructions":["Be brief"],"example_reply":"Thank you."}}"#.utf8), found) }
                return try await tool.execute(arguments: ["template_id": number])
            case .edit:
                return try await TemplateEditTool().execute(
                    arguments: ["template_id": number, "name": .string("Many thanks")], invocation: CardAnswerSink(accept: true).invocation)
            case .toggle:
                return try await TemplateToggleTool().execute(arguments: ["template_id": number, "enabled": .bool(true)])
            case .share:
                var tool = TemplateShareTool()
                tool.validToken = { .success("test-token") }
                tool.send = { _ in (Data(#"{"status":"pending_review"}"#.utf8), found) }
                return try await tool.execute(arguments: ["template_id": number], invocation: CardAnswerSink(accept: true).invocation)
            }
        }
    }

    @Test("The template_id of a template tool's answer works in the next call", arguments: NamesATemplate.allCases)
    @MainActor
    func nextCallOnATemplate(_ first: NamesATemplate) async throws {
        let store = PromptStore.shared
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        DemoModeStore.shared._resetForTests()
        let saved = store.templates
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            store.applySyncedTemplates(saved)
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
        let own = UUID().uuidString
        let isLocal = first != .readInMarketplace
        store.applySyncedTemplates(isLocal ? [ReplyTemplate(id: own, name: "Thanks", exampleReply: "Thank you.")] : [])
        // Another item has the first number, so a fixed 1 fails.
        _ = await ChatIdTranslator.shared.toNumericId(UUID().uuidString)
        let number = await ChatIdTranslator.shared.toNumericId(own)

        let answer = await ChatIdTranslator.shared.processToolOutputForLLM(try await first.run(.int(number)))
        let given = try JSONDecoder().decode([String: JSONValue].self, from: Data(answer.utf8))["template_id"]
        #expect(given?.wholeNumber == number, "\(answer)")
        #expect(!answer.contains(own), "\(answer)")

        let next = try #require(given)
        if isLocal {
            _ = try await TemplateToggleTool().execute(arguments: ["template_id": next, "enabled": .bool(false)])
            let isOn = store.templates.first { $0.id == own }?.enabled
            #expect(isOn == false, "the next call turned the template off")
        } else {
            let asked = Mutex("")
            _ = try await TemplateDownloadTool(fetch: { id in
                asked.withLock { $0 = id }
                return .failure("not downloaded here")
            }).execute(arguments: ["template_id": next])
            #expect(asked.withLock { $0 } == own, "the next call asked the marketplace for this template")
        }
        await ChatIdTranslator.shared.reloadFromDBForTesting()
    }

    /// A day whose occurrences, as the calendar lists them, don't tell which one a date means.
    struct UnclearDay: Sendable, CustomTestStringConvertible {
        let calendar: AccountProvider
        let starts: [String]
        var zone = "UTC"
        let says: String
        var testDescription: String { "\(calendar): \(says)" }
    }
    private static let day = String(GraphFixture.naive(GraphFixture.start).prefix(10))
    static let unclearDays = [
        UnclearDay(calendar: .gmail, starts: ["\(day)T09:00:00Z", "\(day)T15:00:00Z"], says: "matched 2 occurrences"),
        UnclearDay(calendar: .gmail, starts: ["soon"], says: "Could not interpret the start time"),
        UnclearDay(calendar: .outlook, starts: ["\(day)T09:00:00.0000000", "\(day)T15:00:00.0000000"], says: "matched 2 occurrences"),
        UnclearDay(calendar: .outlook, starts: ["soon"], says: "Could not interpret the start time"),
        UnclearDay(calendar: .outlook, starts: ["\(day)T09:00:00.0000000"], zone: "Nowhere Time", says: "unrecognized timezone"),
    ]

    @Test("A date that names no one occurrence is refused without the calendar's own ids", arguments: unclearDays)
    func unclearOccurrence(_ unclear: UnclearDay) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        func json(_ value: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        func time(_ start: String) -> [String: Any] { ["dateTime": start, "timeZone": unclear.zone] }
        let google = unclear.calendar == .gmail
        let series: [String: Any] = google
            ? ["id": "own-series", "summary": "Standup", "status": "confirmed", "recurrence": ["RRULE:FREQ=DAILY"],
               "start": ["dateTime": "\(Self.day)T09:00:00Z", "timeZone": "UTC"], "end": ["dateTime": "\(Self.day)T09:30:00Z", "timeZone": "UTC"]]
            : GraphFixture.event(id: "own-series", recurring: true)
        let listed = unclear.starts.enumerated().map { ["id": "own-occurrence-\($0.offset)", "start": time($0.element)] as [String: Any] }
        http.register(path: "/events/own-series", response: .json(raw: try json(series)))
        http.register(path: "/events/own-series/instances", response: .json(raw: try json([google ? "items" : "value": listed])))
        let provider: any CalendarProvider = google
            ? GoogleCalendarProvider(accessToken: { _ in "test-token" }, session: http.session)
            : ExchangeCalendarProvider(mailbox: "calendar@example.com", accessToken: { _ in "test-token" }, session: http.session)

        var reason = ""
        do {
            _ = try await provider.occurrence(calendarId: "primary", eventId: "own-series", recurrenceId: Self.day, recurrenceIdZone: .gmt)
        } catch CalendarProviderError.notSupported(let words) {
            reason = words
        }
        #expect(reason.contains(unclear.says), "\(reason)")
        #expect(!reason.contains("own-"), "\(reason)")
    }
}
