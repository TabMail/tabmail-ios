/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// With debug logging on, text a user or a model wrote never reaches the log
/// file: the code under test runs with a marker in that text, and the whole log
/// is then read back. Each test also checks its own log line was written, so a
/// line that moved or stopped logging cannot pass for one that logs no text.
/// The source fence (`DebugLogsNoUserTextFenceTests`) covers every log call by
/// reading it; these run the paths where the text sits in a local or a list the
/// fence's names cannot see on their own.
@Suite("Debug logs keep no user or model text, at run time", .serialized, .processGlobalState)
struct DebugLogsNoUserTextBehaviourTests {

    private static func marker() -> String { "quillfeather\(UUID().uuidString.prefix(8).lowercased())" }

    private func withDebugLog(_ body: () async throws -> Void) async rethrows -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("textlog_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = url }
        DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = true }
        defer {
            DebugModeManager.loggingEnabledOverrideForTesting.withLock { $0 = nil }
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: url)
        }
        try await body()
        return AppLogStore.read()
    }

    @Test("A keyword search logs its arguments by count, never the query")
    func searchLogsNoQuery() async throws {
        // The search reads year shards; one indexed header makes sure one exists,
        // whatever ran before this test.
        let hid = "test_debuglog_search:INBOX:1"
        let record = FTSHeaderRecord(contentKey: ContentKey(rawValue: hid), headerId: hid,
                                     messageId: "<debuglog1@example.com>", subject: "Quarterly report",
                                     from: "alice@example.com", to: "bob@example.com",
                                     dateMs: Int64(Date().timeIntervalSince1970 * 1000))
        _ = try await SearchIndex.shared.indexHeaders([record])

        let marker = Self.marker()
        let log = try await withDebugLog {
            _ = try await SearchIndex.shared.keywordSearch(query: marker)
        }
        try await SearchIndex.shared.removeMessages(contentKeys: [ContentKey(rawValue: hid)])
        #expect(log.contains("[SearchIndex] FTS-only args="), "the search's own line was not written: \(log)")
        #expect(!log.contains(marker), "the search query reached the log")
    }

    @Test("Indexing a chat turn logs its length, never its text")
    func chatTurnLogsNoText() async throws {
        await MemoryIndex.shared._testReset()
        await MemorySearchCache.shared.reset()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.prepareDatabase { db in
            if let sqliteConn = db.sqliteConnection {
                _ = tabmail_register_sqlite_vec_on_db(UnsafeMutableRawPointer(sqliteConn))
            }
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }
        let pool = try DatabasePool(path: dir.appendingPathComponent("memory.db").path, configuration: config)
        try await MemoryIndex.shared._testInstallPool(pool)

        let marker = Self.marker()
        let text = "please remember \(marker) for later"
        let log = await withDebugLog {
            await MemoryIndex.shared.indexTurn(chatHistoryId: "turn-1", sessionId: "s1", role: "user",
                                               dateMs: Int64(Date().timeIntervalSince1970 * 1000), text: text)
        }
        // Torn down here, awaited, while this suite still holds the process-global lock.
        await MemoryIndex.shared._testReset()
        await MemorySearchCache.shared.reset()
        TestDatabaseTeardown.retire(pool: pool, directory: dir)

        #expect(log.contains("indexTurn WRITE id=turn-1"), "the turn's own line was not written: \(log)")
        #expect(log.contains("chars=\(text.count)"))
        #expect(!log.contains(marker), "the chat turn's text reached the log")
    }

    @Test("Removing a KB entry logs its length, never its text")
    func kbRemovalLogsNoText() async throws {
        let marker = Self.marker()
        let entry = "My code word is \(marker)."
        let log = await withDebugLog {
            let result = KBPatchApplier.applyKBPatch(content: "- I prefer formal emails.\n- \(entry)",
                                                     patchText: "DEL\n\(entry)")
            #expect(result?.contains(marker) == false, "the entry was not removed")
        }
        #expect(log.contains("Successfully removed content (len="), "the removal's own line was not written: \(log)")
        #expect(!log.contains(marker), "the KB entry reached the log")
    }

    @Test("A Google Calendar event search logs the query's length, never the query")
    func calendarSearchLogsNoQuery() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/events?", method: "GET", response: .json(raw: #"{"items": []}"#))
        let provider = GoogleCalendarProvider(accessToken: { _ in "fake-access-token" }, session: http.session)
        let marker = Self.marker()

        let log = try await withDebugLog {
            _ = try await provider.listEvents(calendarId: "primary", query: marker)
        }
        #expect(http.recordedCalls().count == 1, "the search request really went out")
        #expect(log.contains("queryLen=\(marker.count)"), "the search's own line was not written: \(log)")
        #expect(!log.contains(marker), "the calendar search query reached the log")
    }
}
