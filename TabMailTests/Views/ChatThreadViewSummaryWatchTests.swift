/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114 decision 9, ios#1782: a chat that lands asks for its emails' summaries, however its
/// opening changes fall into frames.
///
/// THE SYSTEM PROPERTY pinned here: a chat on screen whose open has landed asks for the summary of
/// every email in it that has its body and no summary.
///
/// The open is arranged so that the thread's emails and the landing change in ONE update: the
/// chat's context is read before it shows, and its thread is not, so the thread read's result (its
/// emails and `hasLoadedThread`, set together) lands the chat in the same update that changes its
/// emails. SwiftUI drops a `.task(id:)` value that changes more than once in a frame; a watch keyed
/// by those values was left on the value before the landing and never asked. Whether the landing
/// counts as a second change depends on the order SwiftUI runs that frame's handlers in, so the
/// chat is opened several times and every open must ask.
///
/// Also pinned: the watch follows the chat's emails after the landing, survives the iPhone's
/// spurious disappear, stops while another screen covers the chat and resumes after, follows the
/// view model the chat takes in place (`reopened`), and ends with the chat: a chat torn down while
/// its navigation still shows it asks for nothing more.
///
/// The thread is in Archive, so the background walk (the newest Inbox rows' threads) never reaches
/// it and cannot ask for it in the chat's place.
/// How many times the one-frame test opens the chat (`openAndWatch`). On the pre-fix code about 6
/// opens in 45 dropped the landing (13%), so all 35 pass with a chance of 0.87^35, under 1%.
private let oneFrameOpens = 35

extension ChatThreadViewLifecycleTests {
    private static let watchAccount = "acc-chat-watch"

    /// Two emails in Archive, oldest first, both with their bodies. The older has its summary; the
    /// newer has none, and its AI Suggestion is already made, so the chat asks only for its summary.
    private static func insertWatchThread(pool: DatabasePool) throws -> [MessageHeader] {
        _ = try FolderEpochTestFixture.makeAccount(id: watchAccount, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: watchAccount, path: "Archive", role: .archive, pool: pool)
        let now = Date()
        var headers: [MessageHeader] = []
        for index in 0..<2 {
            var header = MessageHeader(
                messageId: "watch\(index)", subject: "Plans \(index)", from: "Sender \(index)",
                fromAddress: "sender\(index)@example.com", to: "me@example.com",
                date: now.addingTimeInterval(TimeInterval(index - 2) * 600), snippet: "Note \(index)",
                folderId: MessageIdentity.folderId(accountId: watchAccount, folderPath: "Archive"),
                accountId: watchAccount, folderPath: "Archive", isInInbox: false)
            header.rfc822MessageId = "<watch-\(index)@example.com>"
            header.inReplyTo = index == 0 ? nil : "<watch-\(index - 1)@example.com>"
            header.headerComplete = true
            header.isRead = true
            header.bodyComplete = true
            if index == 0 {
                header.summaryBlurb = "A note."
                header.summaryTextMessage = "Older plans note."
            } else {
                header.cachedReply = "Sounds good."
                header.replyTextMessage = "Sounds good!"
            }
            let row = header
            try pool.write { db in
                try row.insert(db)
                try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Note \(index)</p>").insert(db)
            }
            headers.append(header)
        }
        return headers
    }

    @Test("A chat whose emails and landing change in one frame asks for its summaries")
    func aChatWhoseEmailsAndLandingChangeInOneFrameAsksForItsSummaries() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation { try await emailsAndLandingInOneFrame() }
    }

    private func emailsAndLandingInOneFrame() async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        saved.setChatView(on: true)
        let headers = try Self.insertWatchThread(pool: pool)
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        do {
            try await openAndWatch(headers: headers, queue: queue)
        } catch {
            await Self.cleanUpWatch(queue: queue)
            throw error
        }
        await Self.cleanUpWatch(queue: queue)
    }

    private static func cleanUpWatch(queue: ActiveAIQueue) async {
        await queue.clearForTesting()
        await ActiveEmbeddingQueue.shared.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
    }

    /// Opens the chat `oneFrameOpens` times, each a fresh view on a fresh view model, and requires
    /// every open to ask. Whether SwiftUI drops the second change of a frame depends on the order it
    /// runs that frame's change handlers in, which a host cannot fix: a watch keyed by the changes
    /// asked on some opens and not on others (red-first: one run green, one red). Each open is
    /// another draw, so a watch that can miss the landing misses it on at least one of them, short
    /// of a chance under 1% (`oneFrameOpens`).
    private func openAndWatch(headers: [MessageHeader], queue: ActiveAIQueue) async throws {
        for open in 1...oneFrameOpens {
            // The chat before is gone; nothing it asked for stays in the queue.
            try await Task.sleep(for: .milliseconds(300))
            await queue.clearForTesting()
            try await openOnceAndWatch(headers: headers, queue: queue, open: open)
        }
    }

    private func openOnceAndWatch(headers: [MessageHeader], queue: ActiveAIQueue, open: Int) async throws {
        let opened = headers[0]
        let newest = headers[1]
        // The context is read before the chat shows (its first frame is landable); the thread is
        // not: the view model has read nothing, and the chat's own load reads it after it shows.
        let viewModel = MessageDetailViewModel(messageId: opened.id, loadsBody: false)
        let context = await ChatThreadContext.load(members: [opened], pool: AppDatabase.dbPool)
        #expect(context.isLoaded, "control: the context is read before the chat shows")
        let threadReadBefore = viewModel.hasLoadedThread || !viewModel.threadMessages.isEmpty
        #expect(!threadReadBefore, "control: the thread is not read before the chat shows")
        let prepared = ChatThreadOpened(viewModel: viewModel, context: context, header: ChatThreadHeader(people: []))

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { ChatThreadView(messageId: opened.id, prepared: prepared) }
                .environment(NavigationStore()))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let view = try #require(window.rootViewController?.view)
        func labels() -> [String] { HostedAccessibility.labels(in: view) }

        // The chat opens and lands on both emails. The opened email's bubble shows before the
        // chat's own load has read the thread, so the wait is for the read too.
        func threadHasLanded() -> Bool {
            viewModel.hasLoadedThread && viewModel.threadMessages.contains { $0.id == newest.id }
        }
        try await Self.pollWatch { labels().contains { $0.hasSuffix("said: Older plans note.") } && threadHasLanded() }
        #expect(labels().contains { $0.hasSuffix("said: Older plans note.") }, "control: the chat shows: \(labels().prefix(12))")
        let threadRead = threadHasLanded()
        #expect(threadRead, "control: the chat's own load read the thread")

        // The newer email has its body and no summary: the landed chat asks for it.
        try await Self.pollWatch { await Self.chatSummaryQueued(newest, queue: queue) }
        let asked = await Self.chatSummaryQueued(newest, queue: queue)
        #expect(asked, "open \(open) of \(oneFrameOpens): the landed chat asks for the summary of its email with a body and no summary")
    }

    // MARK: - The watch's lifetime

    /// One email of a watch thread in Archive. `hasBody`: its body is downloaded; `summarized`: it
    /// has its summary. Every email's AI Suggestion is made, so the chat asks only for summaries.
    private static func insertWatchRow(
        _ index: Int, hasBody: Bool, summarized: Bool, pool: DatabasePool
    ) throws -> MessageHeader {
        var header = MessageHeader(
            messageId: "watch\(index)", subject: "Plans \(index)", from: "Sender \(index)",
            fromAddress: "sender\(index)@example.com", to: "me@example.com",
            date: Date().addingTimeInterval(TimeInterval(index - 4) * 600), snippet: "Note \(index)",
            folderId: MessageIdentity.folderId(accountId: watchAccount, folderPath: "Archive"),
            accountId: watchAccount, folderPath: "Archive", isInInbox: false)
        header.rfc822MessageId = "<watch-\(index)@example.com>"
        header.inReplyTo = index == 0 ? nil : "<watch-\(index - 1)@example.com>"
        header.headerComplete = true
        header.isRead = true
        header.bodyComplete = hasBody
        header.cachedReply = "Sounds good."
        header.replyTextMessage = "Sounds good!"
        if summarized {
            header.summaryBlurb = "A note."
            header.summaryTextMessage = "Plans note \(index)."
        }
        let row = header
        try pool.write { db in
            try row.insert(db)
            if hasBody {
                try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: "<p>Note \(index)</p>").insert(db)
            }
        }
        return header
    }

    /// The database, queue and chat view setting for one case, the account and its Archive made;
    /// `body` gets the pool and the queue. Every row is removed from the search index afterwards.
    private func withWatchDatabase(_ body: (DatabasePool, ActiveAIQueue) async throws -> Void) async throws {
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        saved.setChatView(on: true)
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        func cleanUp() async {
            await Self.cleanUpWatch(queue: queue)
            let ids = (try? await pool.read { try MessageHeader.fetchAll($0).map(\.id) }) ?? []
            try? await SearchIndex.shared.removeMessages(contentKeys: ids.map { ContentKey(rawValue: $0) })
        }
        do {
            _ = try FolderEpochTestFixture.makeAccount(id: Self.watchAccount, provider: .gmail, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: Self.watchAccount, path: "Archive", role: .archive, pool: pool)
            try await body(pool, queue)
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    /// A window over the whole screen, showing `root`.
    private static func showWindow(_ root: some View) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        return window
    }

    private static func closeWindow(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// The body of `header` lands by the backfill writer, which asks for no AI.
    private static func landBody(of header: MessageHeader) async {
        let item = BodyFetchProcessor.ProcessedItem(
            contentKey: ContentKey(rawValue: header.id), headerId: header.id, accountId: header.accountId,
            isInInbox: false, body: "Shall we plan the trip?", snippet: "Shall we plan the trip?")
        await BodyFetchProcessor.flushBatch([item], enableAI: false)
    }

    enum WatchEnding: String, CaseIterable, CustomTestStringConvertible {
        /// The control: the chat stays on screen.
        case stillShown
        /// The chat is torn down while its list's selection still opens it.
        case torndown

        var testDescription: String { rawValue }
    }

    @Test("The watch follows an email that joins the landed chat, survives the phone's spurious disappear, and ends with the chat",
          arguments: WatchEnding.allCases)
    func theWatchFollowsAJoiningEmailAndEndsWithTheChat(ending: WatchEnding) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withWatchDatabase { pool, queue in
                let first = try Self.insertWatchRow(0, hasBody: true, summarized: true, pool: pool)
                let waiting = try Self.insertWatchRow(1, hasBody: false, summarized: false, pool: pool)
                try await ChatSummaryExecutionTests.index(waiting, body: nil)
                let selectionOpen = SelectionOpenModel()
                let window = try Self.showWindow(
                    SelectionOpenSplitHost(model: selectionOpen, rows: [first.id]).environment(NavigationStore()))
                defer { Self.closeWindow(window) }
                @MainActor func labels() -> [String] { window.rootViewController.map { HostedAccessibility.labels(in: $0.view) } ?? [] }
                try await Task.sleep(for: .milliseconds(300))
                selectionOpen.selected = first.id
                try await Self.pollWatch { labels().contains { $0.hasSuffix("said: Plans note 0.") } }
                #expect(labels().contains { $0.hasSuffix("said: Plans note 0.") }, "control: the chat lands: \(labels().prefix(12))")

                // The phone's spurious disappear, while the open stays selected (ADR-IOS-054).
                SelectionOpenSplitHost.sendSpuriousDisappear()
                try await Task.sleep(for: .milliseconds(300))
                #expect(selectionOpen.selected == first.id, "control: the open is still the selected one")

                // An email joins the landed chat: the watch follows the chat's emails anew.
                _ = try Self.insertWatchRow(2, hasBody: true, summarized: true, pool: pool)
                NotificationCenter.default.post(name: .nseMergeDidCommit, object: nil)
                try await Self.pollWatch { labels().contains { $0.hasSuffix("said: Plans note 2.") } }
                #expect(labels().contains { $0.hasSuffix("said: Plans note 2.") }, "control: the joining email shows: \(labels().prefix(12))")
                try await Task.sleep(for: .milliseconds(500))
                let askedBefore = await Self.chatSummaryQueued(waiting, queue: queue)
                #expect(!askedBefore, "control: no summary can be asked for without the body")

                if ending == .torndown {
                    // The selection still opens the chat, so only the chat's going can end its watch.
                    Self.closeWindow(window)
                    try await Task.sleep(for: .seconds(1))
                }
                await Self.landBody(of: waiting)
                let landed = try await pool.read { try MessageHeader.fetchOne($0, key: waiting.id)?.bodyComplete }
                #expect(landed == true, "control: the body landed")
                switch ending {
                case .stillShown:
                    try await Self.pollWatch { await Self.chatSummaryQueued(waiting, queue: queue) }
                    let asked = await Self.chatSummaryQueued(waiting, queue: queue)
                    #expect(asked, "a body that lands in the shown chat has its summary asked for")
                case .torndown:
                    try await Task.sleep(for: .seconds(2))
                    let asked = await Self.chatSummaryQueued(waiting, queue: queue)
                    #expect(!asked, "a chat that is gone asks for nothing")
                }
            }
        }
    }

    enum WatchCover: String, CaseIterable, CustomTestStringConvertible {
        /// The account page is pushed over the chat.
        case accountPage
        /// The slot's push names another email: the slot stops showing the chat with no change to
        /// the view tree, so only the chat's on-screen change, not an appearance callback, says so.
        case slotNamesAnotherEmail

        var testDescription: String { rawValue }
    }

    @Test("A covered chat asks for nothing while covered, and asks once uncovered", arguments: WatchCover.allCases)
    func aCoveredChatAsksOnceUncovered(cover: WatchCover) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withWatchDatabase { pool, queue in
                let first = try Self.insertWatchRow(0, hasBody: true, summarized: true, pool: pool)
                let waiting = try Self.insertWatchRow(1, hasBody: false, summarized: false, pool: pool)
                try await ChatSummaryExecutionTests.index(waiting, body: nil)
                let early = try Self.insertWatchRow(2, hasBody: false, summarized: false, pool: pool)
                try await ChatSummaryExecutionTests.index(early, body: nil)
                let selectionOpen = SelectionOpenModel()
                let window = try Self.showWindow(
                    SelectionOpenSplitHost(model: selectionOpen, rows: [first.id]).environment(NavigationStore()))
                defer { Self.closeWindow(window) }
                @MainActor func labels() -> [String] { window.rootViewController.map { HostedAccessibility.labels(in: $0.view) } ?? [] }
                try await Task.sleep(for: .milliseconds(300))
                selectionOpen.selected = first.id
                try await Self.pollWatch { labels().contains { $0.hasSuffix("said: Plans note 0.") } }
                #expect(labels().contains { $0.hasSuffix("said: Plans note 0.") }, "control: the chat lands: \(labels().prefix(12))")
                try await Task.sleep(for: .seconds(1))

                // Shown by its slot from its first appearance, with no disappear and no cover, the
                // chat asks for a body that lands: its appearance started the watch.
                await Self.landBody(of: early)
                try await Self.pollWatch { await Self.chatSummaryQueued(early, queue: queue) }
                let askedAtFirst = await Self.chatSummaryQueued(early, queue: queue)
                #expect(askedAtFirst, "the chat its slot shows from the start asks for a landed body's summary")

                // The chat is covered (the slot no longer shows it); the body lands.
                switch cover {
                case .accountPage:
                    selectionOpen.showsAccount = true
                    try await Self.pollWatch { labels().contains(SelectionOpenSplitHost.accountPage) }
                    #expect(labels().contains(SelectionOpenSplitHost.accountPage), "control: the account page covers the chat")
                case .slotNamesAnotherEmail:
                    selectionOpen.pushedMessageId = "watch-elsewhere"
                }
                try await Task.sleep(for: .seconds(1))
                await Self.landBody(of: waiting)
                try await Task.sleep(for: .seconds(2))
                let askedCovered = await Self.chatSummaryQueued(waiting, queue: queue)
                #expect(!askedCovered, "a covered chat asks for nothing")

                switch cover {
                case .accountPage: selectionOpen.showsAccount = false
                case .slotNamesAnotherEmail: selectionOpen.pushedMessageId = nil
                }
                try await Self.pollWatch { await Self.chatSummaryQueued(waiting, queue: queue) }
                let askedShown = await Self.chatSummaryQueued(waiting, queue: queue)
                #expect(askedShown, "uncovered, the chat asks for the summary of the body that landed")
            }
        }
    }

    /// The host of a chat that takes another read of its thread in place (`reopened`).
    @MainActor @Observable
    final class ReopenModel {
        let opened: ChatThreadOpened
        var reopened: ChatThreadOpened?

        init(opened: ChatThreadOpened) {
            self.opened = opened
        }
    }

    private struct ReopenHost: View {
        let model: ReopenModel

        var body: some View {
            NavigationStack { ChatThreadView(opened: model.opened, reopened: model.reopened) }
                .environment(NavigationStore())
        }
    }

    @Test("A chat that takes another read of its thread in place watches the emails of the read it took")
    func aReopenedChatWatchesTheReadItTook() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withWatchDatabase { pool, queue in
                let first = try Self.insertWatchRow(0, hasBody: true, summarized: true, pool: pool)
                _ = try Self.insertWatchRow(1, hasBody: true, summarized: true, pool: pool)
                let model = ReopenModel(opened: await ChatThreadOpened.read(messageId: first.id))
                let window = try Self.showWindow(ReopenHost(model: model))
                defer { Self.closeWindow(window) }
                @MainActor func labels() -> [String] { window.rootViewController.map { HostedAccessibility.labels(in: $0.view) } ?? [] }
                try await Self.pollWatch { labels().contains { $0.hasSuffix("said: Plans note 1.") } }
                #expect(labels().contains { $0.hasSuffix("said: Plans note 1.") }, "control: the chat lands: \(labels().prefix(12))")

                // A newer email with its body and no summary, which only the next read has.
                let newer = try Self.insertWatchRow(2, hasBody: true, summarized: false, pool: pool)
                try await Task.sleep(for: .seconds(1))
                let askedBefore = await Self.chatSummaryQueued(newer, queue: queue)
                #expect(!askedBefore, "control: the first read does not have the newer email")

                let reread = await ChatThreadOpened.read(messageId: first.id)
                let rereadHasNewer = ChatThreadView.members(of: reread.viewModel).contains { $0.id == newer.id }
                #expect(rereadHasNewer, "control: the next read has the newer email")
                model.reopened = reread
                try await Self.pollWatch { await Self.chatSummaryQueued(newer, queue: queue) }
                let asked = await Self.chatSummaryQueued(newer, queue: queue)
                #expect(asked, "the chat asks for the summary of the newer email the read it took has")
            }
        }
    }

    /// #2049: the body fetch of a sent copy posts nothing, and the row already has its summary, so
    /// nothing else tells the open chat that its file can be opened now.
    /// A read that fails then changes nothing on screen (#1241).
    @Test("In an open chat, a just-sent file's chip opens the file once the sent copy's body is fetched; if the chat cannot be read then, it stays as it was",
          arguments: [false, true])
    func aSentFileCanBeOpenedOnceItsBodyLands(readFails: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted chat")
        try await HostedAccessibility.withAutomation {
            try await withWatchDatabase { pool, _ in
                let first = try Self.insertWatchRow(0, hasBody: true, summarized: true, pool: pool)
                let sent = try Self.insertWatchRow(1, hasBody: false, summarized: true, pool: pool)
                try await ChatSummaryExecutionTests.index(sent, body: nil)
                func photo(section: String) -> ChatExtras {
                    ChatExtras.make(attachments: [AttachmentInfo(
                        filename: "Photo.png", contentType: "image/png", section: section, size: 10, encoding: nil)], icsText: nil)
                }
                let ownFile = photo(section: "\(ChatExtras.ownFileSectionPrefix)0")
                let serverFile = photo(section: "2")
                try await pool.write { try ChatExtras.write($0, headerId: sent.id, extras: ownFile) }

                let model = ReopenModel(opened: await ChatThreadOpened.read(messageId: first.id))
                let window = try Self.showWindow(ReopenHost(model: model))
                defer { Self.closeWindow(window) }
                @MainActor func chips() -> [Bool] {
                    guard let view = window.rootViewController?.view else { return [] }
                    return HostedAccessibility.elements(under: view)
                        .filter { $0.accessibilityLabel == "Attachment Photo.png" }
                        .map { $0.accessibilityTraits.contains(.button) }
                }
                try await Self.pollWatch { !chips().isEmpty }
                try await Task.sleep(for: .seconds(1))
                let before = chips()
                #expect(before == [false], "control: the sent file shows, with nothing to tap: \(before)")

                try await pool.write { try ChatExtras.write($0, headerId: sent.id, extras: serverFile) }
                if readFails {
                    // The chat's context reads the labels; without their table its next read fails.
                    try await pool.write { try $0.rename(table: "messageUserLabel", to: "messageUserLabelGone") }
                }
                await Self.landBody(of: sent)
                let landed = try await pool.read { try MessageHeader.fetchOne($0, key: sent.id)?.bodyComplete }
                #expect(landed == true, "control: the body landed")
                if readFails {
                    try await Task.sleep(for: .seconds(1))
                    let kept = chips()
                    #expect(kept == [false], "the chip stays as it was: \(kept)")
                    return
                }
                try await Self.pollWatch { chips() == [true] }
                let after = chips()
                #expect(after == [true], "the chip opens its file: \(after)")
            }
        }
    }

    private static func chatSummaryQueued(_ header: MessageHeader, queue: ActiveAIQueue) async -> Bool {
        await queue.queuedJobsForTesting.contains { $0.headerId == header.id && $0.forChat }
    }

    /// Polls `condition` for up to five seconds; the caller asserts on it afterwards.
    private static func pollWatch(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<50 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - The gate itself

    // The hosted chat cannot see these two: a second watch asks for what the first asks for (the
    // queue keeps one job per email), and after the window closes nothing the watch asks reaches
    // the queue, so the asks stay right while a watch is doubled or outlives its chat. Both leave
    // a database observation running for nothing, so the gate is checked directly.

    /// Counts the watches `ScreenGate` starts and how many still run.
    @MainActor
    private final class WatchRuns {
        var started = 0
        var running = 0

        /// A watch that runs until it is cancelled.
        func follow() async {
            started += 1
            running += 1
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            running -= 1
        }
    }

    @Test("The summary gate runs one watch however often the chat is shown, and leaving ends it")
    func theSummaryGateRunsOneWatch() async throws {
        let runs = WatchRuns()
        let gate = ChatThreadView.ScreenGate()
        // Three pieces of work, as the chat's (summaries, outbox replies, context): each runs once.
        let work: [@MainActor () async -> Void] = [runs.follow, runs.follow, runs.follow]
        gate.show(true, work: work)
        gate.show(true, work: work)
        try await Self.pollWatch { runs.started >= 3 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(runs.started == 3, "a chat shown again keeps its one run of each")
        #expect(runs.running == 3, "all of it runs while the chat is shown")
        gate.show(false, work: work)
        try await Self.pollWatch { runs.running == 0 }
        #expect(runs.running == 0, "a chat that leaves the screen has no watch running")
    }

    /// MECHANISM PIN, not the property: the property is pinned by the hosted tests above (the
    /// 35-open one-frame test and the watch's lifetime) and by the gate tests. This guards the
    /// reintroduction of the cause: SwiftUI drops a `.task(id:)` or `onChange` value that changes
    /// more than once in a frame, so the summary watch must never be keyed by the emails or the
    /// landing that way. It follows them by observation (`followSummaries`), started once.
    @Test("The summary watch is not keyed by a task id or a change of the emails or the landing")
    func theSummaryWatchIsNotKeyedByATaskIdOrChange() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: root.appendingPathComponent("TabMail/Views/Chat/ChatThreadView.swift"), encoding: .utf8)
        let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let keyed = try NSRegularExpression(
            pattern: #"(?:task\(id:|onChange\(of:)[^{]*?(?:didInitialScroll|SummaryWatch|screenGate\.landed)"#)
        let keyedCount = keyed.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        #expect(keyedCount == 0, "no .task(id:) or onChange key holds the summary watch's emails or landing")
        let observed = text.contains("follow({ SummaryWatch(")
        #expect(observed, "the watch follows the emails and the landing by observation")
        let starts = text.components(separatedBy: "await Self.followSummaries(").count - 1
        #expect(starts == 1, "one place starts the watch (the gate's task)")
    }

    @Test("A summary gate that goes ends its watch")
    func aGoneSummaryGateEndsItsWatch() async throws {
        let runs = WatchRuns()
        var gate: ChatThreadView.ScreenGate? = ChatThreadView.ScreenGate()
        gate?.show(true, work: [runs.follow, runs.follow, runs.follow])
        try await Self.pollWatch { runs.running == 3 }
        #expect(runs.running == 3, "control: all of it runs while the chat is shown")
        gate = nil
        try await Self.pollWatch { runs.running == 0 }
        #expect(runs.running == 0, "the chat's going ends its watch")
    }
}
