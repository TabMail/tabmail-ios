/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// A view model whose view has gone away is released, and takes its own pending work with it.
///
/// The `.inboxDataDidChange` throttle loop once held its view model strongly across each
/// 500 ms sleep, so while change signals kept arriving a released view model never
/// deinited, and the sync it had scheduled (`startSync`) still ran a second later. A
/// reload in between could also heal its folders from the database (`applyResolvedFolders`),
/// so that stray sync read whatever account it found there. In the tests, a hosted inbox
/// left behind this way synced the next test's account through that test's mock provider
/// and deleted its rows (#1988).
///
/// Only the released view model's own tasks end: a live one keeps its reloads and its sync.
@Suite("A released inbox view model takes its pending work with it", .serialized, .processGlobalState)
struct InboxViewModelReleasedViewTests {

    private static let releasedAccount = "released-view"
    private static let liveAccount = "live-view"

    @Test("A released view model's pending sync never runs, and a live sibling's still does")
    @MainActor
    func releasedViewModelPendingSyncIsCancelled() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: Self.releasedAccount, provider: .imap, pool: pool)
        _ = try FolderEpochTestFixture.makeAccount(id: Self.liveAccount, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.releasedAccount, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: Self.liveAccount, path: "INBOX", role: .inbox, pool: pool)
        // A row with no snippet yet, as a fresh inbox has: every reload queues it for the
        // snippet loader, whose task holds the view model while it runs. That task is what
        // carried the old loop's strong hold from one iteration into the next.
        var row = MessageHeader(
            messageId: "1", subject: "No preview yet", from: "sender@example.com", fromAddress: "sender@example.com",
            to: "\(Self.releasedAccount)@example.com", date: Date(), snippet: "",
            folderId: MessageIdentity.folderId(accountId: Self.releasedAccount, folderPath: "INBOX"),
            accountId: Self.releasedAccount, folderPath: "INBOX", isInInbox: true)
        row.headerComplete = true
        let seeded = row
        try await pool.write { db in try seeded.insert(db) }
        let releasedFolder = try #require(try FolderEpochTestFixture.readFolder(accountId: Self.releasedAccount, path: "INBOX", pool: pool))
        let liveFolder = try #require(try FolderEpochTestFixture.readFolder(accountId: Self.liveAccount, path: "INBOX", pool: pool))

        let releasedProvider = MockEmailProvider()
        // The snippet fetch fails, so the row keeps no snippet and is queued again on every reload.
        await releasedProvider.setFetchMessageThrows(ProviderError.messageNotFound)
        let liveProvider = MockEmailProvider()
        await AccountManager.shared.registerProviderForTesting(accountId: Self.releasedAccount, provider: releasedProvider)
        await AccountManager.shared.registerProviderForTesting(accountId: Self.liveAccount, provider: liveProvider)

        // Both appear the way InboxView.onAppear starts them: observers, then a sync one
        // debounce later. Each shows its own folder: a unified inbox heals its folders to
        // every account's inbox on a reload, so the live one would sync both accounts.
        var released: InboxViewModel? = InboxViewModel(folders: [releasedFolder], selection: .folder(releasedFolder))
        let live = InboxViewModel(folders: [liveFolder], selection: .folder(liveFolder))
        released?.start()
        released?.startSync()
        live.start()
        live.startSync()
        weak let releasedRef = released

        // Arm the released one's throttle loop, then let its view go.
        NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        released = nil

        // Change signals keep arriving past both syncs' debounce (startSync: 1000 ms).
        for _ in 0..<15 {
            NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(releasedRef == nil, "the change signals kept the released view model alive")

        // The live one still syncs: its sync reaches its own provider.
        for _ in 0..<100 where await liveProvider.callLog.isEmpty || live.isRefreshing {
            try await Task.sleep(for: .milliseconds(50))
        }
        let liveCalls = await liveProvider.callLog
        // Its snippet fetches are the loader's, not a sync: only the sync's calls count here.
        let releasedCalls = await releasedProvider.callLog.filter { !$0.hasPrefix("fetchMessage(") }
        #expect(!liveCalls.isEmpty, "the live view model's sync never reached its provider")
        #expect(releasedCalls.isEmpty, "the released view model's sync still ran: \(releasedCalls)")
        await AccountManager.shared.awaitWriteQueueDrain()
        await AccountManager.shared.unregisterProviderForTesting(accountId: Self.releasedAccount)
        await AccountManager.shared.unregisterProviderForTesting(accountId: Self.liveAccount)
    }
}
