/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// `SEARCH TEXT` finds a string as it is, so quotes around a phrase are searched for too (#2377). The server is the
/// test's; it compares the text as RFC 3501 §6.4.4 says (`FakeIMAPServer.honorSearchTextCriterion`).
@Suite("A phrase in quotes on an IMAP server", .serialized)
struct IMAPSearchQuotedPhraseTests {
    private static let bodies = [
        1: "The budget plan for June",
        2: "Plan the picnic budget",
        3: "Read the \"Budget Plan\" today",
        4: "Read the \u{201C}budget plan\u{201D} today",
        5: "The \"budget plan\" june needs",
    ]

    struct Search: CustomTestStringConvertible, Sendable {
        let typed: String
        /// What the server is asked for.
        let sent: String
        let found: Set<String>
        var testDescription: String { typed }
    }

    private static func messages() -> [FakeIMAPServer.Message] {
        bodies.map { uid, body in
            FakeIMAPServer.makeMessage(uid: uid, rfc822Text: """
            From: Sender <sender@example.com>\r
            To: Recipient <recipient@example.com>\r
            Subject: note \(uid)\r
            Date: \(TestFixtureDate.rfc2822(daysFromAnchor: -uid))\r
            Message-ID: <note-\(uid)@example.com>\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            \(body)\r

            """)
        }.sorted { $0.uid < $1.uid }
    }

    private func check(_ search: Search) async throws {
        try await SearchAnswerRefusalCallerTests.withProvider(messages: Self.messages()) { server, provider in
            server.honorSearchTextCriterion()
            let found = try await provider.search(query: search.typed, folder: "INBOX")
            let asked = server.recordedCommands().filter { $0.contains("UID SEARCH") }.map { FakeIMAPServer.searchText(in: $0) }
            #expect(asked == [search.sent])
            #expect(Set(found.map(\.messageId)) == search.found)
        }
    }

    @Test("A search that is one phrase in quotes finds the phrase, with or without quotes in the email", arguments: [
        Search(typed: "\"budget plan\"", sent: "budget plan", found: ["1", "3", "4", "5"]),
        Search(typed: "\u{201C}budget plan\u{201D}", sent: "budget plan", found: ["1", "3", "4", "5"]),
        Search(typed: "\u{201E}budget plan\u{201C}", sent: "budget plan", found: ["1", "3", "4", "5"]),
        Search(typed: "\"picnic\"", sent: "picnic", found: ["2"]),
    ])
    func onePhrase(_ search: Search) async throws {
        try await check(search)
    }

    @Test("Every other search goes out as typed", arguments: [
        Search(typed: "budget plan", sent: "budget plan", found: ["1", "3", "4", "5"]),
        Search(typed: "\"budget plan\" june", sent: "\"budget plan\" june", found: ["5"]),
        Search(typed: "\"budget\" \"plan\"", sent: "\"budget\" \"plan\"", found: []),
        Search(typed: "\"budget plan", sent: "\"budget plan", found: ["3", "5"]),
        Search(typed: "budget plan\u{201D}", sent: "budget plan\u{201D}", found: ["4"]),
        Search(typed: "\"", sent: "\"", found: ["3", "5"]),
        Search(typed: "\"\"", sent: "\"\"", found: []),
        Search(typed: "\" \"", sent: "\" \"", found: []),
    ])
    func asTyped(_ search: Search) async throws {
        try await check(search)
    }
}
