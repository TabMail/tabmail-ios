/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The iPhone's keyboard types a phrase's quotes as “ ” (#269). The app's own search page is typed into, over a real index;
/// the mail servers are the test's and find nothing.
@Suite("A phrase typed in the iPhone's quotes is searched as a phrase", .serialized, .processGlobalState)
@MainActor
struct SearchPhraseQuotesTests {
    nonisolated private static let together = "The budget plan for June"
    nonisolated private static let apart = "Plan the picnic budget"
    /// In the list of emails but not in the index yet: found only by the text as it was typed.
    nonisolated private static let notIndexed = "Notes on the \u{201C}budget plan\u{201D}"

    struct Typed: CustomTestStringConvertible, Sendable {
        let text: String
        let findsBoth: Bool
        var findsNotIndexed = false
        var testDescription: String { text }
    }

    nonisolated private static let typed = [
        Typed(text: "budget plan", findsBoth: true, findsNotIndexed: true),
        Typed(text: "\"budget plan\"", findsBoth: false),
        Typed(text: "\u{201C}budget plan\u{201D}", findsBoth: false, findsNotIndexed: true),
        Typed(text: "\u{201E}budget plan\u{201C}", findsBoth: false),
        Typed(text: "\u{201E}budget plan\u{201D}", findsBoth: false),
        Typed(text: "subject:\u{201C}budget plan\u{201D}", findsBoth: false),
        Typed(text: "\u{201C}plan\u{201D} \u{201C}budget plan\u{201D}", findsBoth: false),
        // Two closing marks, the first one typed for inches, hold no phrase between them.
        Typed(text: "27\u{201D} OR budget\u{201D}", findsBoth: true),
        Typed(text: "27\u{201C} OR budget\u{201C}", findsBoth: true),
        // A phrase ends at its own closing mark, whatever stands beside it.
        Typed(text: "\u{201C}budget plan\u{201D} OR 27\u{201D}", findsBoth: false),
        Typed(text: "27 \u{201C} OR \u{201C}budget plan\u{201D}", findsBoth: false),
        Typed(text: "\u{201E}budget plan\u{201C} OR 27\u{201D}", findsBoth: false),
        Typed(text: "\u{201E}budget plan\u{201D} OR 27\u{201D}", findsBoth: false),
        // The closing quote isn't typed yet: a single mark changes nothing, and a word still being typed is completed.
        Typed(text: "\u{201C}budget plan", findsBoth: true, findsNotIndexed: true),
        Typed(text: "\u{201C}budg", findsBoth: true, findsNotIndexed: true),
    ]

    @Test("The search on the iPhone finds the phrase; the field and the mail servers keep what was typed", arguments: typed)
    func phraseIsFound(_ typed: Typed) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("search-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = SearchIndex(directoryForTesting: directory, statementTraceForTesting: { _ in })
        try await index.initialize()

        let host = SearchFailureShownTests()
        try await host.withPage(index: index) { page in
            let folder = try #require(try await page.pool.read { try Folder.filter(Column("path") == "INBOX").fetchOne($0) })
            for (id, subject) in [("1", Self.together), ("2", Self.apart), ("3", Self.notIndexed)] {
                let email = MessageHeader(
                    messageId: id, subject: subject, from: "Maria", fromAddress: "maria@example.com", to: SearchFailureShownTests.sam,
                    date: Date(), snippet: "", folderId: folder.id, accountId: folder.accountId, folderPath: "INBOX", isInInbox: true)
                try await page.pool.write { try email.insert($0) }
                guard subject != Self.notIndexed else { continue }
                _ = try await index.indexHeaders([FTSHeaderRecord(
                    contentKey: ContentKey(rawValue: email.id), headerId: email.id, messageId: id, subject: subject,
                    from: "maria@example.com", to: SearchFailureShownTests.sam, dateMs: Int64(Date().timeIntervalSince1970 * 1000),
                    folderId: folder.id)])
            }
            let asked = Mutex<[String: Set<String>]>([:])
            for (name, provider) in [("Gmail", page.sam), ("IMAP", page.alex)] {
                await provider.setSearchHook { query, _ in
                    asked.withLock { _ = $0[name, default: []].insert(query) }
                    return []
                }
            }

            try await host.submit(typed.text, in: page)
            #expect(await host.waitUntil { page.says(Self.together) }, "\(page.words)")
            try await host.settle()
            #expect(page.says(Self.together), "\(page.words)")
            #expect(page.says(Self.apart) == typed.findsBoth, "the two words apart: \(page.words)")
            #expect(page.says(Self.notIndexed) == typed.findsNotIndexed, "the text itself: \(page.words)")

            #expect(host.field(in: page.window)?.text == typed.text, "the field shows what was typed")
            #expect(await host.waitUntil { asked.withLock { $0.count } == 2 }, "control: both servers were asked")
            #expect(asked.withLock { $0 } == ["Gmail": [typed.text], "IMAP": [typed.text]], "the servers get what was typed")
        }
    }
}
