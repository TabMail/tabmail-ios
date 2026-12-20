/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// Memory rows are stored AI text: the memory index holds a turn's text with each hidden value as its token, and the
/// row's entries are its chat history turn's. `memory_read` and `memory_search` send each row with those entries (its
/// own ids carried, restored in an answer), a row whose turn is gone sends its ids as literals, the search also looks
/// for the ids of the model's form of its query, and Chat History shows and searches rows decoded.
@Suite(.serialized, .processGlobalState)
struct MemoryStoredTextTests {
    static let code = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")
    static let token = "[CODE_k3m9q2x7wd]"

    /// An app database (chat history) and a memory index, both fresh, for `body`.
    private func withStores(_ body: (DatabasePool) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var appConfig = Configuration()
        appConfig.foreignKeysEnabled = true
        let appPool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: appConfig)
        defer { TestDatabaseTeardown.retire(pool: appPool, directory: dir) }
        let appDb = try AppDatabase(dbPool: appPool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current
            current = appDb
            return prev
        }
        defer { AppDatabase.shared.withLock { $0 = previous } }

        await MemoryIndex.shared._testReset()
        await MemorySearchCache.shared.reset()
        let memDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        var memConfig = Configuration()
        memConfig.prepareDatabase { db in
            if let sqliteConn = db.sqliteConnection {
                _ = tabmail_register_sqlite_vec_on_db(UnsafeMutableRawPointer(sqliteConn))
            }
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }
        let memPool = try DatabasePool(path: memDir.appendingPathComponent("memory.db").path, configuration: memConfig)
        try await MemoryIndex.shared._testInstallPool(memPool)
        do {
            try await body(appPool)
        } catch {
            await MemoryIndex.shared._testReset()
            await MemorySearchCache.shared.reset()
            TestDatabaseTeardown.retire(pool: memPool, directory: memDir)
            throw error
        }
        await MemoryIndex.shared._testReset()
        await MemorySearchCache.shared.reset()
        TestDatabaseTeardown.retire(pool: memPool, directory: memDir)
    }

    /// An assistant turn stored as `text`, indexed in memory, with `values` on its chat history row (none: no row).
    private func storeTurn(_ pool: DatabasePool, id: String, text: String, values: PrivacyValues?, dateMs: Int64) async throws {
        if let values {
            try await pool.write { db in
                try ChatHistoryTurn(id: id, timestamp: Double(dateMs), role: "assistant", content: text, userMessage: nil,
                                    sessionId: "s1", chars: text.count, type: "normal", privacyValues: values.json).insert(db)
            }
        }
        await MemoryIndex.shared.indexTurn(chatHistoryId: id, sessionId: "s1", role: "assistant", dateMs: dateMs, text: text)
    }

    private func tools(_ pool: DatabasePool) -> (search: MemorySearchTool, read: MemoryReadTool) {
        let context = ToolContext(db: pool, translator: MockChatIdTranslator())
        return (MemorySearchTool(context: context), MemoryReadTool(context: context))
    }

    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) - 60_000 }

    /// The `results` text of a memory_search output.
    private static func results(_ output: String) throws -> String {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        return try #require(object["results"] as? String)
    }

    // MARK: - memory_read

    @Test("memory_read sends a row with its turn's entries: its id carried, restored in the answer")
    func readCarriesTheRowsIds() async throws {
        try await withStores { pool in
            let dateMs = Self.now
            try await storeTurn(pool, id: "a1", text: "Your code is \(Self.token).", values: PrivacyValues([Self.code]), dateMs: dateMs)
            let arguments: [String: JSONValue] = ["timestamp": .string(String(dateMs)), "tolerance_minutes": .int(1)]
            let output = try await PrivacyToolHarness.output(of: tools(pool).read, arguments: arguments)
            #expect(output.contains(Self.token), "the id is sent as written: \(output)")
            #expect(!output.contains("482913"))
            let restored = try await PrivacyToolHarness.restoredOutput(of: tools(pool).read, arguments: arguments)
            #expect(restored.contains("Your code is 482913."))
        }
    }

    @Test("A row whose turn is gone sends its id as a literal, and the read still answers")
    func readOfARowWithNoTurnSendsALiteral() async throws {
        try await withStores { pool in
            let dateMs = Self.now
            try await storeTurn(pool, id: "gone", text: "Your code is \(Self.token).", values: nil, dateMs: dateMs)
            let arguments: [String: JSONValue] = ["timestamp": .string(String(dateMs)), "tolerance_minutes": .int(1)]
            let output = try await PrivacyToolHarness.output(of: tools(pool).read, arguments: arguments)
            #expect(output.contains("Your code is"), "control: the turn is read")
            #expect(!output.contains(Self.token), "a literal is not sent as a carried id")
            let restored = try await PrivacyToolHarness.restoredOutput(of: tools(pool).read, arguments: arguments)
            #expect(!restored.contains("482913"))
        }
    }

    @Test("memory_read with no recorder throws once it has turns to write")
    func readWithNoRecorderThrows() async throws {
        try await withStores { pool in
            let dateMs = Self.now
            try await storeTurn(pool, id: "a1", text: "Your code is \(Self.token).", values: PrivacyValues([Self.code]), dateMs: dateMs)
            await #expect(throws: PrivacyFilterError.noRecorder) {
                _ = try await tools(pool).read.execute(arguments: ["timestamp": .string(String(dateMs)), "tolerance_minutes": .int(1)])
            }
        }
    }

    // MARK: - memory_search

    @Test("memory_search's snippet of a row carries the row's id", arguments: ["code", ""])
    func searchCarriesTheRowsIds(query: String) async throws {
        try await withStores { pool in
            try await storeTurn(pool, id: "a1", text: "Your code is \(Self.token). Keep it.", values: PrivacyValues([Self.code]),
                                dateMs: Self.now)
            let arguments: [String: JSONValue] = ["query": .string(query)]
            let output = try Self.results(try await PrivacyToolHarness.output(of: tools(pool).search, arguments: arguments))
            #expect(output.contains(Self.token), "the id is sent as written: \(output)")
            #expect(!output.contains("482913"))
            let restored = try await PrivacyToolHarness.restoredOutput(of: tools(pool).search, arguments: arguments)
            #expect(restored.contains("482913"))
        }
    }

    @Test("A listed row with entries is cut outside its id, never through it")
    func longRowIsCutOutsideItsId() async throws {
        try await withStores { pool in
            let lead = String(repeating: "lorem ", count: SearchConfig.memorySnippetMaxLength / 6 - 2)
            let text = lead + "code \(Self.token) and the rest of the turn."
            #expect(lead.utf16.count + 6 < SearchConfig.memorySnippetMaxLength && text.utf16.count > SearchConfig.memorySnippetMaxLength + 20,
                    "control: the limit falls inside the id")
            try await storeTurn(pool, id: "a1", text: text, values: PrivacyValues([Self.code]), dateMs: Self.now)
            let output = try Self.results(try await PrivacyToolHarness.output(of: tools(pool).search, arguments: [:]))
            #expect(output.contains("lorem lorem"), "control: the row is listed")
            #expect(!output.contains("[CODE_k3m"), "no part of the id is sent: \(output)")
            #expect(!output.contains("482913"))
        }
    }

    @Test("memory_search also searches the ids of its model-form query")
    func searchFindsARowByTheModelFormsIds() async throws {
        try await withStores { pool in
            try await storeTurn(pool, id: "a1", text: "Saved \(Self.token) for you.", values: PrivacyValues([Self.code]), dateMs: Self.now)
            let found = try Self.results(try await PrivacyToolHarness.output(
                of: tools(pool).search, arguments: ["query": .string("482913")], forwarded: ["query": .string(Self.token)]))
            #expect(found.contains("Saved"), "the row holding the id is found: \(found)")
            await MemorySearchCache.shared.reset()
            let unflagged = try await PrivacyToolHarness.output(of: tools(pool).search, arguments: ["query": .string("482913")])
            #expect(!unflagged.contains("Saved"), "control: the restored words alone do not find it")
        }
    }

    @Test("The search cache keys on the ids too")
    func cacheKeyHoldsTheIds() {
        #expect(MemorySearchCache.makeKey(query: "q", ids: ["k3m9q2x7wd"], fromDate: nil, toDate: nil, demoActive: false)
                != MemorySearchCache.makeKey(query: "q", ids: [], fromDate: nil, toDate: nil, demoActive: false))
    }

    // MARK: - Chat History

    @Test("Chat History shows a row decoded, and a search of the value finds the row that keeps its id")
    func chatHistoryShowsAndSearchesDecoded() async throws {
        try await withStores { pool in
            let key = try PrivacyKeyStore.current()
            let id = key.id(kind: "CODE", value: Array("482913".utf16))
            let entry = PrivacyValue(kind: "CODE", id: id, value: "482913")
            try await storeTurn(pool, id: "a1", text: "Your code is [CODE_\(id)].", values: PrivacyValues([entry]), dateMs: Self.now)
            let listed = await ChatHistoryView.listHistory()
            #expect(listed.map(\.content) == ["Your code is 482913."])
            let searched = await ChatHistoryView.searchHistory("482913")
            #expect(searched.map(\.content) == ["Your code is 482913."])
        }
    }

    // MARK: - Regions

    @Test("An encoded piece's entries vouch only for its own region of the assembled text")
    func entriesVouchOnlyInTheirRegion() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let row = PrivacyEncodedText(text: "Row: \(Self.token).", values: PrivacyValues([Self.code]))
        let result = try filter.filter(parts: [.pieces([.encoded(row), .text(" Mail: \(Self.token).")])],
                                       context: PrivacyFilterContext(config: config))
        let sent = try #require(result.filtered.texts.first)
        #expect(sent.components(separatedBy: Self.token).count == 2, "the row's id only: \(sent)")
        #expect(sent.hasPrefix("Row: \(Self.token)."))
    }

    @Test("An excerpt with entries is sent encoded when aligned, and as the plain note when withheld")
    func excerptWithEntries() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let source = "Your code is \(Self.token). Keep it."
        let aligned = try filter.filter(parts: [.pieces([
            .excerpt("\u{2026}\u{1}code\u{2} is \(Self.token).\u{2026}", sources: [source], marks: PrivacyExcerptTests.marks, withheld: "withheld",
                     values: PrivacyValues([Self.code])),
        ])], context: PrivacyFilterContext(config: config))
        #expect(aligned.filtered.texts.first?.contains(Self.token) == true, "\(aligned.filtered.texts)")
        #expect(aligned.withheld == [false])
        let plain = try filter.filter(parts: [.pieces([
            .excerpt("\u{2026}\u{1}code\u{2} is \(Self.token).\u{2026}", sources: [source], marks: PrivacyExcerptTests.marks, withheld: "withheld"),
        ])], context: PrivacyFilterContext(config: config))
        #expect(plain.withheld == [false], "control: aligned too")
        #expect(plain.filtered.texts.first?.contains(Self.token) == false, "control: with no entries the id is a literal")
    }
}
