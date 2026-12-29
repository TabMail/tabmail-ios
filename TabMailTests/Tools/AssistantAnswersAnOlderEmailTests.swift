/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// The assistant writes a reply to, or a forward of, an older email whose stored page has expired (#2387).
///
/// THE SYSTEM PROPERTY: what the assistant writes about an email is written from the email's text, not from its preview.
///
/// Real: the assistant's tools, the loader, the Gmail reader, the search index, the page's expiry and the database. Made
/// up: Gmail's answers, and the AI that writes: it only keeps what it was given.
@Suite("The assistant answers an older email whose page has expired", .serialized, .processGlobalState)
@MainActor
struct AssistantAnswersAnOlderEmailTests {
    enum Way: String, CaseIterable, Sendable { case reply, forward }

    private nonisolated static let account = "assistant-older-email", old = "901"
    /// Far behind what a preview holds.
    private static let lastWords = "The key is under the blue pot."
    private static let text = String(repeating: "We walked along the river and talked about the garden. ", count: 40) + lastWords

    private static var email: FakeHTTP.CannedResponse {
        .json(raw: """
        {"id": "\(old)", "threadId": "\(old)", "internalDate": "1700000000000", "labelIds": ["Label_1"], "snippet": "",
         "payload": {"mimeType": "text/plain", "filename": "", "body": {"size": \(text.utf8.count),
          "data": "\(Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"))"},
         "headers": [{"name": "Message-ID", "value": "<epoch-fixture-\(old)@example.com>"}, {"name": "Subject", "value": "Plans"},
          {"name": "From", "value": "sender@example.com"}, {"name": "Content-Type", "value": "text/plain; charset=UTF-8"}]}}
        """)
    }

    private struct World {
        let pool: DatabasePool
        func row() throws -> MessageHeader {
            try #require(try pool.read { try MessageHeader.filter(Column("messageId") == AssistantAnswersAnOlderEmailTests.old).fetchOne($0) })
        }
        func hasPage() throws -> Bool {
            let id = try row().id
            return try pool.read { try MessageBody.fetchOne($0, key: id) } != nil
        }
        /// The app's own expiry, 30 days after the page was stored.
        func expirePage() async throws {
            let id = try row().id, longAgo = Date().addingTimeInterval(-30 * 86_400)
            try await pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET htmlCachedAt = ? WHERE id = ?", arguments: [longAgo, id])
            }
            await SyncEngine.runEvictStaleBodies(dbPool: PrioritizedDatabase(pool: pool), undoProtectedBodyIds: [], afterEachPage: {})
        }
        /// The email's text as the AI that writes gets it.
        @MainActor
        func writerGets(_ way: Way, loadBody: @escaping ToolContext.BodyLoader = ToolContext.loadBody) async throws -> String {
            let translator = MockChatIdTranslator()
            await translator.seed(try row().id, as: 7)
            let context = ToolContext(db: pool, translator: translator, router: AgentToolRouter(), loadBody: loadBody)
            let given = Mutex<String?>(nil)
            let writer: EmailReplyTool.ComposeEdit = { context, _, _, _ in
                given.withLock { $0 = context.bodyText }
                throw InlineEditFailure(message: "Nothing is written here.")
            }
            let run = Task { @MainActor in
                let words: JSONValue = .string("Thank them")
                switch way {
                case .reply:
                    _ = try? await EmailReplyTool(context: context, composeEdit: writer)
                        .execute(arguments: ["unique_id": .int(7), "request": words], invocation: ComposeTestOrigin.invocation)
                case .forward:
                    _ = try? await EmailForwardTool(context: context, composeEdit: writer).execute(
                        arguments: ["unique_id": .int(7), "to": .array([.string("pat@example.com")]), "request": words],
                        invocation: ComposeTestOrigin.invocation)
                }
            }
            for _ in 0..<1000 where given.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(5)) }
            run.cancel()
            await run.value
            return try #require(given.withLock { $0 }, "control: the AI was asked to write")
        }
    }

    /// A folder with the older email, read once as the app reads it, and as many newer ones as keep their pages.
    private func withWorld(_ body: (World) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        let demo = DemoModeStore.shared.isActive
        DemoModeStore.shared.isActive = false
        defer { DemoModeStore.shared.isActive = demo }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.account, path: "Label_1", role: .custom, pool: pool)
        let newer = Array(1...SyncConfig.bodyCacheRecentPerFolder)
        try FolderEpochTestFixture.insertHeaders(accountId: Self.account, path: "Label_1", uids: newer + [Int(Self.old)!], pool: pool)
        try await pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET snippet = ''")
            try db.execute(sql: "UPDATE messageHeader SET date = ? WHERE messageId <> ?", arguments: [Date(), Self.old])
        }
        try await SearchIndex.shared.removeMessagesForAccount(accountId: Self.account)
        _ = try await SearchIndex.shared.indexHeaders(try await pool.read { try MessageHeader.fetchAll($0) }.map {
            FTSHeaderRecord(contentKey: ContentKey(rawValue: $0.id), headerId: $0.id, messageId: $0.messageId, subject: $0.subject,
                            from: $0.from, to: $0.to, dateMs: Int64($0.date.timeIntervalSince1970 * 1000))
        })
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/messages/\(Self.old)", response: Self.email)
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        NetworkMonitor.setConnectedForTesting(true)
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
        let world = World(pool: pool)
        try await TestProviderRegistry.withRegisteredProvider(accountId: Self.account, provider: provider) {
            try await AccountManager.shared.fetchBody(for: try world.row())
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            #expect(try world.hasPage(), "control: the page is stored")
            try await body(world)
        }
        await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
        try await SearchIndex.shared.removeMessagesForAccount(accountId: Self.account)
    }

    @Test("Control: with the page stored, the AI gets the whole text", arguments: Way.allCases)
    func pageStored(_ way: Way) async throws {
        try await withWorld { world in
            let given = try await world.writerGets(way)
            #expect(given.contains(Self.lastWords), "\(way): the AI got \(given.count) of \(Self.text.count) characters")
        }
    }

    @Test("With the page expired, the AI still gets the whole text", arguments: Way.allCases)
    func pageExpired(_ way: Way) async throws {
        try await withWorld { world in
            try await world.expirePage()
            #expect(try !world.hasPage(), "control: the page has expired")
            let key = ContentKey(rawValue: try world.row().id)
            let indexed = try await SearchIndex.shared.bodyText(contentKey: key)
            #expect(indexed?.contains(Self.lastWords) == true, "control: the search index has the whole text")
            let preview = try world.row().snippet
            let given = try await world.writerGets(way)
            #expect(given.contains(Self.lastWords),
                    "\(way): the AI got \(given.count) of \(Self.text.count) characters, the preview line: \(given == preview)")
        }
    }

    @Test("With the page expired and the account not answering, the AI gets the preview", arguments: Way.allCases)
    func pageNotLoaded(_ way: Way) async throws {
        try await withWorld { world in
            try await world.expirePage()
            let preview = try world.row().snippet
            #expect(!preview.isEmpty, "control: the email has a preview")
            #expect(try await world.writerGets(way, loadBody: { _ in throw ProviderError.notConnected }) == preview)
        }
    }

    @Test("A request that no chat on the screen made loads nothing and writes nothing", arguments: Way.allCases)
    func nobodyAsked(_ way: Way) async throws {
        try await withWorld { world in
            try await world.expirePage()
            #expect(try !world.hasPage(), "control: the page has expired")
            let translator = MockChatIdTranslator()
            await translator.seed(try world.row().id, as: 7)
            let loads = Mutex(0), written = Mutex(false)
            let context = ToolContext(db: world.pool, translator: translator, router: AgentToolRouter(),
                                      loadBody: { _ in loads.withLock { $0 += 1 } })
            let writer: EmailReplyTool.ComposeEdit = { _, _, _, _ in
                written.withLock { $0 = true }
                throw InlineEditFailure(message: "Nothing is written here.")
            }
            let answer: String
            switch way {
            case .reply:
                answer = try await ComposeTestOrigin.runWithoutOrigin(
                    EmailReplyTool(context: context, composeEdit: writer), arguments: ["unique_id": .int(7), "request": .string("Thank them")])
            case .forward:
                answer = try await ComposeTestOrigin.runWithoutOrigin(
                    EmailForwardTool(context: context, composeEdit: writer),
                    arguments: ["unique_id": .int(7), "to": .array([.string("pat@example.com")]), "request": .string("Thank them")])
            }
            #expect(answer.contains(ComposeOrigin.noScreenReason), "refused because no chat asked")
            #expect(loads.withLock { $0 } == 0, "the page is loaded for nobody")
            #expect(!written.withLock { $0 }, "the AI was asked to write")
        }
    }

    @Test("An answer ended while the page loads writes nothing", .timeLimit(.minutes(1)), arguments: Way.allCases)
    func endedWhileLoading(_ way: Way) async throws {
        try await withWorld { world in
            let translator = MockChatIdTranslator()
            await translator.seed(try world.row().id, as: 7)
            let loading = Mutex(false), written = Mutex(false)
            let context = ToolContext(db: world.pool, translator: translator, router: AgentToolRouter(), loadBody: { _ in
                loading.withLock { $0 = true }
                try await Task.sleep(for: .seconds(600))
            })
            let writer: EmailReplyTool.ComposeEdit = { _, _, _, _ in
                written.withLock { $0 = true }
                throw InlineEditFailure(message: "Nothing is written here.")
            }
            let run = Task { @MainActor in
                switch way {
                case .reply:
                    try await EmailReplyTool(context: context, composeEdit: writer).execute(
                        arguments: ["unique_id": .int(7), "request": .string("Thank them")], invocation: ComposeTestOrigin.invocation)
                case .forward:
                    try await EmailForwardTool(context: context, composeEdit: writer).execute(
                        arguments: ["unique_id": .int(7), "to": .array([.string("pat@example.com")]), "request": .string("Thank them")],
                        invocation: ComposeTestOrigin.invocation)
                }
            }
            for _ in 0..<1000 where !loading.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(loading.withLock { $0 }, "control: the page is being loaded")
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(!written.withLock { $0 }, "the AI was still asked to write")
        }
    }
}
