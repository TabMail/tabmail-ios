/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Contacts
import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// The assistant saves a contact, changes the knowledge base or turns on web search only after the user accepts a card
/// that shows all of it (ADR-IOS-024). A reminder is saved without one, and the chat shows what was saved.
@MainActor
@Suite("The assistant asks before it saves", .serialized, .processGlobalState)
struct AskBeforeSavingTests {
    let store = PromptStore.shared
    static let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")

    private func quiet() {
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        DemoModeStore.shared._resetForTests()
    }

    /// Runs `body` with a tag of its own, and removes every line that holds it after.
    private func withTag(_ body: (String) async throws -> Void) async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        do { try await body(tag) } catch {
            await PromptStoreTestCleanup.remove(tag: tag, from: store)
            throw error
        }
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    private func lines(_ tag: String) -> [String] {
        PromptStore.storedSnapshot(.kb).text.components(separatedBy: "\n").filter { $0.contains(tag) }
    }

    private func seed(_ line: String, values: PrivacyValues = .empty) async {
        let outcome = await store.edit("seed") { hold in
            try hold.editText(.kb) { PrivacyEncodedText(text: $0.text + "\n" + line, values: $0.values.merging(values)) }
        }
        #expect(outcome == .saved, "control: seeded")
    }

    // MARK: - Knowledge base, adding

    @Test("kb_add saves only once the user accepts, and the card shows the whole entry")
    func addWaitsForTheCard() async throws {
        try await withTag { tag in
            let statement = tag + " " + String(repeating: "likes short replies ", count: 40) + "end"
            var whileAsked: [String]?
            let sink = AnsweringSink(accept: true) { whileAsked = lines(tag) }
            let result = try await KBAddTool().execute(arguments: ["statement": .string(statement)], invocation: sink.invocation)
            #expect(result == "Added to knowledge base.")
            #expect(whileAsked == [], "nothing is saved while the card is up")
            #expect(sink.cards.map(\.action) == [.knowledgeAdd])
            #expect(lines(tag) == ["- [Pinned] \(statement)."])
            #expect(sink.cards.first?.text?.text == "[Pinned] \(statement).", "the card shows what is stored")
        }
    }

    @Test("kb_add declined, or with no chat to ask in, saves nothing", arguments: [true, false])
    func addDeclined(hasChat: Bool) async throws {
        try await withTag { tag in
            let sink = AnsweringSink(accept: false)
            await #expect(throws: ToolDeclinedError.self) {
                try await KBAddTool().execute(arguments: ["statement": .string(tag)], invocation: hasChat ? sink.invocation : .noninteractive)
            }
            #expect(sink.cards.count == (hasChat ? 1 : 0))
            #expect(lines(tag).isEmpty)
        }
    }

    @Test("kb_add of an entry already there asks nothing")
    func addDuplicateAsksNothing() async throws {
        try await withTag { tag in
            await seed("- [Pinned] \(tag) fact.")
            let sink = AnsweringSink(accept: true)
            let result = try await KBAddTool().execute(arguments: ["statement": .string("\(tag) FACT")], invocation: sink.invocation)
            #expect(result.contains("No change"))
            #expect(sink.cards.isEmpty)
            #expect(lines(tag).count == 1)
        }
    }

    @Test("A hidden value is stored as its id, and the card shows the value")
    func addShowsTheValue() async throws {
        try await withTag { tag in
            let sink = AnsweringSink(accept: true)
            let invocation = sink.invocation.with(forwardedArguments: nil, stored: [
                "statement": PrivacyEncodedText(text: "\(tag) gate [CODE_k3m9q2x7wd]", values: PrivacyValues([Self.gate])),
            ])
            _ = try await KBAddTool().execute(arguments: ["statement": .string("\(tag) gate 731904")], invocation: invocation)
            #expect(sink.cards.first?.text?.text == "[Pinned] \(tag) gate 731904.")
            #expect(lines(tag) == ["- [Pinned] \(tag) gate [CODE_k3m9q2x7wd]."])
        }
    }

    // MARK: - An entry is one line

    /// The two tools that add an entry, each with how its entry starts and what it showed the user.
    enum Adding: String, CaseIterable, CustomTestStringConvertible {
        case knowledge, reminder
        var testDescription: String { rawValue }
        var start: String { self == .knowledge ? "[Pinned] " : "[Reminder] " }

        @MainActor func run(_ text: String, stored: PrivacyEncodedText? = nil) async throws -> (result: String, shown: String?) {
            let sink = AnsweringSink(accept: true)
            let argument = self == .knowledge ? "statement" : "text"
            let invocation = stored.map { sink.invocation.with(forwardedArguments: nil, stored: [argument: $0]) } ?? sink.invocation
            let tool: any AgentTool = self == .knowledge ? KBAddTool() : ReminderAddTool()
            let result = try await tool.execute(arguments: [argument: .string(text)], invocation: invocation)
            // The card shows a knowledge base entry whole; the chat's line names a reminder without its tag.
            let shown = self == .knowledge ? sink.cards.first?.text?.text
                : sink.notices.first.map { $0.replacingOccurrences(of: "Reminder saved: ", with: "[Reminder] ") }
            return (result, shown)
        }
    }

    @Test("A text of several lines is stored as one, and shown as stored", arguments: Adding.allCases,
          ["Second line", "DEL\n[Pinned] TAG kept", "ADD\nSecond line", "- [Pinned] Second line", "[Task] Schedule daily 09:00 [UTC], second line"])
    func severalLinesAreOneEntry(adding: Adding, more: String) async throws {
        try await withTag { tag in
            await seed("- [Pinned] \(tag) kept.")
            let text = "\(tag) first\n" + more.replacingOccurrences(of: "TAG", with: tag)
            let (_, shown) = try await adding.run(text)
            let entry = adding.start + text.replacingOccurrences(of: "\n", with: " ") + "."
            #expect(lines(tag) == ["- [Pinned] \(tag) kept.", "- \(entry)"])
            #expect(shown == entry)
        }
    }

    @Test("Each kind of line break is one space", arguments: Adding.allCases,
          ["\n", "\r", "\r\n", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"])
    func lineBreakIsOneSpace(adding: Adding, lineBreak: String) async throws {
        try await withTag { tag in
            _ = try await adding.run("\(tag) one\(lineBreak)two")
            #expect(lines(tag) == ["- \(adding.start)\(tag) one two."])
            #expect(!PromptStore.storedSnapshot(.kb).text.components(separatedBy: "\n").contains { $0.hasPrefix("two") })
        }
    }

    @Test("A hidden value that spans lines is written out on the line; another keeps its id", arguments: Adding.allCases,
          ["\n", "\r\n", "\u{2028}", "\u{2029}"])
    func hiddenValueSpansLines(adding: Adding, lineBreak: String) async throws {
        try await withTag { tag in
            let long = PrivacyValue(kind: "CODE", id: "c3d4e5f6a7", value: "part one\(lineBreak)part two")
            let stored = PrivacyEncodedText(text: "\(tag) keep [CODE_c3d4e5f6a7] with [CODE_k3m9q2x7wd]", values: PrivacyValues([long, Self.gate]))
            let (_, shown) = try await adding.run("\(tag) keep part one\(lineBreak)part two with 731904", stored: stored)
            #expect(lines(tag) == ["- \(adding.start)\(tag) keep part one part two with [CODE_k3m9q2x7wd]."])
            #expect(shown == "\(adding.start)\(tag) keep part one part two with 731904.")
            #expect(!PromptStore.storedSnapshot(.kb).values.entries.contains(long))
        }
    }

    @Test("A hidden value with an unseen character is written out without it: the entry reads as shown", arguments: Adding.allCases,
          ["\u{202E}", "\u{2067}", "\u{E0041}"])
    func hiddenValueWithAnUnseenCharacter(adding: Adding, unseen: String) async throws {
        try await withTag { tag in
            let value = PrivacyValue(kind: "CODE", id: "c3d4e5f6a7", value: "48\(unseen)2193")
            let stored = PrivacyEncodedText(text: "\(tag) code [CODE_c3d4e5f6a7] or [CODE_k3m9q2x7wd]", values: PrivacyValues([value, Self.gate]))
            let (_, shown) = try await adding.run("\(tag) code 48\(unseen)2193 or 731904", stored: stored)
            #expect(lines(tag) == ["- \(adding.start)\(tag) code 482193 or [CODE_k3m9q2x7wd]."])
            #expect(shown == "\(adding.start)\(tag) code 482193 or 731904.")
            #expect(!PromptStore.storedSnapshot(.kb).values.entries.contains(value))
        }
    }

    /// The shared vectors' hidden values that span lines (private keys and parts of them): written out on the entry's
    /// line, each is found again by the filter every request goes through.
    @Test("A key written out on the line is hidden again when the entry is sent", arguments: Adding.allCases)
    func writtenOutKeyIsHiddenInRequests(adding: Adding) async throws {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let keys = try #require(root["detection"] as? [[String: Any]])
            .flatMap { $0["detections"] as? [[String: Any]] ?? [] }
            .compactMap { $0["original"] as? String }
            .filter { $0.contains("\n") }
        #expect(keys.count >= 7)
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        for key in keys {
            try await withTag { tag in
                let value = PrivacyValue(kind: "PASSWORD", id: "c3d4e5f6a7", value: key)
                let stored = PrivacyEncodedText(text: "\(tag) [PASSWORD_c3d4e5f6a7]", values: PrivacyValues([value]))
                _ = try await adding.run("\(tag) \(key)", stored: stored)
                let entry = try #require(lines(tag).first)
                let parts = key.components(separatedBy: "\n").filter { $0.hasPrefix("MII") }
                #expect(!parts.isEmpty && parts.allSatisfy { entry.contains($0) })
                let sent = try #require(filter.filter(texts: [entry], context: PrivacyFilterContext(config: config)).texts.first)
                #expect(sent.contains(tag))
                for part in parts { #expect(!sent.contains(part.prefix(12))) }
            }
        }
    }

    private final class BundleToken {}

    @Test("Marks that turn the text around and tag characters are dropped", arguments: Adding.allCases)
    func unseenCharactersAreDropped(adding: Adding) async throws {
        try await withTag { tag in
            let (_, shown) = try await adding.run("\(tag) a\u{202A}b\u{202E}c\u{2066}d\u{2069}e\u{E0041}f\u{E007F}")
            #expect(lines(tag) == ["- \(adding.start)\(tag) abcdef."])
            #expect(shown == "\(adding.start)\(tag) abcdef.")
        }
    }

    @Test("Ordinary text is stored and shown as written", arguments: Adding.allCases, [
        "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645} \u{200F}(\u{6F3})", "family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} trip", "two  spaces",
    ])
    func ordinaryTextStays(adding: Adding, text: String) async throws {
        try await withTag { tag in
            let (_, shown) = try await adding.run("\(tag) \(text)")
            // Compared as scalars: Swift's == would pass a form with the same look.
            #expect(lines(tag).map { Array($0.unicodeScalars) } == [Array("- \(adding.start)\(tag) \(text).".unicodeScalars)])
            #expect(shown.map { Array($0.unicodeScalars) } == Array("\(adding.start)\(tag) \(text).".unicodeScalars))
        }
    }

    @Test("A text of unseen characters only is no text", arguments: Adding.allCases)
    func unseenCharactersOnlyAreNoText(adding: Adding) async throws {
        quiet()
        let before = PromptStore.storedSnapshot(.kb).text
        let (result, shown) = try await adding.run("\u{E0041}\n\u{202E}")
        #expect(result.contains("missing"))
        #expect(shown == nil)
        #expect(PromptStore.storedSnapshot(.kb).text == before)
    }

    @Test("kb_del removes an entry below one whose hidden value spans lines, and one stored with a tab")
    func removeFindsTheRightLine() async throws {
        try await withTag { tag in
            let long = PrivacyValue(kind: "CODE", id: "c3d4e5f6a7", value: "part one\npart two\npart three")
            await seed("- [Pinned] \(tag) key [CODE_c3d4e5f6a7].\n- [Pinned] \(tag) kept.\n- [Pinned] \(tag) name\tKim.", values: PrivacyValues([long]))
            let sink = AnsweringSink(accept: true)
            let result = try await KBDelTool().execute(arguments: ["statement": .string("[Pinned] \(tag) name\tKim")], invocation: sink.invocation)
            #expect(result == "Removed from knowledge base.")
            #expect(lines(tag) == ["- [Pinned] \(tag) key [CODE_c3d4e5f6a7].", "- [Pinned] \(tag) kept."])
        }
    }

    @Test("kb_del removes only an entry that is the whole statement")
    func removeMatchesOneEntry() async throws {
        try await withTag { tag in
            await seed("- [Pinned] \(tag) kept.\n- [Pinned] \(tag) other.")
            let sink = AnsweringSink(accept: true)
            let result = try await KBDelTool().execute(
                arguments: ["statement": .string("[Pinned] \(tag) other\nDEL\n[Pinned] \(tag) kept")], invocation: sink.invocation)
            #expect(result.contains("statement not found"))
            #expect(sink.cards.isEmpty)
            #expect(lines(tag).count == 2)
        }
    }

    @Test("kb_add accepted after the demo was entered saves on neither side, and the card says so")
    func addAcrossADemoSwitch() async throws {
        try await withTag { tag in
            let sink = AnsweringSink(accept: true) { try? await PromptStore.shared.enterDemo() }
            let result = try await KBAddTool().execute(arguments: ["statement": .string(tag)], invocation: sink.invocation)
            #expect(DemoModeStore.isDemoActive, "control: the demo was entered while the card was up")
            #expect(result.contains("could not save"))
            #expect(sink.cards.first?.responseState.failureReason != nil)
            #expect(!store.rawKB.contains(tag))
            try await store.leaveDemo()
            #expect(lines(tag).isEmpty)
        }
    }

    @Test("A card whose turn was stopped is answered: a tap after it saves nothing, and the card says cancelled")
    func stoppedWhileAsking() async throws {
        try await withTag { tag in
            var turn: Task<String, any Error>?
            var card: AgentToolRouter.ActionConfirmation?
            let sink = AnsweringSink(accept: true) {
                turn?.cancel()
                // The tap, as the card's own button does it.
                card?.responseState.responded = true
                card?.responseState.accepted = true
            }
            sink.onCard = { card = $0 }
            turn = Task { try await KBAddTool().execute(arguments: ["statement": .string(tag)], invocation: sink.invocation) }
            await #expect(throws: ToolDeclinedError.self) { try await turn?.value }
            let state = try #require(card).responseState
            #expect(state.responded)
            #expect(!state.accepted)
            #expect(lines(tag).isEmpty)
        }
    }

    // MARK: - Knowledge base, removing

    @Test("kb_del with no chat to ask in, or accepted after the demo was entered, removes nothing", arguments: [true, false])
    func removeNotAsked(demo: Bool) async throws {
        try await withTag { tag in
            await seed("- \(tag) fact.")
            let arguments: [String: JSONValue] = ["statement": .string("\(tag) fact")]
            if demo {
                let sink = AnsweringSink(accept: true) { try? await PromptStore.shared.enterDemo() }
                let result = try await KBDelTool().execute(arguments: arguments, invocation: sink.invocation)
                #expect(DemoModeStore.isDemoActive, "control: the demo was entered while the card was up")
                #expect(result.contains("could not save"))
                #expect(sink.cards.first?.responseState.failureReason != nil)
                try await store.leaveDemo()
            } else {
                await #expect(throws: ToolDeclinedError.self) { try await KBDelTool().execute(arguments: arguments, invocation: .noninteractive) }
            }
            #expect(lines(tag) == ["- \(tag) fact."])
        }
    }

    @Test("kb_del's card shows the entry itself, whatever words the assistant used, and only accepting removes it", arguments: [true, false])
    func removeShowsTheEntry(accept: Bool) async throws {
        try await withTag { tag in
            await seed("- \(tag) Gate Code is [CODE_k3m9q2x7wd].", values: PrivacyValues([Self.gate]))
            var whileAsked = 0
            let sink = AnsweringSink(accept: accept) { whileAsked = lines(tag).count }
            let arguments: [String: JSONValue] = ["statement": .string("\(tag) gate code IS 731904")]
            if accept {
                let result = try await KBDelTool().execute(arguments: arguments, invocation: sink.invocation)
                #expect(result == "Removed from knowledge base.")
            } else {
                await #expect(throws: ToolDeclinedError.self) { try await KBDelTool().execute(arguments: arguments, invocation: sink.invocation) }
            }
            #expect(whileAsked == 1)
            #expect(sink.cards.map(\.action) == [.knowledgeRemove])
            #expect(sink.cards.first?.text?.text == "\(tag) Gate Code is 731904.")
            #expect(lines(tag).count == (accept ? 0 : 1))
        }
    }

    @Test("An entry changed while the card was up stays: only what the card showed is removed")
    func removeOnlyWhatWasShown() async throws {
        try await withTag { tag in
            await seed("- \(tag) fact")
            let sink = AnsweringSink(accept: true) {
                _ = await PromptStore.shared.edit("changed meanwhile") { hold in
                    try hold.editText(.kb) { PrivacyEncodedText(text: $0.text.replacingOccurrences(of: "\(tag) fact", with: "\(tag) Fact."), values: $0.values) }
                }
            }
            let result = try await KBDelTool().execute(arguments: ["statement": .string("\(tag) fact")], invocation: sink.invocation)
            #expect(result.contains("statement not found"))
            #expect(sink.cards.first?.responseState.failureReason != nil)
            #expect(lines(tag) == ["- \(tag) Fact."])
        }
    }

    @Test("kb_del of nothing in the knowledge base asks nothing")
    func removeMissingAsksNothing() async throws {
        try await withTag { tag in
            let sink = AnsweringSink(accept: true)
            let result = try await KBDelTool().execute(arguments: ["statement": .string(tag)], invocation: sink.invocation)
            #expect(result.contains("statement not found"))
            #expect(sink.cards.isEmpty)
        }
    }

    // MARK: - Contacts

    private static let contact: [String: JSONValue] = [
        "name": .string("Someone Else"), "first_name": .string("Kim"), "last_name": .string("Lee"), "nickname": .string("Kimmy"),
        "email": .string("kim@example.com"), "second_email": .string("kim.lee@example.com"),
    ]

    /// `contacts_add` with an address book of the test's own; returns the tool and what it saved.
    private func contactTool(failing: Bool = false) throws -> (tool: ContactAddTool, saved: @Sendable () -> [String]) {
        final class Saved: Sendable { let names = Mutex<[String]>([]) }
        let saved = Saved()
        var tool = ContactAddTool(context: ToolContext(db: try DatabaseQueue(), translator: MockChatIdTranslator()))
        tool.requestAccess = { true }
        tool.save = { contact, _ in
            if failing { throw CocoaError(.fileWriteUnknown) }
            let fields = [contact.givenName, contact.familyName, contact.nickname] + contact.emailAddresses.map { $0.value as String }
            saved.names.withLock { $0.append(fields.joined(separator: "|")) }
        }
        tool.books = { [.init(id: "book-2", name: "Family", type: .local, isDefault: false)] }
        tool.savedBookId = { _ in "test-book" }
        return (tool, { saved.names.withLock { $0 } })
    }

    @Test("contacts_add saves only once the user accepts, and the card shows every field as saved")
    func contactWaitsForTheCard() async throws {
        quiet()
        let (tool, saved) = try contactTool()
        var whileAsked: [String]?
        let sink = AnsweringSink(accept: true) { whileAsked = saved() }
        let result = try await tool.execute(arguments: Self.contact, invocation: sink.invocation)
        #expect(result.contains("Contact created successfully."))
        #expect(result.contains("addressbook_id: test-book"))
        #expect(whileAsked == [], "nothing is saved while the card is up")
        #expect(saved() == ["Kim|Lee|Kimmy|kim@example.com|kim.lee@example.com"])
        #expect(sink.cards.map(\.action) == [.contactCreate])
        let shown = try #require(sink.cards.first?.contacts.first)
        #expect(shown.name == "Kim Lee", "the name saved, not the one overridden")
        #expect(shown.email == "kim@example.com")
        #expect(shown.changes == ["nickname: Kimmy", "other email: kim.lee@example.com"])
    }

    @Test("A contact is saved as its card shows it: one line a field, without unseen characters, in the address book named")
    func contactIsSavedAsShown() async throws {
        quiet()
        let (tool, saved) = try contactTool()
        let sink = AnsweringSink(accept: true)
        _ = try await tool.execute(arguments: [
            "first_name": .string("Kim\u{202E}"), "last_name": .string("Lee\nOffice"), "nickname": .string("K\u{2066}im"),
            "email": .string("kim\u{E0041}@example.com"), "second_email": .string("lee\u{202A}@example.com"), "addressbook_id": .string("book-2"),
        ], invocation: sink.invocation)
        #expect(saved() == ["Kim|Lee Office|Kim|kim@example.com|lee@example.com"])
        let shown = try #require(sink.cards.first?.contacts.first)
        #expect(shown.name == "Kim Lee Office")
        #expect(shown.email == "kim@example.com")
        #expect(shown.changes == ["nickname: Kim", "other email: lee@example.com", "address book: Family"])
    }

    @Test("contacts_add declined, or with no chat to ask in, saves nothing", arguments: [true, false])
    func contactDeclined(hasChat: Bool) async throws {
        quiet()
        let (tool, saved) = try contactTool()
        let sink = AnsweringSink(accept: false)
        await #expect(throws: ToolDeclinedError.self) {
            try await tool.execute(arguments: Self.contact, invocation: hasChat ? sink.invocation : .noninteractive)
        }
        #expect(sink.cards.count == (hasChat ? 1 : 0))
        #expect(saved().isEmpty)
    }

    @Test("A contact that could not be saved shows on its card, also when the demo was entered meanwhile", arguments: [true, false])
    func contactNotSaved(demo: Bool) async throws {
        quiet()
        let (tool, saved) = try contactTool(failing: !demo)
        let sink = AnsweringSink(accept: true) { if demo { try? await PromptStore.shared.enterDemo() } }
        let result = try await tool.execute(arguments: Self.contact, invocation: sink.invocation)
        if demo { try await store.leaveDemo() }
        #expect(demo ? result == DemoToolGuard.blockedMessage : result.contains("Failed to create contact"))
        #expect(sink.cards.first?.responseState.failureReason != nil)
        #expect(saved().isEmpty)
    }

    // MARK: - Web search

    /// `change_setting` for web search from `before` to `value`: the cards shown and the setting after.
    private func webSearch(from before: Bool, to value: JSONValue, accept: Bool) async throws -> (cards: [AgentToolRouter.ActionConfirmation], after: Bool, declined: Bool) {
        quiet()
        let key = AIService.webSearchEnabledKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(before, forKey: key)
        let sink = AnsweringSink(accept: accept) { #expect(!UserDefaults.standard.bool(forKey: key), "off while the card is up") }
        var declined = false
        do {
            _ = try await ChangeSettingTool().execute(
                arguments: ["setting": .string("privacy.web_search_enabled"), "value": value], invocation: sink.invocation)
        } catch is ToolDeclinedError { declined = true }
        return (sink.cards, UserDefaults.standard.bool(forKey: key), declined)
    }

    @Test("Turning web search on asks, and stays off when declined", arguments: [JSONValue.bool(true), .string("true")], [true, false])
    func webSearchOnAsks(value: JSONValue, accept: Bool) async throws {
        let (cards, after, declined) = try await webSearch(from: false, to: value, accept: accept)
        #expect(cards.map(\.action) == [.settingTurnOn])
        #expect(cards.first?.text?.title == "Web Search")
        #expect(cards.first?.text?.text == "Allow AI to search the web when answering")
        #expect(after == accept)
        #expect(declined == !accept)
    }

    @Test("Turning web search off, or on when it is on, asks nothing", arguments: [true, false])
    func webSearchOffAsksNothing(value: Bool) async throws {
        let (cards, after, _) = try await webSearch(from: true, to: .bool(value), accept: false)
        #expect(cards.isEmpty)
        #expect(after == value)
    }

    @Test("Web search stays off when the demo was entered while its card was up, and the card says so")
    func webSearchAcrossADemoSwitch() async throws {
        quiet()
        let key = AIService.webSearchEnabledKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        let sink = AnsweringSink(accept: true) { try? await PromptStore.shared.enterDemo() }
        let result = try await ChangeSettingTool().execute(
            arguments: ["setting": .string("privacy.web_search_enabled"), "value": .bool(true)], invocation: sink.invocation)
        let on = UserDefaults.standard.bool(forKey: key)
        try await store.leaveDemo()
        #expect(result == DemoToolGuard.blockedMessage)
        #expect(!on)
        #expect(sink.cards.first?.responseState.failureReason != nil)
    }

    // MARK: - Reminders

    @Test("A reminder is saved without a card, and the chat shows its text and date as saved; the same when removed")
    func reminderShowsWhatWasSaved() async throws {
        try await withTag { tag in
            let sink = AnsweringSink(accept: false)
            let arguments: [String: JSONValue] = ["text": .string("\(tag) call [Kim](https://example.com)"), "due_date": .string("2099/01/02"), "due_time": .string("09:30")]
            _ = try await ReminderAddTool().execute(arguments: arguments, invocation: sink.invocation)
            let zone = TimeZone.current.identifier
            let entry = "Due 2099/01/02 09:30 [\(zone)], \(tag) call [Kim](https://example.com)."
            #expect(lines(tag) == ["- [Reminder] \(entry)"])
            #expect(sink.notices == ["Reminder saved: \(entry)"])

            _ = try await ReminderAddTool().execute(arguments: arguments, invocation: sink.invocation)
            #expect(sink.notices.count == 1, "nothing was saved the second time")

            _ = try await ReminderDelTool().execute(arguments: ["text": .string("\(tag) call")], invocation: sink.invocation)
            #expect(lines(tag).isEmpty)
            #expect(sink.notices.last == "Reminder removed: \(entry)")
            #expect(sink.cards.isEmpty)
        }
    }

    // MARK: - On screen

    @Test("The line goes to the chat that asked, as the app's own")
    func noticeReachesTheChat() {
        let session = ChatPillState.shared.session(for: "test:notice:\(UUID().uuidString)")
        SessionUISink(session: session).deliverNotice("Reminder saved: call Kim.")
        #expect(session.chatMessages.map(\.content) == ["Reminder saved: call Kim."])
        #expect(session.chatMessages.first?.role == .notice)
    }

    private static let line = UIFont.preferredFont(forTextStyle: .caption2).lineHeight

    private static func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view.dynamicTypeSize(.large)).sizeThatFits(in: CGSize(width: CGFloat(320), height: CGFloat.greatestFiniteMagnitude)).height
    }

    private static func card(_ action: AgentToolRouter.ActionConfirmation.ActionType, text: String? = nil,
                             contact: AgentToolRouter.ActionConfirmation.ContactDetail? = nil) -> CGFloat {
        height(ActionConfirmationCard(confirmation: .init(
            action: action, emails: [], contacts: contact.map { [$0] } ?? [], calendarEvents: [], templates: [],
            text: text.map { .init(text: $0) }, onRespond: { _ in })))
    }

    @Test("Long text wraps whole on every card and in the chat's line")
    func longTextShowsWhole() {
        let long = String(repeating: "word ", count: 200)
        // 1000 characters at 320 points: well over 10 lines of small text.
        let least = 10 * Self.line
        for action in [AgentToolRouter.ActionConfirmation.ActionType.knowledgeAdd, .knowledgeRemove] {
            #expect(Self.card(action, text: long) - Self.card(action, text: "word") >= least, "\(action)")
        }
        for action in [AgentToolRouter.ActionConfirmation.ActionType.contactCreate, .contactEdit] {
            let short = Self.card(action, contact: .init(contactId: "", name: "a", email: "b", changes: ["c"]))
            #expect(Self.card(action, contact: .init(contactId: "", name: long, email: "b", changes: ["c"])) - short >= least, "name, \(action)")
            #expect(Self.card(action, contact: .init(contactId: "", name: "a", email: long, changes: ["c"])) - short >= least, "email, \(action)")
            #expect(Self.card(action, contact: .init(contactId: "", name: "a", email: "b", changes: [long])) - short >= least, "field, \(action)")
            #expect(Self.card(action, contact: .init(contactId: "", name: "a", email: "b", changes: ["c", "c"])) - short >= Self.line, "two equal fields")
        }
        let bubble = { (text: String) in Self.height(ChatBubble(message: ChatMessage(role: .notice, content: text, timestamp: Date()))) }
        #expect(bubble(long) - bubble("word") >= least)
    }
}
