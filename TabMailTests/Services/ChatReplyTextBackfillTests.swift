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
///     email (from an account address, or in a Sent folder from an alias), the filtered sentinel, an
///     email confirmed to have no content (no body text to reply to: asking would retry forever), a
///     draft, and an email the opened chat does not name as its newest.
///  3. A chat reply the model answers without a text message costs one model call per process,
///     however often the chat asks; AI re-enable asks once more.
///  4. A chat reply job asks the model, never a Device Sync peer, whose reply has none: over an old
///     reply, and over a peer reply written by the same job's peer check.
///  5. The ordinary (Thunderbird-parity) reply job is unchanged: an old suggestion finishes it.
///  6. A chat reply offer is never lost to its ordinary twin: one in flight hands the offer back
///     as a chat REPLY job once it ends without a text message, and a pending one is upgraded and
///     then asks the model, not the peer.
///  7. A newest email without its body gets no chat reply job (it would find no body text and
///     retry): the walk leaves it for a later walk, and an open asks for its body once.
@Suite("Chat reply text backfill", .serialized, .processGlobalState)
struct ChatReplyTextBackfillTests {
    private static let account = "reply-backfill"
    private static let replyBody = "Tuesday at noon works for me."
    private static let replyText = "Tuesday at noon works!"

    private static func header(
        _ uid: String, folder: String = "INBOX", fromAddress: String = "sender@example.com",
        reply: ReplyResult? = nil, inReplyTo: String? = nil, date: Date = Date()
    ) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Lunch \(uid)", from: "Sender", fromAddress: fromAddress,
            to: "\(account)@example.com", date: date, snippet: "",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: folder),
            accountId: account, folderPath: folder, isInInbox: folder == "INBOX")
        header.rfc822MessageId = "<\(uid)@example.com>"
        header.inReplyTo = inReplyTo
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

    /// The installed database with the account, its Inbox, Archive, Sent and Drafts, `rows` inserted and each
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
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Sent", role: .sent, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "Drafts", role: .drafts, pool: pool)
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
                    ChatReplyField.shown(newest: $0, usersTurn: false, onlyTo: nil, sendingAccountId: nil)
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
                let newestRow = try await Self.row(newest, pool)
                let olderRow = try await Self.row(older, pool)
                #expect(newestRow?.replyTextMessage == Self.replyText)
                #expect(olderRow?.suggestion == Self.oldReply, "an older email's reply is not the chat's to ask for")
            }
        }
    }

    // MARK: - 2. Never asked for

    @Test("No chat reply is asked for a no-reply sender, the user's own email, the filtered sentinel or an email with no content, by the walk or an open")
    func neverAskedForSendersWithNoSuggestion() async throws {
        let noReplyOld = Self.header("noreply-old", fromAddress: "noreply@example.com", reply: Self.oldReply)
        let noReplyNone = Self.header("noreply-none", fromAddress: "no-reply@example.com")
        let own = Self.header("own", fromAddress: "\(Self.account)@example.com", reply: Self.oldReply)
        let sentinel = Self.header("sentinel", reply: .filtered)
        // Confirmed to have no content (a subject-only email): the body fetch wrote the local
        // no-content summary and no suggestion; there is no body text to reply to.
        var noContent = Self.header("no-content")
        noContent.summaryBlurb = MessageHeader.noContentSummary
        noContent.summaryTextMessage = nil
        let rows = [noReplyOld, noReplyNone, own, sentinel, noContent]
        try await Self.withRows(rows) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            await ChatSummaryExecutionTests.withAIOn {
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
                for row in [noReplyOld, noReplyNone, sentinel, noContent] {
                    #expect(ActiveAIQueue.replyDone(row, forChat: true), "\(row.messageId): done for the chat")
                }
                // A chat reply job queued anyway (before the body fetch found no content) finishes
                // at its first check instead of retrying with no body text, forever.
                #expect(await queue.jobVerifiedCompleteForTesting(Self.chatReplyJob(noContent)),
                        "a no-content email's chat reply job is finished")
            }
        }
    }

    @Test("The user's own email sent from an alias (in a Sent folder) gets no chat reply, from the walk or an open")
    func aliasSentNewestIsNeverAsked() async throws {
        let now = Date()
        let inbox = Self.header("alias-inbox", reply: Self.fullReply, date: now.addingTimeInterval(-600))
        // The user replied from an alias, not an account address: only its Sent folder says it is theirs.
        var aliasSent = Self.header("alias-sent", folder: "Sent", fromAddress: "alias@example.com",
                                    inReplyTo: inbox.rfc822MessageId, date: now)
        // No summary yet, so the walk's summary job shows it reached this thread.
        aliasSent.summaryBlurb = nil
        aliasSent.summaryTextMessage = nil
        try await Self.withRows([inbox, aliasSent]) { _ in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            await ChatSummaryExecutionTests.withAIOn {
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                #expect(ActiveAIQueue.chatReplyWanted(aliasSent),
                        "control: by its address alone the alias's email is not the user's")

                await queue.repopulateFromDatabase(chatViewActive: true)
                let walked = await Self.queuedChatReplies(queue)
                #expect(walked.isEmpty, "the walk asks no reply for a Sent-folder newest: \(walked)")
                let summaries = await queue.queuedJobsForTesting.filter { $0.headerId == aliasSent.id && $0.jobType == .summary }
                #expect(summaries.count == 1, "control: the walk reached the thread and asked the Sent email's summary")

                // The open names the newest only when the chat does not count it as the user's own.
                let chat = ChatThread(
                    members: [inbox, aliasSent], replyAddresses: { [$0.fromAddress] },
                    ownAddresses: ["\(Self.account)@example.com"], draftFolderIds: [],
                    sentFolderIds: [aliasSent.folderId], unreadAtOpen: [], preferredId: nil)
                #expect(chat.newest?.id == aliasSent.id, "control: the alias's email is the chat's newest")
                #expect(chat.newestForReply == nil, "the user's turn: no newest to ask a reply for")
                let other = ChatThread(
                    members: [inbox], replyAddresses: { [$0.fromAddress] },
                    ownAddresses: ["\(Self.account)@example.com"], draftFolderIds: [],
                    sentFolderIds: [aliasSent.folderId], unreadAtOpen: [], preferredId: nil)
                #expect(other.newestForReply?.id == inbox.id, "control: someone else's newest is named")
                #expect(http.recordedCalls().isEmpty)
            }
        }
    }

    @Test("A draft never gets a chat reply: not from the walk, not from an open, and a chat reply job forced onto one stops before the model")
    func draftNeverGetsAChatReply() async throws {
        let now = Date()
        let inbox = Self.header("draft-inbox", reply: Self.oldReply, date: now.addingTimeInterval(-600))
        let draft = Self.header("draft-newest", folder: "Drafts", reply: Self.oldReply,
                                inReplyTo: inbox.rfc822MessageId, date: now)
        try await Self.withRows([inbox, draft]) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)

                await queue.repopulateFromDatabase(chatViewActive: true)
                let walked = await Self.queuedChatReplies(queue)
                #expect(walked == [inbox.id], "the thread's newest real email, never the draft: \(walked)")

                await queue.clearForTesting()
                await queue.enqueueChatSummaries([draft], newestId: draft.id, requestBodies: { _ in })
                let opened = await Self.queuedChatReplies(queue)
                #expect(opened.isEmpty, "an open naming the draft asks nothing: \(opened)")

                await queue.executeWholeJobForTesting(Self.chatReplyJob(draft), aiService: service)
                #expect(http.recordedCalls().isEmpty, "the user's unsent words never reach the model")
                let draftRow = try await Self.row(draft, pool)
                #expect(draftRow?.suggestion == Self.oldReply, "nothing written")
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
                let upgradedRow = try await Self.row(upgraded, pool)
                #expect(upgradedRow?.suggestion == Self.oldReply, "nothing written")
            }
        }
    }

    // MARK: - 6. The ordinary twin

    @Test("A chat reply offer made while its ordinary reply job is in flight comes back as a chat reply job when that job ends without a text message")
    func chatReplyOfferOutlivesInFlightTwin() async throws {
        let email = Self.header("twin-in-flight")
        try await Self.withRows([email]) { pool in
            try await ChatSummaryExecutionTests.withAIOn {
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                await queue.enqueue(headerId: email.id, accountId: email.accountId)
                let inFlight = await queue.takePendingIntoFlightForTesting()
                let twin = try #require(inFlight.first { $0.headerId == email.id && $0.jobType == .reply })
                #expect(!twin.forChat, "control: the in-flight job is the ordinary reply")

                await queue.enqueueChatSummaries([email], newestId: email.id, requestBodies: { _ in })
                #expect(await Self.queuedChatReplies(queue).isEmpty, "control: the offer waits on its twin")
                // The twin adopts a Device Sync peer's reply, which has no text message.
                try await pool.write { db in
                    try db.execute(sql: "UPDATE messageHeader SET cachedReply = 'A peer reply.', replyTextMessage = NULL WHERE id = ?",
                                   arguments: [email.id])
                }
                await queue.finishInFlightWithNotificationsOffForTesting(twin)
                let queued = await Self.queuedChatReplies(queue)
                #expect(queued == [email.id], "the chat's reply offer is asked for once the twin is gone: \(queued)")
            }
        }
    }

    @Test("A pending ordinary reply job upgraded by the chat asks the model, not the peer, and stores the text message")
    func upgradedPendingReplyAsksTheModel() async throws {
        let email = Self.header("twin-pending")
        try await Self.withRows([email]) { pool in
            let http = Self.replyBackend(textMessage: Self.replyText)
            defer { http.close() }
            let peer: AIService.PeerProbe = { keys in
                Dictionary(uniqueKeysWithValues: keys.map { key in
                    (key, AICacheResult(summary: nil, action: nil, reply: "A peer reply."))
                })
            }
            try await ChatSummaryExecutionTests.withAIOn {
                let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: peer)
                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                await queue.enqueue(headerId: email.id, accountId: email.accountId)
                await queue.enqueueChatSummaries([email], newestId: email.id, requestBodies: { _ in })
                let replies = await queue.queuedJobsForTesting.filter { $0.headerId == email.id && $0.jobType == .reply }
                #expect(replies.count == 1, "the chat offer upgrades the pending reply, never duplicates it")
                #expect(replies.allSatisfy { $0.forChat && $0.windowExempt })

                await Self.drain(queue, service)
                let written = try await Self.row(email, pool)
                #expect(written?.cachedReply == Self.replyBody, "the model's reply, not the peer's")
                #expect(written?.replyTextMessage == Self.replyText, "with its text message")
                #expect(http.recordedCalls().count == 1, "one model call: \(http.recordedCalls().count)")
            }
        }
    }

    // MARK: - 7. Only with its body

    @Test("A newest email without its body gets no chat reply job: the walk leaves it for a later walk and an open asks for its body once")
    func bodylessNewestAsksForTheBodyNotTheModel() async throws {
        let now = Date()
        let inbox = Self.header("bodyless-inbox", reply: Self.fullReply, date: now.addingTimeInterval(-600))
        // Its summary is made, so only the reply branch can ask for the body.
        var newest = Self.header("bodyless-newest", folder: "Archive", reply: Self.oldReply,
                                 inReplyTo: inbox.rfc822MessageId, date: now)
        newest.bodyComplete = false
        // Neither summary nor reply made: both branches want the body, and it is asked once.
        var bare = Self.header("bodyless-bare", folder: "Archive", reply: Self.oldReply)
        bare.bodyComplete = false
        bare.summaryBlurb = nil
        bare.summaryTextMessage = nil
        try await Self.withRows([inbox, newest, bare]) { pool in
            try await ChatSummaryExecutionTests.withAIOn {
                #expect(ActiveAIQueue.chatReplyWanted(newest), "control: its old reply is not done for the chat")
                let walk = try ActiveAIQueue.chatWalkCandidates(pool: pool)
                #expect(walk.replies.isEmpty, "no reply job without the body: \(walk.replies.map(\.headerId))")

                let queue = ActiveAIQueue()
                await queue.setDispatchSuppressedForTesting(true)
                let requested = RequestedBodies()
                for email in [newest, bare] {
                    await queue.enqueueChatSummaries([email], newestId: email.id, requestBodies: { headers in
                        await requested.add(headers.map(\.id))
                    })
                }
                let queued = await Self.queuedChatReplies(queue)
                #expect(queued.isEmpty, "no chat reply job without the body: \(queued)")
                let asked = await requested.ids
                #expect(asked == [newest.id, bare.id], "each body asked for once, at the front: \(asked)")
            }
        }
    }

    /// The bodies `enqueueChatSummaries` asked for, in order.
    private actor RequestedBodies {
        var ids: [String] = []
        func add(_ more: [String]) { ids += more }
    }

    /// The invariant is one way to pick the email a summaries ask asks a reply for: the shown chat binds it
    /// once, from `newestForReply`, and every ask in the app that names a newest passes that binding, never
    /// another expression (`thread.newest` would ask a reply for the user's own email). A `newestId:` label
    /// outside a summaries ask is not one: the Reply tag's `ChatReplyStart.Input` names the chat's newest
    /// email, the user's own included, only to end its request when that email changes.
    @Test("Source fence: the shown chat names its newest email for a reply only through newestForReply")
    func openNamesTheNewestThroughNewestForReply() throws {
        let source = try String(contentsOf: Self.chatViewSource, encoding: .utf8)
        let others = try Self.otherAppSources()
        let found = Self.replyEmailViolations(chatView: source, otherSources: others)
        #expect(found.isEmpty, "\(found)")
    }

    @Test("Source fence self-test: the reply email fence refuses the reply's email picked any other way")
    func replyEmailFenceRefusesOtherPicks() throws {
        let source = try String(contentsOf: Self.chatViewSource, encoding: .utf8)
        let others = try Self.otherAppSources()
        let breaks = [
            ("let newestId = thread.newestForReply?.id", "let newestId = thread.newest?.id"),
            ("enqueueChatSummaries(scope, newestId: newestId)", "enqueueChatSummaries(scope, newestId: thread.newest?.id)"),
            ("enqueueChatSummaries([header])", "enqueueChatSummaries([header], newestId: thread.newest?.id)"),
        ]
        for (from, to) in breaks {
            let present = source.contains(from)
            #expect(present, "the source still holds \(from)")
            guard present else { continue }
            let broken = source.replacingOccurrences(of: from, with: to)
            let found = Self.replyEmailViolations(chatView: broken, otherSources: others)
            #expect(!found.isEmpty, "the fence refuses \(to)")
        }
    }

    /// Why the shown chat's source (`chatView`) and the app's other sources break the reply email
    /// invariant, empty when it holds.
    private static func replyEmailViolations(chatView source: String, otherSources: [String]) -> [String] {
        var why: [String] = []
        if !source.contains("let newestId = thread.newestForReply?.id") {
            why.append("the reply's email is not bound from newestForReply")
        }
        if source.components(separatedBy: "let newestId =").count - 1 != 1 {
            why.append("not exactly one binding of the reply's email")
        }
        let asks = ([source] + otherSources).flatMap { summariesAsks(in: $0) }
        let naming = asks.filter { $0.contains("newestId:") }
        if naming != ["scope, newestId: newestId"] {
            why.append("summaries asks naming a newest: \(naming)")
        }
        if !asks.contains(where: { !$0.contains("newestId:") }) {
            why.append("the census found no ask that names no newest")
        }
        return why
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Services
            .deletingLastPathComponent() // TabMailTests
            .deletingLastPathComponent() // repo root
    }

    private static var chatViewSource: URL {
        repoRoot.appendingPathComponent("TabMail/Views/Chat/ChatThreadView.swift")
    }

    /// The text of every Swift file of the app target but the shown chat's.
    private static func otherAppSources() throws -> [String] {
        let app = repoRoot.appendingPathComponent("TabMail")
        guard let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) else { return [] }
        let chatView = chatViewSource.standardizedFileURL.path
        return try files.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && $0.standardizedFileURL.path != chatView }
            .map { try String(contentsOf: $0, encoding: .utf8) }
    }

    /// The argument text of each `enqueueChatSummaries(...)` call in one file's text, its declaration left out.
    private static func summariesAsks(in source: String) -> [String] {
        let name = "enqueueChatSummaries("
        var asks: [String] = []
        var rest = source[...]
        while let found = rest.range(of: name) {
            let before = rest[..<found.lowerBound].suffix(5)
            var depth = 1
            var end = found.upperBound
            while end < rest.endIndex, depth > 0 {
                if rest[end] == "(" { depth += 1 } else if rest[end] == ")" { depth -= 1 }
                end = rest.index(after: end)
            }
            if before != "func " {
                asks.append(String(rest[found.upperBound..<rest.index(before: end)]))
            }
            rest = rest[end...]
        }
        return asks
    }
}
