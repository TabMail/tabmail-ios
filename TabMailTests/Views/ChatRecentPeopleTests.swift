/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// A new email's "Add recipient" sheet lists the people the user recently sent email to
/// (ADR-IOS-114 decision 24): who they are, read from the Sent folders as the sheet opens, and
/// what a tap on one does.
@Suite("Recent people for a new email")
struct ChatRecentPeopleTests {
    static let account = "chat-recent-people"
    static let own: Set<String> = ["me@example.com", "me@company.com"]

    /// An email from the user, `minutesAgo` before now.
    static func email(
        _ id: String, to: String, cc: String = "", bcc: String = "", minutesAgo: Double,
        accountId: String = Self.account, folder: String = "Sent",
        from: String = "Me", fromAddress: String = "me@example.com"
    ) -> MessageHeader {
        var header = MessageHeader(
            messageId: id, subject: "Note \(id)", from: from, fromAddress: fromAddress, to: to,
            date: Date().addingTimeInterval(-minutesAgo * 60), snippet: "Note \(id)",
            folderId: MessageIdentity.folderId(accountId: accountId, folderPath: folder),
            accountId: accountId, folderPath: folder, isInInbox: folder == "INBOX")
        header.cc = cc
        header.bcc = bcc
        header.rfc822MessageId = "\(id)@example.com"
        header.headerComplete = true
        return header
    }

    @Test("Newest email first, To before Cc, each person once whatever the case, never the user")
    func orderAndOnce() {
        let sent = [
            Self.email("3", to: "Maria Lopez <maria@example.com>, me@company.com", cc: "sam@example.com", minutesAgo: 1),
            Self.email("2", to: "SAM@example.com", cc: "Jordan Lee <jordan@example.com>, me@example.com", minutesAgo: 10),
            Self.email("1", to: "maria@example.com, kim@example.com", minutesAgo: 100),
        ]
        let people = ChatRecentPeople.people(sentNewestFirst: sent, ownAddresses: Self.own, limit: 10)
        #expect(people.map(\.address) == ["maria@example.com", "sam@example.com", "jordan@example.com", "kim@example.com"])
    }

    @Test("At most the limit: the newest people are kept")
    func limit() {
        let sent = [
            Self.email("2", to: "a@example.com, b@example.com", minutesAgo: 1),
            Self.email("1", to: "c@example.com", minutesAgo: 10),
        ]
        let two = ChatRecentPeople.people(sentNewestFirst: sent, ownAddresses: Self.own, limit: 2)
        #expect(two.map(\.address) == ["a@example.com", "b@example.com"])
        let none = ChatRecentPeople.people(sentNewestFirst: sent, ownAddresses: Self.own, limit: 0)
        #expect(none.isEmpty)
    }

    @Test("A person goes by the newest name an email gives them, an older one when the newest gives none, else the address's own")
    func names() {
        let sent = [
            Self.email("3", to: "maria@example.com, Sam P <sam@example.com>", minutesAgo: 1),
            Self.email("2", to: "Maria Lopez <maria@example.com>, Samuel Patel <sam@example.com>", minutesAgo: 10),
            Self.email("1", to: "Maria L <maria@example.com>, kim@example.com", minutesAgo: 100),
        ]
        let people = ChatRecentPeople.people(sentNewestFirst: sent, ownAddresses: Self.own, limit: 10)
        #expect(people.map(\.name) == ["Maria Lopez", "Sam P", ChatThread.fallbackName("kim@example.com")])
    }

    @Test("Bcc people count, after To and Cc; a name comes from the recipient fields only, never an older email's From")
    func bccAndRecipientNames() {
        let sent = [
            Self.email("2", to: "Help Desk <desk@example.com>", cc: "sam@example.com",
                       bcc: "Kim Park <kim@example.com>, me@company.com", minutesAgo: 1),
            // Sent as a shared address that is not one of the user's accounts.
            Self.email("1", to: "maria@example.com", minutesAgo: 100, from: "Team Desk", fromAddress: "desk@example.com"),
            // Sam has no recipient name anywhere; an older email sent as Sam's shared address names
            // nobody either.
            Self.email("0", to: "maria@example.com", minutesAgo: 200, from: "Sam Lee", fromAddress: "sam@example.com"),
        ]
        let people = ChatRecentPeople.people(sentNewestFirst: sent, ownAddresses: Self.own, limit: 10)
        #expect(people.map(\.address) == ["desk@example.com", "sam@example.com", "kim@example.com", "maria@example.com"],
                "To, Cc, then Bcc, never the user")
        #expect(people.map(\.name) == ["Help Desk", ChatThread.fallbackName("sam@example.com"), "Kim Park",
                                       ChatThread.fallbackName("maria@example.com")],
                "the newer recipient name, not the older From name; no recipient name and a From name: the address's own")
    }

    @Test("A Recent row offers only someone not in the list; once added they are in the list, ticked")
    func recentRowsAreTheUnlisted() {
        let maria = ChatThread.Person(address: "maria@example.com", name: "Maria")
        let sam = ChatThread.Person(address: "sam@example.com", name: "Sam")
        let jordan = ChatThread.Person(address: "jordan@example.com", name: "Jordan")
        var choice = ChatReplyToChoice(replyPeople: [maria], target: .replyAll)
        #expect(choice.unlisted([maria, sam, jordan]) == [sam, jordan], "Maria is picked already")
        choice.toggle(maria)
        #expect(choice.unlisted([maria, sam]) == [sam], "an unticked person is still in the list")
        let added = choice.add(sam.address, name: sam.name)
        #expect(added)
        #expect(choice.isTicked(sam), "added ticked, as a search result")
        #expect(choice.people.last == sam, "under the name the Recent row shows")
        #expect(choice.unlisted([maria, sam, jordan]) == [jordan])
    }

    @Test("Only the new email's sheet reads recent people, as it opens and in the mode it opens in; an email's Reply to sheet has none")
    func wiring() throws {
        let view = try Self.source("TabMail/Views/Chat/ChatNewThreadView.swift")
        #expect(view.contains("accounts: fromAccounts, recentPeople: { await ChatRecentPeople.load(pool: AppDatabase.rawPool, demoActive: DemoModeStore.isDemoActive) }) { done, sender in"),
                "the new email's sheet reads them from the raw pool, in the demo mode, as it opens")
        let thread = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(thread.contains("ChatReplyToSheet("), "control: the email's chat opens the sheet")
        #expect(!thread.contains("recentPeople"), "the Reply to sheet has no Recent section")
        let sheet = try Self.source("TabMail/Views/Chat/ChatReplyToSheet.swift")
        #expect(sheet.components(separatedBy: ".task { if let recentPeople { recent = await recentPeople() } }").count == 2,
                "read each time the sheet opens, into the sheet's own state")
        let reader = try Self.source("TabMail/Views/Chat/ChatRecentPeople.swift")
        #expect(reader.contains("try await pool.read { db in"), "control: the reader reads")
        #expect(reader.contains("static func load( pool: DatabasePool,") && !reader.contains("PrioritizedDatabase("),
                "GRDB's own read: never the async read that runs the staging merge first")
        #expect(!reader.contains("NSEDataBridge") && !reader.contains("mergeIfStagingPending"),
                "nor the staging merge itself")
        #expect(reader.contains("let sent = try SearchView.recentHeaders(db, folderIds: sentFolderIds, budget: scanCount)"),
                "each Sent folder's newest on its own index, then the newest of those")
        // Database writes and saves by name: the word "insert" alone also matches the Set the reader dedupes with.
        let stores = ["write", "UserDefaults", ".insert(db", ".save(db", ".update(db", ".upsert(db"].filter { reader.contains($0) }
        #expect(stores.isEmpty, "nothing is stored: \(stores)")
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The recent people against a real database: only the Sent folders, every account, newest first,
/// within the scan, at most the configured count.
@Suite("Recent people read from the Sent folders", .serialized, .processGlobalState)
struct ChatRecentPeopleLoadTests {
    private static let other = "chat-recent-people-other"
    /// The other account's Sent folder, by its role under another name; its folder named "Sent"
    /// is the user's own.
    private static let otherSent = "Sent Messages"

    private struct Fixture {
        let pool: DatabasePool
        let directory: URL
        let previous: AppDatabase?
    }

    private func fixture() throws -> Fixture {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        for account in [ChatRecentPeopleTests.account, Self.other] {
            _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .imap, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account, path: "Drafts", role: .drafts, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: account, path: "Archive", role: .archive, pool: pool)
        }
        try FolderEpochTestFixture.insertFolder(accountId: ChatRecentPeopleTests.account, path: "Sent", role: .sent, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.other, path: Self.otherSent, role: .sent, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.other, path: "Sent", role: .custom, pool: pool)
        // The user's own addresses are the accounts' (`ChatRecentPeopleTests.own`), as set up: one with capitals.
        try pool.write { db in
            for (id, address) in [(ChatRecentPeopleTests.account, "me@example.com"), (Self.other, "Me@Company.com")] {
                try db.execute(sql: "UPDATE account SET emailAddress = ? WHERE id = ?", arguments: [address, id])
            }
        }
        return Fixture(pool: pool, directory: directory, previous: previous)
    }

    private func finish(_ fixture: Fixture) {
        AppDatabase.shared.withLock { $0 = fixture.previous }
        TestDatabaseTeardown.retire(pool: fixture.pool, directory: fixture.directory)
    }

    private func insert(_ headers: [MessageHeader], _ fixture: Fixture) async throws {
        try await fixture.pool.write { db in for header in headers { try header.insert(db) } }
    }

    @Test("Only emails in a folder whose role is Sent count, whatever its name, every account's, newest first, never the user")
    func onlySentEveryAccount() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        try await insert([
            T.email("s1", to: "maria@example.com, me@company.com", minutesAgo: 30),
            T.email("o1", to: "sam@example.com", minutesAgo: 5, accountId: Self.other, folder: Self.otherSent),
            T.email("s2", to: "jordan@example.com", minutesAgo: 60),
            T.email("c1", to: "custom-sent@example.com", minutesAgo: 4, accountId: Self.other, folder: "Sent"),
            T.email("i1", to: "me@example.com", cc: "inbox-cc@example.com", minutesAgo: 1, folder: "INBOX"),
            T.email("d1", to: "draft@example.com", minutesAgo: 2, folder: "Drafts"),
            T.email("a1", to: "archived@example.com", minutesAgo: 3, folder: "Archive"),
        ], fixture)
        let people = await ChatRecentPeople.load(pool: fixture.pool, demoActive: false)
        #expect(people.map(\.address) == ["sam@example.com", "maria@example.com", "jordan@example.com"])
    }

    @Test("The user's own addresses, every account's, are never listed: with whatever capitals, stored with a space around it, or a calendar-only account's")
    func neverTheUser() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        _ = try FolderEpochTestFixture.makeAccount(id: "chat-recent-people-calendar", provider: .caldav, pool: fixture.pool)
        _ = try FolderEpochTestFixture.makeAccount(id: "chat-recent-people-padded", provider: .imap, pool: fixture.pool)
        let calendarOnly = try await fixture.pool.write { db in
            try db.execute(sql: "UPDATE account SET calendarOnly = 1 WHERE id = 'chat-recent-people-calendar'")
            try db.execute(sql: "UPDATE account SET emailAddress = ' padded@example.com\n' WHERE id = 'chat-recent-people-padded'")
            return try Account.fetchOne(db, key: "chat-recent-people-calendar")?.calendarOnly
        }
        #expect(calendarOnly == true, "control: a calendar-only account is stored")
        try await insert([
            T.email("s1", to: "maria@example.com", cc: "me@company.com, chat-recent-people-calendar@example.com, padded@example.com",
                    bcc: "ME@example.com", minutesAgo: 1),
        ], fixture)
        let people = await ChatRecentPeople.load(pool: fixture.pool, demoActive: false)
        #expect(people.map(\.address) == ["maria@example.com"])
    }

    @Test("Read again each time: a newer sent email shows on the next read")
    func readEachTime() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        let pool = fixture.pool
        try await insert([T.email("s1", to: "maria@example.com", minutesAgo: 30)], fixture)
        let before = await ChatRecentPeople.load(pool: pool, demoActive: false)
        #expect(before.map(\.address) == ["maria@example.com"], "control")
        try await insert([T.email("s2", to: "sam@example.com", minutesAgo: 1)], fixture)
        let after = await ChatRecentPeople.load(pool: pool, demoActive: false)
        #expect(after.map(\.address) == ["sam@example.com", "maria@example.com"])
    }

    @Test("Demo on: only the demo account's Sent folder; with none, nobody, whatever else is stored")
    func demoReadsOnlyDemo() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        let pool = fixture.pool
        try await insert([
            T.email("s1", to: "maria@example.com", minutesAgo: 30),
            T.email("i1", to: "me@example.com", cc: "inbox-cc@example.com", minutesAgo: 1, folder: "INBOX"),
        ], fixture)
        let noDemoFolder = await ChatRecentPeople.load(pool: pool, demoActive: true)
        #expect(noDemoFolder.isEmpty, "no demo Sent folder reads nothing, not every folder: \(noDemoFolder.map(\.address))")

        _ = try FolderEpochTestFixture.makeAccount(id: DemoSeed.demoAccountId, provider: .imap, pool: fixture.pool)
        try FolderEpochTestFixture.insertFolder(accountId: DemoSeed.demoAccountId, path: "Sent", role: .sent, pool: fixture.pool)
        try await insert([T.email("demo1", to: "demo-person@example.com", minutesAgo: 60, accountId: DemoSeed.demoAccountId)], fixture)
        let demo = await ChatRecentPeople.load(pool: pool, demoActive: true)
        #expect(demo.map(\.address) == ["demo-person@example.com"])
    }

    @Test("Demo off: a demo Sent email, newer than any real one, neither shows nor takes the scan's room")
    func realSkipsDemo() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        _ = try FolderEpochTestFixture.makeAccount(id: DemoSeed.demoAccountId, provider: .imap, pool: fixture.pool)
        try FolderEpochTestFixture.insertFolder(accountId: DemoSeed.demoAccountId, path: "Sent", role: .sent, pool: fixture.pool)
        try await insert([
            T.email("demo1", to: "demo-person@example.com", minutesAgo: 1, accountId: DemoSeed.demoAccountId),
            T.email("s1", to: "maria@example.com", minutesAgo: 30),
        ], fixture)
        let real = await ChatRecentPeople.load(pool: fixture.pool, demoActive: false, scanCount: 1)
        #expect(real.map(\.address) == ["maria@example.com"])
    }

    @Test("The configured scan: the newest that many emails across the Sent folders, not that many per folder")
    func defaultScanAcrossFolders() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        let scan = ChatViewConfig.recentPeopleScanCount
        var headers = (0..<scan).map { T.email("s\($0)", to: "maria@example.com", minutesAgo: Double($0 + 1)) }
        headers.append(T.email("o1", to: "sam@example.com", minutesAgo: Double(scan + 10), accountId: Self.other, folder: Self.otherSent))
        try await insert(headers, fixture)
        let pool = fixture.pool
        let people = await ChatRecentPeople.load(pool: pool, demoActive: false)
        #expect(people.map(\.address) == ["maria@example.com"], "Sam's email is older than the newest \(scan)")
        let wider = await ChatRecentPeople.load(pool: pool, demoActive: false, scanCount: scan + 1)
        #expect(wider.map(\.address) == ["maria@example.com", "sam@example.com"], "control: one more email reaches Sam")
    }

    @Test("Only the newest emails of the scan are read")
    func scanBound() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        try await insert([
            T.email("s1", to: "maria@example.com", minutesAgo: 1),
            T.email("s2", to: "sam@example.com", minutesAgo: 2, accountId: Self.other, folder: Self.otherSent),
            T.email("s3", to: "jordan@example.com", minutesAgo: 3),
        ], fixture)
        let pool = fixture.pool
        let two = await ChatRecentPeople.load(pool: pool, demoActive: false, scanCount: 2)
        #expect(two.map(\.address) == ["maria@example.com", "sam@example.com"])
        let all = await ChatRecentPeople.load(pool: pool, demoActive: false, scanCount: 3)
        #expect(all.map(\.address) == ["maria@example.com", "sam@example.com", "jordan@example.com"], "control")
    }

    @Test("The sheet shows the configured number of people")
    func configuredCount() async throws {
        let fixture = try fixture()
        defer { finish(fixture) }
        typealias T = ChatRecentPeopleTests
        let count = ChatViewConfig.recentPeopleCount
        let headers = (0...count).map { T.email("s\($0)", to: "person\($0)@example.com", minutesAgo: Double($0 + 1)) }
        try await insert(headers, fixture)
        let people = await ChatRecentPeople.load(pool: fixture.pool, demoActive: false)
        let expected = (0..<count).map { "person\($0)@example.com" }
        #expect(people.map(\.address) == expected)
    }

    @Test("A read that fails gives nobody")
    func failedRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chat-recent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A database with no tables: the read throws.
        let empty = try DatabasePool(path: directory.appendingPathComponent("empty.sqlite").path)
        let people = await ChatRecentPeople.load(pool: empty, demoActive: false)
        #expect(people.isEmpty)
        try empty.close()
    }
}

/// The Recent section on screen, as VoiceOver reaches it.
@Suite("Recent people in the Add recipient sheet, on screen", .serialized, .processGlobalState)
@MainActor
struct ChatRecentPeopleHostedTests {
    private static let maria = ChatThread.Person(address: "maria@example.com", name: "Maria Lopez")
    private static let sam = ChatThread.Person(address: "sam@example.com", name: "Sam Patel")
    private static let jordan = ChatThread.Person(address: "jordan@example.com", name: "Jordan Lee")

    @Test("Recent lists the people not picked; a tap adds one to the list, ticked, and takes them off Recent")
    func hostedRecentTap() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedRecentTapBody() }
    }

    private func hostedRecentTapBody() async throws {
        let window = try Self.host(ChatReplyToSheet(
            replyPeople: [Self.maria], target: .replyAll,
            recentPeople: { [Self.maria, Self.sam, Self.jordan] }) { _, _ in })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { Self.labels(ChatReplyToSheet.recentId, in: window).count == 2 }
        let recent = Self.labels(ChatReplyToSheet.recentId, in: window)
        #expect(recent.count == 2 && recent.first?.contains("Sam Patel") == true && recent.last?.contains("Jordan Lee") == true,
                "Recent shows Sam and Jordan, not Maria, who is picked: \(recent)")
        #expect(recent.first?.contains("sam@example.com") == true, "a row shows the address under the name: \(recent)")
        #expect(ChatReplyToSheet.recentTitle == "Recent")
        // A grouped list may show a section heading upper-case, so the heading is matched ignoring case.
        let titled = HostedAccessibility.labels(in: window).contains { $0.caseInsensitiveCompare("Recent") == .orderedSame }
        #expect(titled, "the section is titled Recent")
        // The owner's call on the sheet (ios#1890): no title; the people picked sit under To.
        let labels = HostedAccessibility.labels(in: window)
        #expect(labels.contains { $0.caseInsensitiveCompare(ChatReplyToSheet.toTitle) == .orderedSame },
                "the people picked are under To: \(labels.prefix(12))")
        #expect(!labels.contains(ChatReplyToSheet.addRecipientTitle) && !labels.contains("Reply to"),
                "the sheet has no title: \(labels.prefix(12))")

        let samRecent = Self.elements(ChatReplyToSheet.recentId, in: window).first { ($0.accessibilityLabel ?? "").contains("Sam Patel") }
        let sam = try #require(samRecent)
        let activated = sam.accessibilityActivate()
        #expect(activated)
        _ = await Self.waitUntil { Self.labels(ChatReplyToSheet.recentId, in: window).count == 1 }
        #expect(Self.labels(ChatReplyToSheet.recentId, in: window).map { $0.contains("Jordan Lee") } == [true],
                "Sam left Recent: \(Self.labels(ChatReplyToSheet.recentId, in: window))")
        let listed = Self.elements(ChatReplyToSheet.personId, in: window)
        let samRow = listed.first { ($0.accessibilityLabel ?? "").contains("Sam Patel") }
        let samTicked = samRow.map { $0.accessibilityTraits.contains(.selected) }
        #expect(samTicked == true,
                "Sam is in the list, ticked: \(listed.map { $0.accessibilityLabel ?? "" })")
    }

    @Test("A Recent tap clears the search, so Done adds only who is ticked; the tap itself is not Done")
    func hostedRecentPickClearsSearch() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedRecentPickClearsSearchBody() }
    }

    private func hostedRecentPickClearsSearchBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(
            replyPeople: [Self.maria], target: .replyAll,
            recentPeople: { [Self.sam] }) { target, _ in done.targets.append(target) })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { Self.labels(ChatReplyToSheet.recentId, in: window).count == 1 }
        #expect(ThreadChatTests.type("kim@example.com", in: window), "the search takes typed text")
        try? await Task.sleep(for: .milliseconds(100))
        let sam = try #require(Self.elements(ChatReplyToSheet.recentId, in: window).first)
        #expect(sam.accessibilityActivate())
        _ = await Self.waitUntil { Self.labels(ChatReplyToSheet.recentId, in: window).isEmpty }
        #expect(done.targets.isEmpty, "a Recent tap adds; it is not Done")

        let doneElement = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Done" }
        let doneButton = try #require(doneElement, "the sheet has Done")
        #expect(doneButton.accessibilityActivate(), "Done takes a tap")
        _ = await Self.waitUntil { !done.targets.isEmpty }
        #expect(done.targets.count == 1)
        guard done.targets.count == 1 else { return }
        let picked = ChatNewDraft.people(after: done.targets[0], current: [Self.maria]).map(\.address)
        #expect(picked == ["maria@example.com", "sam@example.com"], "the typed text was cleared by the pick, so Done does not add it")
    }

    @Test("Cancel after a Recent tap gives nothing back")
    func hostedCancelAfterRecent() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedCancelAfterRecentBody() }
    }

    private func hostedCancelAfterRecentBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(
            replyPeople: [Self.maria], target: .replyAll,
            recentPeople: { [Self.sam] }) { target, _ in done.targets.append(target) })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { Self.labels(ChatReplyToSheet.recentId, in: window).count == 1 }
        let sam = try #require(Self.elements(ChatReplyToSheet.recentId, in: window).first)
        #expect(sam.accessibilityActivate())
        _ = await Self.waitUntil { Self.labels(ChatReplyToSheet.recentId, in: window).isEmpty }
        let cancelElement = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Cancel" }
        let cancelButton = try #require(cancelElement, "the sheet has Cancel")
        #expect(cancelButton.accessibilityActivate(), "Cancel takes a tap")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(done.targets.isEmpty, "Cancel leaves the picked people as they were")
    }

    @Test("Recent people who are all picked already, or nobody recent, show no Recent heading")
    func hostedNothingToOffer() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedNothingToOfferBody() }
    }

    private func hostedNothingToOfferBody() async throws {
        for recent in [[Self.maria], []] {
            let read = DoneRecorder()
            let window = try Self.host(ChatReplyToSheet(
                replyPeople: [Self.maria], target: .replyAll,
                recentPeople: { read.reads += 1; return recent }) { _, _ in })
            defer { window.isHidden = true }
            _ = await Self.waitUntil { read.reads == 1 && !Self.elements(ChatReplyToSheet.personId, in: window).isEmpty }
            #expect(read.reads == 1, "control: the sheet read its recent people")
            try? await Task.sleep(for: .milliseconds(100))
            let addresses = recent.map(\.address)
            let recentRows = Self.elements(ChatReplyToSheet.recentId, in: window)
            let titled = HostedAccessibility.labels(in: window).contains { $0.caseInsensitiveCompare("Recent") == .orderedSame }
            #expect(recentRows.isEmpty, "\(addresses)")
            #expect(!titled, "\(addresses)")
        }
    }

    @Test("The Reply to sheet, given no recent people, shows no Recent section")
    func hostedNoRecent() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedNoRecentBody() }
    }

    private func hostedNoRecentBody() async throws {
        let window = try Self.host(ChatReplyToSheet(
            replyPeople: [Self.maria], target: .replyAll) { _, _ in })
        defer { window.isHidden = true }
        // Once the list's row is drawn, a Recent section would be drawn too.
        _ = await Self.waitUntil { !Self.elements(ChatReplyToSheet.personId, in: window).isEmpty }
        #expect(!Self.elements(ChatReplyToSheet.personId, in: window).isEmpty, "control: the list is drawn")
        #expect(Self.elements(ChatReplyToSheet.recentId, in: window).isEmpty)
        #expect(!HostedAccessibility.labels(in: window).contains(ChatReplyToSheet.recentTitle))
    }

    /// The sheet as a new email's chat opens it (nobody picked yet) and as an email's chat opens it.
    enum Mode: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case addRecipient, replyTo
        var testDescription: String { rawValue }
    }

    /// One of the user's own addresses, typed: a note to self.
    private static let typedOwn = "me@example.com"

    @Test("Done takes a typed address, one of the user's own too, with nobody ticked before it",
          arguments: Mode.allCases)
    func hostedDoneTakesTyped(mode: Mode) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedDoneTakesTypedBody(mode: mode) }
    }

    private func hostedDoneTakesTypedBody(mode: Mode) async throws {
        let done = DoneRecorder()
        let thread = mode == .addRecipient ? [] : [Self.maria]
        let window = try Self.host(ChatReplyToSheet(replyPeople: thread, target: .replyAll) { target, _ in
            done.targets.append(target)
        })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { Self.textField(in: window) != nil }
        #expect(ThreadChatTests.type(Self.typedOwn, in: window), "the search takes typed text")
        try? await Task.sleep(for: .milliseconds(100))

        let doneElement = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Done" }
        let doneButton = try #require(doneElement, "the sheet has Done")
        #expect(doneButton.accessibilityActivate(), "Done takes a tap")
        _ = await Self.waitUntil { !done.targets.isEmpty }
        #expect(done.targets.count == 1, "Done gives the typed address back")
        guard done.targets.count == 1 else { return }
        let picked = done.targets[0].only?.map(\.address)
        let expected = thread.map(\.address) + [Self.typedOwn]
        #expect(picked == expected)
    }

    @Test("Return adds a typed address, one of the user's own too, ticked, and clears the search; Done then gives it back alone")
    func hostedReturnAddsTyped() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedReturnAddsTypedBody() }
    }

    private func hostedReturnAddsTypedBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(replyPeople: [], target: .replyAll) { target, _ in done.targets.append(target) })
        defer { window.isHidden = true }
        // To shows only once someone is listed (ADR-IOS-114).
        let titledTo = { HostedAccessibility.labels(in: window).contains { $0.caseInsensitiveCompare(ChatReplyToSheet.toTitle) == .orderedSame } }
        _ = await Self.waitUntil { Self.textField(in: window) != nil }
        #expect(!titledTo(), "nobody listed: no To: \(HostedAccessibility.labels(in: window).prefix(12))")
        try await Self.typeAndReturn(Self.typedOwn, in: window)
        _ = await Self.waitUntil { titledTo() }
        #expect(titledTo(), "someone listed: To shows: \(HostedAccessibility.labels(in: window).prefix(12))")

        let rows = Self.elements(ChatReplyToSheet.personId, in: window)
        let ownRow = rows.first { ($0.accessibilityLabel ?? "").contains(Self.typedOwn) }
        let ticked = ownRow.map { $0.accessibilityTraits.contains(.selected) }
        let query = Self.textField(in: window)?.text ?? ""
        #expect(rows.count == 1, "\(rows.map { $0.accessibilityLabel ?? "" })")
        #expect(ticked == true, "the typed address is in the list, ticked")
        #expect(query.isEmpty, "Return cleared the search")
        #expect(done.targets.isEmpty, "Return adds; it is not Done")

        let doneElement = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Done" }
        let doneButton = try #require(doneElement, "the sheet has Done")
        #expect(doneButton.accessibilityActivate(), "Done takes a tap")
        _ = await Self.waitUntil { !done.targets.isEmpty }
        #expect(done.targets.count == 1)
        guard done.targets.count == 1 else { return }
        let picked = ChatNewDraft.people(after: done.targets[0], current: []).map(\.address)
        #expect(picked == [Self.typedOwn], "the new email goes to the typed address alone")
    }

    @Test("In Reply to, with the thread's people unticked, a typed address alone is the answer, by Return then Done or by Done",
          arguments: [false, true])
    func hostedReplyToTypedReplacesThePeople(viaReturn: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedReplyToTypedReplacesThePeopleBody(viaReturn: viaReturn) }
    }

    private func hostedReplyToTypedReplacesThePeopleBody(viaReturn: Bool) async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(replyPeople: [Self.maria], target: .replyAll) { target, _ in done.targets.append(target) })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { !Self.elements(ChatReplyToSheet.personId, in: window).isEmpty }
        let mariaRow = try #require(Self.elements(ChatReplyToSheet.personId, in: window).first, "the sheet lists Maria")
        #expect(mariaRow.accessibilityActivate(), "Maria's row takes a tap")
        _ = await Self.waitUntil {
            Self.elements(ChatReplyToSheet.personId, in: window).first.map { !$0.accessibilityTraits.contains(.selected) } == true
        }
        let unticked = Self.elements(ChatReplyToSheet.personId, in: window).first.map { !$0.accessibilityTraits.contains(.selected) }
        #expect(unticked == true, "control: Maria is unticked")

        if viaReturn {
            try await Self.typeAndReturn(Self.typedOwn, in: window)
            let ownRow = Self.elements(ChatReplyToSheet.personId, in: window).first { ($0.accessibilityLabel ?? "").contains(Self.typedOwn) }
            let ownTicked = ownRow.map { $0.accessibilityTraits.contains(.selected) }
            let query = Self.textField(in: window)?.text ?? ""
            #expect(ownTicked == true, "Return added the typed address, ticked")
            #expect(query.isEmpty, "Return cleared the search")
            #expect(done.targets.isEmpty, "Return adds; it is not Done")
        } else {
            _ = await Self.waitUntil { Self.textField(in: window) != nil }
            #expect(ThreadChatTests.type(Self.typedOwn, in: window), "the search takes typed text")
            try? await Task.sleep(for: .milliseconds(100))
        }

        let doneButton = try #require(Self.doneButton(in: window), "the sheet has Done")
        #expect(doneButton.accessibilityActivate(), "Done takes a tap")
        _ = await Self.waitUntil { !done.targets.isEmpty }
        #expect(done.targets.count == 1)
        guard done.targets.count == 1 else { return }
        let picked = done.targets[0].only?.map(\.address)
        #expect(picked == [Self.typedOwn], "the typed address alone, none of the thread's people")
    }

    @Test("Text that names no address is kept to correct and adds nobody, Done then gives nothing back, and Done is off with nothing typed or ticked")
    func hostedInvalidTypedIsKept() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedInvalidTypedIsKeptBody() }
    }

    private func hostedInvalidTypedIsKeptBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(replyPeople: [], target: .replyAll) { target, _ in done.targets.append(target) })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { Self.textField(in: window) != nil && Self.doneButton(in: window) != nil }
        let field = try #require(Self.textField(in: window), "the sheet has the search field")
        let blankDone = try #require(Self.doneButton(in: window), "the sheet has Done")
        let offWhenBlank = blankDone.accessibilityTraits.contains(.notEnabled)
        #expect(offWhenBlank, "with nothing typed and nobody ticked, Done is off")

        let invalid = "not an address"
        #expect(ThreadChatTests.type(invalid, in: window), "the search takes typed text")
        try? await Task.sleep(for: .milliseconds(100))
        await Self.pressReturn(in: field)
        try? await Task.sleep(for: .milliseconds(200))
        let afterReturn = field.text ?? ""
        let rowsAfterReturn = Self.elements(ChatReplyToSheet.personId, in: window).count
        #expect(afterReturn == invalid, "Return keeps the text to correct")
        #expect(rowsAfterReturn == 0, "Return adds nobody")

        let typedDone = try #require(Self.doneButton(in: window), "the sheet has Done")
        _ = typedDone.accessibilityActivate()
        try? await Task.sleep(for: .milliseconds(200))
        let afterDone = field.text ?? ""
        #expect(done.targets.isEmpty, "Done gives nothing back")
        #expect(afterDone == invalid, "Done keeps the text to correct")

        // Control: an address in the same field completes.
        #expect(ThreadChatTests.type("sam@example.com", in: window), "the search takes typed text")
        try? await Task.sleep(for: .milliseconds(100))
        let validDone = try #require(Self.doneButton(in: window), "the sheet has Done")
        #expect(validDone.accessibilityActivate(), "Done takes a tap")
        _ = await Self.waitUntil { !done.targets.isEmpty }
        let picked = done.targets.first?.only?.map(\.address)
        #expect(picked == ["sam@example.com"], "control: a typed address completes")
    }

    @Test("Cancel after Return adds a typed address gives nothing back")
    func hostedCancelAfterTyped() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedCancelAfterTypedBody() }
    }

    private func hostedCancelAfterTypedBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(replyPeople: [], target: .replyAll) { target, _ in done.targets.append(target) })
        defer { window.isHidden = true }
        try await Self.typeAndReturn(Self.typedOwn, in: window)
        let added = Self.elements(ChatReplyToSheet.personId, in: window).count
        #expect(added == 1, "control: Return added the typed address")

        let cancelElement = HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Cancel" }
        let cancelButton = try #require(cancelElement, "the sheet has Cancel")
        #expect(cancelButton.accessibilityActivate(), "Cancel takes a tap")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(done.targets.isEmpty, "Cancel leaves the picked people as they were")
    }

    // MARK: - Helpers

    /// The sheet's Done button.
    private static func doneButton(in window: UIWindow) -> NSObject? {
        HostedAccessibility.elements(under: window).first { $0.accessibilityLabel == "Done" }
    }

    /// The sheet's search field, as UIKit draws it.
    private static func textField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for subview in view.subviews {
            if let field = textField(in: subview) { return field }
        }
        return nil
    }

    /// Types `text` into the search field and presses Return, then waits for its row: people can be listed before it.
    private static func typeAndReturn(_ text: String, in window: UIWindow) async throws {
        _ = await waitUntil { textField(in: window) != nil }
        let field = try #require(textField(in: window), "the sheet has the search field")
        #expect(ThreadChatTests.type(text, in: window), "the search takes typed text")
        try? await Task.sleep(for: .milliseconds(100))
        await pressReturn(in: field)
        _ = await waitUntil {
            elements(ChatReplyToSheet.personId, in: window).contains { ($0.accessibilityLabel ?? "").contains(text) } && (field.text ?? "").isEmpty
        }
    }

    /// Presses Return in `field` as the keyboard does: in the focused field, UIKit asks the field's
    /// delegate and then sends the end-on-exit action. Asking the delegate of an unfocused field
    /// did not reach the sheet's `.onSubmit` in the test host.
    private static func pressReturn(in field: UITextField) async {
        field.becomeFirstResponder()
        _ = await waitUntil { field.isFirstResponder }
        #expect(field.isFirstResponder, "control: the search field is focused")
        if field.delegate?.textFieldShouldReturn?(field) ?? true {
            field.sendActions(for: .editingDidEndOnExit)
        }
    }

    /// What the sheet gave back through Done, and how many times it read its recent people.
    @MainActor
    private final class DoneRecorder {
        var targets: [ChatReplyTarget] = []
        var senders: [String?] = []
        var reads = 0
    }

    private struct HostingFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func host<V: View>(_ view: V) throws -> UIWindow {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw HostingFailure(description: "no UIWindowScene is available to host the view")
        }
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.rootViewController = controller
        window.isHidden = false
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private static func elements(_ identifier: String, in view: UIView) -> [NSObject] {
        HostedAccessibility.elements(under: view).filter { HostedAccessibility.identifier(of: $0) == identifier }
    }

    private static func labels(_ identifier: String, in view: UIView) -> [String] {
        elements(identifier, in: view).map { $0.accessibilityLabel ?? "" }
    }

    /// Bounded: a view that never shows the element fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}

// MARK: - From: the sending account (ios#1890)

extension ChatRecentPeopleHostedTests {
    private static let home = Account(emailAddress: "home@example.com", displayName: "Home", provider: .gmail)
    private static let work = Account(emailAddress: "work@example.com", displayName: "Work", provider: .imap)

    @Test("Reply to's first row is From, the sending account: with two accounts a tap lists both, the sender ticked, and the one picked is what Done hands back with the people")
    func hostedFromPicksTheSender() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedFromPicksTheSenderBody() }
    }

    private func hostedFromPicksTheSenderBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(
            replyPeople: [Self.maria], target: .replyAll, sender: Self.home, accounts: [Self.home, Self.work]
        ) { target, sender in
            done.targets.append(target)
            done.senders.append(sender?.id)
        })
        defer { window.isHidden = true }
        _ = await Self.waitUntil { !Self.elements(ChatReplyToSheet.senderId, in: window).isEmpty }
        let from = try #require(Self.elements(ChatReplyToSheet.senderId, in: window).first, "the sheet shows a From row")
        #expect((from.accessibilityLabel ?? "").contains(Self.home.emailAddress), "From shows the sending account: \(from.accessibilityLabel ?? "")")
        #expect(from.accessibilityActivate(), "From takes a tap")
        _ = await Self.waitUntil { Self.elements(AccountFromPickerIds.row, in: window).count == 2 }
        let rows = Self.elements(AccountFromPickerIds.row, in: window)
        #expect(rows.count == 2, "the list holds both accounts: \(rows.map { $0.accessibilityLabel ?? "" })")
        let ticked = rows.filter { $0.accessibilityTraits.contains(.selected) }.map { $0.accessibilityLabel ?? "" }
        #expect(ticked.count == 1 && ticked.first?.contains(Self.home.emailAddress) == true, "the sender is ticked: \(ticked)")
        let workRow = try #require(rows.first { ($0.accessibilityLabel ?? "").contains(Self.work.emailAddress) })
        #expect(workRow.accessibilityActivate(), "the other account takes a tap")
        _ = await Self.waitUntil {
            Self.labels(ChatReplyToSheet.senderId, in: window).first?.contains(Self.work.emailAddress) == true
                && Self.elements(AccountFromPickerIds.row, in: window).isEmpty
        }
        #expect(Self.elements(AccountFromPickerIds.row, in: window).isEmpty, "the list closes on a pick")
        #expect(Self.labels(ChatReplyToSheet.senderId, in: window).first?.contains(Self.work.emailAddress) == true,
                "From now shows the account picked: \(Self.labels(ChatReplyToSheet.senderId, in: window))")
        #expect(done.senders.isEmpty, "a pick is not Done")
        let doneButton = try #require(Self.doneButton(in: window))
        #expect(doneButton.accessibilityActivate())
        _ = await Self.waitUntil { !done.senders.isEmpty }
        #expect(done.senders == [Self.work.id], "Done hands back the account picked: \(done.senders)")
        #expect(done.targets.count == 1, "with the people")
    }

    @Test("With one account, From shows the sender and no list; with no sender given, there is no From row")
    func hostedFromWithOneAccount() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await hostedFromWithOneAccountBody() }
    }

    private func hostedFromWithOneAccountBody() async throws {
        let done = DoneRecorder()
        let window = try Self.host(ChatReplyToSheet(
            replyPeople: [Self.maria], target: .replyAll, sender: Self.home, accounts: [Self.home]
        ) { _, sender in done.senders.append(sender?.id) })
        _ = await Self.waitUntil { !Self.elements(ChatReplyToSheet.senderId, in: window).isEmpty }
        let from = try #require(Self.elements(ChatReplyToSheet.senderId, in: window).first, "the sheet shows a From row")
        #expect((from.accessibilityLabel ?? "").contains(Self.home.emailAddress), "From shows the one account")
        #expect(!from.accessibilityTraits.contains(.button), "with one account it is not a picker")
        _ = from.accessibilityActivate()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(Self.elements(AccountFromPickerIds.row, in: window).isEmpty, "nothing to pick from")
        let doneButton = try #require(Self.doneButton(in: window))
        #expect(doneButton.accessibilityActivate())
        _ = await Self.waitUntil { !done.senders.isEmpty }
        #expect(done.senders == [Self.home.id], "Done hands back the one account")
        window.isHidden = true

        let none = try Self.host(ChatReplyToSheet(replyPeople: [Self.maria], target: .replyAll) { _, _ in })
        defer { none.isHidden = true }
        _ = await Self.waitUntil { !Self.elements(ChatReplyToSheet.personId, in: none).isEmpty }
        #expect(!Self.elements(ChatReplyToSheet.personId, in: none).isEmpty, "control: the sheet is up")
        #expect(Self.elements(ChatReplyToSheet.senderId, in: none).isEmpty, "no sender given: no From row")
    }
}
