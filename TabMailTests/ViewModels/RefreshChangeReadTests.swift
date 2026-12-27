/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// Pull-to-refresh (`InboxViewModel.refreshSync`) also reads what changed on the
/// server for each account (#902), not only the newest mail of the folder on
/// screen.
///
/// The property asserted is the user's: a message in a folder that is NOT on
/// screen, marked read elsewhere, shows as read once the pull ends. The reader is
/// a scripted `MockEmailProvider` change reader (the generic apply, ADR-IOS-111),
/// so nothing here is provider-specific. With two accounts, one whose change read
/// throws does not stop the other's change from landing.
///
/// A pull during the folder view's own sync does its own read too (#1539; sync timing
/// promise 7): what arrived after that sync's read is there when the pull ends.
@Suite("Pull-to-refresh reads what changed for each account", .serialized, .processGlobalState,
       .timeLimit(.minutes(2)))
@MainActor
struct RefreshChangeReadTests {

    private struct Member {
        let accountId: String
        let inbox: Folder
        let archiveId: String
        let mock: MockEmailProvider
    }

    nonisolated private static func rfc(_ id: String) -> String { "\(id)-refresh@example.com" }

    /// Builds one Gmail-shaped account per entry (bookmark set, full sync recent),
    /// with an unread message "old" in Archive, registered as connected.
    private func withAccounts(_ count: Int, _ body: (DatabasePool, [Member]) async throws -> Void) async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        let manager = AccountManager.shared
        let suffix = UUID().uuidString.prefix(8).lowercased()
        var members: [Member] = []
        for index in 0..<count {
            let id = "refreshread-\(index)-\(suffix)"
            var account = Account(emailAddress: "\(id)@example.com", displayName: "Refresh", provider: .gmail)
            account.id = id
            account.lastHistoryId = "100"
            account.lastFullSyncAt = Date()
            let toInsert = account
            try await pool.write { db in
                try toInsert.insert(db)
                try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: id).insert(db)
                try Folder(name: "Archive", path: "Archive", role: .archive, accountId: id).insert(db)
                var header = MessageHeader(
                    messageId: "old", subject: "refresh old", from: "Sender",
                    fromAddress: "sender@example.com", to: "recipient@example.com",
                    date: Date().addingTimeInterval(-30 * 86_400), snippet: "refresh fixture",
                    folderId: "\(id):Archive", accountId: id, folderPath: "Archive", isInInbox: false)
                header.rfc822MessageId = Self.rfc("old")
                header.isRead = false
                header.headerComplete = true
                try header.insert(db)
            }
            let inbox = try #require(try FolderEpochTestFixture.readFolder(accountId: id, path: "INBOX", pool: pool))
            let mock = MockEmailProvider()
            await manager.registerProviderForTesting(accountId: id, provider: mock)
            await manager.syncEngine.register(
                accountId: id, provider: mock,
                workQueue: ProviderWorkQueue(provider: mock, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))
            members.append(Member(accountId: id, inbox: inbox, archiveId: "\(id):Archive", mock: mock))
        }
        await manager.clearRecentlyCompletedForTesting()
        let state = AccountManagerState.shared
        let saved = (state.syncErrorBanner, state.lastSyncCompletedAt, state.lastSyncFailed)
        defer {
            state.syncErrorBanner = saved.0
            state.lastSyncCompletedAt = saved.1
            state.lastSyncFailed = saved.2
        }
        state.syncErrorBanner = nil
        state.lastSyncFailed = false
        var thrown: Error?
        do { try await body(pool, members) } catch { thrown = error }
        for member in members {
            await manager.syncEngine.remove(accountId: member.accountId)
            await manager.unregisterProviderForTesting(accountId: member.accountId)
        }
        await manager.clearRecentlyCompletedForTesting()
        await UnreadCountManager.shared.awaitIdleForTesting()
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
        if let thrown { throw thrown }
    }

    /// The server's reader: "old" in Archive is now read.
    private static func markOldRead(_ member: Member) async {
        let archiveId = member.archiveId
        await member.mock.setChangeReader { _, request in
            var record = ChangeRecord(messageId: "old")
            record.isRead = true
            return ChangeSet(account: .set("200"), folderList: nil, folders: request.folders.map {
                FolderChanges(folderId: $0.id, status: .tracked, addressEpoch: nil,
                              records: $0.id == archiveId ? [record] : [], removals: [])
            })
        }
    }

    private static func oldIsRead(_ member: Member, _ pool: DatabasePool) throws -> Bool? {
        try pool.read { db in
            try MessageHeader
                .filter(Column("messageId") == "old" && Column("folderId") == member.archiveId)
                .fetchOne(db)?.isRead
        }
    }

    @Test("a message marked read elsewhere, in a folder not on screen, shows read after the pull")
    func pullAppliesTheServersChanges() async throws {
        try await withAccounts(1) { pool, members in
            let member = try #require(members.first)
            await Self.markOldRead(member)
            await InboxViewModel(folders: [member.inbox]).refreshSync()
            let read = try Self.oldIsRead(member, pool)
            #expect(read == true,
                    "the pull re-listed the inbox only; the change to the Archive message did not land")
        }
    }

    @Test("one account's failing change read does not stop the other account's changes, in either order")
    func failingChangeReadDoesNotStopTheOtherAccount() async throws {
        // Both the order the accounts start in and the order their reads end
        // in: the pull reports a failed read whichever account finishes last.
        for failingFirst in [true, false] {
            try await withAccounts(2) { pool, members in
                guard members.count == 2 else { return }
                let failing = members[failingFirst ? 0 : 1]
                let healthy = members[failingFirst ? 1 : 0]
                await Self.markOldRead(healthy)
                let healthyMock = healthy.mock
                let failingMock = failing.mock
                if failingFirst {
                    // The failing read ends first: the healthy one waits for it.
                    await healthyMock.setChangeReader { [archiveId = healthy.archiveId] _, request in
                        await Self.waitForARead(failingMock)
                        try await Task.sleep(for: Self.finishGap)
                        var record = ChangeRecord(messageId: "old")
                        record.isRead = true
                        return ChangeSet(account: .set("200"), folderList: nil, folders: request.folders.map {
                            FolderChanges(folderId: $0.id, status: .tracked, addressEpoch: nil,
                                          records: $0.id == archiveId ? [record] : [], removals: [])
                        })
                    }
                    await failingMock.setChangeReader { _, _ in
                        throw NSError(domain: "com.example.test", code: 12)
                    }
                } else {
                    // The failing read ends last: it waits for the healthy one.
                    await failingMock.setChangeReader { _, _ in
                        await Self.waitForARead(healthyMock)
                        try await Task.sleep(for: Self.finishGap)
                        throw NSError(domain: "com.example.test", code: 12)
                    }
                }
                let state = AccountManagerState.shared
                let completedBefore = Date(timeIntervalSinceNow: -300)
                state.lastSyncCompletedAt = completedBefore
                await InboxViewModel(folders: members.map(\.inbox)).refreshSync()
                let healthyRead = try Self.oldIsRead(healthy, pool)
                let failingRead = try Self.oldIsRead(failing, pool)
                #expect(healthyRead == true,
                        "the healthy account's change did not land (failing account first: \(failingFirst))")
                #expect(failingRead == false)
                // A read failure the pass reports in its result never fails the
                // pull (coordinator ruling Q1 = a): it shows nothing new, neither
                // a failure nor a success (#918; SyncRunBannerEntryPointTests).
                #expect(!AccountManagerState.shared.lastSyncFailed,
                        "a change-read failure the pass reports in its result failed the pull")
                #expect(AccountManagerState.shared.syncErrorBanner == nil)
                #expect(state.lastSyncCompletedAt == completedBefore,
                        "a pull with a failed change read moved \"Updated\" (failing account first: \(failingFirst))")
            }
        }
    }

    /// Time a read waits after the other account's read began, so that the
    /// other account's part of the pull ends first.
    nonisolated private static let finishGap = Duration.milliseconds(300)

    /// Waits until `mock` has been asked for its changes.
    nonisolated private static func waitForARead(_ mock: MockEmailProvider) async {
        let until = Date().addingTimeInterval(10)
        while await mock.changeRequests.isEmpty, Date() < until {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The pull keeps the background pass's meaning (coordinator ruling Q1 = a):
    /// a read failure the pass rethrows (a connection error whose retry fails too)
    /// fails the pull, and the healthy account's change still lands.
    @Test("a change read that fails again on its retry fails the pull, beside a healthy account")
    func rethrownChangeReadFailureFailsThePull() async throws {
        try await withAccounts(2) { pool, members in
            guard members.count == 2 else { return }
            let failing = members[0]
            let healthy = members[1]
            await failing.mock.setChangeReader { _, _ in throw ProviderError.notConnected }
            await Self.markOldRead(healthy)
            await InboxViewModel(folders: members.map(\.inbox)).refreshSync()
            let healthyRead = try Self.oldIsRead(healthy, pool)
            #expect(healthyRead == true, "the healthy account's change did not land")
            #expect(AccountManagerState.shared.lastSyncFailed,
                    "a change read that failed on its retry was hidden by the pull")
        }
    }

    /// Records the order of the mock's calls across tasks.
    private actor CallLog {
        private(set) var calls: [String] = []
        func add(_ call: String) { calls.append(call) }
    }

    @Test("the pull re-lists the folder on screen first, then reads what changed")
    func reListsBeforeTheChangeRead() async throws {
        try await withAccounts(1) { pool, members in
            let member = try #require(members.first)
            let log = CallLog()
            await member.mock.setFetchMessagesHook { _ in await log.add("list") }
            let archiveId = member.archiveId
            await member.mock.setChangeReader { _, request in
                await log.add("changes")
                var record = ChangeRecord(messageId: "old")
                record.isRead = true
                return ChangeSet(account: .set("200"), folderList: nil, folders: request.folders.map {
                    FolderChanges(folderId: $0.id, status: .tracked, addressEpoch: nil,
                                  records: $0.id == archiveId ? [record] : [], removals: [])
                })
            }
            await InboxViewModel(folders: [member.inbox]).refreshSync()
            let calls = await log.calls
            #expect(calls.first == "list" && calls.contains("changes"),
                    "the change read ran before the re-list, or not at all: \(calls)")
            let read = try Self.oldIsRead(member, pool)
            #expect(read == true)
        }
    }

    @Test("an account whose re-list fails gets no change read")
    func failedReListSkipsTheChangeRead() async throws {
        try await withAccounts(1) { _, members in
            let member = try #require(members.first)
            await member.mock.setFetchMessagesThrows(NSError(domain: "com.example.test", code: 13))
            let log = CallLog()
            await member.mock.setChangeReader { _, _ in
                await log.add("changes")
                return ChangeSet(account: .keep, folderList: nil, folders: [])
            }
            await InboxViewModel(folders: [member.inbox]).refreshSync()
            let calls = await log.calls
            #expect(calls.isEmpty, "the change read ran after the account's re-list failed")
            #expect(AccountManagerState.shared.lastSyncFailed)
        }
    }
    // MARK: - A pull during the folder view's own sync (#1539)

    /// Holds whoever waits for it until it is released (bounded, so a failed test strands nothing).
    private actor Gate {
        private(set) var isHolding = false
        private var released = false

        func hold() async {
            isHolding = true
            let until = ContinuousClock.now + .seconds(20)
            while !released, ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(5)) }
        }

        func release() { released = true }
    }

    nonisolated private static func eventually(
        seconds: Double = 5, _ condition: @Sendable () async throws -> Bool
    ) async rethrows -> Bool {
        let until = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < until {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return try await condition()
    }

    /// The server's reader: nothing changed.
    nonisolated private static func nothingChanged(_ request: ChangeRequest) -> ChangeSet {
        ChangeSet(account: .set("200"), folderList: nil, folders: request.folders.map {
            FolderChanges(folderId: $0.id, status: .tracked, addressEpoch: nil, records: [], removals: [])
        })
    }

    nonisolated private static func hasNewMail(_ accountId: String, _ pool: DatabasePool) async throws -> Bool {
        try await pool.read { db in
            try MessageHeader.filter(Column("messageId") == "new" && Column("folderId") == "\(accountId):INBOX").fetchCount(db) == 1
        }
    }

    /// RED while a pull only waited for the view's running sync: that sync had listed the inbox before the email
    /// arrived, and nothing else asked for it.
    @Test("an email that arrives while the opening sync runs is there when the pull ends")
    func pullDuringTheOpeningSync() async throws {
        try await withAccounts(1) { pool, members in
            let member = try #require(members.first)
            let (openingRead, log) = (Gate(), CallLog())
            await member.mock.setFetchMessagesHook { _ in await log.add("list") }
            await member.mock.setChangeReader { _, request in
                await openingRead.hold()
                return Self.nothingChanged(request)
            }
            let list = InboxViewModel(folders: [member.inbox])
            list.startSync()
            let holds = await Self.eventually { await openingRead.isHolding }
            #expect(holds, "control: the opening sync has listed the inbox and still runs")

            await member.mock.setFetchMessagesResult([ChangeApplyTests.info("new")])
            let pull = Task { await list.refreshSync() }
            let engine = await AccountManager.shared.syncEngine
            let asksAtOnce = await Self.eventually(seconds: 1) { await engine.syncPassWaiterCountForTesting(accountId: member.accountId) == 1 }
            #expect(asksAtOnce, "the pull is in line for its own read while the opening sync still runs")
            await openingRead.release()
            await pull.value
            let listings = await log.calls.count
            #expect(listings == 2, "the opening sync's and the pull's, no third")
            let isThere = try await Self.hasNewMail(member.accountId, pool)
            #expect(isThere)
        }
    }

    /// RED while a pull only waited for the view's running sync: the account that had long been read stayed as it was.
    @Test("a pull brings one account's new email while the opening sync still reads a slow account")
    func pullBesideASlowAccount() async throws {
        try await withAccounts(2) { pool, members in
            guard members.count == 2 else { return }
            let (fast, slow) = (members[0], members[1])
            await fast.mock.setChangeReader { _, request in Self.nothingChanged(request) }
            let slowRead = Gate()
            await slow.mock.setChangeReader { _, request in
                await slowRead.hold()
                return Self.nothingChanged(request)
            }
            let list = InboxViewModel(folders: members.map(\.inbox))
            list.startSync()
            let fastMock = fast.mock
            let engine = await AccountManager.shared.syncEngine
            let fastIsRead = await Self.eventually {
                let (holds, reads) = (await slowRead.isHolding, await fastMock.changeRequests.count)
                return holds && reads > 0
            }
            #expect(fastIsRead, "control: the opening sync has read the fast account and still reads the slow one")
            await engine.oneSyncAtATime(accountId: fast.accountId) { @Sendable in }

            await fast.mock.setFetchMessagesResult([ChangeApplyTests.info("new")])
            let pull = Task { await list.refreshSync() }
            let arrived = try await Self.eventually { try await Self.hasNewMail(fast.accountId, pool) }
            #expect(arrived, "the slow account is still being read")
            await slowRead.release()
            await pull.value
        }
    }

    /// Takes connections and never answers. As a session's proxy it stands for a mail server that has gone silent.
    private final class SilentServer {
        let port: Int
        private let listener: Int32

        init() throws {
            listener = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let descriptor = listener
            let isUp = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            port = Int(UInt16(bigEndian: address.sin_port))
            guard isUp else { throw POSIXError(.EADDRNOTAVAIL) }
        }

        func stop() { close(listener) }
    }

    /// The opening sync's listing runs into the time limit, then the pull's own: twice the limit, and no longer. The
    /// app's own limits are longer; the session here has a short one.
    @Test("a pull during the opening sync ends also when the mail server never answers")
    func pullFromASilentServer() async throws {
        try await withAccounts(1) { _, members in
            let member = try #require(members.first)
            let server = try SilentServer()
            defer { server.stop() }
            let limit = 2.0
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = limit
            configuration.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": server.port]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let gmail = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: session)
            let engine = await AccountManager.shared.syncEngine
            await AccountManager.shared.registerProviderForTesting(accountId: member.accountId, provider: gmail)
            await engine.register(
                accountId: member.accountId, provider: gmail,
                workQueue: ProviderWorkQueue(provider: gmail, maxConcurrency: SyncConfig.imapMaxConnectionCeiling))

            let list = InboxViewModel(folders: [member.inbox])
            let (started, log) = (ContinuousClock.now, CallLog())
            list.startSync()
            let asks = await Self.eventually { await !session.allTasks.isEmpty }
            #expect(asks, "control: the opening sync has asked the server")
            let pull = Task {
                await list.refreshSync()
                await log.add("ended")
            }
            let waits = await Self.eventually(seconds: 1) { await engine.syncPassWaiterCountForTesting(accountId: member.accountId) == 1 }
            #expect(waits, "control: the pull waits behind the opening sync")
            let ended = await Self.eventually(seconds: 5 * limit) { await !log.calls.isEmpty }
            #expect(ended, "the pull ended by itself")
            let took = ContinuousClock.now - started
            #expect(took > .seconds(1.5 * limit), "control: the pull asked the server itself")
            #expect(AccountManagerState.shared.lastSyncFailed)
            pull.cancel()
            await pull.value
        }
    }

    /// Both change reads find the account busy: the opening sync's behind the pull's listing, the pull's behind the
    /// pass that waited after it. The flag they set asks for one stage 2.
    @Test("a pull and the opening sync that both find the account busy get one follow-up")
    func busyAccountGetsOneFollowUp() async throws {
        let scheduler = SyncScheduler.shared
        let saved = (scheduler.applicationStateForTesting, scheduler.foregroundReadinessHook, scheduler.stageTwoHook)
        scheduler.applicationStateForTesting = .active
        scheduler.foregroundReadinessHook = { true }
        scheduler.stageTwoHook = nil
        defer {
            scheduler.applicationStateForTesting = saved.0
            scheduler.foregroundReadinessHook = saved.1
            scheduler.stageTwoHook = saved.2
        }
        try await withAccounts(1) { _, members in
            let member = try #require(members.first)
            let (accountId, log) = (member.accountId, CallLog())
            let engine = await AccountManager.shared.syncEngine
            await member.mock.setFetchMessagesHook { _ in await log.add("list") }
            await member.mock.setChangeReader { _, request in
                await log.add("changes")
                return Self.nothingChanged(request)
            }
            let (before, after) = (Gate(), Gate())
            let first = Task { await engine.oneSyncAtATime(accountId: accountId) { @Sendable in await before.hold() } }
            let isBusy = await Self.eventually { await before.isHolding }
            #expect(isBusy, "control: another pass holds the account's turn")

            let list = InboxViewModel(folders: [member.inbox])
            list.startSync()
            let openingWaits = await Self.eventually { await engine.syncPassWaiterCountForTesting(accountId: accountId) == 1 }
            #expect(openingWaits, "control: the opening sync is in line")
            let pull = Task { await list.refreshSync() }
            let pullWaits = await Self.eventually(seconds: 1) { await engine.syncPassWaiterCountForTesting(accountId: accountId) == 2 }
            #expect(pullWaits, "the pull is in line at once, behind it")
            let last = Task { await engine.oneSyncAtATime(accountId: accountId) { @Sendable in await after.hold() } }
            let lastWaits = await Self.eventually(seconds: 1) { await engine.syncPassWaiterCountForTesting(accountId: accountId) == 3 }
            #expect(lastWaits, "control: one more pass is in line")

            await before.release()
            await first.value
            await pull.value
            let isFlagged = await engine.followUpWanted(accountId: accountId)
            #expect(isFlagged)
            let whileBusy = await log.calls
            #expect(whileBusy == ["list", "list"], "the opening sync and the pull each listed the inbox; neither waited to read changes")

            await after.release()
            await last.value
            let followed = await Self.eventually { await log.calls.contains("changes") }
            #expect(followed, "the follow-up ran")
            // Whatever else the flag had asked for would be in line by now.
            for _ in 0..<3 { await engine.oneSyncAtATime(accountId: accountId) { @Sendable in } }
            let isStillFlagged = await engine.followUpWanted(accountId: accountId)
            #expect(!isStillFlagged)
            let reads = await log.calls.filter { $0 == "changes" }.count
            #expect(reads == 1)
        }
    }

    /// The list of the inbox screen goes away with a pull still in line: "Switch to triage" puts the other list in
    /// its place, over the same rows.
    @Test("switching between list and triage while a pull waits keeps the rows on screen", arguments: [true, false])
    func switchingTheListDuringAPull(openingSyncRuns: Bool) async throws {
        // The app's own inbox behind the tests would show this account too, and hand its list to the hook below.
        try await TestHostRoot.setAside { try await switchTheListDuringAPull(openingSyncRuns: openingSyncRuns) }
    }

    private func switchTheListDuringAPull(openingSyncRuns: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted inbox")
        try await withAccounts(1) { pool, members in
            let member = try #require(members.first)
            try await pool.write { db in
                for (id, minutes, tag) in [("shown", 0.0, nil), ("to-answer", 5, ActionTag.reply)] {
                    var header = MessageHeader(
                        messageId: id, subject: "The row on screen", from: "Sender", fromAddress: "sender@example.com",
                        to: "recipient@example.com", date: Date().addingTimeInterval(-60 * minutes), snippet: "fixture",
                        folderId: "\(member.accountId):INBOX", accountId: member.accountId, folderPath: "INBOX", isInInbox: true)
                    header.rfc822MessageId = Self.rfc(id)
                    header.headerComplete = true
                    header.setActionTag(tag)
                    try header.insert(db)
                }
            }
            await member.mock.setFetchMessagesResult([ChangeApplyTests.info("shown"), ChangeApplyTests.info("to-answer", actionTag: .reply)])
            let (gate, engine) = (Gate(), await AccountManager.shared.syncEngine)
            await member.mock.setChangeReader { _, request in
                if openingSyncRuns { await gate.hold() }
                return Self.nothingChanged(request)
            }
            // An inbox the test host put aside still holds a list of its own, and that one reloads too.
            final class Shown { var lists: [InboxViewModel] = [] }
            let shown = Shown()
            InboxViewModel.beforeReloadDiffForTesting = { list in
                if !shown.lists.contains(where: { $0 === list }) { shown.lists.append(list) }
            }
            defer { InboxViewModel.beforeReloadDiffForTesting = nil }

            let root = NavigationStack {
                InboxView(title: "Inbox", folders: [member.inbox], selection: .unified(.inbox),
                          selectedMessageId: .constant(nil), pushedMessageId: .constant(nil), replyStartId: .constant(nil))
            }
            .environment(NavigationStore())
            .environment(\.hasTabMailSession, true)
            let controller = UIHostingController(rootView: root)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            @MainActor func refreshControl(in view: UIView) -> UIRefreshControl? {
                (view as? UIScrollView)?.refreshControl ?? view.subviews.lazy.compactMap { refreshControl(in: $0) }.first
            }

            try await HostedAccessibility.withAutomation {
                var other: Task<Void, Never>?
                if openingSyncRuns {
                    let holds = await Self.eventually { await gate.isHolding }
                    #expect(holds, "control: the opening sync has listed the inbox and still runs")
                } else {
                    let mock = member.mock
                    let isRead = await Self.eventually { await !mock.changeRequests.isEmpty }
                    #expect(isRead, "control: the opening sync has run")
                    try await Task.sleep(for: .milliseconds(500))
                    other = Task { await engine.oneSyncAtATime(accountId: member.accountId) { @Sendable in await gate.hold() } }
                    let holds = await Self.eventually { await gate.isHolding }
                    #expect(holds, "control: another pass holds the account's turn")
                }
                let rowsBefore = shown.lists.map(\.loadedMessages.count)
                let control = try #require(refreshControl(in: controller.view), "control: the list has its refresh control")
                control.beginRefreshing()
                control.sendActions(for: .valueChanged)
                let waits = await Self.eventually { await engine.syncPassWaiterCountForTesting(accountId: member.accountId) == 1 }
                #expect(waits, "control: the pull waits for the account's turn")

                #expect(HostedAccessibility.activate(labelled: "Switch to triage", in: controller.view), "control: the tap")
                try await Task.sleep(for: .milliseconds(1500))
                let switched = shown.lists.indices.filter { shown.lists[$0].mode == .triage }
                #expect(switched.count == 1, "the tap switched \(switched.count) lists")
                let index = try #require(switched.first)
                let list = shown.lists[index]
                #expect(index < rowsBefore.count && rowsBefore[index] == 2, "control: the rows were on screen before the tap")
                let triage = list.loadedMessages.map(\.messageId)
                #expect(triage == ["to-answer", "shown"], "control: the other list, the one to answer first")
                await gate.release()
                await other?.value
                var fewest = list.loadedMessages.count
                for _ in 0..<300 {
                    try await Task.sleep(for: .milliseconds(5))
                    fewest = min(fewest, list.loadedMessages.count)
                }
                #expect(fewest == 2, "the rows left the screen; now \(list.loadedMessages.count)")
                #expect(list.loadedMessages.map(\.messageId) == triage)
            }
        }
    }
}
