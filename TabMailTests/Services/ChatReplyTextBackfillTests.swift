/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// ADR-IOS-114 decision 8 (amended 2026-12-04): the chat asks for the AI Suggestion of a thread's
/// newest email until it has its text message, as it does for summaries.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. An email whose AI Suggestion was stored without a text message (made before the text message
///     existed, so `v105_addAITextMessages` left it NULL) gets a chat reply job from the background
///     walk and from an opened chat, and once the job runs it has a suggestion with its text
///     message, which the chat's ghost shows (`ChatReplyField.shown`). An email whose suggestion
///     already has its text message gets no job.
///  2. Never asked for: a no-reply sender (its filtered sentinel or peer reply stands), the user's own
///     email, the filtered sentinel, and an email the opened chat does not name as its newest.
///  3. A chat reply the model answers without a text message costs one model call per process,
///     however often the chat asks; AI re-enable asks once more.
///  4. A chat reply job asks the model, never a Device Sync peer, whose reply has none: over an old
///     reply, and over a peer reply written by the same job's peer check.
///  5. The ordinary (Thunderbird-parity) reply job is unchanged: an old suggestion finishes it.
@Suite("Chat reply text backfill", .serialized, .processGlobalState)
struct ChatReplyTextBackfillTests {
    private static let account = "reply-backfill"
    private static let replyBody = "Tuesday at noon works for me."
    private static let replyText = "Tuesday at noon works!"

    private static func header(
        _ uid: String, folder: String = "INBOX", fromAddress: String = "sender@example.com",
        reply: ReplyResult? = nil
    ) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Lunch \(uid)", from: "Sender", fromAddress: fromAddress,
            to: "\(account)@example.com", date: Date(), snippet: "",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: folder),
            accountId: account, folderPath: folder, isInInbox: folder == "INBOX")
        header.rfc822MessageId = "<\(uid)@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        // Summary and action are made, so every model call counted is a reply's.
        header.summaryBlurb = "Lunch on Tuesday."
        header.summaryTextMessage = "Lunch Tuesday?"
        header.actionTag = .reply
        header.actionTagSetAt = Date()
        header.cachedReply = reply?.body
        header.replyTextMessage = reply?.textMessage
        return header
    }

    /// A suggestion stored before the text message existed.
    private static let oldReply = ReplyResult(body: "Sounds good, see you then.", textMessage: nil)
    private static let fullReply = ReplyResult(body: "Sounds good.", textMessage: "Sounds good!")

    /// A backend that answers every request with one reply, `textMessage` nil: none in the answer.
    private static func replyBackend(textMessage: String?) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { _ in
            var object: [String: Any] = ["subject": "Re: Lunch", "body": replyBody]
            if let textMessage { object["text_message"] = textMessage }
            let assistant = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            let final = String(decoding: try! JSONSerialization.data(withJSONObject: ["assistant": assistant]), as: UTF8.self)
            return .bytes(Data("event: final\ndata: \(final)\n\n".utf8), contentType: "text/event-stream")
        }
        return http
    }

    private static func chatReplyJob(_ header: MessageHeader) -> ActiveAIQueue.AIJob {
        .init(headerId: header.id, accountId: header.accountId, jobType: .reply, windowExempt: true, forChat: true)
    }

    private static func queuedChatReplies(_ queue: ActiveAIQueue) async -> Set<String> {
        Set(await queue.queuedJobsForTesting.filter { $0.jobType == .reply && $0.forChat }.map(\.headerId))
    }

    /// The installed database with the account, its Inbox and Archive, `rows` inserted and each
    /// one's body indexed; runs `body`, then removes the index entries and the database.
    private static func withRows(
        _ rows: [MessageHeader], _ body: (DatabasePool) async throws -> Void
    ) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            EmailFilter.invalidateUserEmailCache()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Archive", role: .archive, pool: pool)
        EmailFilter.invalidateUserEmailCache()
        try await pool.write { db in for row in rows { try row.insert(db) } }
        for row in rows { try await ChatSummaryExecutionTests.index(row, body: "Lunch on Tuesday?") }
        let keys = rows.map { ContentKey(rawValue: $0.id) }
        do {
            try await body(pool)
        } catch {
            try? await SearchIndex.shared.removeMessages(contentKeys: keys)
            throw error
        }
        try? await SearchIndex.shared.removeMessages(contentKeys: keys)
    }

    private static func row(_ header: MessageHeader, _ pool: DatabasePool) async throws -> MessageHeader? {
        try await pool.read { try MessageHeader.fetchOne($0, key: header.id) }
    }

    /// Runs every queued job as the drain does, and finishes it, until nothing is left.
    private static func drain(_ queue: ActiveAIQueue, _ service: AIService) async {
        for _ in 0..<5 {
            let jobs = await queue.takePendingIntoFlightForTesting()
            guard !jobs.isEmpty else { return }
            for job in jobs {
                await queue.executeWholeJobForTesting(job, aiService: service)
                await queue.finishInFlightWithNotificationsOffForTesting(job)
            }
        }
    }

    // MARK: - 1. An old suggestion is asked for again, with its text message

    @Test("The walk asks for the AI Suggestion of an email whose stored one has no text message, and the job stores one with it; an email whose suggestion has one gets no job")
    func walkAsksForAnOldSuggestionsTextMessage() async throws {
        let upgraded = Self.header("upgraded", reply: Self.oldReply)
        let complete = Self.header("complete", reply: Self.fullReply)
        try await Self.withRows([upgraded, complete]) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)

                // A sync start with the chat view on (launch, foreground return, push wake).
                await queue.repopulateFromDatabase(chatViewActive: true)
                let queued = await Self.queuedChatReplies(queue)
                #expect(queued == [upgraded.id], "a chat reply job for the old suggestion only: \(queued)")

                await Self.drain(queue, service)
                let written = try await Self.row(upgraded, pool)
                #expect(written?.cachedReply == Self.replyBody, "the job really ran and stored the reply")
                #expect(written?.replyTextMessage == Self.replyText, "with its text message")
                #expect(http.recordedCalls().count == 1, "one model call: \(http.recordedCalls().count)")
                #expect(await queue.jobVerifiedCompleteForTesting(Self.chatReplyJob(upgraded)), "and the chat job is finished")
                let shown = written.flatMap {
                    ChatReplyField.shown(newest: $0, usersTurn: false, onlyTo: nil)
                }
                #expect(shown?.textMessage == Self.replyText, "the chat's ghost now shows the suggestion")

                // The next sync start asks for nothing more.
                await queue.repopulateFromDatabase(chatViewActive: true)
                let again = await Self.queuedChatReplies(queue)
                #expect(again.isEmpty, "nothing left to ask: \(again)")
                let unchanged = try await Self.row(complete, pool)
                #expect(unchanged?.suggestion == Self.fullReply, "the complete suggestion is untouched")
            }
        }
    }

    @Test("An opened chat asks for its newest email's AI Suggestion when it has no text message, and only for the newest it names")
    func openedChatAsksForTheNewestEmailsTextMessage() async throws {
        let older = Self.header("open-older", folder: "Archive", reply: Self.oldReply)
        let newest = Self.header("open-newest", folder: "Archive", reply: Self.oldReply)
        let complete = Self.header("open-complete", folder: "Archive", reply: Self.fullReply)
        try await Self.withRows([older, newest, complete]) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)

                await queue.enqueueChatSummaries([newest, older], requestBodies: { _ in })
                let unnamed = await Self.queuedChatReplies(queue)
                #expect(unnamed.isEmpty, "no newest named, no reply asked: \(unnamed)")

                await queue.enqueueChatSummaries([newest, older], newestId: newest.id, requestBodies: { _ in })
                let named = await Self.queuedChatReplies(queue)
                #expect(named == [newest.id], "the newest email's reply only, in any folder: \(named)")

                await queue.enqueueChatSummaries([complete], newestId: complete.id, requestBodies: { _ in })
                let afterComplete = await Self.queuedChatReplies(queue)
                #expect(afterComplete == [newest.id], "a newest whose suggestion has its text message gets none: \(afterComplete)")

                await Self.drain(queue, service)
                #expect(try await Self.row(newest, pool)?.replyTextMessage == Self.replyText)
                #expect(try await Self.row(older, pool)?.suggestion == Self.oldReply, "an older email's reply is not the chat's to ask for")
            }
        }
    }

    // MARK: - 2. Never asked for

    @Test("No chat reply is asked for a no-reply sender, the user's own email or the filtered sentinel, by the walk or an open")
    func neverAskedForSendersWithNoSuggestion() async throws {
        let noReplyOld = Self.header("noreply-old", fromAddress: "noreply@example.com", reply: Self.oldReply)
        let noReplyNone = Self.header("noreply-none", fromAddress: "no-reply@example.com")
        let own = Self.header("own", fromAddress: "\(Self.account)@example.com", reply: Self.oldReply)
        let sentinel = Self.header("sentinel", reply: .filtered)
        let rows = [noReplyOld, noReplyNone, own, sentinel]
        try await Self.withRows(rows) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            try await ChatSummaryExecutionTests.withAIOn {
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                for row in rows {
                    #expect(!ActiveAIQueue.chatReplyWanted(row), "\(row.messageId): never wanted")
                }
                // Control: the same email from someone else is wanted.
                #expect(ActiveAIQueue.chatReplyWanted(Self.header("control", reply: Self.oldReply)))

                await queue.repopulateFromDatabase(chatViewActive: true)
                for row in rows {
                    await queue.enqueueChatSummaries([row], newestId: row.id, requestBodies: { _ in })
                }
                let queued = await Self.queuedChatReplies(queue)
                #expect(queued.isEmpty, "no chat reply job: \(queued)")
                #expect(http.recordedCalls().isEmpty)
                // The done rule agrees, so a chat job queued another way stops at its first check.
                for row in [noReplyOld, noReplyNone, sentinel] {
                    #expect(ActiveAIQueue.replyDone(row, forChat: true), "\(row.messageId): done for the chat")
                }
            }
        }
    }

    // MARK: - 3. A textless answer is asked once per process

    @Test("A chat reply the model answers without a text message costs one model call per process however often the chat asks; AI re-enable asks once more")
    func textlessChatReplyIsAskedOncePerProcess() async throws {
        let email = Self.header("textless-reply", reply: Self.oldReply)
        try await Self.withRows([email]) { pool in
            let http = Self.replyBackend(textMessage: nil)
            defer { http.close() }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                func askAndDrain() async {
                    await queue.repopulateFromDatabase(chatViewActive: true)
                    await queue.enqueueChatSummaries([email], newestId: email.id, requestBodies: { _ in })
                    await Self.drain(queue, service)
                }
                for _ in 0..<3 { await askAndDrain() }
                let written = try await Self.row(email, pool)
                #expect(written?.cachedReply == Self.replyBody && written?.replyTextMessage == nil,
                        "control: the call completed and stored a reply without a text message")
                #expect(http.recordedCalls().count == 1,
                        "one model call in this process, however often the chat asks: \(http.recordedCalls().count)")

                await queue.aiReenabled(chatViewActive: true)
                for _ in 0..<3 { await askAndDrain() }
                #expect(http.recordedCalls().count == 2, "one more call after AI re-enable: \(http.recordedCalls().count)")
            }
        }
    }

    // MARK: - 4. The model, never a peer

    @Test("A chat reply job asks the model, not the Device Sync peer, over an old reply and over the peer reply its own peer check wrote")
    func chatReplyAsksTheModelNotThePeer() async throws {
        let upgraded = Self.header("peer-upgraded", reply: Self.oldReply)
        let bare = Self.header("peer-bare", folder: "Archive")
        try await Self.withRows([upgraded, bare]) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            // Another device (Thunderbird) has a reply for both emails, without a text message.
            let peer: AIService.PeerProbe = { keys in
                Dictionary(uniqueKeysWithValues: keys.map { key in
                    (key, AICacheResult(summary: nil, action: nil, reply: "A peer reply."))
                })
            }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: peer)
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                for (index, email) in [upgraded, bare].enumerated() {
                    await queue.executeWholeJobForTesting(Self.chatReplyJob(email), aiService: service)
                    #expect(http.recordedCalls().count == index + 1, "\(email.messageId): the model was asked")
                    let written = try await Self.row(email, pool)
                    #expect(written?.cachedReply == Self.replyBody, "\(email.messageId): the model's reply, not the peer's")
                    #expect(written?.replyTextMessage == Self.replyText, "\(email.messageId): with its text message")
                    #expect(await queue.jobVerifiedCompleteForTesting(Self.chatReplyJob(email)))
                }
            }
        }
    }

    // MARK: - 5. The ordinary reply job is unchanged

    @Test("An ordinary reply job takes the old suggestion: no model call, nothing written")
    func ordinaryReplyJobTakesTheOldSuggestion() async throws {
        let upgraded = Self.header("ordinary-upgraded", reply: Self.oldReply)
        try await Self.withRows([upgraded]) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                let job = ActiveAIQueue.AIJob(headerId: upgraded.id, accountId: upgraded.accountId, jobType: .reply)
                #expect(await queue.jobVerifiedCompleteForTesting(job), "an old suggestion finishes an ordinary job")
                await queue.executeWholeJobForTesting(job, aiService: service)
                #expect(http.recordedCalls().isEmpty, "no model call")
                #expect(try await Self.row(upgraded, pool)?.suggestion == Self.oldReply, "nothing written")
            }
        }
    }
}
