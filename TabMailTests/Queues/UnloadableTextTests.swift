/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Gmail answers a large text separately from its email. Email 22's can't be loaded (#2323).
///
/// THE SYSTEM PROPERTY: an email Gmail still has is never removed from the phone or taken for empty because of its text.
///
/// Real: both body queues, the opened email, the preview, the Gmail reader and the database. Made up: Gmail's answers.
@Suite("An email whose text can't be loaded", .serialized, .processGlobalState)
struct UnloadableTextTests {
    enum Queue: String, CaseIterable, Sendable { case newMail, olderMail }

    /// What Gmail answers for the large text of email 22.
    enum Answer: String, CaseIterable, Sendable {
        case notFound, gone, garbled, empty, badRequest
        /// 404 for the text of an email that 22 carries.
        case notFoundInAnAttachedEmail

        var response: FakeHTTP.CannedResponse {
            switch self {
            case .notFound, .notFoundInAnAttachedEmail: .status(404)
            case .gone: .status(410)
            case .badRequest: .status(400)
            case .garbled: .json(raw: #"{"size": 3000000, "data": "*"}"#)
            case .empty: .json(raw: #"{"size": 3000000}"#)
            }
        }
        /// Several of these in a row could come from the account or from Google: not this email's fault.
        var isSetAside: Bool { self != .badRequest }
    }

    private static let small = #"{"mimeType": "text/plain", "filename": "", "body": {"size": 6, "data": "V29yZHMu"}"#
    private static let large = #"{"mimeType": "text/plain", "filename": "", "body": {"size": 3000000, "attachmentId": "a22"}"#

    /// `part`: the start of the payload, without its closing brace.
    private static func email(_ id: String, _ part: String) -> FakeHTTP.CannedResponse {
        .json(raw: """
        {"id": "\(id)", "threadId": "\(id)", "internalDate": "1700000000000", "labelIds": ["INBOX"], "snippet": "",
         "payload": \(part), "headers": [
          {"name": "Message-ID", "value": "<epoch-fixture-\(id)@example.com>"}, {"name": "Subject", "value": "Plans"},
          {"name": "From", "value": "sender@example.com"}, {"name": "Content-Type", "value": "text/plain; charset=UTF-8"}]}}
        """)
    }

    /// What Gmail answers for email 22 and for its large text; a test can change both.
    private final class Gmail: Sendable {
        let email = Mutex(UnloadableTextTests.email("22", UnloadableTextTests.large))
        let text = Mutex(FakeHTTP.CannedResponse.status(404))
        /// Deleted in Gmail after the first answer.
        let isDeletedByTheNextRead = Mutex(false)

        func answerEmail() -> FakeHTTP.CannedResponse {
            let answer = email.withLock { $0 }
            if isDeletedByTheNextRead.withLock({ $0 }) { email.withLock { $0 = .status(404) } }
            return answer
        }
    }

    private struct World {
        let folder: String, pool: DatabasePool, http: FakeHTTP.Scenario, gmail = Gmail()
        func row(_ id: String) throws -> MessageHeader? {
            try pool.read { try MessageHeader.filter(Column("messageId") == id).fetchOne($0) }
        }
        func hasText(_ id: String) throws -> Bool {
            guard let row = try row(id) else { return false }
            let body = try pool.read { try MessageBody.fetchOne($0, key: row.id) }
            return row.bodyComplete && body?.htmlContent?.contains("Words.") == true
        }
        /// How often the large text of email 22 was asked for.
        var tries: Int { http.servedCallSequence().filter { $0.hasSuffix("/attachments/a22") }.count }
    }

    /// `body` with the three emails on the phone, their texts not yet read.
    private func withWorld(
        _ name: String, _ kind: Queue = .newMail, isolation: isolated (any Actor)? = #isolation, _ body: (World) async throws -> Void
    ) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        let account = "unloadable-\(name)", folder = kind == .newMail ? "INBOX" : "Label_1"
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: account, path: folder, role: kind == .newMail ? .inbox : .custom, pool: pool)
        try FolderEpochTestFixture.insertHeaders(accountId: account, path: folder, uids: [21, 22, 23], pool: pool)
        try await pool.write { try $0.execute(sql: "UPDATE messageHeader SET isInInbox = ?, snippet = ''", arguments: [kind == .newMail]) }
        // A text read counts as complete only for an email the search index holds, as every synced one is.
        try await SearchIndex.shared.removeMessagesForAccount(accountId: account)
        _ = try await SearchIndex.shared.indexHeaders(try await pool.read { try MessageHeader.fetchAll($0) }.map {
            FTSHeaderRecord(contentKey: ContentKey(rawValue: $0.id), headerId: $0.id, messageId: $0.messageId, subject: $0.subject,
                            from: $0.from, to: $0.to, dateMs: Int64($0.date.timeIntervalSince1970 * 1000))
        })

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        for id in ["21", "23"] { http.register(path: "/messages/\(id)", response: Self.email(id, Self.small)) }
        let world = World(folder: folder, pool: pool, http: http), gmail = world.gmail
        http.register(path: "/messages/22") { _ in gmail.answerEmail() }
        http.register(path: "/messages/22/attachments/a22") { _ in gmail.text.withLock { $0 } }
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)

        SyncEngine.backfillPowerStateForTesting.withLock { $0 = (fastSync: true, lowPowerMode: false, onPower: true, batteryLevel: 1) }
        defer { SyncEngine.backfillPowerStateForTesting.withLock { $0 = nil } }
        NetworkMonitor.setConnectedForTesting(true)
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(true)
        try await TestProviderRegistry.withRegisteredProvider(accountId: account, provider: provider) {
            try await body(world)
        }
        await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
        await ActiveAIQueue.shared.setDispatchSuppressedForTesting(false)
        try await SearchIndex.shared.removeMessagesForAccount(accountId: account)
    }

    /// Older mail is asked for again as long as every read of it fails (IOS-BODY-007). This many requests are enough then.
    private static let mostRequests = 100

    /// Two returns to the app and one new start: each reads what waits, and gives an email that couldn't be read four tries.
    private func readWhatWaits(_ kind: Queue, in world: World) async {
        func goesOn(_ hasDownloadsLeft: Bool) async -> Bool {
            guard hasDownloadsLeft, world.http.servedCallSequence().count < Self.mostRequests else { return false }
            try? await Task.sleep(for: .milliseconds(20))
            return true
        }
        await DownloadGateHarness.withPath(DownloadGateHarness.unmeteredWiFi, wifiOnly: true) {
            for returns in [2, 1] {
                let newMail = ActiveBodyQueue(), olderMail = BackfillBodyQueue()
                for _ in 1...returns {
                    if kind == .newMail {
                        await newMail.repopulateFromDatabase()
                        while await goesOn(await newMail.hasDownloadsLeft) {}
                    } else {
                        await olderMail.repopulateFromDatabase()
                        while await goesOn(await olderMail.hasDownloadsLeft) {}
                    }
                }
                await newMail.cancelAllInFlight()
                await olderMail.cancelAllInFlight()
                await newMail.awaitDurableWritesForTesting()
                await olderMail.awaitDurableWritesForTesting()
            }
        }
    }

    @Test("It stays on the phone, unread",
          arguments: Queue.allCases, Answer.allCases)
    func inAGroup(kind: Queue, answer: Answer) async throws {
        try await withWorld("\(kind)-\(answer)", kind) { world in
            world.gmail.text.withLock { $0 = answer.response }
            if answer == .notFoundInAnAttachedEmail {
                let carrying = Self.email("22", """
                {"mimeType": "multipart/mixed", "filename": "", "body": {"size": 0}, "parts": [\(Self.small)},
                 {"mimeType": "message/rfc822", "filename": "Inner.eml", "body": {"size": 0}, "parts": [\(Self.large)}]}]
                """)
                world.gmail.email.withLock { $0 = carrying }
            }
            await readWhatWaits(kind, in: world)

            let email = try #require(try world.row("22"), "not on the phone, though it is in Gmail")
            #expect(!email.bodyEmptyConfirmed && !email.bodyComplete, "taken for empty or read after \(world.tries) tries")
            #expect(email.actionTag == nil && email.summaryBlurb == nil)
            #expect(email.bodyMetadataOversized == answer.isSetAside, "set aside")
            guard answer.isSetAside else { return }
            #expect(world.tries == 2)
            for id in ["21", "23"] {
                let hasText = try world.hasText(id)
                #expect(hasText, "email \(id)")
            }
        }
    }

    @Test("An email deleted after Gmail answered it is still found gone by the next read", arguments: Queue.allCases)
    func deletedInBetween(kind: Queue) async throws {
        try await withWorld("deleted-\(kind)", kind) { world in
            world.gmail.isDeletedByTheNextRead.withLock { $0 = true }
            await readWhatWaits(kind, in: world)
            #expect(world.tries == 1, "control: the text was asked for, once")
            let row = try world.row("22")
            #expect(row == nil)
            for id in ["21", "23"] {
                let hasText = try world.hasText(id)
                #expect(hasText, "email \(id)")
            }
        }
    }

    @Test("Opened, it stays on the phone and says that it can't be loaded; a pull asks again")
    func openedAndPulled() async throws {
        try await withWorld("opened") { world in
            let email = try #require(try world.row("22"))
            for _ in 1...2 {
                do {
                    try await AccountManager.shared.fetchBody(for: email)
                    Issue.record("there is no text to show")
                } catch {
                    #expect(BodyFetchRefusal.endsPolling(error), "\(error)")
                }
            }
            await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            #expect(world.tries == 1, "opening it again doesn't ask again")
            let aside = try #require(try world.row("22"))
            #expect(aside.isBodyQuarantined && !aside.bodyEmptyConfirmed)

            world.gmail.text.withLock { $0 = .json(raw: #"{"size": 6, "data": "V29yZHMu"}"#) }
            try await AccountManager.shared.fetchBody(for: aside, replaceExistingBody: true)
            let hasText = try world.hasText("22"), row = try world.row("22")
            #expect(hasText)
            #expect(row?.isBodyQuarantined == false)
        }
    }

    @Test("The list's preview asks for it once")
    @MainActor
    func preview() async throws {
        try await withWorld("preview") { world in
            let email = try #require(try world.row("22")), path = world.folder
            let folder = try #require(try await world.pool.read { try Folder.filter(Column("path") == path).fetchOne($0) })
            for _ in 1...2 {
                _ = await InboxViewModel(folders: [folder]).runSnippetBatchForTesting([email.id])
                await ActiveBodyQueue.shared.awaitDurableWritesForTesting()
            }
            #expect(world.tries == 1)
            let row = try world.row("22")
            #expect(row?.isBodyQuarantined == true)
        }
    }

    @Test("It isn't taken for a lost connection")
    func isNoConnectionError() {
        #expect(!SyncEngine.isConnectionError(ProviderStructureUnreadable(underlying: GmailTextPart.Unreadable())))
        let notFound = ProviderError.networkError(underlying: HTTPError.networkError(statusCode: 404))
        #expect(!SyncEngine.isConnectionError(ProviderStructureUnreadable(underlying: notFound)))
        #expect(!isHttpGoneStatus(ProviderStructureUnreadable(underlying: notFound)))
    }
}
