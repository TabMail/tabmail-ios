/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// INVARIANT: the assistant's email search names only emails it can open, each once. An email removed on another
/// device, whose removal the notification extension saw, leaves the search as it does when a sync sees it; an entry
/// left behind leads to the email where it is now, or nowhere (#2270).
///
/// The merge, the staging file, the databases, the search index and both assistant tools are the app's own.
/// Made up by the tests: the emails, their search entries, and the removal the extension would have written.
///
/// `.serialized` / `.processGlobalState`: swaps `AppDatabase.shared` and uses the process-wide search index.
@Suite("The search entry of an email that a notification removed", .serialized, .processGlobalState, .timeLimit(.minutes(2)))
struct SearchEntryOfARemovedEmailTests {
    private static let accountId = "test_removed_entry"
    private static let word = "quokkaville"

    private struct Env {
        let dir: URL
        let pool: DatabasePool
        let previous: AppDatabase?
        let path: String
        let staging: DatabaseQueue
    }

    private func makeEnv(_ provider: AccountProvider = .gmail) async throws -> Env {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("removed-entry-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: dir.appendingPathComponent("tabmail.sqlite").path)
        let app = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { old -> AppDatabase? in
            let saved = old
            old = app
            return saved
        }
        try await pool.write { db in
            var account = Account(emailAddress: "user@example.com", displayName: "Test", provider: provider)
            account.id = Self.accountId
            try account.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.accountId).insert(db)
            try Folder(name: "Archive", path: "Archive", role: .archive, accountId: Self.accountId).insert(db)
        }
        let path = dir.appendingPathComponent("nse_staging.sqlite").path
        #expect(AppDatabase.createNSEStagingDB(atPath: path))
        return Env(dir: dir, pool: pool, previous: previous, path: path, staging: try DatabaseQueue(path: path))
    }

    private func finish(_ env: Env, _ keys: [String]) async {
        try? await SearchIndex.shared.removeMessages(contentKeys: keys.map(ContentKey.init(rawValue:)))
        InstalledTestDatabaseLifetime.finish(previous: env.previous, pool: env.pool, queues: [env.staging], directory: env.dir)
    }

    /// The email as a sync stores it in `folder`: its row, its text and its search entry. Without `indexed`, as it is
    /// before its text is indexed there; `minutes` ago, so a list's order is known.
    @discardableResult
    private func store(
        _ env: Env, _ messageId: String = "m1", folder: String, subject: String = "Trip", indexed inSearch: Bool = true,
        minutes: Double = 60
    ) async throws -> String {
        let date = Date().addingTimeInterval(-60 * minutes)
        var row = MessageHeader(
            messageId: messageId, subject: "\(subject) to \(Self.word)", from: "Sender", fromAddress: "sender@example.com",
            to: "user@example.com", date: date, snippet: "Tickets",
            folderId: "\(Self.accountId):\(folder)", accountId: Self.accountId, folderPath: folder,
            isInInbox: folder == "INBOX")
        row.headerComplete = true
        let stored = row
        try await env.pool.write { db in
            try stored.insert(db)
            try MessageBody(contentKey: ContentKey(rawValue: stored.id), htmlContent: "<p>Tickets</p>").insert(db)
        }
        try await SearchIndex.shared.removeMessages(contentKeys: [ContentKey(rawValue: stored.id)])
        guard inSearch else { return stored.id }
        let indexed = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
            contentKey: ContentKey(rawValue: stored.id), headerId: stored.id, messageId: stored.messageId,
            subject: stored.subject, from: stored.fromAddress, to: stored.to,
            dateMs: Int64(date.timeIntervalSince1970 * 1000))])
        #expect(indexed == 1)
        return stored.id
    }

    /// The email lost its Inbox label on another device: the extension's record, and the app's merge of it.
    private func mergeRemoval(_ env: Env, of id: String) async throws {
        try await env.staging.write { db in
            try db.execute(
                sql: "INSERT INTO nse_inbox_removal (id, accountId, messageId, timestamp) VALUES ('removal', ?, 'm1', ?)",
                arguments: [Self.accountId, Date().timeIntervalSince1970])
        }
        await NSEDataBridge.mergeNSEStagingData(stagingPathOverride: env.path)
        #expect(try await env.pool.read { try MessageHeader.fetchOne($0, key: id) } == nil, "control: the merge removed the email")
        // The release after the merge has run once the text is gone.
        for _ in 0..<500 {
            if try await env.pool.read({ try MessageBody.fetchOne($0, key: id) }) == nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("control: the merge released the email's text")
    }

    private func isIndexed(_ id: String) async throws -> Bool {
        try await SearchIndex.shared.isIndexed(contentKey: ContentKey(rawValue: id))
    }

    /// Waits for the background step after a merge or a search.
    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 where try await !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// The email's row goes and its search entry stays, as earlier versions left it.
    private func leaveTheEntryBehind(_ env: Env, of id: String) async throws {
        try await env.pool.write { db in try db.execute(sql: "DELETE FROM messageHeader WHERE id = ?", arguments: [id]) }
    }

    private func search(_ env: Env, page: Int = 1, sort: SearchSort = .relevance) async throws -> [String: Any] {
        let output = try await PrivacyToolHarness.output(
            of: EmailSearchTool(context: ToolContext(db: env.pool, translator: MockChatIdTranslator())),
            arguments: ["query": .string(Self.word), "page_index": .int(page), "sort": .string(sort.rawValue)])
        return try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }

    private func listed(_ answer: [String: Any]) -> Int {
        (answer["results"] as? String ?? "").components(separatedBy: "\n").count { $0.hasPrefix("unique_id: ") }
    }

    /// What the assistant gets: each found id, and whether its read tool opens it.
    private func found(_ env: Env, _ arguments: [String: JSONValue] = ["query": .string(Self.word)]) async throws -> [Bool] {
        let context = ToolContext(db: env.pool, translator: MockChatIdTranslator())
        let output = try await PrivacyToolHarness.output(of: EmailSearchTool(context: context), arguments: arguments)
        let data = try #require(output.data(using: .utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let results = object["results"] as? String ?? ""
        let ids = results.components(separatedBy: "\n").filter { $0.hasPrefix("unique_id: ") }
            .compactMap { Int($0.dropFirst("unique_id: ".count)) }
        var opened: [Bool] = []
        for id in ids {
            let text = try await PrivacyToolHarness.output(
                of: EmailReadTool(context: context), arguments: ["unique_id": .int(id)])
            opened.append(!text.contains("message not found"))
        }
        return opened
    }

    @Test("An email that is gone is not found any more")
    func goneEmailIsNotFound() async throws {
        let env = try await makeEnv()
        let id = try await store(env, folder: "INBOX")
        #expect(try await found(env) == [true], "control: before the removal the search finds it and it opens")
        try await mergeRemoval(env, of: id)
        #expect(try await found(env) == [], "the search names an email that can't be opened")
        try await waitUntil { try await !isIndexed(id) }
        #expect(try await !isIndexed(id), "the search entry goes with the email")
        await finish(env, [id])
    }

    @Test("An email archived on another device is found once, in the Archive")
    func archivedEmailIsFoundOnce() async throws {
        let env = try await makeEnv()
        let id = try await store(env, folder: "INBOX")
        try await mergeRemoval(env, of: id)
        let archived = try await store(env, folder: "Archive")
        #expect(try await found(env) == [true], "the search names it twice, once with an id that can't be opened")
        try await waitUntil { try await !isIndexed(id) }
        #expect(try await !isIndexed(id))
        #expect(try await isIndexed(archived), "the Archive's own entry stays")
        await finish(env, [id, archived])
    }

    @Test("An entry left behind leads to the email where it is now, once, and is repaired", arguments: [true, false])
    func leftoverLeadsToTheMovedEmail(archiveIndexed: Bool) async throws {
        let env = try await makeEnv()
        let id = try await store(env, folder: "INBOX")
        try await leaveTheEntryBehind(env, of: id)
        let archived = try await store(env, folder: "Archive", indexed: archiveIndexed)
        #expect(try await found(env) == [true])
        try await waitUntil { try await !isIndexed(id) }
        #expect(try await !isIndexed(id))
        #expect(try await isIndexed(archived))
        #expect(try await found(env) == [true], "and after the repair")
        await finish(env, [id, archived])
    }

    @Test("A repaired entry is found by a search in the folder the email is in now")
    func repairedEntryIsInItsFolder() async throws {
        let env = try await makeEnv()
        let id = try await store(env, folder: "INBOX")
        try await leaveTheEntryBehind(env, of: id)
        let archived = try await store(env, folder: "Archive", indexed: false)
        func inArchive() async throws -> [String] {
            try await SearchIndex.shared.keywordSearch(query: Self.word, folderIds: ["\(Self.accountId):Archive"])
                .map(\.contentKey.rawValue)
        }
        #expect(try await inArchive() == [], "control: the entry left behind isn't in the Archive")
        #expect(try await found(env) == [true])
        try await waitUntil { try await inArchive() == [archived] }
        #expect(try await inArchive() == [archived])
        await finish(env, [id, archived])
    }

    /// Dates no other test's entries are near: the index is the process-wide one.
    @Test("A search of only dates leads to the moved email too")
    func datesOnly() async throws {
        let env = try await makeEnv()
        let days = 20_000
        let minutes = Double(-days * 24 * 60)
        let id = try await store(env, folder: "INBOX", minutes: minutes)
        try await leaveTheEntryBehind(env, of: id)
        let archived = try await store(env, folder: "Archive", indexed: false, minutes: minutes)
        func day(_ offset: Int) -> JSONValue {
            .string(Date().addingTimeInterval(Double(days + offset) * 86_400).formatted(.iso8601.year().month().day()))
        }
        let arguments = ["query": JSONValue.string("*"), "from_date": day(-2), "to_date": day(2)]
        #expect(try await found(env, arguments) == [true])
        try await waitUntil { try await isIndexed(archived) }
        #expect(try await isIndexed(archived), "the entry is repaired")
        #expect(try await !isIndexed(id))
        await finish(env, [id, archived])
    }

    @Test("A moved email keeps the place and the text of its better hit")
    func movedEmailKeepsItsPlaceAndText() async throws {
        let env = try await makeEnv()
        var ids = [try await store(env, "m0", folder: "INBOX", subject: "First", minutes: 10)]
        ids.append(try await store(env, folder: "INBOX", subject: "Moved", minutes: 20))
        try await leaveTheEntryBehind(env, of: ids[1])
        ids.append(try await store(env, "m2", folder: "INBOX", subject: "Third", minutes: 30))
        ids.append(try await store(env, folder: "Archive", subject: "Moved", minutes: 40))
        let results = try #require(try await search(env, sort: .dateDesc)["results"] as? String)
        let lines = results.components(separatedBy: "\n")
        #expect(lines.filter { $0.hasPrefix("subject: ") }
            == ["First", "Moved", "Third"].map { "subject: \($0) to \(Self.word)" })
        let snippets = lines.filter { $0.hasPrefix("search snippet: ") }
        #expect(snippets.count == 3)
        #expect(snippets.allSatisfy { $0.contains(Self.word) }, "each email's own text, no withheld note: \(snippets)")
        await finish(env, ids)
    }

    @Test("On a mail server an entry left behind is no other email with the same number")
    func leftoverOfAMailServerIsLeftOut() async throws {
        let env = try await makeEnv(.imap)
        let id = try await store(env, "7", folder: "INBOX")
        try await leaveTheEntryBehind(env, of: id)
        #expect(try await search(env)["results"] as? String == "No emails found with the query. Use a different query.")
        let other = try await store(env, "7", folder: "Archive", indexed: false)
        #expect(try await listed(search(env)) == 0)
        #expect(try await isIndexed(id), "nothing says where its email went, so the entry isn't moved")
        await finish(env, [id, other])
    }

    @Test("Entries left behind take no place: the pages are full and the count is of emails")
    func pagesAreFull() async throws {
        let env = try await makeEnv()
        var ids: [String] = []
        for i in 0..<26 { ids.append(try await store(env, "p\(i)", folder: "INBOX", minutes: Double(i + 1))) }
        for id in ids.prefix(5) { try await leaveTheEntryBehind(env, of: id) }
        let first = try await search(env), second = try await search(env, page: 2)
        #expect(listed(first) == 20)
        #expect(listed(second) == 1)
        #expect(first["totalItems"] as? Int == 21)
        #expect(first["totalPages"] as? Int == 2)
        await finish(env, ids)
    }

    @Test("While iOS has the databases suspended no entry is repaired; the next search does it")
    func noRepairWhileSuspended() async throws {
        let env = try await makeEnv()
        let id = try await store(env, folder: "INBOX")
        try await leaveTheEntryBehind(env, of: id)
        let archived = try await store(env, folder: "Archive", indexed: false)
        let heal = LocalFTSRekeyHeal(old: id, new: archived, newMessageId: "m1", newFolderId: "\(Self.accountId):Archive")
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        defer { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
        let repair = try #require(SearchView.repairDriftedEntries([heal], in: SearchIndex.shared))
        await repair.value
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
        #expect(try await isIndexed(id))
        #expect(try await !isIndexed(archived))
        #expect(try await found(env) == [true])
        try await waitUntil { try await isIndexed(archived) }
        #expect(try await isIndexed(archived), "control: the same repair works once iOS lets the app run")
        await finish(env, [id, archived])
    }
}
