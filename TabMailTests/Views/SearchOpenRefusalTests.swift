/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// tabmail-ios #1171: a search open whose address now holds another email shows the result as gone.
///
/// THE SYSTEM PROPERTY pinned here: an open that carries a witness (search's Message-ID, or for a
/// row with none the address epoch) never shows a PROVEN different email as the result the user
/// tapped, and leaves the read state of that email and of its thread untouched. A UIDVALIDITY reset
/// can put another email at the same address between the tap's check and the destination's read;
/// the destination then shows the result as gone, also after Retry, and a chat has no members, so
/// none of its automatic thread effects (the members' and copies' mark-read, summaries) can run on
/// the other email's thread whatever order SwiftUI runs its callbacks in. The controls: an
/// unchanged address opens, loads its thread and is marked read; a row with no Message-ID of its
/// own against a Message-ID witness proves nothing, so it still opens and only its mark-read is
/// refused (`IOS-SEARCH-003`).
///
/// The account is Gmail: the witness check is the same for every provider, and a Gmail read's queued
/// operation fails at once here, where an IMAP one would try to connect.
///
/// `.serialized, .processGlobalState`: the harness swaps `AppDatabase.shared` and reads
/// `AccountManager.shared`'s write queue, overlay and intent-cycle register, and the staged
/// snapshot.
@Suite("A search open whose address now holds another email shows it as gone", .serialized, .processGlobalState)
@MainActor
struct SearchOpenRefusalTests {
    private static let account = "acc-search-refusal"
    private static let epoch = 11

    enum Witness: CaseIterable, Sendable { case messageId, addressEpoch }

    private func makeDB() throws -> (DatabasePool, Folder, URL, AppDatabase?) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: dir.appendingPathComponent("test.sqlite").path, configuration: config)
        let appDb = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let prev = current; current = appDb; return prev
        }
        var inbox = Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.account)
        inbox.lastKnownUidValidity = Self.epoch
        try pool.writeWithoutTransaction { db in
            var acc = Account(emailAddress: "user@example.com", displayName: "User", provider: .gmail)
            acc.id = Self.account
            try acc.insert(db)
            let folder = inbox
            try folder.insert(db)
        }
        return (pool, inbox, dir, previous)
    }

    private func email(_ uid: String, rfc: String?, inbox: Folder, minutesAgo: Double) -> MessageHeader {
        var h = MessageHeader(
            messageId: uid, subject: "Plans \(uid)", from: "Sender", fromAddress: "sender@example.com",
            to: "user@example.com", date: Date().addingTimeInterval(-minutesAgo * 60), snippet: "",
            folderId: inbox.id, accountId: inbox.accountId, folderPath: inbox.path, isInInbox: true)
        h.rfc822MessageId = rfc
        h.headerComplete = true
        h.observedUidValidity = Self.epoch
        h.isRead = false
        // Body downloaded and summarized, with no action tag: a chat's open asks the AI queue for
        // the opened email's action tag (`askOpenedAction`), which the tests observe.
        h.bodyComplete = true
        h.summaryBlurb = "Summary \(uid)"
        h.summaryTextMessage = "Summary \(uid)"
        return h
    }

    private func intentCycles() -> [String] {
        AccountManager.shared.pendingIntentCyclesForTesting().keys.filter { $0.hasPrefix("\(Self.account):") }.sorted()
    }

    private func clearShared() {
        AccountManager.shared.removeOverlayEntries(ids: Array(AccountManager.shared.snapshotOverlay().keys))
        NSEDataBridge.latestStagedRows.withLock { $0 = [] }
    }

    private static func waitUntil(seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The tapped email, and the email a reset seats at its address with an unread reply of its
    /// own, so the replacement has a thread the chat would act on.
    private struct Scene {
        let tapped: MessageHeader
        let atAddress: MessageHeader
        let replacementSibling: MessageHeader
        let tappedSibling: MessageHeader
    }

    /// `reseated` puts the replacement at the tapped address: under the Message-ID witness a
    /// different Message-ID, under the epoch witness (no Message-ID on either) a new epoch.
    private func seed(_ witness: Witness, reseated: Bool, inbox: Folder, pool: DatabasePool) async throws -> Scene {
        let tappedRfc: String? = witness == .messageId ? "<tapped@example.com>" : nil
        let tapped = email("4242", rfc: tappedRfc, inbox: inbox, minutesAgo: 10)
        // The tapped email's thread: an unread earlier email it replies to (by threadId, so a row
        // with no Message-ID still has a thread).
        var tappedSibling = email("4100", rfc: "<tapped-earlier@example.com>", inbox: inbox, minutesAgo: 60)
        tappedSibling.threadId = "thread-tapped"
        var replacementSibling = email("4101", rfc: "<other-earlier@example.com>", inbox: inbox, minutesAgo: 50)
        replacementSibling.threadId = "thread-other"
        var atAddress = tapped
        atAddress.threadId = "thread-tapped"
        if reseated {
            atAddress.subject = "Another email"
            atAddress.threadId = "thread-other"
            switch witness {
            case .messageId: atAddress.rfc822MessageId = "<replacement@example.com>"
            case .addressEpoch: atAddress.observedUidValidity = Self.epoch + 1
            }
        }
        let rows = [atAddress, tappedSibling, replacementSibling]
        try await pool.write { db in for row in rows { try row.insert(db) } }
        return Scene(tapped: tapped, atAddress: atAddress, replacementSibling: replacementSibling, tappedSibling: tappedSibling)
    }

    /// Body fetches the open asked for, by header id.
    @MainActor
    final class Fetches {
        var ids: [String] = []
    }

    /// The destination's view model, listening for data changes as the production one does.
    private func openViewModel(_ witness: Witness, scene: Scene, inChat: Bool, pool: DatabasePool, fetches: Fetches) -> MessageDetailViewModel {
        MessageDetailViewModel(
            messageId: scene.tapped.id, dbPool: pool,
            fetchBodyOverride: { header in await MainActor.run { fetches.ids.append(header.id) } },
            observeNotifications: true,
            expectedRfc822MessageId: witness == .messageId ? scene.tapped.rfc822MessageId : nil,
            expectedObservedUidValidity: witness == .addressEpoch ? Self.epoch : nil,
            loadsBody: !inChat)
    }

    /// The action-tag jobs the open asked the (held) AI queue for, waited for up to `seconds`.
    private func askedJobs(_ queue: ActiveAIQueue, for headerId: String, seconds: TimeInterval) async -> Int {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let asked = await queue.queuedJobsForTesting.filter { $0.headerId == headerId }.count
            if asked > 0 || Date() >= deadline { return asked }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The open as the destination runs it: its load, its mark-read, and every thread scan either
    /// asked for.
    private func runOpen(_ vm: MessageDetailViewModel) async -> Bool {
        vm._threadScanRequestHook = { _ in }
        await vm.loadBody()
        await vm.markReadOnOpenIfNeeded()
        return await Self.waitUntil {
            vm.threadScansEndedForTesting == vm.threadScansAskedForTesting && vm.displayTurnIsIdleForTesting
        }
    }

    @Test("A witnessed open of a re-seated address shows it gone, also on Retry, and marks nothing read; an unchanged one opens with its thread",
          arguments: Witness.allCases, [false, true])
    func reseatedOpenShowsGone(witness: Witness, inChat: Bool) async throws {
        for reseated in [true, false] {
            let (pool, inbox, dir, previous) = try makeDB()
            defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir); clearShared() }
            clearShared()
            let scene = try await seed(witness, reseated: reseated, inbox: inbox, pool: pool)
            // Hold the write queue so a registered read is still observable below.
            let (gateStream, gate) = AsyncStream<Void>.makeStream()
            await AccountManager.shared.enqueueWrite {
                var it = gateStream.makeAsyncIterator()
                _ = await it.next()
            }
            let fetches = Fetches()
            let vm = openViewModel(witness, scene: scene, inChat: inChat, pool: pool, fetches: fetches)
            defer { vm.cancelBodyPollForTesting() }
            let aiQueue = ActiveAIQueue()
            await aiQueue.setDispatchSuppressedForTesting(true)
            vm._aiQueueOverride = aiQueue
            let settled = await runOpen(vm)
            try #require(settled, "control: every thread scan asked for ended")
            let members = ChatThreadView.members(of: vm).map(\.id)
            if reseated {
                #expect(vm.messageNotFound, "the replaced result shows as gone")
                #expect(vm.message == nil, "no other email is shown as the result")
                #expect(vm.messageBody == nil)
                #expect(vm.threadMessages.isEmpty, "the other email's thread is not shown")
                #expect(members.isEmpty, "the chat has no members, so no thread effect runs: \(members)")
                #expect(fetches.ids.isEmpty, "no body is fetched for the other email: \(fetches.ids)")
                let asked = await askedJobs(aiQueue, for: scene.atAddress.id, seconds: 0.5)
                #expect(asked == 0, "no AI job is asked for the other email: \(asked)")
                // The sync then writes the other email (its AI result lands): the refresh it posts
                // must not bring it back.
                let newSubject = "Another email, summarized"
                let addressId = scene.atAddress.id
                try await pool.write { db in
                    try db.execute(sql: "UPDATE messageHeader SET subject = ? WHERE id = ?", arguments: [newSubject, addressId])
                }
                NotificationCenter.default.post(name: .messageDataDidChange, object: addressId)
                let resurrected = await Self.waitUntil(seconds: 0.5) { vm.message != nil }
                #expect(!resurrected, "a data change at the address does not show the other email again")
                let idle = await Self.waitUntil { vm.displayTurnIsIdleForTesting }
                try #require(idle)
                #expect(vm.message == nil)
                #expect(ChatThreadView.members(of: vm).isEmpty)
                await vm.retryLoad()
                let retried = await Self.waitUntil { vm.displayTurnIsIdleForTesting }
                try #require(retried)
                #expect(vm.messageNotFound, "Retry checks again and still shows it gone")
                #expect(vm.message == nil)
                #expect(ChatThreadView.members(of: vm).isEmpty)
            } else {
                #expect(!vm.messageNotFound, "control: the unchanged result opens")
                #expect(vm.message?.id == scene.tapped.id)
                #expect(vm.threadMessages.map(\.id) == [scene.tappedSibling.id], "control: its thread loads")
                if inChat {
                    let asked = await askedJobs(aiQueue, for: scene.tapped.id, seconds: 3)
                    #expect(asked == 1, "control: the chat's open asks for its email's action tag: \(asked)")
                } else {
                    #expect(fetches.ids.contains(scene.tapped.id), "control: the detail fetches its email's body: \(fetches.ids)")
                }
                // Control: the same data-change refresh does reach an open that was not refused.
                let newSubject = "Plans, summarized"
                let addressId = scene.atAddress.id
                try await pool.write { db in
                    try db.execute(sql: "UPDATE messageHeader SET subject = ? WHERE id = ?", arguments: [newSubject, addressId])
                }
                NotificationCenter.default.post(name: .messageDataDidChange, object: addressId)
                let refreshed = await Self.waitUntil { vm.message?.subject == newSubject }
                #expect(refreshed, "control: a data change at the address refreshes the shown email")
            }
            let registered = intentCycles()
            #expect(registered == (reseated ? [] : [scene.tapped.id]),
                    "a read is registered only for the email search found: \(registered)")
            gate.finish()
            await AccountManager.shared.awaitWriteQueueDrain()
            let (atAddress, sibling) = try await pool.read { db in
                (try MessageHeader.fetchOne(db, key: scene.atAddress.id),
                 try MessageHeader.fetchOne(db, key: scene.replacementSibling.id))
            }
            #expect(atAddress?.rfc822MessageId == scene.atAddress.rfc822MessageId, "control: the row at the address is the one the test put there")
            #expect(atAddress?.observedUidValidity == scene.atAddress.observedUidValidity)
            #expect(atAddress?.isRead == !reseated)
            #expect(sibling?.isRead == false, "the other email's thread keeps its read state")
        }
    }

    @Test("A row with no Message-ID of its own against a Message-ID witness still opens; only its mark-read is refused",
          arguments: [false, true])
    func unprovenMismatchStillOpens(inChat: Bool) async throws {
        let (pool, inbox, dir, previous) = try makeDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: dir); clearShared() }
        clearShared()
        let row = email("4242", rfc: nil, inbox: inbox, minutesAgo: 10)
        try await pool.write { db in try row.insert(db) }
        let vm = MessageDetailViewModel(
            messageId: row.id, dbPool: pool, fetchBodyOverride: { _ in },
            expectedRfc822MessageId: "<server-reported@example.com>", loadsBody: !inChat)
        defer { vm.cancelBodyPollForTesting() }
        let settled = await runOpen(vm)
        try #require(settled)
        #expect(!vm.messageNotFound, "a missing Message-ID proves nothing: the row opens")
        #expect(vm.message?.id == row.id)
        let registered = intentCycles()
        #expect(registered.isEmpty, "its mark-read is still refused (IOS-SEARCH-003): \(registered)")
    }

    @Test("A staged row at the address does not seed a witnessed open; an open with no witness is seeded from it")
    func stagedRowSeedsNoWitnessedOpen() throws {
        defer { clearShared() }
        clearShared()
        let headerId = "\(Self.account):INBOX:4242"
        NSEDataBridge.latestStagedRows.withLock {
            $0 = [StagedInboxRow(
                accountId: Self.account, folderPath: "INBOX", messageId: "4242",
                rfc822MessageId: "<staged-replacement@example.com>",
                threadId: nil, inReplyTo: nil, references: [],
                subject: "Another email", senderName: "Sender",
                senderAddress: "sender@example.com", to: "user@example.com",
                snippet: "", date: Date(),
                isRead: false, isFlagged: false, hasAttachments: false,
                isReplied: false, isForwarded: false, actionTag: nil, summaryBlurb: nil)]
        }
        let staged = NSEDataBridge.latestStagedRows.withLock { $0.first?.headerId }
        try #require(staged == headerId, "control: the staged row sits at the opened address")
        let witnessed = MessageDetailViewModel(messageId: headerId, expectedRfc822MessageId: "<tapped@example.com>")
        #expect(witnessed.message == nil, "a witnessed open shows nothing from the staged snapshot")
        let unwitnessed = MessageDetailViewModel(messageId: headerId)
        #expect(unwitnessed.message?.id == headerId, "control: an open with no witness is seeded from it")
    }
}
