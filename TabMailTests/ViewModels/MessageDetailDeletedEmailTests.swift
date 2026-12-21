/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// An open email deleted on the server shows the app's "Message Not Found" state, and a failed
/// database read keeps what is on screen (tabmail-ios #1020).
///
/// The open screen reads the email back in three places: `loadBody`'s re-read after its body
/// fetch, the body poll's re-read after its fetch, and pull to refresh's header resolve. When
/// that read finds no row, the screen shows the email gone: no header (the views show the email
/// while one is set), no body and `messageNotFound`. When the read itself fails, nothing changes.
/// A move whose new address reaches the view after it was shown gone opens it again there.
///
/// `.serialized`, `.processGlobalState`: the view models install the shared database and read
/// process-wide state.
@Suite("A deleted open email shows Message Not Found; a failed read keeps the screen (#1020)", .serialized, .processGlobalState)
struct MessageDetailDeletedEmailTests {

    private static let openedBody = "<p>opened body</p>"

    private func makePool() throws -> (pool: DatabasePool, dir: URL, previous: AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            acc.id = "acc1"
            try acc.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1").insert(db)
        }
        return (pool, dir, previous)
    }

    private func cleanUp(_ pool: DatabasePool, _ dir: URL, _ previous: AppDatabase?) {
        InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir)
    }

    /// A unique opened email per test: the shared `AccountManager` overlay is keyed by id.
    private func openedEmail(messageId: String? = nil, rfc822MessageId: String? = nil, folderPath: String = "INBOX") -> MessageHeader {
        openedRow(messageId: messageId, rfc822MessageId: rfc822MessageId, folderPath: folderPath).toMessageHeader()
    }

    private func openedRow(messageId: String? = nil, rfc822MessageId: String? = nil, folderPath: String = "INBOX") -> StagedInboxRow {
        let messageId = messageId ?? "opened-\(UUID().uuidString)"
        return StagedInboxRow(
            accountId: "acc1", folderPath: folderPath, messageId: messageId,
            rfc822MessageId: rfc822MessageId ?? "<\(messageId)@example.com>", threadId: nil, inReplyTo: nil,
            references: [], subject: "Subject opened", senderName: "Sender",
            senderAddress: "sender@example.com", to: "me@example.com", snippet: "snip",
            date: Date(), isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: "opened summary"
        )
    }

    private func insert(_ header: MessageHeader, into pool: DatabasePool) throws {
        try pool.writeWithoutTransaction { db in try header.insert(db) }
    }

    private func storeBody(under id: String, in pool: DatabasePool) async throws {
        try await pool.write { db in
            _ = try MessageBody.deleteOne(db, key: id)
            try MessageBody(contentKey: ContentKey(rawValue: id), htmlContent: Self.openedBody).insert(db)
        }
    }

    /// What a sync does when the server reports the email deleted: its header row goes.
    private func deleteHeader(_ id: String, in pool: DatabasePool) async throws {
        _ = try await pool.write { db in try MessageHeader.deleteOne(db, key: id) }
    }

    /// Every header read fails from here until `restoreReads`: the table is renamed away.
    private func failReads(in pool: DatabasePool) async throws {
        try await pool.writeWithoutTransaction { db in try db.execute(sql: "ALTER TABLE messageHeader RENAME TO messageHeaderAway") }
    }

    private func restoreReads(in pool: DatabasePool) async throws {
        try await pool.writeWithoutTransaction { db in try db.execute(sql: "ALTER TABLE messageHeaderAway RENAME TO messageHeader") }
    }

    /// Only the resolve's cross-folder read fails from here until `restoreResolveReads`: a read
    /// by primary key still answers (no row), the read by provider id names a column that is gone.
    private func failResolveReads(in pool: DatabasePool) async throws {
        try await pool.writeWithoutTransaction { db in try db.execute(sql: "ALTER TABLE messageHeader RENAME COLUMN folderId TO folderIdAway") }
    }

    private func restoreResolveReads(in pool: DatabasePool) async throws {
        try await pool.writeWithoutTransaction { db in try db.execute(sql: "ALTER TABLE messageHeader RENAME COLUMN folderIdAway TO folderId") }
    }

    private func insertArchiveFolder(in pool: DatabasePool) async throws {
        try await pool.writeWithoutTransaction { db in
            try Folder(name: "All Mail", path: "Archive", role: .archive, accountId: "acc1").insert(db)
        }
    }

    private final class Fetches: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var ids: [String] { lock.withLock { asked } }
        func record(_ id: String) { lock.withLock { asked.append(id) } }
    }

    /// Whether the shown header was ever blanked, read just after each change of it lands: a
    /// header blanked and put back within one 20 ms sample (a tick's blank that the move's own
    /// refresh fills a moment later) is still seen. Observation reports a change as it is made,
    /// so the check runs before any later display read can put a header back.
    @MainActor
    private final class HeaderWatch {
        private(set) var sawNoHeader = false
        private weak var vm: MessageDetailViewModel?

        init(_ vm: MessageDetailViewModel) {
            self.vm = vm
            watch()
        }

        private func watch() {
            guard let vm else { return }
            withObservationTracking {
                _ = vm.message
            } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self, let vm = self.vm else { return }
                    if vm.message == nil { self.sawNoHeader = true }
                    self.watch()
                }
            }
        }
    }

    @MainActor
    private func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private func expectGone(_ vm: MessageDetailViewModel) {
        #expect(vm.messageNotFound, "the app's Message Not Found state shows")
        #expect(vm.message == nil, "no deleted email stays on screen")
        #expect(vm.messageBody == nil)
        #expect(!vm.isLoading, "no endless placeholder")
    }

    @MainActor
    private func expectShown(_ vm: MessageDetailViewModel, _ opened: MessageHeader) {
        #expect(!vm.messageNotFound)
        #expect(vm.message?.id == opened.id)
        #expect(vm.messageBody?.htmlContent == Self.openedBody)
    }

    // MARK: - loadBody's re-read after its fetch

    @MainActor
    @Test("loadBody's re-read after its body fetch shows a deleted email gone, and a kept one with its body", arguments: [true, false])
    func loadBodyReread(deleted: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            try await storeBody(under: msg.id, in: pool)
            if deleted { try await deleteHeader(msg.id, in: pool) }
        })
        defer { vm.cancelBodyPollForTesting() }

        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let pollStarted = vm.hasStartedBodyPollForTesting
        #expect(!pollStarted, "nothing is polled for: the email is gone, or its body is shown")
        if deleted { expectGone(vm) } else { expectShown(vm, opened) }
    }

    @MainActor
    @Test("A Gmail email whose All Mail copy is deleted too shows Message Not Found; with the copy kept, the poll opens the copy",
          arguments: [true, false])
    func gmailCopy(copyDeleted: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        try await pool.writeWithoutTransaction { db in
            try Folder(name: "All Mail", path: "Archive", role: .archive, accountId: "acc1").insert(db)
        }
        // The same Gmail email under two labels: an Inbox row and an All Mail row.
        let opened = openedEmail()
        let copy = openedEmail(messageId: opened.messageId, rfc822MessageId: opened.rfc822MessageId, folderPath: "Archive")
        try insert(opened, into: pool)
        try insert(copy, into: pool)
        let openedId = opened.id
        let copyId = copy.id
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            if msg.id == openedId {
                // During the open's fetch the Inbox label goes; with `copyDeleted` the email goes altogether.
                try await deleteHeader(openedId, in: pool)
                if copyDeleted { try await deleteHeader(copyId, in: pool) }
            } else {
                try await storeBody(under: msg.id, in: pool)
            }
        })
        defer { vm.cancelBodyPollForTesting() }

        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        if copyDeleted {
            expectGone(vm)
            #expect(!vm.hasStartedBodyPollForTesting, "nothing is polled for a gone email")
        } else {
            #expect(!vm.messageNotFound, "the email is still there under All Mail: not gone")
            try await waitUntil(seconds: 8) { vm.message?.id == copyId && vm.messageBody != nil }
            #expect(vm.message?.id == copyId, "the poll opened the All Mail copy")
            #expect(!vm.messageNotFound)
        }
    }

    @MainActor
    @Test("loadBody's re-read that fails keeps the opened email on screen")
    func loadBodyFailedRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            try await storeBody(under: msg.id, in: pool)
            try await failReads(in: pool)
        })
        defer { vm.cancelBodyPollForTesting() }

        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        try await restoreReads(in: pool)

        #expect(!notFound, "a failed read is not a deleted email")
        #expect(shownId == opened.id, "the opened email stays on screen")
    }

    // MARK: - The body poll's re-read after its fetch

    @MainActor
    @Test("the body poll's re-read after its fetch shows a deleted email gone and ends the poll, and shows a kept one", arguments: [true, false])
    func bodyPollReread(deleted: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            try await storeBody(under: msg.id, in: pool)
            if deleted { try await deleteHeader(msg.id, in: pool) }
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)

        vm.startBodyPoll()
        // The poll's first fetch comes after its first 2 s wait.
        try await waitUntil(seconds: 8) { vm.messageNotFound || vm.messageBody != nil }
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        // Two more ticks' time: a poll still running would fetch again.
        try await Task.sleep(for: .seconds(4.5))

        let fetched = fetches.ids
        #expect(fetched == [opened.id], "the poll fetched once and ended: \(fetched)")
        if deleted { expectGone(vm) } else { expectShown(vm, opened) }
    }

    @MainActor
    @Test("the body poll's re-read that fails keeps the opened email on screen and polls on")
    func bodyPollFailedRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            if fetches.ids.count == 1 {
                try await storeBody(under: msg.id, in: pool)
                try await failReads(in: pool)
            }
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)

        vm.startBodyPoll()
        // The failed re-read publishes nothing; the poll's next tick adopts the body the fetch stored.
        try await waitUntil(seconds: 10) { vm.messageBody != nil || fetches.ids.count >= 2 }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        let wentOn = vm.messageBody != nil || fetches.ids.count >= 2
        vm.cancelBodyPollForTesting()
        try await restoreReads(in: pool)

        #expect(wentOn, "the poll went on after the failed read")
        #expect(!notFound, "a failed read is not a deleted email")
        #expect(shownId == opened.id, "the opened email stays on screen")
    }

    // MARK: - Pull to refresh's header resolve

    @MainActor
    @Test("pull to refresh shows a deleted email gone instead of leaving it on screen, and a kept one as it was", arguments: [true, false])
    func refetchResolve(deleted: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        try await storeBody(under: opened.id, in: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
        })
        defer { vm.cancelBodyPollForTesting() }
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        expectShown(vm, opened)

        if deleted { try await deleteHeader(opened.id, in: pool) }
        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let fetched = fetches.ids
        #expect(fetched == (deleted ? [] : [opened.id]), "nothing is fetched for a deleted email: \(fetched)")
        if deleted { expectGone(vm) } else { expectShown(vm, opened) }
    }

    @MainActor
    @Test("pull to refresh whose read fails keeps the opened email and its body on screen")
    func refetchFailedRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        try await storeBody(under: opened.id, in: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        defer { vm.cancelBodyPollForTesting() }
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        expectShown(vm, opened)

        try await failReads(in: pool)
        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        let shownBody = vm.messageBody?.htmlContent
        try await restoreReads(in: pool)

        #expect(!notFound, "a failed read is not a deleted email")
        #expect(shownId == opened.id, "the opened email stays on screen")
        #expect(shownBody == Self.openedBody, "with its body")
    }

    // MARK: - The opened row goes before a poll tick's fetch

    enum GoneBeforeTick: String, CaseIterable { case noCopy, copyKept, resolveFails }

    @MainActor
    @Test("a poll whose opened row went before its tick shows it gone without fetching, opens a kept copy, and keeps the screen and the poll while the resolve's read fails",
          arguments: GoneBeforeTick.allCases)
    func pollTickFindsTheRowGone(_ state: GoneBeforeTick) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        try await insertArchiveFolder(in: pool)
        let opened = openedEmail()
        try insert(opened, into: pool)
        let copy = openedEmail(messageId: opened.messageId, rfc822MessageId: opened.rfc822MessageId, folderPath: "Archive")
        if state == .copyKept { try insert(copy, into: pool) }
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            try await storeBody(under: msg.id, in: pool)
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)
        // A sync removed the row before the poll's first tick.
        try await deleteHeader(opened.id, in: pool)
        if state == .resolveFails { try await failResolveReads(in: pool) }

        vm.startBodyPoll()
        switch state {
        case .noCopy:
            try await waitUntil(seconds: 8) { vm.messageNotFound }
            try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
            // Two more ticks' time: a poll still running would fetch.
            try await Task.sleep(for: .seconds(4.5))
            expectGone(vm)
            #expect(fetches.ids.isEmpty, "nothing is fetched for a gone email: \(fetches.ids)")
        case .copyKept:
            try await waitUntil(seconds: 10) { vm.message?.id == copy.id && vm.messageBody != nil }
            #expect(!vm.messageNotFound, "the email is still there under All Mail: not gone")
            #expect(vm.message?.id == copy.id, "the copy opens")
            #expect(fetches.ids == [copy.id], "the copy's body is fetched, not the removed row's: \(fetches.ids)")
        case .resolveFails:
            // Two ticks' time.
            try await Task.sleep(for: .seconds(4.5))
            let notFound = vm.messageNotFound
            let shownId = vm.message?.id
            let fetchedWhileFailing = fetches.ids
            // The reads come back with the poll still running: its next tick decides.
            try await restoreResolveReads(in: pool)
            #expect(!notFound, "a failed read is not a deleted email")
            #expect(shownId == opened.id, "the opened email stays on screen")
            #expect(fetchedWhileFailing.isEmpty, "the removed row is not fetched while the read fails: \(fetchedWhileFailing)")
            try await waitUntil(seconds: 8) { vm.messageNotFound }
            try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
            expectGone(vm)
            #expect(fetches.ids.isEmpty, "nothing is fetched for a gone email: \(fetches.ids)")
        }
    }

    @MainActor
    @Test("a notification-tap email only staged, not yet written by the merge, is fetched by the poll and keeps its header, whether or not the merge writes the row meanwhile",
          arguments: [true, false])
    func pollTickFetchesAStagedOpenedEmail(mergeWritesRow: Bool) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let staged = openedRow()
        let opened = staged.toMessageHeader()
        let previousStaged = NSEDataBridge.latestStagedRows.withLock { rows -> [StagedInboxRow] in
            let was = rows; rows = [staged]; return was
        }
        defer { NSEDataBridge.latestStagedRows.withLock { $0 = previousStaged } }
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            // The fetch stores the body; the merge may write the row meanwhile.
            try await storeBody(under: msg.id, in: pool)
            if mergeWritesRow { try insert(opened, into: pool) }
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)

        vm.startBodyPoll()
        // Sampled every 20 ms: a header blanked for a tick (2 s) is seen.
        var sawNoHeader = false
        try await waitUntil(seconds: 8) {
            if vm.message == nil { sawNoHeader = true }
            return vm.messageBody != nil || vm.messageNotFound
        }
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        // Two more ticks' time: a poll still running would fetch again.
        try await Task.sleep(for: .seconds(4.5))

        #expect(fetches.ids == [opened.id], "the poll fetched the opened email once: \(fetches.ids)")
        #expect(!sawNoHeader, "the opened email's header is never blanked")
        expectShown(vm, opened)
    }

    @MainActor
    @Test("loadBody's re-read after its fetch keeps the header of a notification-tap email only staged, and starts no poll")
    func loadBodyKeepsAStagedOpenedEmail() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let staged = openedRow()
        let opened = staged.toMessageHeader()
        let previousStaged = NSEDataBridge.latestStagedRows.withLock { rows -> [StagedInboxRow] in
            let was = rows; rows = [staged]; return was
        }
        defer { NSEDataBridge.latestStagedRows.withLock { $0 = previousStaged } }
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            // The fetch stores the body; the merge has not written the row yet.
            try await storeBody(under: msg.id, in: pool)
        })
        defer { vm.cancelBodyPollForTesting() }

        await vm.loadBody()
        let headerRightAfter = vm.message?.id
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        let pollStarted = vm.hasStartedBodyPollForTesting
        #expect(headerRightAfter == opened.id, "the header stays on screen through the re-read")
        #expect(!pollStarted, "nothing is polled for: the email and its body are shown")
        expectShown(vm, opened)
    }

    @MainActor
    @Test("a move that reaches the view while the poll's tick resolves a missing row decides nothing on that tick, and the poll follows the move")
    func pollTickYieldsToAMoveLandingMidResolve() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let moved = openedEmail(messageId: "moved-\(UUID().uuidString)", rfc822MessageId: opened.rfc822MessageId)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            try await storeBody(under: msg.id, in: pool)
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)
        // The move re-keys the row before the poll's tick; its new address reaches the view
        // while the tick's resolve is between its read and its decision.
        try await deleteHeader(opened.id, in: pool)
        try insert(moved, into: pool)
        let record = HeaderRekeyRecord(oldHeaderId: opened.id, newHeaderId: moved.id, newProviderMessageId: moved.messageId)
        let posted = Fetches()
        vm._displayReadHook = { [weak vm] point in
            guard point == .pollTickResolve, posted.ids.isEmpty, let vm else { return }
            posted.record("move")
            vm.applyPointerMoves(MailPointerMoves([.row(record)]))
        }

        let headerWatch = HeaderWatch(vm)
        vm.startBodyPoll()
        // Sampled every 20 ms: a header blanked for a tick (2 s) is seen.
        var sawNoHeader = false
        try await waitUntil(seconds: 10) {
            if vm.message == nil { sawNoHeader = true }
            return vm.messageNotFound || (vm.message?.id == moved.id && vm.messageBody != nil)
        }
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        #expect(posted.ids == ["move"], "the move landed mid-resolve")
        #expect(!sawNoHeader, "the followed email's header is never blanked")
        #expect(!headerWatch.sawNoHeader,
                "not even for a moment: the tick took the moved row for a copy and dropped the header the move's refresh then put back")
        #expect(!vm.messageNotFound, "a moved email is not gone")
        #expect(vm.message?.id == moved.id, "the poll followed the move")
        #expect(fetches.ids == [moved.id], "only the moved row is fetched: \(fetches.ids)")
    }

    // MARK: - The resolve's own read fails

    @MainActor
    @Test("a failed read in the resolve that asks for a copy keeps the opened email on screen, at the open's re-read")
    func loadBodyResolveFailedRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            try await storeBody(under: msg.id, in: pool)
            try await deleteHeader(msg.id, in: pool)
            try await failResolveReads(in: pool)
        })
        defer { vm.cancelBodyPollForTesting() }

        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        vm.cancelBodyPollForTesting()
        try await restoreResolveReads(in: pool)

        #expect(!notFound, "a failed read is not a deleted email")
        #expect(shownId == opened.id, "the opened email stays on screen")
    }

    @MainActor
    @Test("a failed read in the resolve that asks for a copy keeps the opened email on screen, at the poll's re-read")
    func bodyPollResolveFailedRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            if fetches.ids.count == 1 {
                try await storeBody(under: msg.id, in: pool)
                try await deleteHeader(msg.id, in: pool)
                try await failResolveReads(in: pool)
            }
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)

        vm.startBodyPoll()
        try await waitUntil(seconds: 10) { vm.messageNotFound || vm.messageBody != nil || fetches.ids.count >= 2 }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        vm.cancelBodyPollForTesting()
        try await restoreResolveReads(in: pool)

        #expect(!notFound, "a failed read is not a deleted email")
        #expect(shownId == opened.id, "the opened email stays on screen")
    }

    @MainActor
    @Test("a failed read in the resolve that asks for a copy keeps the opened email and its body on screen, at pull to refresh")
    func refetchResolveFailedRead() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        try await storeBody(under: opened.id, in: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        defer { vm.cancelBodyPollForTesting() }
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        expectShown(vm, opened)

        try await deleteHeader(opened.id, in: pool)
        try await failResolveReads(in: pool)
        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        let shownBody = vm.messageBody?.htmlContent
        try await restoreResolveReads(in: pool)

        #expect(!notFound, "a failed read is not a deleted email")
        #expect(shownId == opened.id, "the opened email stays on screen")
        #expect(shownBody == Self.openedBody, "with its body")
    }

    // MARK: - A copy whose body the fetch stored under the removed row

    enum RereadSite: String, CaseIterable { case open, poll }

    @MainActor
    @Test("a Gmail email whose Inbox row goes after its fetch stored the body opens its All Mail copy, at the open's and the poll's re-read",
          arguments: RereadSite.allCases)
    func copyWithStoredBodyOpens(_ site: RereadSite) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        try await insertArchiveFolder(in: pool)
        let opened = openedEmail()
        let copy = openedEmail(messageId: opened.messageId, rfc822MessageId: opened.rfc822MessageId, folderPath: "Archive")
        try insert(opened, into: pool)
        try insert(copy, into: pool)
        let openedId = opened.id
        let copyId = copy.id
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            // The fetch stores the body, then the Inbox label goes; the All Mail row stays.
            try await storeBody(under: msg.id, in: pool)
            if msg.id == openedId { try await deleteHeader(openedId, in: pool) }
        })
        defer { vm.cancelBodyPollForTesting() }

        switch site {
        case .open:
            await vm.loadBody()
        case .poll:
            vm._testSeedMessage(opened)
            vm.startBodyPoll()
        }
        try await waitUntil(seconds: 10) { vm.message?.id == copyId }
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        #expect(!vm.messageNotFound, "the email is still there under All Mail: not gone")
        #expect(vm.message?.id == copyId, "the copy opens, not an endless placeholder")
        #expect(vm.messageBody?.htmlContent == Self.openedBody)
    }

    // MARK: - A different email under the same provider id in another folder

    @MainActor
    @Test("a different email stored under the opened email's provider id in another folder is refused at the open's re-read, and a later move does not open it again")
    func rereadRefusesADifferentEmailInAnotherFolder() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        try await insertArchiveFolder(in: pool)
        let providerId = "100-\(UUID().uuidString)"
        var opened = openedEmail(messageId: providerId)
        opened.observedUidValidity = 7
        // As on IMAP, where the provider id is the UID: the same id in another folder is another email.
        var other = openedEmail(messageId: providerId, rfc822MessageId: "<other-\(UUID().uuidString)@example.com>", folderPath: "Archive")
        other.subject = "Subject other"
        other.observedUidValidity = 7
        try insert(opened, into: pool)
        try insert(other, into: pool)
        let openedId = opened.id
        let otherId = other.id
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            if msg.id == openedId {
                try await storeBody(under: openedId, in: pool)
                try await deleteHeader(openedId, in: pool)
            }
        })
        defer { vm.cancelBodyPollForTesting() }

        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        // A poll that took the other row would open it on its first tick.
        try await Task.sleep(for: .seconds(3))
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        expectGone(vm)
        #expect(vm.message?.id != otherId, "the other email never shows")
        #expect(!fetches.ids.contains(otherId), "nothing is fetched for the other email: \(fetches.ids)")

        // A refused open stays refused: a posted move naming the opened email does not open it again.
        let moved = openedEmail(messageId: "moved-\(UUID().uuidString)", rfc822MessageId: opened.rfc822MessageId)
        try insert(moved, into: pool)
        try await storeBody(under: moved.id, in: pool)
        let record = HeaderRekeyRecord(oldHeaderId: opened.id, newHeaderId: moved.id, newProviderMessageId: moved.messageId)
        vm.applyPointerMoves(MailPointerMoves([.row(record)]))
        try await Task.sleep(for: .seconds(1.5))
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        expectGone(vm)
    }

    enum PollSite: String, CaseIterable { case beforeTick, afterFetch }

    @MainActor
    @Test("a different email stored under the opened email's provider id in another folder is refused by the poll, before its tick's fetch and after it, and a later move does not open it again",
          arguments: PollSite.allCases)
    func pollRefusesADifferentEmailInAnotherFolder(_ site: PollSite) async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        try await insertArchiveFolder(in: pool)
        let providerId = "100-\(UUID().uuidString)"
        var opened = openedEmail(messageId: providerId)
        opened.observedUidValidity = 7
        // As on IMAP, where the provider id is the UID: the same id in another folder is another email.
        var other = openedEmail(messageId: providerId, rfc822MessageId: "<other-\(UUID().uuidString)@example.com>", folderPath: "Archive")
        other.subject = "Subject other"
        other.observedUidValidity = 7
        try insert(opened, into: pool)
        try insert(other, into: pool)
        let openedId = opened.id
        let otherId = other.id
        let fetches = Fetches()
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { msg in
            fetches.record(msg.id)
            try await storeBody(under: msg.id, in: pool)
            if msg.id == openedId { try await deleteHeader(openedId, in: pool) }
        })
        defer { vm.cancelBodyPollForTesting() }
        vm._testSeedMessage(opened)
        // beforeTick: a sync removed the row before the poll's first tick; afterFetch: the
        // poll's fetch stores the body, then the row goes.
        if site == .beforeTick { try await deleteHeader(openedId, in: pool) }

        vm.startBodyPoll()
        try await waitUntil(seconds: 8) { vm.messageNotFound || vm.message?.id == otherId }
        // Two more ticks' time: a poll that took the other row would open and fetch it.
        try await Task.sleep(for: .seconds(4.5))
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        expectGone(vm)
        #expect(vm.message?.id != otherId, "the other email never shows")
        #expect(fetches.ids == (site == .beforeTick ? [] : [openedId]), "nothing is fetched for the other email: \(fetches.ids)")

        // A refused open stays refused: a posted move naming the opened email does not open it again.
        let moved = openedEmail(messageId: "moved-\(UUID().uuidString)", rfc822MessageId: opened.rfc822MessageId)
        try insert(moved, into: pool)
        try await storeBody(under: moved.id, in: pool)
        let record = HeaderRekeyRecord(oldHeaderId: opened.id, newHeaderId: moved.id, newProviderMessageId: moved.messageId)
        vm.applyPointerMoves(MailPointerMoves([.row(record)]))
        try await Task.sleep(for: .seconds(1.5))
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        expectGone(vm)
    }

    // MARK: - A move that reaches the view after it was shown gone

    @MainActor
    @Test("an email shown gone because it moved opens again at its new address when the move arrives")
    func moveAfterGoneOpensAgain() async throws {
        let (pool, dir, previous) = try makePool()
        defer { cleanUp(pool, dir, previous) }
        let opened = openedEmail()
        try insert(opened, into: pool)
        try await storeBody(under: opened.id, in: pool)
        let vm = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        defer { vm.cancelBodyPollForTesting() }
        await vm.loadBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        expectShown(vm, opened)

        // The move re-keys the row; pull to refresh reads before its new address reaches the view.
        let moved = openedEmail(messageId: "moved-\(UUID().uuidString)", rfc822MessageId: opened.rfc822MessageId)
        try await deleteHeader(opened.id, in: pool)
        try insert(moved, into: pool)
        try await storeBody(under: moved.id, in: pool)
        await vm.refetchBody()
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }
        expectGone(vm)

        let record = HeaderRekeyRecord(oldHeaderId: opened.id, newHeaderId: moved.id, newProviderMessageId: moved.messageId)
        vm.applyPointerMoves(MailPointerMoves([.row(record)]))
        try await waitUntil(seconds: 5) { !vm.messageNotFound && vm.messageBody != nil }
        try await waitUntil(seconds: 3) { vm.displayTurnIsIdleForTesting }

        #expect(!vm.messageNotFound, "the moved email opens again")
        #expect(vm.message?.id == moved.id, "at its new address")
        #expect(vm.messageBody?.htmlContent == Self.openedBody)
    }
}
