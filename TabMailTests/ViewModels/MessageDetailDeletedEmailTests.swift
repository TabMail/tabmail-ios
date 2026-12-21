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
    private func openedEmail(messageId: String? = nil, rfc822MessageId: String? = nil) -> MessageHeader {
        let messageId = messageId ?? "opened-\(UUID().uuidString)"
        return StagedInboxRow(
            accountId: "acc1", folderPath: "INBOX", messageId: messageId,
            rfc822MessageId: rfc822MessageId ?? "<\(messageId)@example.com>", threadId: nil, inReplyTo: nil,
            references: [], subject: "Subject opened", senderName: "Sender",
            senderAddress: "sender@example.com", to: "me@example.com", snippet: "snip",
            date: Date(), isRead: true, isFlagged: false, hasAttachments: false,
            isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: "opened summary"
        ).toMessageHeader()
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

    private final class Fetches: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var ids: [String] { lock.withLock { asked } }
        func record(_ id: String) { lock.withLock { asked.append(id) } }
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
        // The second fetch comes only after the first re-read published nothing.
        try await waitUntil(seconds: 10) { fetches.ids.count >= 2 }
        let notFound = vm.messageNotFound
        let shownId = vm.message?.id
        let fetchedCount = fetches.ids.count
        vm.cancelBodyPollForTesting()
        try await restoreReads(in: pool)

        #expect(fetchedCount >= 2, "the poll went on after the failed read")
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
