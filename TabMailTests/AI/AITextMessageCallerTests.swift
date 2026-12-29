/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
import Synchronization
@testable import TabMail

/// The providers whose numbering can be reset under an email (main's `epochProviders`).
private let recomputeEpochProviders: [AccountProvider] = [.imap, .icloud]

/// ADR-IOS-114: every producer of an AI summary or reply stores its text message with it, on the
/// header and in the AI cache, from the reply the backend actually sends (protocol 2.0.0 JSON).
///
/// THE SYSTEM PROPERTIES pinned here, each through the real producer and a fake backend:
///  1. The AI queue's summary and reply jobs and the opened-email direct path write the summary,
///     the reply and both text messages to the header and the cache.
///  2. A backend-valid reply survives decoding: curly and fullwidth quotes inside the JSON strings,
///     and a reply body that is the word "None".
///  3. A filtered reply (a no-reply sender) stores no reply and no text message, and asks nothing.
///     A failed reply (empty, or not the reply JSON) is not filtered: the email is asked again.
///  4. A recomputed reply in compose stores its text message; the extension sends the same
///     protocol version as the app and reads the summary JSON the same way.
///  5. A result another device (Thunderbird) already has is stored as it is, with no text
///     message, and asks the model nothing.
///
/// `.processGlobalState`: the AI opt-out flag and `AppDatabase.shared` are process-wide.
@Suite("AI text messages through their producers", .serialized, .processGlobalState)
struct AITextMessageCallerTests {

    static let blurb = "The team wants the \u{201C}final\u{201D} budget by Friday."
    static let summaryText = "Can you send the \u{201C}final\u{201D} budget? \u{FF02}Thanks\u{FF02}"
    static let replyBody = "None"
    static let replyText = "None from me, thanks"
    static let replyCommand = "ask for more time"
    /// The text message the backend writes when asked for the user's voice (`is_sent_by_user`).
    static let ownSummaryText = "Can you send me the \u{201C}final\u{201D} budget?"
    static let peerBlurb = "Peer summary of the plans."
    static let peerReply = "Peer reply to the plans."

    /// Answers `/completions/chat` by prompt: the summary JSON, an action, the reply JSON.
    final class Backend: Sendable {
        let http = FakeHTTP.Scenario()
        var service: AIService { AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil }) }
        /// The service when another device (Thunderbird) already has this email's AI.
        var peerService: AIService { AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: Self.peer) }

        /// Answers the Device Sync probe as Thunderbird would: a summary, an action and a reply,
        /// and no text message for either.
        static let peer: AIService.PeerProbe = { keys in
            Dictionary(uniqueKeysWithValues: keys.map { key in
                (key, AICacheResult(
                    summary: AICacheSummary(blurb: AITextMessageCallerTests.peerBlurb, todos: nil, detailed: nil,
                                            reminderDate: nil, reminderTime: nil, reminderContent: nil),
                    action: "reply", reply: AITextMessageCallerTests.peerReply))
            })
        }

        /// `summary`: the summary the backend answers with. `reply`: the reply request's response in
        /// place of the usual answer. `duringReply`, `duringAction`: run as the reply (action) request
        /// arrives, so while the model call is in flight.
        init(summary: String = AITextMessageCallerTests.blurb,
             reply: (@Sendable () -> FakeHTTP.CannedResponse)? = nil,
             duringReply: (@Sendable () -> Void)? = nil,
             duringAction: (@Sendable () -> Void)? = nil) {
            http.register(path: "/completions/chat", method: "POST") { request in
                let prompt = Self.prompt(request.body)
                let object: [String: Any]
                switch prompt {
                case "system_prompt_summary":
                    object = ["summary": summary, "todos": [],
                              "reminder": ["due_date": NSNull(), "due_time": NSNull(), "content": NSNull()],
                              "text_message": Self.ownFlag(request.body)
                                  ? AITextMessageCallerTests.ownSummaryText : AITextMessageCallerTests.summaryText]
                case "system_prompt_action":
                    duringAction?()
                    object = ["action": "reply"]
                default:
                    duringReply?()
                    if let reply { return reply() }
                    object = ["subject": "Re: Plans", "body": AITextMessageCallerTests.replyBody,
                              "text_message": AITextMessageCallerTests.replyText,
                              "change_command": AITextMessageCallerTests.replyCommand]
                }
                return Self.streamed(object)
            }
        }

        /// The backend's streamed answer carrying `object` as the assistant's JSON.
        static func streamed(_ object: [String: Any]) -> FakeHTTP.CannedResponse {
            let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
            return streamed(assistant: assistant)
        }

        /// The backend's streamed answer with `assistant` as the assistant's text, verbatim.
        static func streamed(assistant: String) -> FakeHTTP.CannedResponse {
            let final = (try? JSONSerialization.data(withJSONObject: ["assistant": assistant])) ?? Data()
            let stream = "event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n"
            return .bytes(Data(stream.utf8), contentType: "text/event-stream")
        }

        /// The text of each request's message (the email the model is told about).
        var messages: [String] {
            http.recordedCalls().compactMap { call -> String? in
                let json = call.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                return (json["messages"] as? [[String: Any]])?.first?["message"] as? String
            }
        }

        static func prompt(_ body: Data?) -> String? {
            let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return (json["messages"] as? [[String: Any]])?.first?["content"] as? String
        }

        /// The request says the user wrote the email.
        static func ownFlag(_ body: Data?) -> Bool {
            let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return (json["messages"] as? [[String: Any]])?.first?["is_sent_by_user"] as? Bool == true
        }

        var prompts: [String] { http.recordedCalls().compactMap { Self.prompt($0.body) } }

        /// For each summary request, whether it said the user wrote the email.
        var summaryOwnFlags: [Bool] {
            http.recordedCalls().filter { Self.prompt($0.body) == "system_prompt_summary" }.map { Self.ownFlag($0.body) }
        }

        func close() { http.close() }
    }

    /// A database with one account, its inbox, and one email from `fromAddress`.
    struct Fixture {
        let pool: DatabasePool
        let dir: URL
        let previous: AppDatabase?
        let account: Account
        let header: MessageHeader
        let target: AIWriteTarget
        static let rfc = "plans@example.com"

        /// `summarized`: the email already has its summary and action, so opening it asks only
        /// for the reply.
        init(fromAddress: String = "sender@example.com", replyTextMessage: String? = nil, summarized: Bool = false,
             messageId: String = "1", provider: AccountProvider = .imap, cc: String = "", bcc: String = "") throws {
            (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
            account = try FolderEpochTestFixture.makeAccount(id: "acc1", provider: provider, pool: pool)
            try FolderEpochTestFixture.insertFolder(accountId: "acc1", path: "INBOX", role: .inbox, pool: pool)
            var header = MessageHeader(
                messageId: messageId, subject: "Plans", from: "Sender", fromAddress: fromAddress,
                to: "acc1@example.com", date: Date(), snippet: "snippet", folderId: "acc1:INBOX",
                accountId: "acc1", folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = Self.rfc
            header.cc = cc
            header.bcc = bcc
            header.replyTextMessage = replyTextMessage
            if summarized {
                header.summaryBlurb = "An earlier summary."
                header.actionTag = .reply
                header.tagSortOrder = ActionTag.reply.sortOrder
            }
            let toInsert = header
            try pool.write { db in
                try toInsert.insert(db)
                try MessageBody(contentKey: ContentKey(rawValue: toInsert.id), htmlContent: "<p>Can you send the budget?</p>").insert(db)
            }
            self.header = header
            target = try #require(try pool.read { try AIWriteTarget.capture(message: toInsert, db: $0) })
        }

        func close() {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }

        func row() throws -> MessageHeader? {
            try pool.read { try MessageHeader.fetchOne($0, key: header.id) }
        }

        func cache() throws -> MessageAICache? {
            try pool.read { try MessageAICache.fetchOne($0, key: "acc1:INBOX:\(Self.rfc)") }
        }

        var body: MessageBody {
            get throws { try #require(try pool.read { try MessageBody.fetchOne($0, key: ContentKey(rawValue: header.id)) }) }
        }
    }

    private func withAIEnabled<T>(_ body: () async throws -> T) async rethrows -> T {
        try await AITestSetting.with(aiOff: false, body)
    }

    private func runJob(_ type: ActiveAIQueue.AIJob.JobType, _ fixture: Fixture, _ service: AIService) async -> Bool {
        let queue = ActiveAIQueue()
        await queue.setDispatchSuppressedForTesting(true)
        return await queue.executeJobForTesting(
            ActiveAIQueue.AIJob(headerId: fixture.header.id, accountId: "acc1", jobType: type),
            message: fixture.header, plainText: "Can you send the budget?", account: fixture.account,
            target: fixture.target, aiService: service)
    }

    // MARK: - 1 and 2. The AI queue

    @Test("The queue's action job sends the stored summary with the row's entries: its token goes as written, the value never")
    func queueActionCarriesTheStoredSummary() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let token = "[CODE_k3m9q2x7wd]"
            var header = fixture.header
            header.summaryBlurb = "Your code is \(token)."
            header.privacyValues = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "482913")]).json
            let stored = header
            try await fixture.pool.write { try stored.update($0) }

            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            _ = await queue.executeJobForTesting(
                ActiveAIQueue.AIJob(headerId: header.id, accountId: "acc1", jobType: .action),
                message: header, plainText: "Can you send the budget?", account: fixture.account,
                target: fixture.target, aiService: backend.service)

            let action = try #require(backend.http.recordedCalls().first { Backend.prompt($0.body) == "system_prompt_action" })
            let sent = String(decoding: try #require(action.body), as: UTF8.self)
            #expect(sent.contains("Your code is \(token)."), "the row's own token is carried as written: \(sent)")
            #expect(!sent.contains("482913"))
        }
    }

    @Test("The queue's summary job stores the summary and its text message, quotes intact")
    func queueSummaryJob() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            let retry = await runJob(.summary, fixture, backend.service)

            #expect(!retry)
            #expect(backend.prompts == ["system_prompt_summary"])
            let row = try fixture.row()
            #expect(row?.summaryBlurb == Self.blurb)
            #expect(row?.summaryTextMessage == Self.summaryText)
            let cache = try fixture.cache()
            #expect(cache?.summaryBlurb == Self.blurb)
            #expect(cache?.summaryTextMessage == Self.summaryText)
            #expect(cache?.rfc822MessageId == Fixture.rfc)
        }
    }

    @Test("A summary that reads \"None\" is stored, and the email is not asked again")
    func queueSummaryNone() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend(summary: "None")
            defer { backend.close(); fixture.close() }

            let retry = await runJob(.summary, fixture, backend.service)

            #expect(!retry)
            let row = try #require(try fixture.row())
            #expect(row.summaryBlurb == "None", "the backend sends any nonblank summary as a summary")
            #expect(row.summaryTextMessage == Self.summaryText)
            #expect(try fixture.cache()?.summaryBlurb == "None")
            // The stored row is a finished summary: the job runs again without asking the backend.
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            _ = await queue.executeJobForTesting(
                ActiveAIQueue.AIJob(headerId: row.id, accountId: "acc1", jobType: .summary),
                message: row, plainText: "Can you send the budget?", account: fixture.account,
                target: fixture.target, aiService: backend.service)
            #expect(backend.prompts.filter { $0 == "system_prompt_summary" }.count == 1)
        }
    }

    @Test("The queue's reply job stores the reply and its text message; a body of \"None\" is a reply")
    func queueReplyJob() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            let retry = await runJob(.reply, fixture, backend.service)

            #expect(!retry)
            #expect(backend.prompts == ["system_prompt_compose"])
            let row = try fixture.row()
            #expect(row?.cachedReply == Self.replyBody)
            #expect(row?.replyTextMessage == Self.replyText)
            #expect(row?.replyChangeCommand == Self.replyCommand)
            let cache = try fixture.cache()
            #expect(cache?.cachedReply == Self.replyBody)
            #expect(cache?.replyTextMessage == Self.replyText)
            #expect(cache?.replyChangeCommand == Self.replyCommand)
        }
    }

    @Test("A filtered reply stores no reply and no text message, and asks the backend nothing")
    func queueReplyFiltered() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(fromAddress: "noreply@example.com", replyTextMessage: "stale")
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            _ = await runJob(.reply, fixture, backend.service)

            #expect(backend.prompts.isEmpty)
            let row = try fixture.row()
            #expect(row?.cachedReply == "")
            #expect(row?.replyTextMessage == nil)
            #expect(try fixture.cache()?.cachedReply == nil)
        }
    }

    /// A queue job's requests are the queue's own, whatever started the launch (ios#1969): run from a
    /// task no job marked, as a launch from opening a message is, the whole reply job (its task group,
    /// the reply service and the tool loop, with no detached hop) still waits out another request's
    /// rate limit before it sends.
    @Test("A whole queue job started from outside the queue still waits out the backend's rate limit")
    func queueJobFromOutsideWaitsOutTheRateLimit() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
            let http = FakeHTTP.Scenario()
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                http.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            var local = fixture.header
            local.headerComplete = true
            local.bodyComplete = true
            let seeded = local
            try await fixture.pool.write { try seeded.update($0) }
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "Can you send the budget?")

            let start = Date()
            let firstSentAfter = Mutex<TimeInterval?>(nil)
            http.register(path: "/completions/chat", method: "POST") { _ in
                firstSentAfter.withLock { if $0 == nil { $0 = Date().timeIntervalSince(start) } }
                let assistant = #"{"subject":"Re: Plans","body":"Waited reply","text_message":"Waited text"}"#
                let final = (try? JSONSerialization.data(withJSONObject: ["assistant": assistant])) ?? Data()
                return .bytes(Data(("event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n").utf8),
                              contentType: "text/event-stream")
            }
            let limits = AIRequestLimits()
            limits.noteRateLimited(retryAfter: 3)
            let service = AIService(
                backendClient: BackendClient(llmSession: http.session, isAIOff: { false }, limits: limits), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let job = ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .reply, windowExempt: true)
            #expect(!AIRequestLimits.queueJob, "control: the test's own task is not a queue job")

            await queue.executeWholeJobForTesting(job, aiService: service)

            let waited = try #require(firstSentAfter.withLock { $0 }, "control: the job asked for its reply")
            #expect(waited >= 2.9, "the job sent \(waited)s into a 3 s rate limit")
            #expect(try fixture.row()?.cachedReply == "Waited reply")
        }
    }

    /// The backend sends an empty reply when its retries are exhausted. That is a failure, not a
    /// filtered reply: the email stays without a reply and is picked up again, and the next answer
    /// is stored with its text message.
    @Test("A failed reply leaves the email to be asked again, and the next reply is stored",
          arguments: ["", "not the reply JSON"])
    func queueReplyFailureRecovers(firstAnswer: String) async throws {
        try await withAIEnabled {
            // A unique UID: the search index is shared by the whole test process.
            let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
            let http = FakeHTTP.Scenario()
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                http.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            var local = fixture.header
            local.headerComplete = true
            local.bodyComplete = true
            let seeded = local
            try await fixture.pool.write { try seeded.update($0) }
            // The job reads the email's text from the search index.
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "Can you send the budget?")

            let calls = Mutex(0)
            http.register(path: "/completions/chat", method: "POST") { _ in
                let n = calls.withLock { value in value += 1; return value }
                let assistant = n == 1 ? firstAnswer
                    : #"{"subject":"Re: Plans","body":"Recovered reply","text_message":"Recovered text"}"#
                let final = (try? JSONSerialization.data(withJSONObject: ["assistant": assistant])) ?? Data()
                let stream = "event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n"
                return .bytes(Data(stream.utf8), contentType: "text/event-stream")
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let job = ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .reply, windowExempt: true)
            func pending() throws -> Bool {
                try fixture.pool.read { try ActiveAIQueue.repopulationCandidates(db: $0) }.contains { $0.headerId == seeded.id }
            }

            await queue.executeWholeJobForTesting(job, aiService: service)

            #expect(calls.withLock { $0 } == 1)
            let failed = try #require(try fixture.row())
            #expect(failed.cachedReply == nil, "a failure is not a filtered reply")
            #expect(failed.replyTextMessage == nil)
            #expect(try fixture.cache() == nil)
            #expect(try pending(), "the email is still to be asked for its reply")

            await queue.executeWholeJobForTesting(job, aiService: service)

            #expect(calls.withLock { $0 } == 2)
            let row = try #require(try fixture.row())
            #expect(row.cachedReply == "Recovered reply")
            #expect(row.replyTextMessage == "Recovered text")
            let cache = try #require(try fixture.cache())
            #expect(cache.cachedReply == "Recovered reply")
            #expect(cache.replyTextMessage == "Recovered text")
            #expect(try !pending())
        }
    }

    /// THE SYSTEM PROPERTY: a reply whose answer the privacy filter refuses costs one model call per process, as a
    /// summary's: the job joins the queue's refusal memo; a transient failure does not, and is asked again.
    @Test("A reply the privacy filter refuses is retired for the process; a transient failure is not",
          arguments: [true, false])
    func refusedReplyJoinsTheMemo(refused: Bool) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
            let http = FakeHTTP.Scenario()
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                http.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            var local = fixture.header
            local.headerComplete = true
            local.bodyComplete = true
            let seeded = local
            try await fixture.pool.write { try seeded.update($0) }
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "Can you send the budget?")

            http.register(path: "/completions/chat", method: "POST") { _ in
                // An answer holding a placeholder no request carried, or a server error.
                guard refused else { return .status(500) }
                let assistant = #"{"subject":"Re: Plans","body":"Use [CODE_zz9zz].","text_message":"x"}"#
                let final = (try? JSONSerialization.data(withJSONObject: ["assistant": assistant])) ?? Data()
                return .bytes(Data(("event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n").utf8),
                              contentType: "text/event-stream")
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let job = ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .reply, windowExempt: true)

            await queue.executeWholeJobForTesting(job, aiService: service)

            #expect(http.recordedCalls().count >= 1, "control: the reply was asked")
            #expect(try fixture.row()?.cachedReply == nil, "nothing is written")
            #expect(await queue.privacyRefusedJobs.contains(job) == refused,
                    refused ? "a refused reply is not asked again this process" : "a transient failure is asked again")
            #expect(queue.givenUp.replies.contains(seeded.id) == refused, "a refused reply shows no work")
        }
    }

    /// THE SYSTEM PROPERTY: the reply job reads its answer as JSON, so a hidden value holding a quote and a backslash
    /// is kept exactly: the row stores its id, its entries hold the exact value, and the suggestion shows it.
    @Test("A reply holding a hidden value with a quote and a backslash is stored with its id and shown with the exact value")
    func replyRestoresThroughItsReader() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(summarized: true, messageId: UUID().uuidString)
            let http = FakeHTTP.Scenario()
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                http.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            var local = fixture.header
            local.headerComplete = true
            local.bodyComplete = true
            let seeded = local
            try await fixture.pool.write { try seeded.update($0) }
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: seeded.id, messageId: seeded.messageId, subject: seeded.subject,
                from: "\(seeded.from) <\(seeded.fromAddress)>", to: seeded.to,
                dateMs: Int64(seeded.date.timeIntervalSince1970 * 1000))])
            let password = PrivacyToolLoopTests.quotedPassword
            try await SearchIndex.shared.updateBody(contentKey: key, body: "Password: \(password) for the budget.")

            http.register(path: "/completions/chat", method: "POST") { request in
                let placeholder = PrivacyToolLoopTests.firstPlaceholder(request.body)
                let reply: [String: Any] = ["subject": "Re: Plans", "body": "Use \(placeholder)", "text_message": "Use it"]
                let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: reply)) ?? Data(), as: UTF8.self)
                return PrivacyToolLoopTests.stream(["assistant": assistant])
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let queue = ActiveAIQueue()
            await queue.setDispatchSuppressedForTesting(true)
            let job = ActiveAIQueue.AIJob(headerId: seeded.id, accountId: "acc1", jobType: .reply, windowExempt: true)

            await queue.executeWholeJobForTesting(job, aiService: service)

            let sent = String(decoding: http.recordedCalls().first?.body ?? Data(), as: UTF8.self)
            #expect(!sent.contains("Tn3"), "control: the value was hidden in the request")
            let row = try #require(try fixture.row())
            #expect(row.cachedReply?.contains("Tn3") == false, "the stored reply holds the value's id, not the value")
            #expect(row.storedPrivacyValues.entries.contains { $0.value == password }, "its entries hold the exact value")
            #expect(row.suggestionAsShown?.body == "Use \(password)", "the suggestion shows the exact value")
        }
    }

    // MARK: - The "no content" summary

    /// The local "no content" summary replaces an earlier summary, and that summary's text
    /// message goes with it.
    @Test("Opening an email whose body is empty replaces the summary and clears its text message")
    func noContentClearsTextMessage() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            defer { fixture.close() }
            var earlier = fixture.header
            earlier.summaryBlurb = "An earlier summary."
            earlier.summaryTextMessage = "Earlier text"
            let seeded = earlier
            try await fixture.pool.write { db in
                try seeded.update(db)
                try db.execute(sql: "UPDATE messageBody SET htmlContent = NULL WHERE id = ?", arguments: [seeded.id])
            }

            // The shortcut writes before any model call, so nothing is asked of a backend.
            await AccountManager.shared.processOpenedMessage(seeded)

            let row = try fixture.row()
            #expect(row?.summaryBlurb == "This message has no content.")
            #expect(row?.summaryTextMessage == nil)
            #expect(row?.actionTag == .delete)
        }
    }

    @Test("A body confirmed empty by the fetch replaces the summary and clears its text message")
    func confirmedEmptyClearsTextMessage() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let h = fixture.header
        try await fixture.pool.write { db in
            try db.execute(sql: """
                UPDATE messageHeader SET summaryBlurb = 'An earlier summary.', summaryTextMessage = 'Earlier text',
                    emptyFetchCount = 2 WHERE id = ?
                """, arguments: [h.id])
            try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [h.id])
        }
        let key = ContentKey(rawValue: h.id)

        let (result, _) = await BodyFetchProcessor.process(
            fetchResult: BodyFetchProcessor.FetchResult(
                item: BodyFetchProcessor.Item(
                    headerId: h.id, accountId: h.accountId, folderPath: h.folderPath,
                    messageId: h.messageId, isInInbox: true),
                renderedBody: MessageBody.create(contentKey: key, htmlBody: nil),
                plainText: nil, hasAttachments: false, hasUnresolvedICS: false,
                fetchedRfc822MessageId: Fixture.rfc),
            enableAI: false)

        guard case .confirmedEmpty = result else {
            Issue.record("expected a confirmed-empty body, got \(result)")
            return
        }
        let row = try #require(try fixture.row())
        #expect(row.summaryBlurb == "This message has no content.")
        #expect(row.summaryTextMessage == nil)
    }

    // MARK: - 1. The opened-email direct path

    @Test("Opening an email stores its summary, reply and both text messages")
    func directPath() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            await AccountManager.shared.processMessage(
                fixture.header, body: try fixture.body, account: fixture.account,
                target: fixture.target, prompts: await .current(), aiService: backend.service)

            // The direct path runs detached; wait for both writes, bounded.
            let deadline = Date().addingTimeInterval(20)
            var row = try fixture.row()
            while (row?.summaryTextMessage == nil || row?.replyTextMessage == nil), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                row = try fixture.row()
            }
            #expect(row?.summaryBlurb == Self.blurb)
            #expect(row?.summaryTextMessage == Self.summaryText)
            #expect(row?.cachedReply == Self.replyBody)
            #expect(row?.replyTextMessage == Self.replyText)
            #expect(row?.replyChangeCommand == Self.replyCommand)
            let cache = try fixture.cache()
            #expect(cache?.summaryTextMessage == Self.summaryText)
            #expect(cache?.replyTextMessage == Self.replyText)
            #expect(cache?.replyChangeCommand == Self.replyCommand)
            #expect(Set(backend.prompts) == ["system_prompt_summary", "system_prompt_action", "system_prompt_compose"])
        }
    }

    @Test("Opening the user's own email asks for its summary in the user's voice, as the queue does",
          arguments: [("acc1@example.com", true), ("ACC2@example.com", true), ("sender@example.com", false)])
    func directPathOwnEmail(fromAddress: String, own: Bool) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(fromAddress: fromAddress)
            // A second registered account: an email from it is the user's own too.
            _ = try FolderEpochTestFixture.makeAccount(id: "acc2", provider: .imap, pool: fixture.pool)
            // The own-address list is cached app-wide; an earlier test may have filled it without acc2, and
            // then the second account's email is not the user's own and starts a reply request (#1975).
            EmailFilter.invalidateUserEmailCache()
            let backend = Backend()
            defer { backend.close(); fixture.close(); EmailFilter.invalidateUserEmailCache() }

            await AccountManager.shared.processMessage(
                fixture.header, body: try fixture.body, account: fixture.account,
                target: fixture.target, prompts: await .current(), aiService: backend.service)

            // The direct path runs detached. For another sender's email it also asks for a reply: wait for
            // that write too, bounded, so the reply request never starts after `backend.close()` invalidates
            // the session. The user's own email gets no reply request (`processReply` skips self-sent mail).
            let deadline = Date().addingTimeInterval(20)
            var row = try fixture.row()
            while (row?.summaryTextMessage == nil || (!own && row?.replyTextMessage == nil)), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                row = try fixture.row()
            }
            #expect(backend.summaryOwnFlags == [own])
            let expected = own ? Self.ownSummaryText : Self.summaryText
            #expect(row?.summaryTextMessage == expected)
            #expect(try fixture.cache()?.summaryTextMessage == expected)
        }
    }

    @Test("The queue's summary job asks for the user's voice for their own email, and only then",
          arguments: [("acc1@example.com", true), ("ACC2@example.com", true), ("sender@example.com", false)])
    func queueSummaryOwnEmail(fromAddress: String, own: Bool) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(fromAddress: fromAddress)
            _ = try FolderEpochTestFixture.makeAccount(id: "acc2", provider: .imap, pool: fixture.pool)
            // The own-address list is cached app-wide; an earlier test may have filled it without acc2, and
            // then the second account's email is not the user's own and starts a reply request (#1975).
            EmailFilter.invalidateUserEmailCache()
            let backend = Backend()
            defer { backend.close(); fixture.close(); EmailFilter.invalidateUserEmailCache() }

            _ = await runJob(.summary, fixture, backend.service)

            #expect(backend.summaryOwnFlags == [own])
            #expect(try fixture.row()?.summaryTextMessage == (own ? Self.ownSummaryText : Self.summaryText))
        }
    }

    @Test("Opening a summarized email stores only its reply and the reply's text message")
    func directPathReplyOnly() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(summarized: true)
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            await AccountManager.shared.processMessage(
                fixture.header, body: try fixture.body, account: fixture.account,
                target: fixture.target, prompts: await .current(), aiService: backend.service)

            // The direct path runs detached; wait for the reply write, bounded.
            let deadline = Date().addingTimeInterval(20)
            var cache = try fixture.cache()
            while cache?.replyTextMessage == nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                cache = try fixture.cache()
            }
            #expect(backend.prompts == ["system_prompt_compose"])
            #expect(cache?.cachedReply == Self.replyBody)
            #expect(cache?.replyTextMessage == Self.replyText)
            #expect(cache?.replyChangeCommand == Self.replyCommand)
            let row = try fixture.row()
            #expect(row?.cachedReply == Self.replyBody)
            #expect(row?.replyTextMessage == Self.replyText)
            #expect(row?.replyChangeCommand == Self.replyCommand)
            #expect(row?.summaryBlurb == "An earlier summary.")
        }
    }

    // MARK: - 5. A result from another device

    @Test("Opening an email another device already summarized stores its results, with no text message and no model call")
    func directPathPeerResult() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            await AccountManager.shared.processMessage(
                fixture.header, body: try fixture.body, account: fixture.account,
                target: fixture.target, prompts: await .current(), aiService: backend.peerService)

            // The direct path runs detached; wait for both writes, bounded.
            let deadline = Date().addingTimeInterval(20)
            var row = try fixture.row()
            while (row?.summaryBlurb == nil || row?.cachedReply == nil), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                row = try fixture.row()
            }
            #expect(row?.summaryBlurb == Self.peerBlurb)
            #expect(row?.summaryTextMessage == nil)
            #expect(row?.cachedReply == Self.peerReply)
            #expect(row?.replyTextMessage == nil)
            let cache = try fixture.cache()
            #expect(cache?.summaryBlurb == Self.peerBlurb)
            #expect(cache?.summaryTextMessage == nil)
            #expect(cache?.cachedReply == Self.peerReply)
            #expect(cache?.replyTextMessage == nil)
            #expect(backend.prompts.isEmpty)
        }
    }

    @Test("The queue's reply job stores another device's reply with no text message and no model call")
    func queueReplyPeerResult() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(replyTextMessage: "stale")
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            let retry = await runJob(.reply, fixture, backend.peerService)

            #expect(!retry)
            #expect(backend.prompts.isEmpty)
            let row = try fixture.row()
            #expect(row?.cachedReply == Self.peerReply)
            #expect(row?.replyTextMessage == nil)
            let cache = try fixture.cache()
            #expect(cache?.cachedReply == Self.peerReply)
            #expect(cache?.replyTextMessage == nil)
        }
    }

    /// Another device's summary and reply holding a hidden value as its id, each with its entry (stored AI text).
    static let peerCode = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")
    static let peerWithEntries: AIService.PeerProbe = { keys in
        Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, AICacheResult(
                summary: AICacheSummary(blurb: "Gate code [CODE_k3m9q2x7wd].", todos: nil, detailed: nil,
                                        reminderDate: nil, reminderTime: nil, reminderContent: nil,
                                        values: PrivacyValues([AITextMessageCallerTests.peerCode])),
                action: "reply", reply: "Use [CODE_k3m9q2x7wd] at the gate.",
                replyValues: PrivacyValues([AITextMessageCallerTests.peerCode])))
        })
    }

    /// `text` as a person reads it, with the entries the row keeps.
    private static func shown(_ text: String?, _ json: String?) -> String? {
        text.map { PrivacyStoredText.decode($0, values: PrivacyValues(json: json)) }
    }

    @Test("The queue stores another device's summary and reply with their entries: the row and the cache keep the ids, and each reads as the value")
    func queuePeerResultKeepsEntries() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                backend.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            let service = AIService(backendClient: BackendClient(llmSession: backend.http.session), peerProbe: Self.peerWithEntries)
            // The job reads the email's text from the search index.
            let h = fixture.header
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: h.id, messageId: h.messageId, subject: h.subject,
                from: "\(h.from) <\(h.fromAddress)>", to: h.to,
                dateMs: Int64(h.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "Can you send the budget?")

            // One whole job, as the drain runs it: its peer check writes the peer's summary and reply together.
            await ActiveAIQueue().executeWholeJobForTesting(
                ActiveAIQueue.AIJob(headerId: h.id, accountId: "acc1", jobType: .summary, windowExempt: true),
                aiService: service)

            #expect(backend.prompts.isEmpty, "control: no model call, the peer's results are stored")
            let row = try fixture.row()
            #expect(row?.summaryBlurb == "Gate code [CODE_k3m9q2x7wd].", "the row keeps the id")
            #expect(row?.cachedReply == "Use [CODE_k3m9q2x7wd] at the gate.")
            #expect(Self.shown(row?.summaryBlurb, row?.privacyValues) == "Gate code 731904.", "the summary reads as the value")
            #expect(Self.shown(row?.cachedReply, row?.privacyValues) == "Use 731904 at the gate.", "the reply reads as the value")
            let cache = try fixture.cache()
            #expect(Self.shown(cache?.summaryBlurb, cache?.privacyValues) == "Gate code 731904.")
            #expect(Self.shown(cache?.cachedReply, cache?.privacyValues) == "Use 731904 at the gate.")
        }
    }

    @Test("Opening an email another device already summarized stores its summary and reply with their entries")
    func directPathPeerResultKeepsEntries() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let service = AIService(backendClient: BackendClient(llmSession: backend.http.session), peerProbe: Self.peerWithEntries)

            await AccountManager.shared.processMessage(
                fixture.header, body: try fixture.body, account: fixture.account, target: fixture.target, prompts: await .current(), aiService: service)

            // The direct path runs detached; wait for both writes, bounded.
            let deadline = Date().addingTimeInterval(20)
            var row = try fixture.row()
            while (row?.summaryBlurb == nil || row?.cachedReply == nil), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                row = try fixture.row()
            }
            #expect(row?.summaryBlurb == "Gate code [CODE_k3m9q2x7wd].", "the row keeps the id")
            #expect(Self.shown(row?.summaryBlurb, row?.privacyValues) == "Gate code 731904.", "the summary reads as the value")
            #expect(Self.shown(row?.cachedReply, row?.privacyValues) == "Use 731904 at the gate.", "the reply reads as the value")
            let cache = try fixture.cache()
            #expect(Self.shown(cache?.summaryBlurb, cache?.privacyValues) == "Gate code 731904.")
            #expect(Self.shown(cache?.cachedReply, cache?.privacyValues) == "Use 731904 at the gate.")
            #expect(backend.prompts.isEmpty)
        }
    }

    @Test("A queue job that adopts another device's action keeps this device's summary and reply text messages")
    func queuePeerActionKeepsLocalPairs() async throws {
        try await withAIEnabled {
            // A unique UID: the search index is shared by the whole test process.
            let fixture = try Fixture(messageId: UUID().uuidString)
            let backend = Backend()
            let key = ContentKey(rawValue: fixture.header.id)
            defer {
                backend.close(); fixture.close()
                Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) }
            }
            // This device already made the summary and the reply; only the action is missing.
            var local = fixture.header
            local.summaryBlurb = Self.blurb
            local.summaryTextMessage = Self.summaryText
            local.cachedReply = Self.replyBody
            local.replyTextMessage = Self.replyText
            let seeded = local
            try await fixture.pool.write { try seeded.update($0) }
            // The job reads the email's text from the search index.
            let h = fixture.header
            try await SearchIndex.shared.removeMessages(contentKeys: [key])
            _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(
                contentKey: key, headerId: h.id, messageId: h.messageId, subject: h.subject,
                from: "\(h.from) <\(h.fromAddress)>", to: h.to,
                dateMs: Int64(h.date.timeIntervalSince1970 * 1000))])
            try await SearchIndex.shared.updateBody(contentKey: key, body: "Can you send the budget?")

            await ActiveAIQueue().executeWholeJobForTesting(
                ActiveAIQueue.AIJob(headerId: h.id, accountId: "acc1", jobType: .action, windowExempt: true),
                aiService: backend.peerService)

            #expect(backend.prompts.isEmpty, "the peer's action is adopted without asking the model")
            let row = try #require(try fixture.row())
            #expect(row.actionTag == .reply)
            #expect(row.summaryBlurb == Self.blurb)
            #expect(row.summaryTextMessage == Self.summaryText)
            #expect(row.cachedReply == Self.replyBody)
            #expect(row.replyTextMessage == Self.replyText)
            let cache = try #require(try fixture.cache())
            #expect(cache.actionTag == .reply)
            #expect(cache.summaryBlurb == Self.blurb)
            #expect(cache.summaryTextMessage == Self.summaryText)
            #expect(cache.cachedReply == Self.replyBody)
            #expect(cache.replyTextMessage == Self.replyText)
        }
    }

    // MARK: - 4. Compose and the extension

    @Test("Recomputing a reply in compose stores the reply and its text message")
    func composeRecompute() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(replyTextMessage: "Earlier text")
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(suggestion?.body == Self.replyBody)
            #expect(backend.prompts == ["system_prompt_compose"])
            let row = try fixture.row()
            #expect(row?.cachedReply == Self.replyBody)
            #expect(row?.replyTextMessage == Self.replyText)
            #expect(row?.replyChangeCommand == Self.replyCommand)
        }
    }

    /// THE SYSTEM PROPERTY: the stored AI Suggestion is the email's own account's Reply All draft.
    /// A card whose From was changed to another account recomputes a reply for that card alone: the
    /// card gets it, and the stored suggestion (header and cache) stays as it was. Control: the same
    /// recompute from the email's own account stores it.
    @Test("A recompute from another sender stays in its card; from the email's own account it is stored",
          arguments: [true, false])
    func composeRecomputeFromAnotherSender(otherSender: Bool) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(replyTextMessage: "Earlier text")
            let other = try FolderEpochTestFixture.makeAccount(id: "acc2", provider: .imap, pool: fixture.pool)
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let before = try #require(try fixture.row())

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: otherSender ? other : fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(backend.prompts == ["system_prompt_compose"], "the reply is asked for once")
            #expect(suggestion?.body == Self.replyBody, "the card gets the recomputed reply")
            let row = try #require(try fixture.row())
            if otherSender {
                #expect(row.suggestion == before.suggestion, "another sender's reply is never stored as the email's suggestion")
                #expect(row.cachedReply == before.cachedReply && row.replyTextMessage == "Earlier text")
                #expect(try fixture.cache()?.cachedReply == nil, "nor in the cache")
            } else {
                #expect(row.cachedReply == Self.replyBody)
                #expect(row.replyTextMessage == Self.replyText)
                #expect(row.replyChangeCommand == Self.replyCommand)
                #expect(try fixture.cache()?.cachedReply == Self.replyBody, "control: stored in the cache too")
            }
        }
    }

    /// The bug this guards (ios#1670): a peer device's stored reply was written for the email's own
    /// account, but a card whose From was changed to another account took it on Recompute.
    /// THE SYSTEM PROPERTY: a Recompute signed as the email's own account may take the peer's reply;
    /// one signed as another account asks the model for a reply written for that sender.
    @Test("With a peer's reply stored, a recompute from the email's own account takes it; from another sender it asks the model",
          arguments: [true, false])
    func composeRecomputePeerReplyOnlyForOwnAccount(otherSender: Bool) async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let other = try FolderEpochTestFixture.makeAccount(id: "acc2", provider: .imap, pool: fixture.pool)
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: otherSender ? other : fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.peerService, dbPool: AppDatabase.dbPool)

            if otherSender {
                #expect(backend.prompts == ["system_prompt_compose"], "another sender's reply is asked of the model")
                #expect(suggestion?.body == Self.replyBody, "the card gets the reply written for its sender, not the peer's")
            } else {
                #expect(backend.prompts.isEmpty, "control: the email's own account takes the peer's reply")
                #expect(suggestion?.body == Self.peerReply)
            }
        }
    }

    /// The bug this guards: a card's Recompute, then Discard while it waits, then a reopened card's
    /// Recompute that finishes first. The first card's late write landed last, and the AI
    /// Suggestion showed the superseded reply.
    /// THE SYSTEM PROPERTY: a recompute stores its reply only over the suggestion it started from,
    /// so a superseded one never lands over a newer one.
    @Test("A superseded recompute that finishes last never replaces the newer suggestion")
    func supersededRecomputeLosesToTheNewer() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(replyTextMessage: "Earlier text")
            defer { fixture.close() }
            let release = DispatchSemaphore(value: 0)
            let calls = Mutex(0)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/completions/chat", method: "POST") { _ in
                let call = calls.withLock { value -> Int in value += 1; return value }
                let object: [String: Any] = call == 1
                    ? ["subject": "Re: Plans", "body": "First recompute", "text_message": "First text"]
                    : ["subject": "Re: Plans", "body": "Second recompute", "text_message": "Second text"]
                let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
                let final = (try? JSONSerialization.data(withJSONObject: ["assistant": assistant])) ?? Data()
                let answer = FakeHTTP.CannedResponse.bytes(
                    Data(("event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n").utf8),
                    contentType: "text/event-stream")
                // The first card's request waits, parked off the loader so the second card's
                // request is served meanwhile, until the second card's reply is stored.
                guard call == 1 else { return answer }
                return .parked {
                    _ = release.wait(timeout: .now() + 10)
                    return answer
                }
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let header = fixture.header
            let account = fixture.account

            // Card 1: Recompute, then Discard while it waits (its request is already out).
            let first = Task {
                await ComposeView.recomputedReply(
                    for: header, account: account, kbText: "", compositionPrompt: "",
                    aiService: service, dbPool: AppDatabase.dbPool)
            }
            for _ in 0..<400 where calls.withLock({ $0 }) < 1 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(calls.withLock { $0 } == 1, "control: the first recompute is waiting on its reply")

            // Card 2, reopened: Recompute finishes first.
            let second = await ComposeView.recomputedReply(
                for: header, account: account, kbText: "", compositionPrompt: "",
                aiService: service, dbPool: AppDatabase.dbPool)
            #expect(second?.body == "Second recompute")
            release.signal()
            _ = await first.value

            let row = try #require(try fixture.row())
            #expect(row.cachedReply == "Second recompute", "the newer recompute's reply stays")
            #expect(row.replyTextMessage == "Second text")
            #expect(ChatReplyField.shown(newest: row, usersTurn: false, onlyTo: nil, sendingAccountId: nil)?.textMessage == "Second text",
                    "the ghost shows the second recompute")
        }
    }

    /// THE SYSTEM PROPERTY: closing a card ends its Recompute still waiting for its reply: the reply
    /// that comes back afterwards is stored nowhere and shown nowhere. Control: with the card open,
    /// the same held reply is stored. The task is shaped as `ComposeView.recomputeReply` builds it,
    /// and closed through the card's own close step (`ComposeView.cardClosed`, what its disappear runs).
    @Test("Closing the card while its Recompute waits stores nothing; left open, the reply is stored",
          arguments: [true, false])
    func cardCloseEndsTheRecompute(closed: Bool) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(replyTextMessage: "Earlier text")
            defer { fixture.close() }
            let release = DispatchSemaphore(value: 0)
            let calls = Mutex(0)
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/completions/chat", method: "POST") { _ in
                calls.withLock { $0 += 1 }
                let object: [String: Any] = ["subject": "Re: Plans", "body": "Recomputed", "text_message": "Recomputed text"]
                let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
                let final = (try? JSONSerialization.data(withJSONObject: ["assistant": assistant])) ?? Data()
                let answer = FakeHTTP.CannedResponse.bytes(
                    Data(("event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n").utf8),
                    contentType: "text/event-stream")
                return .parked {
                    _ = release.wait(timeout: .now() + 10)
                    return answer
                }
            }
            let service = AIService(backendClient: BackendClient(llmSession: http.session), peerProbe: { _ in nil })
            let header = fixture.header
            let account = fixture.account
            let shown = Mutex<ReplyResult?>(nil)
            // As the card's Recompute: the result is shown only while the card is still open.
            let recompute = Task {
                if let result = await ComposeView.recomputedReply(
                    for: header, account: account, kbText: "", compositionPrompt: "",
                    aiService: service, dbPool: AppDatabase.dbPool) {
                    guard !Task.isCancelled else { return }
                    shown.withLock { $0 = result }
                }
            }
            for _ in 0..<400 where calls.withLock({ $0 }) < 1 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(calls.withLock { $0 } == 1, "control: the Recompute is waiting on its reply")

            // The card closes on the main actor, as ComposeView does.
            if closed { await MainActor.run { ComposeView.cardClosed(recompute: recompute) } }
            release.signal()
            _ = await recompute.value

            let row = try #require(try fixture.row())
            if closed {
                #expect(row.cachedReply == nil && row.replyTextMessage == "Earlier text", "a closed card's Recompute stores nothing")
                #expect(shown.withLock { $0 } == nil, "and shows nothing")
            } else {
                #expect(row.cachedReply == "Recomputed" && row.replyTextMessage == "Recomputed text", "control: stored")
                #expect(shown.withLock { $0 }?.body == "Recomputed", "control: shown in the card")
            }
        }
    }

    @Test("Recomputing for a sender that gets no reply suggests nothing and keeps the stored reply")
    func composeRecomputeFiltered() async throws {
        try await withAIEnabled {
            let fixture = try Fixture(fromAddress: "noreply@example.com", replyTextMessage: "Earlier text")
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let id = fixture.header.id
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET cachedReply = 'Earlier reply' WHERE id = ?", arguments: [id])
            }

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(suggestion == nil)
            #expect(backend.prompts.isEmpty)
            let row = try fixture.row()
            #expect(row?.cachedReply == "Earlier reply")
            #expect(row?.replyTextMessage == "Earlier text")
        }
    }

    @Test("Recomputing for an email with no stored body asks with its snippet")
    func composeRecomputeFromSnippet() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let id = fixture.header.id
            try await fixture.pool.write { db in
                try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [id])
            }

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(suggestion?.body == Self.replyBody)
            let messages = backend.http.recordedCalls().compactMap { call -> String? in
                let json = call.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                // The prompt's variables are fields of the message itself.
                return (json["messages"] as? [[String: Any]])?.first?["message"] as? String
            }
            #expect(messages == [fixture.header.snippet])
        }
    }

    /// THE SYSTEM PROPERTY: Recompute gives the model the email's own text, never the text of an
    /// email attached to it (an attached .eml is another person's email). Control: the email's own
    /// text is there.
    @Test("Recomputing for an email with an attached email asks with the email's own text only")
    func composeRecomputeWithoutTheAttachedEmail() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let id = fixture.header.id
            let html = "<p>Main text</p><div class=\"tm-eml-section\" data-filename=\"attached.eml\"><p>Attached email text</p></div>"
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE messageBody SET htmlContent = ? WHERE id = ?", arguments: [html, id])
            }

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(suggestion?.body == Self.replyBody)
            let messages = backend.http.recordedCalls().compactMap { call -> String? in
                let json = call.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                return (json["messages"] as? [[String: Any]])?.first?["message"] as? String
            }
            #expect(messages.count == 1)
            guard messages.count == 1 else { return }
            #expect(messages[0].contains("Main text"), "control: the email's own text: \(messages[0])")
            #expect(!messages[0].contains("Attached email text"), "the attached email's text: \(messages[0])")
        }
    }

    @Test("A recompute does not store its reply on a different email that took the same address")
    func composeRecomputeReplacedEmail() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            // A UIDVALIDITY reset removed the email compose is replying to, and a different
            // email was synced in at the same folder and UID.
            let original = fixture.header
            try await fixture.pool.write { db in
                _ = try MessageHeader.deleteOne(db, key: original.id)
                var successor = MessageHeader(
                    messageId: original.messageId, subject: "Different email", from: "Other sender",
                    fromAddress: "other@example.com", to: original.to, date: Date(), snippet: "Different email",
                    folderId: original.folderId, accountId: original.accountId, folderPath: original.folderPath,
                    isInInbox: true)
                successor.rfc822MessageId = "different@example.com"
                successor.cachedReply = "The other email's reply"
                successor.replyTextMessage = "The other email's text"
                try successor.insert(db)
            }

            let suggestion = await ComposeView.recomputedReply(
                for: original, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(suggestion == nil, "the AI is never asked about, or shown a reply for, another email")
            #expect(backend.http.recordedCalls().isEmpty, "the model was asked about another email")
            let fetched = try fixture.row()
            let row = try #require(fetched)
            #expect(row.rfc822MessageId == "different@example.com")
            #expect(row.cachedReply == "The other email's reply")
            #expect(row.replyTextMessage == "The other email's text")
        }
    }

    /// Another email at `original`'s address, holding its own AI Suggestion: what a UIDVALIDITY reset
    /// and a resync leave there.
    private static func successor(of original: MessageHeader) -> MessageHeader {
        var successor = MessageHeader(
            messageId: original.messageId, subject: "Different email", from: "Other sender",
            fromAddress: "other@example.com", to: original.to, date: Date(), snippet: "Different email",
            folderId: original.folderId, accountId: original.accountId, folderPath: original.folderPath,
            isInInbox: true)
        successor.rfc822MessageId = "different@example.com"
        successor.cachedReply = "The other email's reply"
        successor.replyTextMessage = "The other email's text"
        return successor
    }

    /// THE SYSTEM PROPERTY (main's `recomputeStoresOnTheEmailTheModelWasToldAbout`): the email the
    /// model is told about is the email its answer is stored on. Compose hands Recompute one email
    /// (`ComposeView.aiReplyEmail`); here it is the email renumbered to another address, as a saved
    /// draft resolves it. The model gets that email's own text and the answer lands on it. The
    /// header held at the old address is refused before the model is asked: the chat view's
    /// stricter rule for a card that holds the old address, listed in the merge's PR.
    @Test("Recompute tells the model about the email it was handed and stores the answer on that same email")
    func composeRecomputeStoresOnTheEmailTheModelWasToldAbout() async throws {
        try await withAIEnabled {
            let fixture = try Fixture()
            let backend = Backend()
            defer { backend.close(); fixture.close() }
            let held = fixture.header
            var renumbered = MessageHeader(
                messageId: "9", subject: "Plans", from: held.from, fromAddress: held.fromAddress, to: held.to,
                date: held.date, snippet: held.snippet, folderId: held.folderId, accountId: held.accountId,
                folderPath: held.folderPath, isInInbox: true)
            renumbered.rfc822MessageId = held.rfc822MessageId
            let renumberedRow = renumbered
            try await fixture.pool.write { db in
                _ = try MessageHeader.deleteOne(db, key: held.id)
                try renumberedRow.insert(db)
                try MessageBody(contentKey: ContentKey(rawValue: renumberedRow.id),
                                htmlContent: "<p>The renumbered email's own text</p>").insert(db)
            }

            let atOldAddress = await ComposeView.recomputedReply(
                for: held, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)
            #expect(atOldAddress == nil)
            #expect(backend.messages.isEmpty, "the model was asked about an address that no longer holds the email")

            let suggestion = await ComposeView.recomputedReply(
                for: renumberedRow, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)
            #expect(suggestion?.body == Self.replyBody)
            let messages = backend.messages
            #expect(messages.count == 1)
            guard messages.count == 1 else { return }
            #expect(messages[0].contains("The renumbered email's own text"), "the model was told about another email: \(messages[0])")
            let fetched = try await fixture.pool.read { db in try MessageHeader.fetchOne(db, key: renumberedRow.id) }
            let stored = try #require(fetched)
            #expect(stored.suggestion == ReplyResult(body: Self.replyBody, textMessage: Self.replyText, changeCommand: Self.replyCommand))
            let oldAddress = try fixture.row()
            #expect(oldAddress == nil, "something was written at the old address")
        }
    }

    /// THE SYSTEM PROPERTY (main's `recomputeDoesNotStoreOnAReplacementSeatedDuringTheModelCall`):
    /// another email seated at the address while the model writes keeps its own suggestion; the
    /// card still shows the answer the user asked for, which was written for the email it holds (#1719). The
    /// original and the replacement hold the SAME stored suggestion, so the whole-value compare alone
    /// would let the write through: only the identity check keeps the answer off the replacement.
    @Test("A different email seated at the address while the model runs keeps its own suggestion",
          arguments: recomputeEpochProviders)
    func composeRecomputeReplacedDuringTheModelCall(provider: AccountProvider) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(provider: provider)
            let shared = ReplyResult(body: "The shared earlier reply", textMessage: "The shared earlier text")
            let id = fixture.header.id
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET cachedReply = ?, replyTextMessage = ? WHERE id = ?",
                               arguments: [shared.body, shared.textMessage, id])
            }
            let seeded = try fixture.row()
            let original = try #require(seeded)
            #expect(original.suggestion == shared)
            var replacement = Self.successor(of: original)
            replacement.cachedReply = shared.body
            replacement.replyTextMessage = shared.textMessage
            let seat = replacement
            let pool = fixture.pool
            let backend = Backend(duringReply: {
                // A UIDVALIDITY reset purges the email and a resync seats another at its address.
                try? pool.write { db in
                    _ = try MessageHeader.deleteOne(db, key: original.id)
                    try seat.insert(db)
                }
            })
            defer { backend.close(); fixture.close() }

            let suggestion = await ComposeView.recomputedReply(
                for: original, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            // Non-vacuity: the model was asked, about the email compose opened for.
            #expect(backend.messages.count == 1)
            #expect(suggestion?.body == Self.replyBody, "the card dropped the answer the user asked for")
            let fetched = try fixture.row()
            let row = try #require(fetched)
            #expect(row.rfc822MessageId == "different@example.com")
            #expect(row.suggestion == shared, "the answer was stored on another email")
        }
    }

    /// The positive control for the test above: with no replacement, the same seeded email takes the
    /// whole answer, so the refusal above is the identity check's and not a compare or write failure.
    @Test("With no replacement, the same seeded email takes the answer", arguments: recomputeEpochProviders)
    func composeRecomputeKeptEmailTakesTheAnswer(provider: AccountProvider) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(provider: provider)
            let id = fixture.header.id
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET cachedReply = ?, replyTextMessage = ? WHERE id = ?",
                               arguments: ["The shared earlier reply", "The shared earlier text", id])
            }
            let seeded = try fixture.row()
            let original = try #require(seeded)
            let backend = Backend()
            defer { backend.close(); fixture.close() }

            let suggestion = await ComposeView.recomputedReply(
                for: original, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(suggestion?.body == Self.replyBody)
            let fetched = try fixture.row()
            let row = try #require(fetched)
            #expect(row.suggestion == ReplyResult(body: Self.replyBody, textMessage: Self.replyText, changeCommand: Self.replyCommand))
        }
    }

    /// THE SYSTEM PROPERTY (main's `recomputeWithoutAnAnswerShowsAndStoresNothing`): a recompute
    /// whose model call gives no reply (an empty body, an answer that cannot be read, a failed call)
    /// shows nothing and leaves the stored suggestion as it was.
    @Test("No answer, an empty answer or a failed model call shows and stores nothing", arguments: RecomputeNoAnswer.allCases)
    func composeRecomputeWithoutAnAnswer(answer: RecomputeNoAnswer) async throws {
        try await withAIEnabled {
            let fixture = try Fixture(replyTextMessage: "Earlier text")
            let backend = Backend(reply: {
                switch answer {
                case .emptyBody: return Backend.streamed(["subject": "Re: Plans", "body": "", "text_message": "Empty"])
                case .unreadable: return Backend.streamed(assistant: "not a reply")
                case .failedCall: return .status(500)
                }
            })
            defer { backend.close(); fixture.close() }
            let id = fixture.header.id
            try await fixture.pool.write { db in
                try db.execute(sql: "UPDATE messageHeader SET cachedReply = 'Earlier reply' WHERE id = ?", arguments: [id])
            }

            let suggestion = await ComposeView.recomputedReply(
                for: fixture.header, account: fixture.account, kbText: "", compositionPrompt: "",
                aiService: backend.service, dbPool: AppDatabase.dbPool)

            #expect(!backend.messages.isEmpty, "precondition: the model was asked")
            #expect(suggestion == nil)
            let row = try fixture.row()
            #expect(row?.suggestion == ReplyResult(body: "Earlier reply", textMessage: "Earlier text"))
        }
    }

    @Test("The extension sends the app's protocol version and returns the summary the app would read")
    func extensionRequest() async throws {
        let seen = Mutex<URLRequest?>(nil)
        let summary = #"{"summary":"\#(Self.blurb)","todos":[],"reminder":{"due_date":null,"due_time":null,"content":null},"text_message":"\#(Self.summaryText)"}"#
        let final = try JSONSerialization.data(withJSONObject: ["assistant": summary])
        let stream = Data(("event: final\ndata: " + String(decoding: final, as: UTF8.self) + "\n\n").utf8)

        // The AI setting is not under test here: the extension reads it as on.
        let response = await BackendNSEClient.$isAIOff.withValue({ false }) {
            await BackendNSEClient.$transport.withValue({ request in
                seen.withLock { $0 = request }
                return (stream, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }) {
                try? await BackendNSEClient.sendCompletions(
                    promptAlias: "system_prompt_summary", variables: BackendNSEClient.Vars([:]),
                    authToken: "synthetic-token", privacy: try PrivacyExchange.fresh(.text))
            }
        }

        let request = try #require(seen.withLock { $0 })
        #expect(request.value(forHTTPHeaderField: "X-Client-Version") == "2.0.3")
        #expect(request.value(forHTTPHeaderField: "X-Client-Version") == BackendClient.clientVersion)
        #expect(request.url?.path == "/completions/chat")
        let parsed = NSEResponseParser.parseSummary(try #require(response?.assistant))
        #expect(parsed.blurb == Self.blurb)
        #expect(parsed.textMessage == Self.summaryText)
    }

}

/// How a recompute's model call gives no reply (`AITextMessageCallerTests.composeRecomputeWithoutAnAnswer`),
/// at file scope: a test trait cannot name a member of the suite it is attached to.
enum RecomputeNoAnswer: CaseIterable, Sendable { case emptyBody, unreadable, failedCall }
