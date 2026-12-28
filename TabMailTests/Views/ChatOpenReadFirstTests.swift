/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114: a chat opened from a list slides in only once it is read (ios#1757).
///
/// THE SYSTEM PROPERTIES pinned here:
/// - The thread's other emails are local rows: their read never waits for the opened email's body,
///   which may come from the server (`threadReadDoesNotWaitForTheBody`).
/// - The read before the slide (`ChatThreadOpened.read`) ends with the email, the thread's other
///   emails and their context, while the body is still on its way (`readBeforeTheSlideHasTheThread`),
///   and a thread read that ends without its emails still ends it, so a tap never stays without a
///   chat (`aThreadReadThatEndsEmptyStillOpens`).
/// - A read while a preview shows ends without reading the store, and the preview's end reads
///   the thread (`aReadDuringAPreviewStillOpens`).
/// - An open reads the thread once, at the tap, also when its body comes from the server: the body
///   fetch writes no other email (`aServerBodyOpenReadsTheThreadOnce`).
/// - A chat loads no body: it asks the server for none, starts no body poll and reads no stored
///   body, and still shows its thread and marks the email read (`aChatOpenLoadsNoBody`,
///   `aChatLeavesAStoredBodyUnread`); its two view models are made so (`aChatsViewModelsLoadNoBody`).
///   A chat open whose resolve is cancelled loads again by itself, whether its read was cancelled
///   (`aCancelledChatOpenLoadsAgain`) or it found no email first (`aChatOpenCancelledAfterAMissLoadsAgain`).
///   Its open still asks for the opened email's action tag, from the queue, which reads the search
///   text (`aChatOpenAsksForTheActionTag`, `theOpenedActionJobNeedsAnInboxEmailWithASummaryAndNoTag`).
/// - The last tap wins: an earlier tap's open, and the Reply tag's request with it, never happens;
///   the read is held while its open is the selection and let go once it is not
///   (`theLastTapWins`, `theListGoingAwayDropsTheOpen`).
/// - Every frame of the push already has the subject line, the bubbles and the field, never the
///   spinner, and the user's own email already on the user's side (`everyFrameOfThePushHasTheChat`).
/// - The inbox's row tap and its Reply tag go through that read, the tapped row keeps its selected
///   look meanwhile, the navigation lets the read go when the selection moves, and only an open
///   without a witness takes it (`theInboxOpensThroughTheRead`).
///
/// The phone showed the push with only the header and an empty chat, the rest dissolving in after
/// the slide.
@Suite("A chat read before it slides in", .serialized, .processGlobalState)
@MainActor
struct ChatOpenReadFirstTests {
    private static let account = "acc-read-first"
    private static var ownAddress: String { "\(account)@example.com" }

    /// Holds a step at its point until `open()`; only the first arrival holds.
    @MainActor
    final class Gate {
        private(set) var reached = false
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func hold() async {
            reached = true
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// What the opens' callbacks set, as the inbox's selection and Reply tag request.
    @MainActor
    final class Opens {
        var selected: String?
        var replyStart: String?
        var read: ChatThreadOpened?
        var scansRead = 0
        var fetches = 0
    }

    /// Bounded: a condition that never holds fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// A thread of two emails in the Inbox: an earlier one and the one the chat opens, Alex's reply
    /// to it. The earlier one is from Alex too, or from the user when `earlierFromUser`. The opened
    /// one's body is on the device only when `openedHasBody`.
    private static func insertThread(
        openedHasBody: Bool, earlierFromUser: Bool = false, pool: DatabasePool
    ) throws -> (opened: MessageHeader, earlier: MessageHeader) {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        func email(_ uid: String, minutesAgo: Double, snippet: String) -> MessageHeader {
            var header = MessageHeader(
                messageId: uid, subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
                to: ownAddress, date: Date().addingTimeInterval(-minutesAgo * 60), snippet: snippet,
                folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
                accountId: account, folderPath: "INBOX", isInInbox: true)
            header.headerComplete = true
            header.bodyComplete = true
            header.isRead = true
            // Summarized, so no bubble shows its own "Summarizing" spinner: the only spinner the
            // hosted test can see is the chat's own, while it reads.
            header.summaryBlurb = snippet
            header.summaryTextMessage = snippet
            return header
        }
        var earlier = email("read1", minutesAgo: 30, snippet: "Free today?")
        if earlierFromUser {
            earlier.from = "Sam Example"
            earlier.fromAddress = ownAddress
            earlier.to = "alex@example.com"
        }
        earlier.rfc822MessageId = "<read-first-1@example.com>"
        var opened = email("read2", minutesAgo: 10, snippet: "Noon?")
        opened.rfc822MessageId = "<read-first-2@example.com>"
        opened.inReplyTo = "<read-first-1@example.com>"
        opened.referencesJSON = MessageHeader.encodeReferences(["<read-first-1@example.com>"])
        opened.bodyComplete = openedHasBody
        let rows = (earlier, opened)
        try pool.write { db in
            try rows.0.insert(db)
            try rows.1.insert(db)
            try MessageBody(contentKey: ContentKey(rawValue: rows.0.id), htmlContent: "<p>Free today?</p>").insert(db)
            if openedHasBody {
                try MessageBody(contentKey: ContentKey(rawValue: rows.1.id), htmlContent: "<p>Noon?</p>").insert(db)
            }
        }
        return (opened, earlier)
    }

    @Test("The thread's other emails are read while the opened email's body still comes from the server")
    func threadReadDoesNotWaitForTheBody() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let gate = Gate()
        defer {
            gate.open()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in await gate.hold() })
        let load = Task { await viewModel.loadBody() }
        defer { load.cancel() }

        let fetching = await Self.waitUntil { gate.reached }
        try #require(fetching, "control: the open asks the server for the body, and that fetch is held")
        let read = await Self.waitUntil { viewModel.hasLoadedThread }
        #expect(read, "the thread's emails are read while the body is still on its way")
        let members = viewModel.threadMessages.map(\.id)
        #expect(members == [earlier.id], "the thread's other email is read: \(members)")
        #expect(viewModel.messageBody == nil, "control: the body is still held")
    }

    @Test("The read before the slide ends with the email, the thread's other emails and their context, before the body")
    func readBeforeTheSlideHasTheThread() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let gate = Gate()
        defer {
            gate.open()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in await gate.hold() })
        let opens = Opens()
        let reading = Task { opens.read = await ChatThreadOpened.read(viewModel: viewModel) }
        defer { reading.cancel() }

        let ended = await Self.waitUntil { opens.read != nil }
        #expect(ended, "the read ends without the body (the body fetch was reached: \(gate.reached))")
        guard let read = opens.read else { return }
        let members = Set(ChatThreadView.members(of: read.viewModel).map(\.id))
        #expect(members == [opened.id, earlier.id], "the read has the whole thread: \(members)")
        #expect(read.context.isLoaded, "the read has the thread's context")
        let ownAccountRead = read.context.accounts.contains { $0.id == opened.accountId }
        #expect(ownAccountRead, "the context tells the user's own emails apart")
        #expect(read.viewModel.messageBody == nil, "control: the body is still on its way")
    }

    @Test("A thread read that ends without its emails still ends the read before the slide")
    func aThreadReadThatEndsEmptyStillOpens() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            PreviewFreezeGate.shared.end()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, _) = try Self.insertThread(openedHasBody: true, pool: pool)
        let viewModel = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in })
        // A preview opens while the thread is read: its result is held back, never applied.
        viewModel._displayReadHook = { point in
            if point == .threadScan { PreviewFreezeGate.shared.begin() }
        }
        let opens = Opens()
        let reading = Task { opens.read = await ChatThreadOpened.read(viewModel: viewModel) }
        defer { reading.cancel() }

        let ended = await Self.waitUntil { opens.read != nil }
        #expect(ended, "the read ends, so the tap opens its chat")
        #expect(!viewModel.hasLoadedThread, "control: the thread's read was not applied")
        #expect(viewModel.threadReadEnded, "control: the thread's read ended")
    }

    @Test("A read before the slide while a preview shows ends without reading the store, and the thread is read when the preview ends")
    func aReadDuringAPreviewStillOpens() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            PreviewFreezeGate.shared.end()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, earlier) = try Self.insertThread(openedHasBody: true, pool: pool)
        // Observing notifications, as the app's screens do: the preview's end reaches the screen
        // only through its release listener.
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in }, observeNotifications: true)
        let opens = Opens()
        viewModel._displayReadHook = { point in
            if point == .threadScan { opens.scansRead += 1 }
        }
        PreviewFreezeGate.shared.begin()
        let reading = Task { opens.read = await ChatThreadOpened.read(viewModel: viewModel) }
        defer { reading.cancel() }

        let ended = await Self.waitUntil { opens.read != nil }
        #expect(ended, "the read ends while the preview shows, so the tap opens its chat")
        let scansRead = opens.scansRead
        #expect(scansRead == 0, "nothing reads the thread while the preview shows: \(scansRead) scans")
        #expect(!viewModel.hasLoadedThread, "control: no thread is applied during the preview")

        PreviewFreezeGate.shared.end()
        let replayed = await Self.waitUntil { viewModel.hasLoadedThread }
        #expect(replayed, "the preview's end reads the thread the open put off")
        #expect(viewModel.threadMessages.map(\.id) == [earlier.id], "the thread's other email is read after the preview")
    }

    @Test("An open whose body comes from the server reads the thread once, at the tap")
    func aServerBodyOpenReadsTheThreadOnce() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let openedKey = ContentKey(rawValue: opened.id)
        // The server's body lands as the body fetch writes it: the opened email's body only.
        let viewModel = MessageDetailViewModel(messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in
            try await pool.write { db in
                try MessageBody(contentKey: openedKey, htmlContent: "<p>Noon?</p>").insert(db)
            }
        })
        defer { viewModel.cancelBodyPollForTesting() }
        let opens = Opens()
        viewModel._displayReadHook = { point in
            if point == .threadScan { opens.scansRead += 1 }
        }
        // Counts the thread scans asked for and ended (the counters count only while it is set).
        viewModel._threadScanRequestHook = { _ in }

        await viewModel.loadBody()
        let settled = await Self.waitUntil {
            viewModel.threadScansEndedForTesting == viewModel.threadScansAskedForTesting
                && viewModel.displayTurnIsIdleForTesting
        }
        try #require(settled, "control: every thread scan asked for ended")
        #expect(viewModel.messageBody != nil, "control: the body came from the server")
        #expect(viewModel.threadMessages.map(\.id) == [earlier.id], "the thread's other email is read")
        let asked = viewModel.threadScansAskedForTesting
        let scansRead = opens.scansRead
        #expect(asked == 1, "one thread scan is asked for per open: \(asked)")
        #expect(scansRead == 1, "the thread is read once per open, not again after the body: \(scansRead) reads")
    }

    @Test("A chat open on an email with no stored body fetches nothing and starts no poll, and still marks it read and shows its thread")
    func aChatOpenLoadsNoBody() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let openedId = opened.id
        try await pool.write { db in
            try db.execute(sql: "UPDATE messageHeader SET isRead = 0 WHERE id = ?", arguments: [openedId])
        }
        let opens = Opens()
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool,
            fetchBodyOverride: { _ in await MainActor.run { opens.fetches += 1 } }, loadsBody: false)
        defer { viewModel.cancelBodyPollForTesting() }
        viewModel._threadScanRequestHook = { _ in }

        let read = await ChatThreadOpened.read(viewModel: viewModel)
        await viewModel.markReadOnOpenIfNeeded()
        let settled = await Self.waitUntil {
            viewModel.threadScansEndedForTesting == viewModel.threadScansAskedForTesting
                && viewModel.displayTurnIsIdleForTesting
        }
        try #require(settled, "control: every thread scan asked for ended")

        let members = Set(ChatThreadView.members(of: read.viewModel).map(\.id))
        #expect(members == [opened.id, earlier.id], "the chat shows the thread: \(members)")
        let fetches = opens.fetches
        #expect(fetches == 0, "a chat open asks the server for no body: \(fetches) fetches")
        let polling = viewModel.hasStartedBodyPollForTesting
        #expect(!polling, "a chat open starts no body poll")
        #expect(viewModel.messageBody == nil, "a chat open loads no body")
        #expect(viewModel.message?.isRead == true, "the chat open still marks the email read")
    }

    @Test("A chat never reads a stored body, at its open or when a preview's end refreshes it")
    func aChatLeavesAStoredBodyUnread() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            PreviewFreezeGate.shared.end()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        let (opened, earlier) = try Self.insertThread(openedHasBody: true, pool: pool)
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in },
            observeNotifications: true, loadsBody: false)
        defer { viewModel.cancelBodyPollForTesting() }
        // The open's thread read is put off by a preview, so its end runs the screen's refresh,
        // which takes a body that landed meanwhile on a screen that loads one.
        PreviewFreezeGate.shared.begin()
        _ = await ChatThreadOpened.read(viewModel: viewModel)
        #expect(viewModel.messageBody == nil, "the open reads no stored body")

        PreviewFreezeGate.shared.end()
        let refreshed = await Self.waitUntil { viewModel.hasLoadedThread }
        #expect(refreshed, "control: the preview's end refreshed the chat")
        #expect(viewModel.threadMessages.map(\.id) == [earlier.id], "control: the refresh read the thread")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(viewModel.messageBody == nil, "the refresh reads no stored body either")
    }

    @Test("A chat open whose resolve is cancelled loads again by itself: the email and its thread arrive, with no body poll")
    func aCancelledChatOpenLoadsAgain() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let opens = Opens()
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool,
            fetchBodyOverride: { _ in await MainActor.run { opens.fetches += 1 } }, loadsBody: false)
        defer { viewModel.cancelBodyPollForTesting() }
        viewModel._threadScanRequestHook = { _ in }
        // The mark-read's own resolve holds the display turn, so the open's resolve waits behind it.
        let gate = Gate()
        viewModel._displayReadHook = { point in
            if point == .markReadResolve { await gate.hold() }
        }
        let markRead = Task { await viewModel.markReadOnOpenIfNeeded() }
        let held = await Self.waitUntil { gate.reached }
        try #require(held, "control: the mark-read's resolve holds the turn")
        let load = Task { await viewModel.loadBody() }
        let waiting = await Self.waitUntil { viewModel.displayTurnWaitersForTesting == 1 }
        try #require(waiting, "control: the open's resolve waits for the turn")

        // The open's view task is cancelled while it waits, as when the app goes to the background:
        // no new appearance comes to load the chat again.
        load.cancel()
        gate.open()
        await load.value
        await markRead.value

        let loaded = await Self.waitUntil { viewModel.threadReadEnded }
        #expect(loaded, "the cancelled open loads again by itself and reads the thread")
        let settled = await Self.waitUntil {
            viewModel.threadScansEndedForTesting == viewModel.threadScansAskedForTesting
                && viewModel.displayTurnIsIdleForTesting
        }
        try #require(settled, "control: every thread scan asked for ended")
        let members = Set(ChatThreadView.members(of: viewModel).map(\.id))
        #expect(members == [opened.id, earlier.id], "the chat shows the thread: \(members)")
        let fetches = opens.fetches
        #expect(fetches == 0, "the reload asks the server for no body: \(fetches) fetches")
        let polling = viewModel.hasStartedBodyPollForTesting
        #expect(!polling, "a chat's cancelled open starts no body poll")
        #expect(viewModel.messageBody == nil, "the reload loads no body")
    }

    @Test("A chat open cancelled after its email was not found locally loads again by itself once the email is there, with no body poll")
    func aChatOpenCancelledAfterAMissLoadsAgain() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, earlier) = try Self.insertThread(openedHasBody: false, pool: pool)
        let openedId = opened.id
        // The opened email is not on the device yet when the open starts.
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM messageHeader WHERE id = ?", arguments: [openedId])
        }
        let opens = Opens()
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool,
            fetchBodyOverride: { _ in await MainActor.run { opens.fetches += 1 } }, loadsBody: false)
        defer { viewModel.cancelBodyPollForTesting() }
        viewModel._threadScanRequestHook = { _ in }
        // Held after both of the open's local reads missed: the cancel lands after reads that did
        // not throw, so the load leaves by its "not found while cancelled" exit.
        let gate = Gate()
        var heldWithoutEmail = false
        viewModel._displayReadHook = { [weak viewModel] point in
            guard point == .openResolve, !gate.reached else { return }
            heldWithoutEmail = viewModel?.message == nil
            await gate.hold()
        }
        let load = Task { await viewModel.loadBody() }
        let held = await Self.waitUntil { gate.reached }
        try #require(held, "control: the open's resolve reached its hold")
        #expect(heldWithoutEmail, "control: the open's reads found no email")

        // The open's view task is cancelled, and the email lands meanwhile.
        load.cancel()
        try await pool.write { db in try opened.insert(db) }
        gate.open()
        await load.value

        let loaded = await Self.waitUntil { viewModel.threadReadEnded }
        #expect(loaded, "the cancelled open loads again by itself and reads the thread")
        let settled = await Self.waitUntil {
            viewModel.threadScansEndedForTesting == viewModel.threadScansAskedForTesting
                && viewModel.displayTurnIsIdleForTesting
        }
        try #require(settled, "control: every thread scan asked for ended")
        let members = Set(ChatThreadView.members(of: viewModel).map(\.id))
        #expect(members == [opened.id, earlier.id], "the chat shows the thread: \(members)")
        let fetches = opens.fetches
        #expect(fetches == 0, "the reload asks the server for no body: \(fetches) fetches")
        let polling = viewModel.hasStartedBodyPollForTesting
        #expect(!polling, "a chat's cancelled open starts no body poll")
        #expect(viewModel.messageBody == nil, "the reload loads no body")
    }

    @Test("A chat open asks the queue for the opened email's action tag, at its front, window-exempt and Inbox-scoped")
    func aChatOpenAsksForTheActionTag() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        // The opened email has its body downloaded and a summary, and no action tag yet.
        let (opened, earlier) = try Self.insertThread(openedHasBody: true, pool: pool)
        let queue = ActiveAIQueue()
        await queue.setDispatchSuppressedForTesting(true)
        // Background work already waits in the queue: the open's job goes in front of it.
        await queue.enqueueBatch([(headerId: earlier.id, accountId: Self.account)])
        let background = await queue.queuedJobsForTesting.count
        try #require(background > 0, "control: background jobs wait in the queue")
        let viewModel = MessageDetailViewModel(
            messageId: opened.id, dbPool: pool, fetchBodyOverride: { _ in }, loadsBody: false)
        defer { viewModel.cancelBodyPollForTesting() }
        viewModel._aiQueueOverride = queue

        _ = await ChatThreadOpened.read(viewModel: viewModel)
        var asked: [ActiveAIQueue.AIJob] = []
        var queued: [ActiveAIQueue.AIJob] = []
        for _ in 0..<150 where asked.isEmpty {
            queued = await queue.queuedJobsForTesting
            asked = queued.filter { $0.headerId == opened.id }
            if asked.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(asked.count == 1, "the open asks for one job: \(asked.map(\.jobType))")
        guard asked.count == 1, let first = queued.first else { return }
        let job = asked[0]
        #expect(first.headerId == opened.id, "the open's job goes to the front, ahead of the background work")
        #expect(job.headerId == opened.id, "for the opened email")
        #expect(job.jobType == .action, "its action tag")
        #expect(job.windowExempt, "window-exempt, as every open")
        #expect(!job.forChat, "Inbox-scoped, not a chat job")
        #expect(viewModel.messageBody == nil, "control: the open read no body")
    }

    @Test("The open's action job is asked only for an Inbox email with its body, a summary and no action tag")
    func theOpenedActionJobNeedsAnInboxEmailWithASummaryAndNoTag() {
        var email = MessageHeader(
            messageId: "tag1", subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
            to: Self.ownAddress, date: Date(), snippet: "Noon?",
            folderId: MessageIdentity.folderId(accountId: Self.account, folderPath: "INBOX"),
            accountId: Self.account, folderPath: "INBOX", isInInbox: true)
        email.bodyComplete = true
        email.summaryBlurb = "Noon?"
        let job = ActiveAIQueue.openedActionJob(email)
        let askedId = job?.headerId
        let askedType = job?.jobType
        #expect(askedId == email.id, "asked for the opened email")
        #expect(askedType == .action, "its action tag")
        #expect(job?.windowExempt == true, "window-exempt")
        #expect(job?.forChat == false, "not a chat job")

        var tagged = email
        tagged.setActionTag(.delete)
        #expect(ActiveAIQueue.openedActionJob(tagged) == nil, "an email with its tag is not asked again")
        var unsummarized = email
        unsummarized.summaryBlurb = nil
        #expect(ActiveAIQueue.openedActionJob(unsummarized) == nil, "without a summary the summary job's chain asks for it")
        var noBody = email
        noBody.bodyComplete = false
        #expect(ActiveAIQueue.openedActionJob(noBody) == nil, "without its body it waits for the body queue")
        var archived = email
        archived.isInInbox = false
        #expect(ActiveAIQueue.openedActionJob(archived) == nil, "outside the Inbox no action tag is asked")
    }

    @Test("The last tap wins: an earlier tap's open, and its Reply request, never happen")
    func theLastTapWins() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, earlier) = try Self.insertThread(openedHasBody: true, pool: pool)
        let preparation = ChatOpenPreparation()
        let opens = Opens()

        // The Reply tag on one row, then a plain tap on another during its read.
        preparation.open(opened.id) {
            opens.replyStart = opened.id
            opens.selected = opened.id
        }
        #expect(preparation.pendingId == opened.id, "the tapped row shows as selected while it reads")
        preparation.open(earlier.id) { opens.selected = earlier.id }
        #expect(preparation.pendingId == earlier.id, "the later tap's row shows as selected")

        let landed = await Self.waitUntil { opens.selected != nil }
        try #require(landed, "control: the later open happens")
        try await Task.sleep(for: .milliseconds(300))
        #expect(opens.selected == earlier.id, "the later tap opens: \(String(describing: opens.selected))")
        #expect(opens.replyStart == nil, "the earlier Reply tag leaves no request behind")
        #expect(preparation.pendingId == nil, "no row shows as selected for a read once it ended")
        #expect(preparation.read(for: earlier.id) != nil, "the later open's chat gets its read")
        #expect(preparation.read(for: opened.id) == nil, "the earlier open's read is gone")

        // The read stays while its open is the selection, so a chat built again for the same open
        // (the collapsed split view, ADR-IOS-054) takes the same read; the open ending lets it go.
        let first = preparation.read(for: earlier.id)?.viewModel
        preparation.selectionChanged(to: earlier.id)
        let kept = preparation.read(for: earlier.id)?.viewModel
        #expect(kept != nil && kept === first, "the read stays while its open is the selection")
        preparation.selectionChanged(to: nil)
        #expect(preparation.read(for: earlier.id) == nil, "going back lets the read go")
    }

    @Test("The list going away during the read drops the open")
    func theListGoingAwayDropsTheOpen() async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let (opened, _) = try Self.insertThread(openedHasBody: true, pool: pool)
        let preparation = ChatOpenPreparation()
        let opens = Opens()
        preparation.open(opened.id) { opens.selected = opened.id }
        preparation.cancel()
        try await Task.sleep(for: .milliseconds(600))
        #expect(opens.selected == nil, "a dropped open never happens")
        #expect(preparation.pendingId == nil, "no row shows as selected")
        #expect(preparation.read(for: opened.id) == nil, "nothing is held for it")
    }

    /// The stack an inbox row pushes onto: a list screen, then the open.
    @MainActor @Observable
    final class Path {
        var ids: [String] = []
    }

    struct Host: View {
        @Bindable var path: Path

        var body: some View {
            NavigationStack(path: $path.ids) {
                Text("List")
                    .navigationTitle("List")
                    .navigationDestination(for: String.self) { MessageOpenView(messageId: $0) }
            }
        }
    }

    /// The navigation controller SwiftUI's stack runs on, found from the window's views.
    private static func navigationController(in view: UIView) -> UINavigationController? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let nav = next as? UINavigationController { return nav }
            if next is UIWindow { break }
            responder = next
        }
        for subview in view.subviews {
            if let nav = navigationController(in: subview) { return nav }
        }
        return nil
    }

    /// SwiftUI backs an indeterminate `ProgressView` with a `UIActivityIndicatorView`.
    private static func showsSpinner(_ view: UIView) -> Bool {
        if view is UIActivityIndicatorView, !view.isHidden { return true }
        return view.subviews.contains(where: showsSpinner)
    }

    @Test("Every frame of the push already has the subject line, the bubbles and the field, never the spinner")
    func everyFrameOfThePushHasTheChat() async throws {
        try await HostedAccessibility.withAutomation { try await everyFrameOfThePushHasTheChatBody() }
    }

    private func everyFrameOfThePushHasTheChatBody() async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            ChatOpenPreparation.shared.cancel()
            ChatOpenPreparation.shared.selectionChanged(to: nil)
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        // The earlier email is the user's: only the thread's context tells it apart, so the side
        // its bubble is on shows whether the chat's first frame has the read's context.
        let (opened, _) = try Self.insertThread(openedHasBody: true, earlierFromUser: true, pool: pool)
        let accounts = try await pool.read { db in try Account.fetchAll(db) }

        let store = NavigationStore()
        store.accounts = accounts
        let path = Path()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: Host(path: path).environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var found: UINavigationController?
        for _ in 0..<40 where found == nil {
            try await Task.sleep(for: .milliseconds(50))
            found = Self.navigationController(in: window)
        }
        let nav = try #require(found, "control: the stack's navigation controller is up")
        try await Task.sleep(for: .milliseconds(300))
        #expect(nav.viewControllers.count == 1, "control: the list screen is up")

        struct Frame {
            let bubbles: Int
            let own: Bool
            let subject: Bool
            let field: Bool
            let spinner: Bool
        }
        func frame() -> Frame {
            let elements = HostedAccessibility.elements(under: window)
            let ids = elements.compactMap { HostedAccessibility.identifier(of: $0) }
            let bubbles = elements.filter { HostedAccessibility.identifier(of: $0) == ChatBubbleView.bubbleId }
            return Frame(
                bubbles: ids.filter { $0 == ChatBubbleView.bubbleId }.count,
                own: bubbles.contains { $0.accessibilityLabel?.hasPrefix("You ") == true },
                subject: elements.contains { $0.accessibilityLabel?.contains("Lunch") == true },
                field: ids.contains(ChatThreadView.replyPillId),
                spinner: Self.showsSpinner(window))
        }

        // The row's tap, as the inbox makes it: read first, then the push.
        ChatOpenPreparation.shared.open(opened.id) { path.ids = [opened.id] }
        var started = false
        for _ in 0..<400 {
            if nav.transitionCoordinator != nil { started = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started, "control: the push runs as an animated transition")

        // A sample counts from the push's first frame: once the bar holds the opened screen's item,
        // as `ChatHeaderPushTests` counts (ios#1812). The coordinator is up a moment before UIKit
        // pushes the opened screen; a loaded run sampled there and found no chat at all, the screen
        // still showing the list, before any frame of the push was drawn (ios#1763, ios#1771).
        func barHoldsTheOpen() -> Bool { nav.navigationBar.topItem === nav.topViewController?.navigationItem }
        var frames: [Frame] = []
        var beforeTheBar = 0
        while nav.transitionCoordinator != nil, frames.count + beforeTheBar < 400 {
            if barHoldsTheOpen() {
                frames.append(frame())
            } else {
                beforeTheBar += 1
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(frames.count >= 3, "control: the push was sampled while it ran, with the opened screen's item in the bar (\(frames.count) samples, \(beforeTheBar) before the bar held it)")
        let spinner = frames.filter(\.spinner).count
        #expect(spinner == 0, "no frame of the push shows the spinner: \(spinner) of \(frames.count)")
        let withoutBubbles = frames.filter { $0.bubbles < 2 }.count
        #expect(withoutBubbles == 0, "every frame has both emails' bubbles: short on \(withoutBubbles) of \(frames.count)")
        let withoutOwn = frames.filter { !$0.own }.count
        #expect(withoutOwn == 0, "every frame has the user's own email on the user's side: missing on \(withoutOwn) of \(frames.count)")
        let withoutSubject = frames.filter { !$0.subject }.count
        #expect(withoutSubject == 0, "every frame has the subject line: missing on \(withoutSubject) of \(frames.count)")
        let withoutField = frames.filter { !$0.field }.count
        #expect(withoutField == 0, "every frame has the field: missing on \(withoutField) of \(frames.count)")
        let shown = ChatOpenPreparation.shared.read(for: opened.id)
        #expect(shown != nil, "control: the open's read is held while it is the selection")
    }

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The inbox's side of the read, which the tests above drive directly: a host of the whole
    /// navigation does not run the collapsed split view's pushes, so the wiring is pinned in source.
    @Test("The inbox opens through the read: row tap, Reply tag, selected look, release, witness")
    func theInboxOpensThroughTheRead() throws {
        let inbox = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        #expect(inbox.contains("} else if let newId = newValue, newId != selectedMessageId, ChatViewConfig.opensInChat {"),
                "a row's tap in the chat view takes the read path")
        #expect(inbox.contains("ChatOpenPreparation.shared.open(newId) { showEmail(newId) } } else if let newId = newValue { showEmail(newId) } else { ChatOpenPreparation.shared.cancel() selectedMessageId = nil }"),
                "the row's tap selects only once the read ends, and a cleared selection drops a pending open")
        #expect(inbox.contains("selectedMessageId == id || ChatOpenPreparation.shared.pendingId == id"),
                "a row whose chat is being read shows as selected")
        let selectedLooks = inbox.components(separatedBy: "isSelected: showsSelected(snapshot.id)").count - 1
        #expect(selectedLooks == 2, "the row and its background both take the selected look: \(selectedLooks)")
        #expect(inbox.contains("ChatOpenPreparation.shared.cancel() let detailPushed: Bool = selectedMessageId != nil || pushedMessageId != nil"),
                "the list going away drops a pending open")
        #expect(inbox.contains("ChatOpenPreparation.shared.cancel() showEmail(id) replyStartId = id break }"),
                "the Reply tag on the open email drops a pending open of another row")
        let cancels = inbox.components(separatedBy: "ChatOpenPreparation.shared.cancel()").count - 1
        #expect(cancels == 3, "the three drops and no other: \(cancels)")
        let navigation = try Self.source("TabMail/Views/MailNavigationView.swift")
        #expect(navigation.contains("ChatOpenPreparation.shared.selectionChanged(to: newId) }"),
                "the navigation lets the held read go when the selection moves")
        let open = try Self.source("TabMail/Views/Chat/MessageOpenView.swift")
        #expect(open.contains("let carriesWitness = expectedRfc822MessageId != nil || expectedObservedUidValidity != nil"),
                "an open with a witness is told apart")
        #expect(open.contains("prepared: carriesWitness ? nil : ChatOpenPreparation.shared.read(for: messageId))"),
                "only an open without a witness takes the held read; one with a witness checks its own")
    }

    /// Both places a chat makes its view model make it load no body (ios#1764); the tests above
    /// drive a view model made that way directly.
    @Test("A chat's view models are made to load no body")
    func aChatsViewModelsLoadNoBody() throws {
        let opened = try Self.source("TabMail/Views/Chat/ChatThreadOpened.swift")
        #expect(opened.contains("await read(viewModel: MessageDetailViewModel(messageId: messageId, loadsBody: false))"),
                "the read before the slide makes a chat's view model")
        let view = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(view.contains("prepared?.viewModel ?? MessageDetailViewModel( messageId: messageId, expectedRfc822MessageId: expectedRfc822MessageId, expectedObservedUidValidity: expectedObservedUidValidity, loadsBody: false))"),
                "a chat opened without that read makes a chat's view model too")
        let made = view.components(separatedBy: "MessageDetailViewModel(").count - 1
        #expect(made == 1, "the chat makes its view model in one place: \(made)")
    }
}
