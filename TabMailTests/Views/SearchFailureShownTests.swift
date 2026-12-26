/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import TabMail

/// A server search that failed is not "No Results" (ios#1030). The real search page is hosted, typed
/// into and submitted; the accounts' providers answer or fail.
@Suite("Search says which account it couldn't search", .serialized, .processGlobalState)
@MainActor
struct SearchFailureShownTests {
    nonisolated private static let sam = "sam@example.com"
    nonisolated private static let alex = "alex@example.com"
    nonisolated private static let note = "Only emails on this iPhone were searched."
    /// Matches no email on the device.
    nonisolated private static let query = "zzpicnic"

    private struct Failure: Error {}

    /// One Gmail account (searched in one call) and one IMAP account with two folders.
    private struct World {
        let pool: DatabasePool
        let window: UIWindow
        let sam: MockEmailProvider
        let alex: MockEmailProvider

        /// What VoiceOver reads on the page.
        @MainActor var words: String { HostedAccessibility.labels(in: window).joined(separator: " | ") }
        @MainActor func says(_ text: String) -> Bool { words.contains(text) }
    }

    /// Holds a provider's answer until the test releases it, also after the search was cancelled.
    private actor Gate {
        private var isOpen = false
        private var parked: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0

        func wait() async {
            arrivals += 1
            guard !isOpen else { return }
            await withCheckedContinuation { parked.append($0) }
        }

        func open() {
            isOpen = true
            let waiting = parked
            parked.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }

    nonisolated private static func hit(_ id: String) -> MessageHeaderInfo {
        MessageHeaderInfo(
            messageId: id, rfc822MessageId: "\(id)@example.com", inReplyTo: nil, references: [], threadId: nil,
            subject: "Bring a blanket \(id)", from: "Maria", fromAddress: "maria@example.com", to: sam,
            cc: "", bcc: "", replyTo: nil, date: Date(), snippet: "See you there",
            isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil)
    }

    private func withPage(index: SearchIndex = .shared, _ body: (World) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted page")
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir) }
        let suffix = UUID().uuidString.prefix(8)
        var samAccount = Account(emailAddress: Self.sam, displayName: "Sam", provider: .gmail)
        samAccount.id = "search-sam-\(suffix)"
        var alexAccount = Account(emailAddress: Self.alex, displayName: "Alex", provider: .imap)
        alexAccount.id = "search-alex-\(suffix)"
        let accounts = [samAccount, alexAccount]
        try await pool.write { db in for account in accounts { try account.insert(db) } }
        var folders: [Folder] = []
        for (account, path, role) in [(samAccount, "INBOX", FolderRole.inbox), (alexAccount, "INBOX", .inbox), (alexAccount, "Work", .custom)] {
            try FolderEpochTestFixture.insertFolder(accountId: account.id, path: path, role: role, pool: pool)
            folders.append(try #require(try FolderEpochTestFixture.readFolder(accountId: account.id, path: path, pool: pool)))
        }
        let sam = MockEmailProvider()
        let alex = MockEmailProvider()
        await AccountManager.shared.registerProviderForTesting(accountId: samAccount.id, provider: sam)
        await AccountManager.shared.registerProviderForTesting(accountId: alexAccount.id, provider: alex)

        let store = NavigationStore()
        store.accounts = accounts
        store.folders = folders
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(
            rootView: SearchView(folders: folders, scopeTitle: "Inbox", searchIndex: index).environment(store))
        window.makeKeyAndVisible()
        var failure: (any Error)?
        do {
            try await HostedAccessibility.withAutomation {
                try await body(World(pool: pool, window: window, sam: sam, alex: alex))
            }
        } catch { failure = error }
        window.isHidden = true
        window.rootViewController = nil
        await AccountManager.shared.unregisterProviderForTesting(accountId: samAccount.id)
        await AccountManager.shared.unregisterProviderForTesting(accountId: alexAccount.id)
        if let failure { throw failure }
    }

    // MARK: - No results at all

    @Test("When no server answered, the page names the accounts and says only this iPhone was searched")
    func nobodyAnswered() async throws {
        try await withPage { page in
            await page.sam.setSearchHook { _, _ in throw Failure() }
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)

            #expect(await waitUntil { page.says(Self.note) }, "\(page.words)")
            #expect(page.says("Couldn't search \(Self.sam) and \(Self.alex)"), "\(page.words)")
            #expect(!page.says("No Results"), "a failed search was shown as an empty one: \(page.words)")
        }
    }

    @Test("When another account answered with nothing, the page doesn't say only this iPhone was searched")
    func oneAnsweredWithNothing() async throws {
        try await withPage { page in
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)

            #expect(await waitUntil { page.says("Couldn't search \(Self.alex)") }, "\(page.words)")
            try await settle()
            #expect(!page.says(Self.note), "a server was searched too: \(page.words)")
            #expect(!page.says(Self.sam), "an account that answered was named: \(page.words)")
            #expect(!page.says("No Results"))
        }
    }

    /// Waits out the page's real limit of 10 seconds for one account.
    @Test("A server that gives no answer in time counts as failed")
    func noAnswerInTime() async throws {
        try await withPage { page in
            await page.sam.setSearchHook { _, _ in
                try await Task.sleep(for: .seconds(60))
                return []
            }
            try await submit(Self.query, in: page)

            #expect(await waitUntil(seconds: 20) { page.says("Couldn't search \(Self.sam)") }, "\(page.words)")
            #expect(!page.says(Self.alex), "an account that answered was named: \(page.words)")
            #expect(!page.says("No Results"))
        }
    }

    @Test("When the search on this iPhone failed too, the page doesn't claim it")
    func localSearchFailedToo() async throws {
        try await withPage { page in
            try await page.pool.write { try $0.execute(sql: "ALTER TABLE messageHeader RENAME TO messageHeaderAway") }
            await page.sam.setSearchHook { _, _ in throw Failure() }
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)

            #expect(await waitUntil { page.says("Couldn't search \(Self.sam) and \(Self.alex)") }, "\(page.words)")
            try await settle()
            #expect(!page.says(Self.note), "the search on this iPhone didn't finish: \(page.words)")
        }
    }

    private func indexOneEmail(subject: String, in index: SearchIndex, page: World) async throws {
        let folderId = try #require(try await page.pool.read { db in
            try Folder.filter(Column("path") == "INBOX").fetchOne(db)?.id
        })
        _ = try await index.indexHeaders([FTSHeaderRecord(
            contentKey: ContentKey(rawValue: "\(folderId):1"), headerId: "\(folderId):1", messageId: "1", subject: subject,
            from: "maria@example.com", to: Self.sam, dateMs: Int64(Date().timeIntervalSince1970 * 1000), folderId: folderId)])
    }

    @Test("Another text's page says only this iPhone was searched once that search has ended, not before")
    func anotherTextWaitsForItsOwnSearch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("search-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let holds = Mutex(false)
        let isHeld = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let index = SearchIndex(directoryForTesting: directory, statementTraceForTesting: { statement in
            guard statement.contains("MATCH"), holds.withLock({ $0 }) else { return }
            isHeld.withLock { $0 = true }
            _ = release.wait(timeout: .now() + 10)
        })
        try await index.initialize()

        try await withPage(index: index) { page in
            // Without an indexed email the index isn't asked at all.
            try await indexOneEmail(subject: "Bring a blanket", in: index, page: page)
            await page.sam.setSearchHook { _, _ in throw Failure() }
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)
            #expect(await waitUntil { page.says(Self.note) }, "control: \(page.words)")

            holds.withLock { $0 = true }
            try await submit("zzother", in: page)
            #expect(await waitUntil { isHeld.withLock { $0 } }, "control: the search on this iPhone is under way")
            #expect(await waitUntil { page.says("Couldn't search \(Self.sam) and \(Self.alex)") }, "\(page.words)")
            #expect(!page.says(Self.note), "this iPhone is still being searched: \(page.words)")

            holds.withLock { $0 = false }
            release.signal()
            #expect(await waitUntil { page.says(Self.note) }, "\(page.words)")
        }
    }

    @Test("The page repairs an entry left behind by an email that moved")
    func entryLeftBehindIsRepaired() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("search-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = SearchIndex(directoryForTesting: directory, statementTraceForTesting: { _ in })
        try await index.initialize()

        try await withPage(index: index) { page in
            // The Gmail account's email is in the Archive; its entry still says Inbox, where this page searches.
            let account = try #require(try await page.pool.read { db in
                try Account.filter(Column("provider") == AccountProvider.gmail.rawValue).fetchOne(db)
            })
            let email = MessageHeader(
                messageId: "1", subject: Self.query, from: "Maria", fromAddress: "maria@example.com", to: Self.sam,
                date: Date(), snippet: "", folderId: "\(account.id):Archive", accountId: account.id, folderPath: "Archive",
                isInInbox: false)
            try FolderEpochTestFixture.insertFolder(accountId: account.id, path: "Archive", role: .archive, pool: page.pool)
            try await page.pool.write { db in try email.insert(db) }
            let left = "\(account.id):INBOX:1"
            _ = try await index.indexHeaders([FTSHeaderRecord(
                contentKey: ContentKey(rawValue: left), headerId: left, messageId: "1", subject: Self.query,
                from: "maria@example.com", to: Self.sam, dateMs: Int64(Date().timeIntervalSince1970 * 1000),
                folderId: "\(account.id):INBOX")])
            try await submit(Self.query, in: page)

            let present = ContentKey(rawValue: email.id)
            #expect(await waitUntilAsync { (try? await index.isIndexed(contentKey: present)) == true })
            #expect(try await !index.isIndexed(contentKey: ContentKey(rawValue: left)))
        }
    }

    @Test("Searching the same text again keeps saying only this iPhone was searched")
    func sameTextAgainKeepsTheNote() async throws {
        try await withPage { page in
            let gate = Gate()
            await gate.open()
            for provider in [page.sam, page.alex] {
                await provider.setSearchHook { _, _ in
                    await gate.wait()
                    throw Failure()
                }
            }
            try await submit(Self.query, in: page)
            #expect(await waitUntil { page.says(Self.note) }, "control: \(page.words)")

            try await pressReturn(in: page)
            #expect(await waitUntilAsync { await gate.arrivals == 6 }, "control: the servers were asked again")
            try await settle()
            #expect(page.says(Self.note), "\(page.words)")
        }
    }

    /// A step of the search in the index on this iPhone that can go wrong by itself.
    enum BrokenStep: CaseIterable, Sendable { case notOpen, query, emailsOfTheHits }

    @Test("When the index on this iPhone couldn't be searched, the page doesn't claim it", arguments: BrokenStep.allCases)
    func indexSearchFailed(at step: BrokenStep) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("search-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // The database the page reads is opened after the index.
        let pagePool = Mutex<DatabasePool?>(nil)
        let index = SearchIndex(directoryForTesting: directory, statementTraceForTesting: { statement in
            // The index is asked after the first look through the emails and before the hits' emails are read.
            guard step == .emailsOfTheHits, statement.contains("MATCH"), let pool = pagePool.withLock({ $0 }) else { return }
            try? pool.writeWithoutTransaction { try $0.execute(sql: "ALTER TABLE messageHeader RENAME TO messageHeaderAway") }
        })
        if step == .notOpen {
            try Data().write(to: directory)
        } else {
            try await index.initialize()
        }

        try await withPage(index: index) { page in
            if step != .notOpen {
                try await indexOneEmail(subject: Self.query, in: index, page: page)
                pagePool.withLock { $0 = page.pool }
            }
            if step == .query {
                let file = try DatabaseQueue(path: directory.appendingPathComponent("fts.db").path)
                try await file.write { try $0.execute(sql: "DROP TABLE message_meta") }
            }
            await page.sam.setSearchHook { _, _ in throw Failure() }
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)

            #expect(await waitUntil { page.says("Couldn't search \(Self.sam) and \(Self.alex)") }, "\(page.words)")
            try await settle()
            #expect(!page.says(Self.note), "the search on this iPhone didn't finish: \(page.words)")
            let isOpen = await index.isReady
            #expect(isOpen == (step != .notOpen), "control")
            if step == .emailsOfTheHits {
                let isAway = try await page.pool.read { try $0.tableExists("messageHeaderAway") }
                #expect(isAway, "control: the hits' emails couldn't be read")
            }
        }
    }

    @Test("An IMAP account is named once: with one failed folder, and with two", arguments: [["Work"], ["INBOX", "Work"]])
    func imapAccountIsNamedOnce(failing: [String]) async throws {
        try await withPage { page in
            await page.alex.setSearchHook { _, folder in
                if failing.contains(folder) { throw Failure() }
                return []
            }
            try await submit(Self.query, in: page)

            #expect(await waitUntil { page.says("Couldn't search \(Self.alex)") }, "\(page.words)")
            try await settle()
            #expect(page.words.components(separatedBy: Self.alex).count == 2, "named more than once: \(page.words)")
        }
    }

    @Test("When every server answered with nothing, the page still says No Results")
    func everyoneAnsweredWithNothing() async throws {
        try await withPage { page in
            try await submit(Self.query, in: page)

            #expect(await waitUntil { page.says("No Results") }, "\(page.words)")
            try await settle()
            #expect(!page.says("Couldn't search"), "\(page.words)")
            #expect(!page.says(Self.note))
        }
    }

    // MARK: - Results from elsewhere

    @Test("With results from another account the list stays and its last line names the failed one")
    func resultsFromElsewhereStay() async throws {
        try await withPage { page in
            await page.sam.setSearchHook { _, _ in [Self.hit("hit-1")] }
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)

            let line = "Couldn't search \(Self.alex) on the server."
            #expect(await waitUntil { page.says(line) && page.says("Bring a blanket hit-1") }, "\(page.words)")
            let words = page.words
            let result = try #require(words.range(of: "Bring a blanket hit-1"))
            let notice = try #require(words.range(of: line))
            #expect(result.upperBound <= notice.lowerBound, "the line comes after the results: \(words)")
            #expect(!page.says(Self.note))
        }
    }

    private func pressOlder(in page: World) async throws {
        let label = "Search older emails"
        #expect(await waitUntil { page.says(label) }, "control: \(page.words)")
        let button = try #require(HostedAccessibility.elements(under: page.window).first { $0.accessibilityLabel == label })
        #expect(button.accessibilityActivate(), "control: it was pressed")
    }

    @Test("Searching older emails keeps naming the account that failed before, though it now answers")
    func olderEmailsKeepTheFailure() async throws {
        try await withPage { page in
            await page.sam.setSearchHook { _, _ in [Self.hit("hit-1")] }
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)
            let line = "Couldn't search \(Self.alex) on the server."
            #expect(await waitUntil { page.says(line) }, "control: \(page.words)")

            await page.sam.setSearchHook { _, _ in [Self.hit("hit-2")] }
            await page.alex.setSearchHook(nil)
            try await pressOlder(in: page)
            #expect(await waitUntil { page.says("Bring a blanket hit-2") }, "control: \(page.words)")
            try await settle()
            #expect(page.says(line), "the recent emails of that account are still not searched: \(page.words)")
        }
    }

    // MARK: - Replaced and closed searches

    @Test("The first of two waves, failing after another query was typed, says nothing on the new page")
    func firstWaveOfAnOldQuerySaysNothing() async throws {
        try await withPage { page in
            let gate = Gate()
            await page.sam.setSearchHook { _, _ in [Self.hit("hit-1")] }
            await page.alex.setSearchHook { _, _ in
                await gate.wait()
                throw Failure()
            }
            try await submit(Self.query, in: page)
            #expect(await waitUntilAsync { await gate.arrivals == 2 }, "control: the first wave is under way")
            try await pressOlder(in: page)
            #expect(await waitUntilAsync { await gate.arrivals == 4 }, "control: the second wave is under way")

            #expect(ThreadChatTests.type("zzother", in: page.window), "control: the field takes typed text")
            #expect(await waitUntil { page.says("No Results") }, "control: \(page.words)")
            await gate.open()
            try await settle()
            #expect(!page.says("Couldn't search"), "the old search spoke on the new page: \(page.words)")
            #expect(page.says("No Results"), "control: the page is still drawn")
        }
    }

    @Test("A late failure of a replaced search says nothing on the new page")
    func replacedSearchSaysNothing() async throws {
        try await withPage { page in
            let gate = Gate()
            let old = Self.query
            for provider in [page.sam, page.alex] {
                await provider.setSearchHook { query, _ in
                    guard query == old else { return [] }
                    await gate.wait()
                    throw Failure()
                }
            }
            try await submit(old, in: page)
            #expect(await waitUntilAsync { await gate.arrivals == 3 }, "control: the first search is under way")

            try await submit("zzother", in: page)
            #expect(await waitUntil { page.says("No Results") }, "\(page.words)")
            await gate.open()
            try await settle()
            #expect(!page.says("Couldn't search"), "the old search spoke on the new page: \(page.words)")
        }
    }

    @Test("A failure of the search before is gone once a new one is answered")
    func newSubmitStartsClean() async throws {
        try await withPage { page in
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)
            #expect(await waitUntil { page.says("Couldn't search \(Self.alex)") }, "control: \(page.words)")

            await page.alex.setSearchHook(nil)
            try await pressReturn(in: page)
            #expect(await waitUntil { page.says("No Results") }, "\(page.words)")
            try await settle()
            #expect(!page.says("Couldn't search"), "\(page.words)")
        }
    }

    @Test("Typing another query takes the failure of the search before away")
    func typingStartsClean() async throws {
        try await withPage { page in
            await page.alex.setSearchHook { _, _ in throw Failure() }
            try await submit(Self.query, in: page)
            #expect(await waitUntil { page.says("Couldn't search \(Self.alex)") }, "control: \(page.words)")

            #expect(ThreadChatTests.type("zzother", in: page.window), "control: the field takes typed text")
            #expect(await waitUntil { page.says("No Results") }, "\(page.words)")
            #expect(!page.says("Couldn't search"), "\(page.words)")
        }
    }

    @Test("A search the user closes says nothing")
    func closedSearchSaysNothing() async throws {
        try await withPage { page in
            let gate = Gate()
            for provider in [page.sam, page.alex] {
                await provider.setSearchHook { _, _ in
                    await gate.wait()
                    throw Failure()
                }
            }
            try await submit(Self.query, in: page)
            #expect(await waitUntilAsync { await gate.arrivals == 3 }, "control: the search is under way")

            let done = try #require(HostedAccessibility.elements(under: page.window).first { $0.accessibilityLabel == "Done" })
            #expect(done.accessibilityActivate(), "control: Done was pressed")
            await gate.open()
            try await settle()
            #expect(!page.says("Couldn't search"), "\(page.words)")
        }
    }

    // MARK: - The words

    private func account(_ id: String, _ address: String) -> Account {
        var account = Account(emailAddress: address, displayName: id, provider: .imap)
        account.id = id
        return account
    }

    @Test("Several accounts share one line, in the app's order, and one address is named once")
    func titleNamesAccounts() {
        let accounts = [account("a", Self.sam), account("b", Self.alex), account("c", "work@example.com"), account("d", Self.sam)]
        var outcome = ServerSearchOutcome()
        #expect(outcome.title(accounts: accounts) == nil)
        for id in ["d", "c", "b", "a"] { outcome.record(accountId: id, failed: true) }
        #expect(outcome.title(accounts: accounts) == "Couldn't search \(Self.sam), \(Self.alex) and work@example.com")
    }

    @Test("An answer doesn't take back another folder's failure")
    func answerKeepsTheFailure() {
        var outcome = ServerSearchOutcome()
        outcome.record(accountId: "a", failed: true)
        outcome.record(accountId: "a", failed: false)
        #expect(outcome.title(accounts: [account("a", Self.sam)]) == "Couldn't search \(Self.sam)")
        #expect(outcome.note(searchedThisDevice: true) == nil, "part of the server was searched")
    }

    // MARK: - Helpers

    private func field(in view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    private func submit(_ text: String, in page: World) async throws {
        #expect(await waitUntil { field(in: page.window) != nil }, "control: the page has its search field")
        #expect(ThreadChatTests.type(text, in: page.window), "control: the field takes typed text")
        try await Task.sleep(for: .milliseconds(100))
        try await pressReturn(in: page)
    }

    /// The keyboard's search key: UIKit asks the focused field's delegate, then sends the end-on-exit action.
    private func pressReturn(in page: World) async throws {
        let field = try #require(field(in: page.window))
        field.becomeFirstResponder()
        #expect(await waitUntil { field.isFirstResponder }, "control: the field is focused")
        if field.delegate?.textFieldShouldReturn?(field) ?? true { field.sendActions(for: .editingDidEndOnExit) }
    }

    /// Longer than the typing pause plus the local reads, for a check that something is NOT shown.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(600)) }

    private func waitUntil(seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        await waitUntilAsync(seconds: seconds) { condition() }
    }

    private func waitUntilAsync(seconds: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}
