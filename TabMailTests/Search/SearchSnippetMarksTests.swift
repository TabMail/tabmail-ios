/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import SwiftUI
@testable import TabMail

/// Search snippets mark each matched term with `SearchConfig.snippetMarkOpen`/`Close`, on the keyword-only path and the
/// hybrid path; the search screen reads those marks, so a `[` or `]` from the email stays text; the agent's search
/// tool sends the snippet without them.
@Suite("Search snippets carry their match marks", .serialized, .processGlobalState)
struct SearchSnippetMarksTests {

    private var index: SearchIndex { SearchIndex.shared }

    private static func oneHot(_ i: Int) -> [Float] {
        var v = [Float](repeating: 0, count: SearchConfig.embeddingDims)
        v[i] = 1
        return v
    }

    /// Two messages in a far-future year shard whose subjects hold a bracket and the searched word. The year is 2098, not
    /// 2099, so the shard stays apart from the other search suites' 2099 fixtures.
    private func indexFixture() async throws -> (from: Int64, to: Int64, keys: [String]) {
        let calendar = Calendar(identifier: .gregorian)
        let start = try #require(calendar.date(from: DateComponents(timeZone: .gmt, year: 2098, month: 1, day: 1)))
        let end = try #require(calendar.date(from: DateComponents(timeZone: .gmt, year: 2098, month: 12, day: 31)))
        let from = Int64(start.timeIntervalSince1970 * 1000), to = Int64(end.timeIntervalSince1970 * 1000)
        let keys = (0..<2).map { "test_snippet_marks:INBOX:m\($0)" }
        try await index.removeMessages(contentKeys: keys.map(ContentKey.init(rawValue:)))
        let records = keys.enumerated().map { i, key in
            FTSHeaderRecord(contentKey: ContentKey(rawValue: key), headerId: key, messageId: "m\(i)",
                            subject: "Plan [draft] kinkajou", from: "a@example.com", to: "b@example.com",
                            dateMs: from + Int64(i) * 86_400_000)
        }
        let indexed = try await index.indexHeaders(records)
        #expect(indexed == 2)
        for key in keys {
            try await index.storeEmbedding(contentKey: ContentKey(rawValue: key), embedding: Self.oneHot(1))
        }
        return (from, to, keys)
    }

    private static let marked = "Plan [draft] \(SearchConfig.snippetMarkOpen)kinkajou\(SearchConfig.snippetMarkClose)"

    @Test("the keyword-only path marks the matched term and keeps the source's brackets")
    func keywordOnlyPathMarks() async throws {
        let fixture = try await indexFixture()
        let results = try await index.searchFTSOnly(ftsQuery: "kinkajou", fromDateMs: fixture.from, toDateMs: fixture.to,
                                                    limit: 10, sort: .relevance)
        let snippets = results.map(\.snippet)
        #expect(snippets == [Self.marked, Self.marked])
    }

    @Test("the hybrid path marks the matched term and keeps the source's brackets")
    func hybridPathMarks() async throws {
        let fixture = try await indexFixture()
        let results = try await index.hybridSearch(ftsQuery: "kinkajou", queryEmbedding: Self.oneHot(1),
                                                   fromDateMs: fixture.from, toDateMs: fixture.to, limit: 10,
                                                   folderIds: nil, sort: .relevance)
        let snippets = results.map(\.snippet)
        #expect(snippets == [Self.marked, Self.marked])
    }

    @Test("the search screen highlights the marked term and shows the source's brackets as text")
    func screenReadsTheMarks() {
        let open = SearchConfig.snippetMarkOpen, close = SearchConfig.snippetMarkClose
        let runs = SearchSnippet.runs("Plan [draft] \(open)kinkajou\(close) and \(open)more\(close)").map { "\($0.matched):\($0.text)" }
        #expect(runs == ["false:Plan [draft] ", "true:kinkajou", "false: and ", "true:more"])
        let unclosed = SearchSnippet.runs("a [b] \(open)c").map { "\($0.matched):\($0.text)" }
        #expect(unclosed == ["false:a [b] ", "false:c"])
        let bracketsOnly = SearchSnippet.runs("a [b] c").map { "\($0.matched):\($0.text)" }
        #expect(bracketsOnly == ["false:a [b] c"])
    }

    @Test("the result row styles the marked term and leaves the source's brackets plain")
    func rowStylesTheMarkedTerm() {
        let open = SearchConfig.snippetMarkOpen, close = SearchConfig.snippetMarkClose
        let attributed = SearchSnippet.attributed("Plan [draft] \(open)kinkajou\(close) now")
        let runs = attributed.runs.map { run in
            (text: String(attributed[run.range].characters), bold: run.inlinePresentationIntent == .stronglyEmphasized,
             accent: run.swiftUI.foregroundColor == Theme.accent, secondary: run.swiftUI.foregroundColor == Theme.textSecondary)
        }
        let spelled = runs.map { "\($0.text)|\($0.bold)|\($0.accent)|\($0.secondary)" }
        #expect(spelled == ["Plan [draft] |false|false|true", "kinkajou|true|true|false", " now|false|false|true"])
        let text = String(attributed.characters)
        #expect(text == "Plan [draft] kinkajou now")
    }

    @Test("the marks are characters the privacy filter deletes before it reads a text, and the ellipsis is not")
    func marksAreDeletedBeforeReading() throws {
        let deletion = try PrivacyFilterConfigTests.bundledConfig().deletion
        let marks = PrivacyTextDeletion.delete(from: SearchConfig.snippetMarkOpen + SearchConfig.snippetMarkClose, config: deletion)
        #expect(marks.isEmpty)
        let ellipsis = PrivacyTextDeletion.delete(from: "\u{2026}", config: deletion)
        #expect(ellipsis == "\u{2026}")
        #expect(SearchSnippet.plain(Self.marked) == "Plan [draft] kinkajou")
    }

    @Test("email_search sends the snippet without its marks, raw or escaped")
    func emailSearchSendsPlainSnippets() async throws {
        let fixture = try await indexFixture()
        defer { Task { try? await SearchIndex.shared.removeMessages(contentKeys: fixture.keys.map(ContentKey.init(rawValue:))) } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path)
        defer { TestDatabaseTeardown.retire(pool: pool, directory: dir) }
        _ = try AppDatabase(dbPool: pool)
        // The first hit has its header, so the tool writes its header lines; the second has none and takes the
        // fallback branch. Both write the snippet.
        var account = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
        account.id = "test_snippet_marks"
        let folder = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: account.id)
        let header = MessageHeader(messageId: "m0", subject: "Plan [draft] kinkajou", from: "A", fromAddress: "a@example.com",
                                   to: "b@example.com", date: Date(timeIntervalSince1970: Double(fixture.from) / 1000),
                                   snippet: "", folderId: "\(account.id):INBOX", accountId: account.id, folderPath: "INBOX",
                                   isInInbox: true)
        let headerKey = fixture.keys.first
        #expect(header.id == headerKey)
        let accountRow = account
        try await pool.write { db in
            try accountRow.insert(db)
            try folder.insert(db)
            try header.insert(db)
        }
        let tool = EmailSearchTool(context: ToolContext(db: pool, translator: MockChatIdTranslator()))
        let output = try await PrivacyToolHarness.output(of: tool, arguments: ["query": .string("kinkajou"), "from_date": .string("2098-01-01"),
                                                        "to_date": .string("2098-12-31")])
        let data = try #require(output.data(using: .utf8))
        let decoded = try JSONSerialization.jsonObject(with: data)
        let object = try #require(decoded as? [String: Any])
        let results = try #require(object["results"] as? String)
        let allLines = results.components(separatedBy: "\n")
        let subjects = allLines.filter { $0.hasPrefix("subject: ") }
        #expect(subjects == ["subject: Plan [draft] kinkajou"])
        let lines = allLines.filter { $0.hasPrefix("search snippet: ") }
        #expect(lines == ["search snippet: Plan [draft] kinkajou", "search snippet: Plan [draft] kinkajou"])
        #expect(!output.contains("\\u0001"))
        #expect(!output.contains("\\u0002"))
        #expect(!results.contains(SearchConfig.snippetMarkOpen))
        #expect(!results.contains(SearchConfig.snippetMarkClose))
    }
}
