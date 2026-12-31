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
            let sink = CardAnswerSink(accept: true) { whileAsked = lines(tag) }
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
            let sink = CardAnswerSink(accept: false)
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
            let sink = CardAnswerSink(accept: true)
            let result = try await KBAddTool().execute(arguments: ["statement": .string("\(tag) FACT")], invocation: sink.invocation)
            #expect(result.contains("No change"))
            #expect(sink.cards.isEmpty)
            #expect(lines(tag).count == 1)
        }
    }

    @Test("A hidden value is stored as its id, and the card shows the value")
    func addShowsTheValue() async throws {
        try await withTag { tag in
            let sink = CardAnswerSink(accept: true)
            let invocation = sink.invocation.with(forwardedArguments: nil, stored: [
                "statement": PrivacyEncodedText(text: "\(tag) gate [CODE_k3m9q2x7wd]", values: PrivacyValues([Self.gate])),
            ])
            _ = try await KBAddTool().execute(arguments: ["statement": .string("\(tag) gate 731904")], invocation: invocation)
            #expect(sink.cards.first?.text?.text == "[Pinned] \(tag) gate 731904.")
            #expect(lines(tag) == ["- [Pinned] \(tag) gate [CODE_k3m9q2x7wd]."])
        }
    }

    // MARK: - A saved text names nothing by the chat's number

    @Test("A text that points to an item by the chat's number is refused before anything is asked or saved, with what to write instead",
          arguments: Adding.allCases, [
            ("answer [Email](1)", "an email", "the email's subject"),
            ("answer `[email](12)` today", "an email", "the email's subject"),
            ("answer [Email](abc-def)", "an email", "the email's subject"),
            ("answer [\u{1F4E7} [Shop] Your order](tabmail://email/3)", "an email", "the email's subject"),
            ("answer (email 4)", "an email", "the email's subject"),
            ("prepare [Event](5)", "an event", "the event's title and day"),
            ("prepare [\u{1F4C5} Standup](tabmail://event/5)", "an event", "the event's title and day"),
            ("call [Contact](6)", "a contact", "the person's name"),
            ("call [\u{1F464} Kim](tabmail://contact/6)", "a contact", "the person's name"),
            ("use [Template](7)", "a template", "the template's name"),
            ("use [\u{1F4DD} Weekly](tabmail://template/7)", "a template", "the template's name"),
            ("answer unique_id 8", "item IDs", "the email's subject"),
            ("answer unique_id:8", "item IDs", "the email's subject"),
            ("answer unique_id8", "item IDs", "the email's subject"),
            ("answer message_ids = 8, 9", "item IDs", "the email's subject"),
            ("see event_id: a1b2", "item IDs", "the email's subject"),
            ("answer Unique_ID 8", "item IDs", "the email's subject"),
            ("call contact_id 6", "item IDs", "the email's subject"),
            ("use template_id: 7", "item IDs", "the email's subject"),
            ("look in calendar_id 2", "item IDs", "the email's subject"),
            ("look in addressbook_id 3", "item IDs", "the email's subject"),
            ("\u{56DE}\u{590D}unique_id 5\u{7684}\u{90AE}\u{4EF6}", "item IDs", "the email's subject"),
            ("answer \u{3010}Email\u{3011}(1)", "an email", "the email's subject"),
            ("answer [Email]\u{202C}(1)", "an email", "the email's subject"),
          ])
    func numbersOfTheChatAreRefused(adding: Adding, text: (saved: String, names: String, instead: String)) async throws {
        try await withTag { tag in
            let sink = CardAnswerSink(accept: true)
            let result = try await adding.run("\(tag) \(text.saved)", through: sink)
            #expect(result.contains("\"error\""))
            #expect(result.contains(text.names))
            #expect(result.contains("Call the tool again with \(text.instead)"))
            #expect(sink.cards.isEmpty, "nothing is asked")
            #expect(sink.notices.isEmpty, "the chat doesn't say it was saved")
            #expect(lines(tag).isEmpty, "nothing is saved")
        }
    }

    @Test("A refusal repeats nothing of the text", arguments: Adding.allCases,
          ["[Email](1)", "[Email](GATE)", "[GATE](tabmail://email/3)", "unique_id: GATE", "unique_id8", "(email 731904)"])
    func aRefusalRepeatsNothing(adding: Adding, pointer: String) async throws {
        try await withTag { tag in
            let sink = CardAnswerSink(accept: true)
            let written = "\(tag) gate GATE \(pointer)"
            let stored = PrivacyEncodedText(text: written.replacingOccurrences(of: "GATE", with: "[CODE_k3m9q2x7wd]"), values: PrivacyValues([Self.gate]))
            let result = try await adding.run(written.replacingOccurrences(of: "GATE", with: Self.gate.value), stored: stored, through: sink)
            #expect(result.contains("A saved text must not"))
            for part in [Self.gate.value, Self.gate.id, tag] {
                #expect(!result.contains(part))
            }
            #expect(sink.cards.isEmpty && sink.notices.isEmpty)
            #expect(lines(tag).isEmpty, "nothing is saved")
        }
    }

    @Test("A text of the same kind without a number is saved as written", arguments: Adding.allCases, [
        "answer the email Budget plan for spring from Alice",
        "read [Email](https://example.com/mail/1) and [Event](http://example.com/e?event_id=5)",
        "read https://example.com/e?a=1&event_id=5 and https://example.com/e?my_event_id=5",
        "read https://example.com/e?myevent_id=5 and https://example.com/e?a2event_id=5",
        "order number 42, ticket #42, room 7",
        "email me at 5, or email 2 people",
        "the unique_id column of the sheet",
        "ask Kim (contact 1) about [the plan](https://example.com/plan)",
    ])
    func ordinaryTextsAreSaved(adding: Adding, text: String) async throws {
        try await withTag { tag in
            _ = try await adding.run("\(tag) \(text)", through: CardAnswerSink(accept: true))
            #expect(lines(tag) == ["- \(adding.start)\(tag) \(text)."])
        }
    }

    @Test("A refused text is saved when it comes again with the subject", arguments: Adding.allCases)
    func theSecondTryIsSaved(adding: Adding) async throws {
        try await withTag { tag in
            let sink = CardAnswerSink(accept: true)
            _ = try await adding.run("\(tag) answer [Email](1)", through: sink)
            #expect(lines(tag).isEmpty)
            _ = try await adding.run("\(tag) answer the email Budget plan for spring", through: sink)
            #expect(lines(tag) == ["- \(adding.start)\(tag) answer the email Budget plan for spring."])
        }
    }

    // MARK: - An entry is one line

    /// The two tools that add an entry, each with how its entry starts and what it showed the user.
    enum Adding: String, CaseIterable, CustomTestStringConvertible {
        case knowledge, reminder
        var testDescription: String { rawValue }
        var start: String { self == .knowledge ? "[Pinned] " : "[Reminder] " }

        @MainActor func run(_ text: String, stored: PrivacyEncodedText? = nil) async throws -> (result: String, shown: String?) {
            let sink = CardAnswerSink(accept: true)
            let result = try await run(text, stored: stored, through: sink)
            // The card shows a knowledge base entry whole; the chat's line names a reminder without its tag.
            let shown = self == .knowledge ? sink.cards.first?.text?.text
                : sink.notices.first.map { $0.replacingOccurrences(of: "Reminder saved: ", with: "[Reminder] ") }
            return (result, shown)
        }

        @MainActor func run(_ text: String, stored: PrivacyEncodedText? = nil, through sink: CardAnswerSink) async throws -> String {
            let argument = self == .knowledge ? "statement" : "text"
            let invocation = stored.map { sink.invocation.with(forwardedArguments: nil, stored: [argument: $0]) } ?? sink.invocation
            let tool: any AgentTool = self == .knowledge ? KBAddTool() : ReminderAddTool()
            return try await tool.execute(arguments: [argument: .string(text)], invocation: invocation)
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

    /// What an AI request sends of a stored text and of a message that names the code again.
    private func sent(_ text: String, values: PrivacyValues) throws -> String {
        let exchange = try PrivacyEncodedInputTests.exchange()
        return try exchange.filter(texts: [PrivacyEncodedInputTests.stored(text, values.entries), .fresh("Please remember 482193.")]).texts.joined(separator: "\n")
    }

    @Test("A hidden value that spans lines or holds an unseen character stays hidden, and is kept as shown", arguments: Adding.allCases, [
        ("part one\npart two", "part one part two"), ("part one\r\npart two", "part one part two"),
        ("part one\u{2028}part two", "part one part two"), ("part one\u{2029}part two", "part one part two"),
        ("48\u{202E}2193", "482193"), ("48\u{2067}2193", "482193"), ("48\u{E0041}2193", "482193"),
    ])
    func hiddenValueStaysHidden(adding: Adding, value: (hidden: String, shown: String)) async throws {
        try await withTag { tag in
            // No word near it says "code": only its token keeps it out of a request.
            let old = PrivacyValue(kind: "CODE", id: "c3d4e5f6a7", value: value.hidden)
            let stored = PrivacyEncodedText(text: "\(tag) opens with [CODE_c3d4e5f6a7] or [CODE_k3m9q2x7wd]", values: PrivacyValues([old, Self.gate]))
            let (_, shown) = try await adding.run("\(tag) opens with \(value.hidden) or 731904", stored: stored)
            let id = try PrivacyKeyStore.current().id(kind: "CODE", value: Array(value.shown.utf16))
            #expect(lines(tag) == ["- \(adding.start)\(tag) opens with [CODE_\(id)] or [CODE_k3m9q2x7wd]."])
            #expect(shown.map { Array($0.unicodeScalars) } == Array("\(adding.start)\(tag) opens with \(value.shown) or 731904.".unicodeScalars))
            let values = PromptStore.storedSnapshot(.kb).values
            #expect(values.entries.contains(PrivacyValue(kind: "CODE", id: id, value: value.shown)))
            #expect(!values.entries.contains(old))
            let line = try #require(lines(tag).first)
            #expect(PrivacyStoredText.decode(line, values: values) == "- \(shown ?? "")")
            let request = try sent(line, values: values)
            #expect(request.contains(tag) && !request.contains(value.shown))
        }
    }

    @Test("An id written in capitals gets the new id too when its value spans lines", arguments: Adding.allCases, ["C3D4E5F6A7", "c3D4e5F6a7"])
    func idInCapitals(adding: Adding, written: String) async throws {
        try await withTag { tag in
            let old = PrivacyValue(kind: "CODE", id: "c3d4e5f6a7", value: "part one\npart two")
            let stored = PrivacyEncodedText(text: "\(tag) opens with [CODE_\(written)]", values: PrivacyValues([old]))
            let (_, shown) = try await adding.run("\(tag) opens with part one\npart two", stored: stored)
            let id = try PrivacyKeyStore.current().id(kind: "CODE", value: Array("part one part two".utf16))
            #expect(lines(tag) == ["- \(adding.start)\(tag) opens with [CODE_\(id)]."])
            #expect(shown == "\(adding.start)\(tag) opens with part one part two.")
        }
    }

    @Test("Two hidden values and a link in one entry each keep their place", arguments: Adding.allCases, [
        ("part\ntwo", "part two"), ("one\u{202E} part", "one part"), ("one\r\npart", "one part"),
    ])
    func severalHiddenValuesInOneEntry(adding: Adding, second: (hidden: String, shown: String)) async throws {
        try await withTag { tag in
            let stored = PrivacyEncodedText(text: "\(tag) [CODE_c3d4e5f6a7] then [CODE_d4e5f6a7b8] at [LINK_e5f6a7b8c9 example.com]", values: PrivacyValues([
                .init(kind: "CODE", id: "c3d4e5f6a7", value: "one\npart"), .init(kind: "CODE", id: "d4e5f6a7b8", value: second.hidden),
                .init(kind: "LINK", id: "e5f6a7b8c9", value: "https://example.com/a\u{2066}b"),
            ]))
            let (_, shown) = try await adding.run("\(tag) text", stored: stored)
            let key = try PrivacyKeyStore.current()
            let id = { (kind: String, value: String) in key.id(kind: kind, value: Array(value.utf16)) }
            let link = "https://example.com/ab"
            #expect(lines(tag) == ["- \(adding.start)\(tag) [CODE_\(id("CODE", "one part"))] then [CODE_\(id("CODE", second.shown))] at [LINK_\(id("LINK", link)) example.com]."])
            #expect(shown == "\(adding.start)\(tag) one part then \(second.shown) at \(link).")
            let line = try #require(lines(tag).first)
            #expect(PrivacyStoredText.decode(line, values: PromptStore.storedSnapshot(.kb).values) == "- \(shown ?? "")")
        }
    }

    /// The shared vectors' hidden values that span lines (private keys and parts of them), as a stored entry and in the
    /// clear on one line: the filter every request goes through sends no part of either.
    @Test("A key on one line is hidden when the entry is sent", arguments: Adding.allCases)
    func keyOnOneLineIsHiddenInRequests(adding: Adding) async throws {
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
                let values = PromptStore.storedSnapshot(.kb).values
                let clear = PrivacyStoredText.decode(entry, values: values)
                let parts = key.components(separatedBy: "\n").filter { $0.hasPrefix("MII") }
                #expect(!parts.isEmpty && parts.allSatisfy { clear.contains($0) && !entry.contains($0) })
                let requests = [try sent(entry, values: values),
                                try #require(filter.filter(texts: [clear], context: PrivacyFilterContext(config: config)).texts.first)]
                for request in requests {
                    #expect(request.contains(tag))
                    for part in parts { #expect(!request.contains(part.prefix(12))) }
                }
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
            let sink = CardAnswerSink(accept: true)
            let result = try await KBDelTool().execute(arguments: ["statement": .string("[Pinned] \(tag) name\tKim")], invocation: sink.invocation)
            #expect(result == "Removed from knowledge base.")
            #expect(lines(tag) == ["- [Pinned] \(tag) key [CODE_c3d4e5f6a7].", "- [Pinned] \(tag) kept."])
        }
    }

    @Test("kb_del finds an entry by its hidden value as the user first wrote it, on two lines, saved now or before",
          arguments: [true, false])
    func removeFindsAValueWrittenOnTwoLines(savedNow: Bool) async throws {
        try await withTag { tag in
            let stored = PrivacyEncodedText(text: "\(tag) opens with [CODE_c3d4e5f6a7]", values: PrivacyValues([
                .init(kind: "CODE", id: "c3d4e5f6a7", value: "part one\npart two")]))
            if savedNow {
                _ = try await Adding.knowledge.run("\(tag) opens with part one\npart two", stored: stored)
            } else {
                await seed("- [Pinned] \(stored.text).", values: stored.values)
            }
            #expect(lines(tag).count == 1, "control: saved")
            let sink = CardAnswerSink(accept: true)
            let result = try await KBDelTool().execute(
                arguments: ["statement": .string("[Pinned] \(tag) opens with part one\npart two")], invocation: sink.invocation)
            #expect(result == "Removed from knowledge base.")
            #expect(lines(tag).isEmpty)
        }
    }

    @Test("kb_del finds an entry named with a line break before or after it", arguments: [("", "\n"), ("\n", ""), ("\r\n- ", ".\r\n"), ("\u{202E}- ", ".\u{202C}")])
    func removeIgnoresLineBreaksAround(before: String, after: String) async throws {
        try await withTag { tag in
            await seed("- [Pinned] \(tag) likes tea.")
            let sink = CardAnswerSink(accept: true)
            let result = try await KBDelTool().execute(
                arguments: ["statement": .string("\(before)[Pinned] \(tag) likes tea\(after)")], invocation: sink.invocation)
            #expect(result == "Removed from knowledge base.")
            #expect(lines(tag).isEmpty)
        }
    }

    @Test("reminder_del finds a reminder by its hidden value as the user first wrote it, saved now or before",
          arguments: [true, false])
    func reminderFoundByAValueWrittenOnTwoLines(savedNow: Bool) async throws {
        try await withTag { tag in
            let stored = PrivacyEncodedText(text: "\(tag) opens with [CODE_c3d4e5f6a7]", values: PrivacyValues([
                .init(kind: "CODE", id: "c3d4e5f6a7", value: "part one\npart two")]))
            if savedNow {
                _ = try await Adding.reminder.run("\(tag) opens with part one\npart two", stored: stored)
            } else {
                await seed("- [Reminder] \(stored.text).", values: stored.values)
            }
            #expect(lines(tag).count == 1, "control: saved")
            _ = try await ReminderDelTool().execute(
                arguments: ["text": .string("\(tag) opens with part one\npart two\n")], invocation: CardAnswerSink(accept: nil).invocation)
            #expect(lines(tag).isEmpty)
        }
    }

    @Test("reminder_del removes only the one reminder its words name")
    func reminderRemovesOnlyTheOneNamed() async throws {
        try await withTag { tag in
            let (rent, water, other) = ("- [Reminder] \(tag) pay rent.", "- [Reminder] \(tag) pay rent and water.", "- [Reminder] \(tag) other.")
            await seed([rent, water, other].joined(separator: "\n"))
            let sink = CardAnswerSink(accept: nil)
            func remove(_ words: String) async throws -> String {
                try await ReminderDelTool().execute(arguments: ["text": .string("\(tag) \(words)")], invocation: sink.invocation)
            }
            #expect(try await remove("pay\nrent").contains("be more specific"))
            #expect(try await remove("call home").contains("No reminder found"))
            #expect(lines(tag) == [rent, water, other])
            #expect(sink.notices.isEmpty)

            _ = try await remove("other\n")
            #expect(lines(tag) == [rent, water])
            #expect(sink.notices == ["Reminder removed: \(tag) other."])
        }
    }

    @Test("An entry whose hidden value this device does not hold is found: not added again, and removed once accepted")
    func entryWithoutItsValueIsFound() async throws {
        try await withTag { tag in
            await seed("- [Pinned] \(tag) gate [CODE_k3m9q2x7wd].")
            let words = "\(tag) gate [CODE_k3m9q2x7wd]"
            let adding = CardAnswerSink(accept: true)
            let added = try await KBAddTool().execute(arguments: ["statement": .string(words)], invocation: adding.invocation)
            #expect(added.contains("No change"))
            #expect(adding.cards.isEmpty)
            #expect(lines(tag).count == 1)

            let removing = CardAnswerSink(accept: true)
            let removed = try await KBDelTool().execute(arguments: ["statement": .string("[Pinned] " + words)], invocation: removing.invocation)
            #expect(removed == "Removed from knowledge base.")
            #expect(removing.cards.map(\.action) == [.knowledgeRemove])
            #expect(lines(tag).isEmpty)
        }
    }

    /// What a person or a model may write in place of plain punctuation, and the plain form.
    nonisolated static let typedForms: [(typed: String, plain: String)] = [
        ("Kim\u{2019}s question", "Kim's question"), ("the \u{201C}blue\u{201D} form", "the \"blue\" form"),
        ("form\u{A0}7", "form 7"), ("wait\u{2026} then call", "wait... then call"),
    ]

    @Test("reminder_del finds a reminder typed with a curly apostrophe or a no-break space, by the same words or plain ones",
          arguments: typedForms, [true, false])
    func reminderFoundInItsTypedForm(form: (typed: String, plain: String), plainWords: Bool) async throws {
        try await withTag { tag in
            let other = "- [Reminder] \(tag) pay rent."
            await seed("- [Reminder] \(tag) \(form.typed).\n\(other)")
            #expect(lines(tag).count == 2, "control: both are there, one as typed")
            let sink = CardAnswerSink(accept: nil)
            _ = try await ReminderDelTool().execute(
                arguments: ["text": .string("\(tag) \(plainWords ? form.plain : form.typed)")], invocation: sink.invocation)
            #expect(lines(tag) == [other])
            #expect(sink.notices == ["Reminder removed: \(tag) \(form.typed)."], "the chat shows it as it was typed")
        }
    }

    @Test("kb_del finds an entry typed with a curly apostrophe or a no-break space, by the same words or plain ones",
          arguments: typedForms, [true, false])
    func entryFoundInItsTypedForm(form: (typed: String, plain: String), plainWords: Bool) async throws {
        try await withTag { tag in
            let other = "- [Pinned] \(tag) likes tea."
            await seed("- [Pinned] \(tag) \(form.typed).\n\(other)")
            #expect(lines(tag).count == 2, "control: both are there, one as typed")
            _ = try await KBDelTool().execute(
                arguments: ["statement": .string("[Pinned] \(tag) \(plainWords ? form.plain : form.typed)")],
                invocation: CardAnswerSink(accept: true).invocation)
            #expect(lines(tag) == [other])
        }
    }

    @Test("kb_del removes only an entry that is the whole statement")
    func removeMatchesOneEntry() async throws {
        try await withTag { tag in
            await seed("- [Pinned] \(tag) kept.\n- [Pinned] \(tag) other.")
            let sink = CardAnswerSink(accept: true)
            // Two entries at once, and words that are only the start of an entry.
            for statement in ["[Pinned] \(tag) other\nDEL\n[Pinned] \(tag) kept", "[Pinned] \(tag)"] {
                let result = try await KBDelTool().execute(arguments: ["statement": .string(statement)], invocation: sink.invocation)
                #expect(result.contains("statement not found"))
                #expect(sink.cards.isEmpty)
                #expect(lines(tag).count == 2)
            }
        }
    }

    @Test("kb_add accepted after the demo was entered saves on neither side, and the card says so")
    func addAcrossADemoSwitch() async throws {
        try await withTag { tag in
            let sink = CardAnswerSink(accept: true) { try? await PromptStore.shared.enterDemo() }
            let result = try await KBAddTool().execute(arguments: ["statement": .string(tag)], invocation: sink.invocation)
            #expect(DemoModeStore.isDemoActive, "control: the demo was entered while the card was up")
            #expect(result.contains("could not save"))
            #expect(sink.cards.first?.responseState.failureReason != nil)
            #expect(!store.rawKB.contains(tag))
            try await store.leaveDemo()
            #expect(lines(tag).isEmpty)
        }
    }

    @Test("A card whose turn was stopped is answered, tapped or not: nothing is saved, and the card says cancelled", arguments: [true, false])
    func stoppedWhileAsking(tapped: Bool) async throws {
        try await withTag { tag in
            var turn: Task<String, any Error>?
            var card: AgentToolRouter.ActionConfirmation?
            let sink = CardAnswerSink(accept: nil) {
                turn?.cancel()
                guard tapped else { return }
                // The tap, as the card's own button does it.
                card?.responseState.responded = true
                card?.responseState.accepted = true
                card?.onRespond(true)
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
                let sink = CardAnswerSink(accept: true) { try? await PromptStore.shared.enterDemo() }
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
            let sink = CardAnswerSink(accept: accept) { whileAsked = lines(tag).count }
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
            let sink = CardAnswerSink(accept: true) {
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
            let sink = CardAnswerSink(accept: true)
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
        tool.save = { contact, book in
            if failing { throw CocoaError(.fileWriteUnknown) }
            let fields = [contact.givenName, contact.familyName, contact.nickname] + contact.emailAddresses.map { $0.value as String }
                + [book ?? "default book"]
            saved.names.withLock { $0.append(fields.joined(separator: "|")) }
        }
        tool.books = { [.init(id: "book-1", name: "Work", type: .local, isDefault: true), .init(id: "book-2", name: "Family", type: .local, isDefault: false)] }
        tool.savedBookId = { _ in "test-book" }
        return (tool, { saved.names.withLock { $0 } })
    }

    @Test("contacts_add saves only once the user accepts, and the card shows every field as saved")
    func contactWaitsForTheCard() async throws {
        quiet()
        let (tool, saved) = try contactTool()
        var whileAsked: [String]?
        let sink = CardAnswerSink(accept: true) { whileAsked = saved() }
        let result = try await tool.execute(arguments: Self.contact, invocation: sink.invocation)
        #expect(result.contains("Contact created successfully."))
        #expect(result.contains("addressbook_id: test-book"))
        #expect(whileAsked == [], "nothing is saved while the card is up")
        #expect(saved() == ["Kim|Lee|Kimmy|kim@example.com|kim.lee@example.com|default book"])
        #expect(sink.cards.map(\.action) == [.contactCreate])
        #expect(sink.cards.first?.responseState.accepted == true, "an accepted card stays accepted")
        let shown = try #require(sink.cards.first?.contacts.first)
        #expect(shown.name == "Kim Lee", "the name saved, not the one overridden")
        #expect(shown.email == "kim@example.com")
        #expect(shown.changes == ["nickname: Kimmy", "other email: kim.lee@example.com"])
    }

    @Test("A contact is saved as its card shows it: one line a field, without unseen characters, in the address book named")
    func contactIsSavedAsShown() async throws {
        quiet()
        let (tool, saved) = try contactTool()
        let sink = CardAnswerSink(accept: true)
        _ = try await tool.execute(arguments: [
            "first_name": .string("Kim\u{202E}"), "last_name": .string("Lee\nOffice"), "nickname": .string("K\u{2066}im"),
            "email": .string("kim\u{E0041}@example.com"), "second_email": .string("lee\u{202A}@example.com"), "addressbook_id": .string("book-2"),
        ], invocation: sink.invocation)
        #expect(saved() == ["Kim|Lee Office|Kim|kim@example.com|lee@example.com|book-2"])
        let shown = try #require(sink.cards.first?.contacts.first)
        #expect(shown.name == "Kim Lee Office")
        #expect(shown.email == "kim@example.com")
        #expect(shown.changes == ["nickname: Kim", "other email: lee@example.com", "address book: Family"])
    }

    @Test("contacts_add declined, or with no chat to ask in, saves nothing", arguments: [true, false])
    func contactDeclined(hasChat: Bool) async throws {
        quiet()
        let (tool, saved) = try contactTool()
        let sink = CardAnswerSink(accept: false)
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
        let sink = CardAnswerSink(accept: true) { if demo { try? await PromptStore.shared.enterDemo() } }
        let result = try await tool.execute(arguments: Self.contact, invocation: sink.invocation)
        if demo { try await store.leaveDemo() }
        #expect(demo ? result == DemoToolGuard.blockedMessage : result.contains("Failed to create contact"))
        #expect(sink.cards.first?.responseState.failureReason != nil)
        #expect(saved().isEmpty)
    }

    /// The contact `contacts_edit` finds: before the card, and again after it (nil: gone).
    struct Found: Sendable {
        var first = "Kim", last = "Lee", nickname = "", emails = ["kim@example.com", "old@example.com"]
    }

    /// `contacts_edit` on one contact of the test's own; returns the tool and what it saved.
    private func editTool(failing: Bool = false, before: Found = Found(), after: Found? = Found())
        throws -> (tool: ContactEditTool, saved: @Sendable () -> [String]) {
        final class Saved: Sendable { let contacts = Mutex<[String]>([]); let reads = Mutex(0) }
        let saved = Saved()
        var tool = ContactEditTool(context: ToolContext(db: try DatabaseQueue(), translator: MockChatIdTranslator()))
        tool.requestAccess = { true }
        tool.fetch = { _ in
            let first = saved.reads.withLock { $0 += 1; return $0 == 1 }
            guard let found = first ? before : after else { throw CocoaError(.fileNoSuchFile) }
            let contact = CNMutableContact()
            contact.givenName = found.first
            contact.familyName = found.last
            contact.nickname = found.nickname
            contact.emailAddresses = found.emails.map { CNLabeledValue(label: CNLabelHome, value: $0 as NSString) }
            return contact
        }
        tool.update = { contact in
            if failing { throw CocoaError(.fileWriteUnknown) }
            let fields = [contact.givenName, contact.familyName, contact.nickname] + contact.emailAddresses.map { $0.value as String }
            saved.contacts.withLock { $0.append(fields.joined(separator: "|")) }
        }
        return (tool, { saved.contacts.withLock { $0 } })
    }

    @Test("A contact is changed as its card shows it: one line a field, without unseen characters")
    func contactIsChangedAsShown() async throws {
        quiet()
        let (tool, saved) = try editTool()
        let sink = CardAnswerSink(accept: true)
        _ = try await tool.execute(arguments: [
            "contact_id": .string("contact-a"), "first_name": .string("Kim\u{202E}my"), "last_name": .string("Lee\nOffice"), "nickname": .string("K\u{2066}im"),
            "email": .string("kimmy\u{E0041}@example.com"), "other_emails": .array([.string("lee\u{202A}@example.com"), .string("k\u{2067}@example.com")]),
        ], invocation: sink.invocation)
        #expect(sink.cards.first?.contacts.first?.changes == [
            "first name → Kimmy", "last name → Lee Office", "nickname → Kim", "email → kimmy@example.com",
            "other emails → lee@example.com, k@example.com",
        ])
        #expect(saved() == ["Kimmy|Lee Office|Kim|kimmy@example.com|lee@example.com|k@example.com"])
        #expect(sink.cards.first?.responseState.failureReason == nil)
    }

    @Test("A contact's card says when its other addresses are removed")
    func contactOtherAddressesRemoved() async throws {
        quiet()
        let (tool, saved) = try editTool()
        let sink = CardAnswerSink(accept: true)
        _ = try await tool.execute(arguments: ["contact_id": .string("contact-a"), "other_emails": .array([])], invocation: sink.invocation)
        #expect(sink.cards.first?.contacts.first?.changes == ["other emails → none"])
        #expect(saved() == ["Kim|Lee||kim@example.com"])
    }

    @Test("Removing other addresses a contact does not have is not on its card, and changes nothing")
    func contactWithOneAddressKeepsIt() async throws {
        quiet()
        let one = Found(emails: ["kim@example.com"])
        let (tool, saved) = try editTool(before: one, after: one)
        let sink = CardAnswerSink(accept: true)
        _ = try await tool.execute(arguments: ["contact_id": .string("contact-a"), "other_emails": .array([])], invocation: sink.invocation)
        #expect(sink.cards.first?.contacts.first?.changes == [])
        #expect(saved() == ["Kim|Lee||kim@example.com"])
    }

    @Test("A contact edited or gone while its card was up stays as it is, and the card says so",
          arguments: [Found(first: "Tim"), Found(last: "Lim"), Found(nickname: "K"), Found(emails: ["kim@example.com", "old@example.com", "new@example.com"]), nil])
    func contactEditedMeanwhile(after: Found?) async throws {
        quiet()
        let (tool, saved) = try editTool(after: after)
        let sink = CardAnswerSink(accept: true)
        let result = try await tool.execute(arguments: [
            "contact_id": .string("contact-a"), "first_name": .string("Kimmy"), "last_name": .string("Lee"),
        ], invocation: sink.invocation)
        #expect(result.contains(after == nil ? "no longer exists" : "edited meanwhile"))
        #expect(sink.cards.first?.responseState.failureReason != nil)
        #expect(saved().isEmpty)
    }

    @Test("A contact that could not be changed shows on its card, also when the demo was entered meanwhile", arguments: [true, false])
    func contactNotChanged(demo: Bool) async throws {
        quiet()
        let (tool, saved) = try editTool(failing: !demo)
        let sink = CardAnswerSink(accept: true) { if demo { try? await PromptStore.shared.enterDemo() } }
        let result = try await tool.execute(arguments: ["contact_id": .string("contact-a"), "nickname": .string("Kimmy")], invocation: sink.invocation)
        if demo { try await store.leaveDemo() }
        #expect(demo ? result == DemoToolGuard.blockedMessage : result.contains("Failed to update"))
        #expect(sink.cards.first?.responseState.failureReason != nil)
        #expect(saved().isEmpty)
    }

    enum ContactAnswer: CaseIterable, Sendable { case accepted, declined, failed }

    @Test("Only a contact the user let the assistant save counts as the assistant's", arguments: ContactAnswer.allCases, [true, false])
    func assistantsContactIsNoted(answer: ContactAnswer, adding: Bool) async throws {
        quiet()
        let address = "kim-\(UUID().uuidString.lowercased())@example.com"
        let sink = CardAnswerSink(accept: answer != .declined)
        let email: [String: JSONValue] = ["email": .string(address)]
        do {
            if adding {
                _ = try await contactTool(failing: answer == .failed).tool.execute(arguments: email, invocation: sink.invocation)
            } else {
                _ = try await editTool(failing: answer == .failed).tool.execute(
                    arguments: email.merging(["contact_id": .string("contact-a")]) { $1 }, invocation: sink.invocation)
            }
        } catch is ToolDeclinedError {
            #expect(answer == .declined)
        }
        #expect(sink.cards.count == 1)
        #expect(AIContactSaves.shared.covers(id: "", emails: [address]) == (answer == .accepted))
    }

    // MARK: - Web search

    /// `change_setting` for web search from `before` to `value`: the cards shown and the setting after.
    private func webSearch(from before: Bool, to value: JSONValue, accept: Bool) async throws -> (cards: [AgentToolRouter.ActionConfirmation], after: Bool, declined: Bool) {
        quiet()
        let key = AIService.webSearchEnabledKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(before, forKey: key)
        let sink = CardAnswerSink(accept: accept) { #expect(!UserDefaults.standard.bool(forKey: key), "off while the card is up") }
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
        #expect(cards.first?.text?.text == "The assistant can then search the web and read web pages by itself, also when it prepares replies and writes emails.")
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
        let sink = CardAnswerSink(accept: true) { try? await PromptStore.shared.enterDemo() }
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
            let sink = CardAnswerSink(accept: false)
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

    /// What the user agrees to, and what the card says it did.
    @Test("Each card asks for what it does, and says what became of it", arguments: [
        (.contactCreate, "Create this contact?", "Created this contact"),
        (.knowledgeAdd, "Save this knowledge base entry?", "Saved this knowledge base entry"),
        (.knowledgeRemove, "Remove this knowledge base entry?", "Removed this knowledge base entry"),
        (.settingTurnOn, "Turn on this setting?", "Turned on this setting"),
    ] as [(AgentToolRouter.ActionConfirmation.ActionType, String, String)])
    func words(action: AgentToolRouter.ActionConfirmation.ActionType, asks: String, did: String) {
        let contact = action == .contactCreate
        let card = ActionConfirmationCard(confirmation: .init(
            action: action, emails: [], contacts: contact ? [.init(contactId: "", name: "Kim Lee", email: "kim@example.com")] : [],
            calendarEvents: [], templates: [], text: contact ? nil : .init(text: "Likes tea."), onRespond: { _ in }))
        #expect(card.headerText == asks)
        #expect(asks.hasPrefix(card.actionVerb), "the button says the same")
        card.confirmation.responseState.responded = true
        card.confirmation.responseState.accepted = true
        #expect(card.headerText == did)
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
