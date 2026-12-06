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
/// The open is arranged so that the thread's emails and the landing change in ONE frame, every
/// run: the chat's context is read before it shows, and its thread is not, so the thread read's
/// result (its emails and `hasLoadedThread`, set together) lands the chat in the same update that
/// changes its emails. SwiftUI drops a `.task(id:)` value that changes more than once in a frame;
/// a watch keyed by those values was left on the value before the landing and never asked.
///
/// The thread is in Archive, so the background walk (the newest Inbox rows' threads) never reaches
/// it and cannot ask for it in the chat's place.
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

    private func openAndWatch(headers: [MessageHeader], queue: ActiveAIQueue) async throws {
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

        // The chat opens and lands on both emails.
        try await Self.pollWatch { labels().contains { $0.hasSuffix("said: Older plans note.") } }
        #expect(labels().contains { $0.hasSuffix("said: Older plans note.") }, "control: the chat shows: \(labels().prefix(12))")
        let threadRead = viewModel.hasLoadedThread && viewModel.threadMessages.contains { $0.id == newest.id }
        #expect(threadRead, "control: the chat's own load read the thread")

        // The newer email has its body and no summary: the landed chat asks for it.
        try await Self.pollWatch { await Self.chatSummaryQueued(newest, queue: queue) }
        let asked = await Self.chatSummaryQueued(newest, queue: queue)
        #expect(asked, "the landed chat asks for the summary of its email with a body and no summary")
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
}
