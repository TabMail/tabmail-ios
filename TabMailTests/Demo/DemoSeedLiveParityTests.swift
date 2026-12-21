/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// The demo shows every seeded email as the live AI steps would leave it, so a screen that reads
/// one of those fields (the chat's AI Suggestion and the line under it, the inbox tag, the
/// shimmer) shows in the demo what it shows on a real account:
/// - an Inbox email from a person: a summary with its text message, a tag, and a suggestion with
///   its body, its text version and its other reply (`changeCommand`), cached like a live reply;
/// - an Inbox email from a no-reply sender: a summary, a tag, and the filtered sentinel (`AIService.processReply`), never cached (`AccountManager.storeSuggestion`);
/// - any other folder: the chat summary, no tag, and a suggestion only for a thread's newest email
///   from someone else, which the chat asks for in any folder but Drafts and Sent (#1734); nothing
///   for a draft (`ActiveAIQueue.chatSummaryAllowed`).
/// Seeds the real demo data into an installed `AppDatabase.shared`: `.serialized`, `.processGlobalState`.
@Suite("Demo seed — every email as the live AI steps leave it", .serialized, .processGlobalState)
struct DemoSeedLiveParityTests {
    private func install() throws -> (DatabasePool, URL, AppDatabase?) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-seed-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path,
            configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        return (pool, directory, previous)
    }

    private func finish(_ fixture: (DatabasePool, URL, AppDatabase?)) {
        InstalledTestDatabaseLifetime.finish(previous: fixture.2, pool: fixture.0, directory: fixture.1)
    }

    private static func nonEmpty(_ value: String?) -> Bool {
        !(value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @Test("Every seeded email carries what the live AI steps would store for it")
    func everySeededEmailMatchesLive() async throws {
        let fixture = try install()
        defer { finish(fixture) }
        try DemoSeed.seed()

        try await fixture.0.read { db in
            let headers = try MessageHeader
                .filter(Column("accountId") == DemoSeed.demoAccountId)
                .fetchAll(db)
            let folders = try Folder.filter(Column("accountId") == DemoSeed.demoAccountId).fetchAll(db)
            let roles = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.role) })
            #expect(headers.count == 16)
            // The newest email of each thread, drafts left out as the chat leaves them out; an email
            // with no thread stands alone.
            let newestIds = Set(Dictionary(grouping: headers.filter { roles[$0.folderId] != .drafts }) {
                $0.computedThreadId.isEmpty ? $0.id : $0.computedThreadId
            }.values.compactMap { thread in thread.max { $0.date < $1.date }?.id })
            var newestElsewhere: Set<String> = []

            for header in headers {
                let id = header.messageId
                let role = roles[header.folderId]
                let cacheKey = try #require(MessageAICache.cacheKey(
                    accountId: DemoSeed.demoAccountId, folderPath: header.folderPath,
                    rfc822MessageId: header.rfc822MessageId ?? ""))
                let cache = try MessageAICache.fetchOne(db, key: cacheKey)
                let cachedSuggestion = cache?.suggestion

                let summaryAllowed = try ActiveAIQueue.chatSummaryAllowed(header, db: db)
                #expect(summaryAllowed == (role != .drafts), "\(id)")
                if !summaryAllowed {
                    #expect(header.summaryBlurb == nil, "\(id): a draft is never summarized")
                    #expect(header.summaryTextMessage == nil, "\(id)")
                    #expect(header.actionTag == nil, "\(id)")
                    #expect(header.suggestion == nil, "\(id)")
                    continue
                }
                #expect(Self.nonEmpty(header.summaryBlurb), "\(id): summary")
                #expect(Self.nonEmpty(header.summaryTextMessage), "\(id): summary text message")

                if role == .inbox {
                    #expect(header.isInInbox, "\(id)")
                    #expect(header.actionTag != nil, "\(id): an Inbox email is tagged")
                } else {
                    #expect(header.actionTag == nil, "\(id): only the Inbox is tagged")
                    guard role != .sent, newestIds.contains(header.id) else {
                        #expect(header.suggestion == nil, "\(id): no step asks for its reply")
                        continue
                    }
                    newestElsewhere.insert(id)
                }
                // THE INVARIANT (#1734): the chat has nothing to ask the AI for.
                #expect(ActiveAIQueue.replyDone(header, forChat: true), "\(id): opening its chat would ask for a reply")

                if EmailFilter.isNoReply(header.fromAddress) {
                    #expect(header.suggestion == ReplyResult.filtered, "\(id): the filtered sentinel")
                    #expect(cachedSuggestion == nil, "\(id): the sentinel is not cached")
                } else {
                    let suggestion = try #require(header.suggestion, "\(id): a suggestion")
                    let changeCommand = suggestion.changeCommand
                    let textMessage = suggestion.textMessage
                    #expect(Self.nonEmpty(suggestion.body), "\(id): reply body")
                    #expect(Self.nonEmpty(textMessage), "\(id): reply text message")
                    #expect(Self.nonEmpty(changeCommand), "\(id): the other reply")
                    #expect(cachedSuggestion == suggestion, "\(id): cached like a live reply")
                }
            }
            #expect(newestElsewhere == ["demo-msg-12", "demo-msg-13"], "control: the two newest emails outside the Inbox were checked")
        }
    }

    /// The chat's reply field shows the AI Suggestion and the line under it for every seeded Inbox
    /// email from a person, whichever of them is its chat's newest.
    @Test("The AI Suggestion and its other reply show for every Inbox email from a person")
    func chatShowsTheOtherReply() async throws {
        let fixture = try install()
        defer { finish(fixture) }
        try DemoSeed.seed()

        try await fixture.0.read { db in
            let people = try MessageHeader
                .filter(Column("accountId") == DemoSeed.demoAccountId && Column("isInInbox") == true)
                .fetchAll(db)
                .filter { !EmailFilter.isNoReply($0.fromAddress) }
            #expect(!people.isEmpty)
            for header in people {
                let shown = ChatReplyField.shown(newest: header, usersTurn: false, onlyTo: nil, sendingAccountId: nil)
                let alternative = ChatReplyField.alternative(shown: shown)
                #expect(shown != nil, "\(header.messageId): the AI Suggestion shows")
                #expect(alternative != nil, "\(header.messageId): the line under it shows")
            }
        }
    }
}
