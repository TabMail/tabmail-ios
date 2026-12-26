/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// While the provider of the user's own key limits requests (`byok_rate_limited`), automatic requests with that key wait
/// as long as the provider asks, one goes first afterwards, and nothing the assistant still has to learn is lost
/// (ios#1984, ios#2115). The refusals are the backend's own answers; what refuses is simulated.
@MainActor
@Suite("Own key: automatic requests while its provider limits them", .serialized, .processGlobalState)
struct OwnKeyProviderLimitTests {
    nonisolated static let usage = #""token_usage":{"context_limit":0,"input_tokens":0,"output_tokens":0,"reasoning_tokens":0,"total_tokens":0,"tokens_from_api":false,"usage_percentage":0}"#

    /// The backend's answer when the provider refuses, as its live code writes it.
    nonisolated static func refusal(_ code: String, wait: Int? = nil, notes: Bool = false, tier: String = "background") -> FakeHTTP.CannedResponse {
        let seconds = wait.map { #""retry_after_seconds":\#($0),"# } ?? ""
        return stream(#"{"error":"\#(notes ? "KB refine failed" : "internal_error")","error_code":"\#(code)","error_detail":"{\"type\":\"error\"}",\#(seconds)\#(usage),"byok_routed":true,"byok_provider":"anthropic","byok_tier":"\#(tier)"}"#)
    }

    /// The backend's answer when the provider could not be asked or answered with another error; `code` is nil when its
    /// request to the provider failed.
    nonisolated static func failure(_ code: String?, tier: String = "background") -> FakeHTTP.CannedResponse {
        let named = code.map { #""error_code":"\#($0)","# } ?? ""
        // As the backend answers when a clean-up of the action rules fails: a code and an empty patch, no error.
        let what = code == "byok_other" ? #""assistant":"{\"patch\": \"\"}""# : #""error":"internal_error""#
        return stream(#"{\#(what),\#(named)\#(usage),"byok_routed":true,"byok_provider":"anthropic","byok_tier":"\#(tier)"}"#)
    }

    nonisolated static func answered(_ tier: String = "background") -> FakeHTTP.CannedResponse {
        stream(#"{"assistant":"{\"patch\": \"\"}","byok_routed":true,"byok_provider":"anthropic","byok_tier":"\#(tier)"}"#)
    }

    /// What the model writes for the email's request: its summary, its tag or its prepared reply.
    nonisolated static func written(for body: String, tier: String) -> FakeHTTP.CannedResponse {
        let object: [String: Any] = if body.contains(#""system_prompt_summary""#) {
            ["summary": "Budget wanted", "todos": [String](), "text_message": "Can you send the budget?",
             "reminder": ["due_date": NSNull(), "due_time": NSNull(), "content": NSNull()]]
        } else if body.contains(#""system_prompt_action""#) {
            ["action": "reply"]
        } else {
            ["subject": "Re: Plans", "body": "Here it is.", "text_message": "Here it is."]
        }
        let assistant = String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
        let final: [String: Any] = ["assistant": assistant, "byok_routed": true, "byok_provider": "anthropic", "byok_tier": tier]
        return stream(String(decoding: (try? JSONSerialization.data(withJSONObject: final)) ?? Data(), as: UTF8.self))
    }

    nonisolated static func stream(_ final: String) -> FakeHTTP.CannedResponse {
        .bytes(Data((":" + String(repeating: " ", count: 2048) + "\n\nevent: keepalive\ndata: {}\n\nevent: final\ndata: " + final + "\n\n").utf8),
               contentType: "text/event-stream")
    }

    /// The provider: how it answers now, and when each request came, with its body.
    nonisolated final class Provider: Sendable {
        enum Mode: Sendable { case gives(@Sendable (_ body: String, _ tier: String) -> FakeHTTP.CannedResponse), answers, limits(wait: Int?), rejects, rejectsOnly(String), writes(rejecting: String?), fails(String?), failsFor(String), breaks, holds, holdsThenLimits(wait: Int), holdsThenCutsOff }
        private let mode: Mutex<Mode>
        private let calls = Mutex<[(at: Date, body: String)]>([])
        let gate = DispatchSemaphore(value: 0)
        let http = FakeHTTP.Scenario()

        init(_ mode: Mode) {
            self.mode = Mutex(mode)
            http.register(path: "/completions/chat", method: "POST") { [self] request in
                let body = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                calls.withLock { $0.append((Date(), body)) }
                let notes = body.contains("system_prompt_kb_refine")
                // The backend's own choice (`byok_tier` in its `systemPromptTiers.json`).
                let tier = body.contains(#""system_prompt_compose""#) ? "interactive" : "background"
                switch self.mode.withLock({ $0 }) {
                case .gives(let answer): return answer(body, tier)
                case .answers: return OwnKeyProviderLimitTests.answered(tier)
                case .limits(let wait): return OwnKeyProviderLimitTests.refusal("byok_rate_limited", wait: wait, notes: notes, tier: tier)
                case .rejects: return OwnKeyProviderLimitTests.refusal("byok_key_rejected", notes: notes, tier: tier)
                case .rejectsOnly(let rejected):
                    return tier == rejected ? OwnKeyProviderLimitTests.refusal("byok_key_rejected", notes: notes, tier: tier) : OwnKeyProviderLimitTests.answered(tier)
                case .writes(let rejected):
                    return tier == rejected ? OwnKeyProviderLimitTests.refusal("byok_key_rejected", notes: notes, tier: tier) : OwnKeyProviderLimitTests.written(for: body, tier: tier)
                case .fails(let code): return OwnKeyProviderLimitTests.failure(code, tier: tier)
                case .failsFor(let text):
                    return body.contains(text) ? OwnKeyProviderLimitTests.failure(nil, tier: tier) : OwnKeyProviderLimitTests.answered(tier)
                case .breaks: return .status(503)
                case .holds: return .parked { [self] in gate.wait(); return OwnKeyProviderLimitTests.answered(tier) }
                case .holdsThenLimits(let wait):
                    return .parked { [self] in gate.wait(); return OwnKeyProviderLimitTests.refusal("byok_rate_limited", wait: wait, tier: tier) }
                case .holdsThenCutsOff:
                    return .parked { [self] in
                        gate.wait()
                        return .bytes(Data(#"event: final\#ndata: {"assistant":"Her"#.utf8), contentType: "text/event-stream")
                    }
                }
            }
        }

        func set(_ value: Mode) { mode.withLock { $0 = value } }
        var count: Int { calls.withLock { $0.count } }
        var times: [Date] { calls.withLock { $0.map(\.at) } }
        var bodies: [String] { calls.withLock { $0.map(\.body) } }
        /// How many requests came for a prepared reply, and for anything else.
        var replies: Int { bodies.count { $0.contains(#""system_prompt_compose""#) } }
        var others: Int { count - replies }
        /// Lets every held request, now and later, be answered.
        func release() { set(.answers); for _ in 0..<200 { gate.signal() } }
    }

    /// The user's settings: one key, "model-a" on both tiers unless the interactive one has a model of its own.
    private static func configure(key: String, provider: String = "anthropic", interactiveModel: String = "model-a") throws {
        AIServiceBYOKBundleTests.clearAllBYOK()
        for (tier, model) in [("background", "model-a"), ("interactive", interactiveModel)] {
            UserDefaults.standard.set(provider, forKey: AIService.byokProviderKey(tier: tier))
            UserDefaults.standard.set(model, forKey: AIService.byokModelKey(tier: tier, provider: provider))
        }
        try KeychainHelper.saveBYOK(key, provider: provider)
    }

    private static func bundle(_ key: String, provider: String = "anthropic", model: String = "model-a") -> BYOKConfig {
        BYOKConfig(background: BYOKTierConfig(provider: provider, api_key: key, model: model))
    }

    /// "key-a" with a model for each tier, as `configure(key: "key-a", interactiveModel: "model-b")` sets it.
    private static let twoModels = BYOKConfig(
        background: BYOKTierConfig(provider: "anthropic", api_key: "key-a", model: "model-a"),
        interactive: BYOKTierConfig(provider: "anthropic", api_key: "key-a", model: "model-b"))
    nonisolated static let tiers = ["background", "interactive"]

    private static func request(_ byok: BYOKConfig?) -> CompletionsRequest {
        CompletionsRequest(messages: [], client_timezone: "UTC", disable_tools: nil, web_search_enabled: false, byok: byok)
    }

    private func reached(_ seconds: Double = 20, _ condition: @MainActor () async throws -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    private func arrives(_ condition: @MainActor () async throws -> Bool) async throws {
        let arrived = try await reached(20, condition)
        try #require(arrived)
    }

    private struct Env {
        let pool: DatabasePool
        let provider: Provider
        let limits: AIRequestLimits
        /// Above 0, the client sends nothing more.
        let ended: Counter
        let service: AIService
        let backend: BackendClient
    }

    /// The app's database, the configured own key "key-a", and a client whose backend is `Provider`.
    private func withEnv(_ mode: Provider.Mode, probed: @escaping @Sendable () -> Void = {},
                         _ body: @MainActor (Env) async throws -> Void) async throws {
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
        let connected = NetworkMonitor.checkConnected()
        NetworkMonitor.setConnectedForTesting(true)
        defer { NetworkMonitor.setConnectedForTesting(connected) }
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer { InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory) }
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        try Self.configure(key: "key-a")
        defer { AIServiceBYOKBundleTests.clearAllBYOK() }
        let provider = Provider(mode)
        defer { provider.release(); provider.http.close() }
        let limits = AIRequestLimits()
        let ended = Counter()
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { ended.value > 0 }, limits: limits, needsSignIn: false)
        let service = AIService(backendClient: backend, peerProbe: { _ in probed(); return nil })
        try await body(Env(pool: pool, provider: provider, limits: limits, ended: ended, service: service, backend: backend))
    }

    /// The mail queue with `emails` waiting, not started; the first one's subject is `first`.
    private func withMailQueue(_ env: Env, emails: Int, first: String = "Plans", deviceSync: @escaping @Sendable () -> Bool = { false },
                               whenDrained: @escaping @Sendable () async -> Void = {}, _ body: @MainActor (ActiveAIQueue) async throws -> Void) async throws {
        _ = try FolderEpochTestFixture.makeAccount(id: "limit", provider: .gmail, pool: env.pool)
        try FolderEpochTestFixture.insertFolder(accountId: "limit", path: "INBOX", role: .inbox, pool: env.pool)
        let queue = ActiveAIQueue(limits: env.limits, deviceSyncConnected: deviceSync, whenDrained: whenDrained)
        await queue.setDispatchSuppressedForTesting(true)
        for number in 0..<emails { _ = try await addEmail(env, queue, subject: number == 0 ? first : "Plans") }
        let result: Result<Void, any Error>
        do { try await body(queue); result = .success(()) } catch { result = .failure(error) }
        // Jobs still running send nothing more, so none meets the closed session.
        env.ended.add()
        env.provider.release()
        await queue.cancelAllInFlight()
        await queue.clearForTesting()
        try? await Task.sleep(for: .seconds(1))
        let ids = try await env.pool.read { try String.fetchAll($0, sql: "SELECT id FROM messageHeader") }
        try? await SearchIndex.shared.removeMessages(contentKeys: ids.map(ContentKey.init(rawValue:)))
        try result.get()
    }

    /// A new email in the Inbox, waiting for its AI results. Returns its id.
    private func addEmail(_ env: Env, _ queue: ActiveAIQueue, subject: String) async throws -> String {
        let id = UUID().uuidString
        var header = MessageHeader(
            messageId: "limit-\(id)", subject: subject, from: "Sender", fromAddress: "sender@example.com",
            to: "other@example.com", date: Date(), snippet: "", folderId: "limit:INBOX",
            accountId: "limit", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<\(id)@example.com>"
        header.headerComplete = true
        header.bodyComplete = true
        let seeded = header
        try await env.pool.write { try seeded.insert($0) }
        try await ChatSummaryExecutionTests.index(seeded, body: "Can you send the budget?")
        await queue.enqueue(headerId: seeded.id, accountId: "limit", windowExempt: true)
        return seeded.id
    }

    // MARK: - The mail queue

    @Test("with 40 emails waiting, nothing is asked before the provider's wait is over, then one request goes first, and the rest only once it is answered",
          .timeLimit(.minutes(2)))
    func oneGoesFirstAfterTheWait() async throws {
        let started = Counter()
        try await withEnv(.limits(wait: 4), probed: { started.add() }) { env in
            try await withMailQueue(env, emails: 40) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count > 0 }
                try await Task.sleep(for: .seconds(2))
                let burst = env.provider.count
                #expect(burst <= SyncConfig.maxConcurrentLLMCalls, "only what was out before the first refusal: \(burst)")

                let jobs = started.value
                // Refused again: one request, not all of them.
                try await arrives { env.provider.count > burst }
                env.provider.set(.holds)
                try await Task.sleep(for: .seconds(2))
                #expect(env.provider.count == burst + 1, "asked after the wait: \(env.provider.count - burst)")
                #expect(started.value - jobs <= 3, "jobs started only to be refused: \(started.value - jobs)")
                // Answered this time: until then it is the only one.
                try await arrives { env.provider.count > burst + 1 }
                try await Task.sleep(for: .seconds(2))
                #expect(env.provider.count == burst + 2, "asked while the first one was out: \(env.provider.count - burst - 1)")
                let times = env.provider.times
                try #require(times.count >= burst + 2)
                #expect(times[burst].timeIntervalSince(times[burst - 1]) >= 3.9)
                #expect(times[burst + 1].timeIntervalSince(times[burst]) >= 3.9)

                env.provider.release()
                let rest = try await reached { env.provider.count >= burst + 2 + 20 }
                #expect(rest, "asked after the answer: \(env.provider.count - burst - 2)")
            }
        }
    }

    enum Change: String, CaseIterable, Sendable { case anotherKey, anotherProvider, tabMailsModels }

    @Test("the wait belongs to the key: another key, another provider or TabMail's own models end it at once",
          .timeLimit(.minutes(1)), arguments: Change.allCases)
    func anotherKeyEndsTheWait(change: Change) async throws {
        try await withEnv(.limits(wait: 3000)) { env in
            try await withMailQueue(env, emails: 1) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count > 0 }
                try await Task.sleep(for: .seconds(3))
                let asked = env.provider.count
                #expect(env.provider.bodies.allSatisfy { $0.contains("key-a") }, "control: the configured key is sent")
                env.provider.set(.answers)
                await queue.repopulateFromDatabase()
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == asked, "the same key still waits")

                switch change {
                case .anotherKey: try Self.configure(key: "key-b")
                case .anotherProvider: try Self.configure(key: "key-a", provider: "openai")
                case .tabMailsModels: AIServiceBYOKBundleTests.clearAllBYOK()
                }
                // What leaving Settings > API Keys runs.
                await queue.repopulateFromDatabase()
                let asksAgain = try await reached(5) { env.provider.count > asked }
                #expect(asksAgain)
            }
        }
    }

    @Test("a request already out keeps the key it started with, and its refusal holds only that key")
    func aRunningRequestKeepsItsKey() async throws {
        try await withEnv(.holdsThenLimits(wait: 600)) { env in
            let running = Task {
                try await AIRequestLimits.$queueJob.withValue(true) { try await env.backend.sendCompletions(Self.request(nil), privacy: nil) }
            }
            try await arrives { env.provider.count == 1 }
            try Self.configure(key: "key-b")
            env.provider.gate.signal()
            _ = try await running.value
            guard case .held(until: .some) = env.limits.providerTurn(Self.bundle("key-a")) else {
                Issue.record("the refusal is not on the key the request carried")
                return
            }
            #expect(env.limits.providerTurn(AIService.shared.byokBundle) == .open)
        }
    }

    @Test("the wait goes by the clock: after the app was away, nothing goes out before its end and one request right after",
          .timeLimit(.minutes(1)))
    func theWaitGoesByTheClock() async throws {
        try await withEnv(.limits(wait: 6)) { env in
            try await withMailQueue(env, emails: 5) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count > 0 }
                try await Task.sleep(for: .seconds(1))
                let asked = env.provider.count
                let last = try #require(env.provider.times.last)
                // A return to the app: everything the queue had scheduled is gone.
                await queue.cancelAllInFlight()
                await queue.repopulateFromDatabase()
                await queue.cancelAllInFlight()
                #expect(env.provider.count == asked, "nothing before the wait is over")
                env.provider.set(.holds)
                try await Task.sleep(for: .seconds(max(0, 7 - Date().timeIntervalSince(last))))
                #expect(env.provider.count == asked, "control: no timer of the queue is left")
                await queue.repopulateFromDatabase()
                let goes = try await reached(5) { env.provider.count > asked }
                #expect(goes)
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == asked + 1)
            }
        }
    }

    @Test("a limit holds only the jobs that run on its key: the replies on the interactive one, all others on the background one; with one key for both it holds all, and no held job is started or fails",
          .timeLimit(.minutes(1)), arguments: ["background", "interactive", "one key for both"])
    func aLimitHoldsOnlyItsOwnJobs(limited: String) async throws {
        let started = Counter()
        let failed = Counter()
        let observer = NotificationCenter.default.addObserver(forName: .aiDidFailForMessage, object: nil, queue: nil) { note in
            if (note.object as? String)?.hasPrefix("limit:") == true { failed.add() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await withEnv(.answers, probed: { started.add() }) { env in
            let both = limited == "one key for both"
            try Self.configure(key: "key-a", interactiveModel: both ? "model-a" : "model-b")
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: both ? "background" : limited, byok: AIService.shared.byokBundle, retryAfter: 600)
            try await withMailQueue(env, emails: 5) { queue in
                await queue.launchForTesting(aiService: env.service)
                if !both { try await arrives { (limited == "background" ? env.provider.replies : env.provider.others) >= 5 } }
                try await Task.sleep(for: .seconds(2))
                if limited != "interactive" { #expect(env.provider.others == 0, "sent on the limited background key: \(env.provider.others)") }
                if limited != "background" { #expect(env.provider.replies == 0, "sent on the limited interactive key: \(env.provider.replies)") }
                if both { #expect(started.value == 0, "jobs started: \(started.value)") }
                if limited != "interactive" { #expect(failed.value == 0, "summaries reported as failed: \(failed.value)") }
                let queued = await queue.queuedJobsForTesting
                for type in [ActiveAIQueue.AIJob.JobType.summary, .reply] where both || type.byokTier == limited {
                    #expect(queued.count { $0.jobType == type } == 5, "still waiting: \(type)")
                }
            }
        }
    }

    @Test("a rejected key holds only the jobs that run on it: a rejected writing key the prepared replies, a rejected background key all others",
          .timeLimit(.minutes(1)), arguments: tiers)
    func aRejectedKeyHoldsOnlyItsOwnJobs(rejected: String) async throws {
        try await withEnv(.rejectsOnly(rejected)) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            let byok = try #require(AIService.shared.byokBundle)
            // What the user started is answered with the rejection.
            let prompt = rejected == "interactive" ? "system_prompt_compose" : "system_prompt_summary"
            let asked = CompletionsRequest(
                messages: [CompletionsMessage(role: "system", content: prompt, vars: [:])],
                client_timezone: "UTC", disable_tools: nil, web_search_enabled: false, byok: byok)
            let answer = try await env.backend.sendCompletions(asked, privacy: nil)
            try #require(answer.error_code == "byok_key_rejected" && answer.byok_tier == rejected, "control")
            try #require(env.provider.count == 1, "control")
            try await withMailQueue(env, emails: 5) { queue in
                await queue.launchForTesting(aiService: env.service)
                let own = { rejected == "interactive" ? env.provider.replies : env.provider.others }
                let others = { rejected == "interactive" ? env.provider.others : env.provider.replies }
                let went = try await reached(10) { others() >= 5 }
                #expect(went, "requests on the good key for five new emails: \(others())")
                try await Task.sleep(for: .seconds(2))
                #expect(own() == 1, "asked again on the rejected key: \(own() - 1)")
            }
        }
    }

    @Test("an email whose part on the rejected key was left out gets that part, and no other again, once the key works; until then the queue is done each time and new mail's reminders come",
          .timeLimit(.minutes(1)), arguments: tiers)
    func onlyTheMissingPartComesLater(rejected: String) async throws {
        let drained = Counter()
        try await withEnv(.writes(rejecting: rejected)) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            let asks = { @Sendable (_ tier: String) in tier == "interactive" ? env.provider.replies : env.provider.others }
            let good = rejected == "interactive" ? "background" : "interactive"
            // How many emails have the part each key writes.
            func written(_ tier: String) async throws -> Int {
                try await env.pool.read { db in
                    let all = try MessageHeader.fetchAll(db)
                    return tier == "interactive" ? all.count { $0.cachedReply != nil } : all.count { $0.summaryBlurb != nil && $0.actionTag != nil }
                }
            }
            try await withMailQueue(env, emails: 3, whenDrained: { drained.add() }) { queue in
                await queue.launchForTesting(aiService: env.service)
                let goes = try await reached(10) { try await written(good) == 3 && drained.value > 0 }
                let (there, missing) = (try await written(good), try await written(rejected))
                #expect(goes, "written on the good key: \(there) of 3, the queue was done \(drained.value) times")
                #expect(missing == 0, "control")
                #expect(await queue.isIdle)
                let asked = asks(good)

                // The key works again, and what leaving Settings > API Keys runs.
                env.provider.set(.writes(rejecting: nil))
                env.limits.clearBYOKRejections()
                await queue.repopulateFromDatabase()
                let complete = try await reached(10) { try await written(rejected) == 3 }
                #expect(complete, "the missing parts are written once the key works")
                try await Task.sleep(for: .seconds(1))
                #expect(asks(good) == asked, "asked again for what was there: \(asks(good) - asked)")
            }
        }
    }

    @Test("an email shows no work for the part its rejected key pauses, also at a sync start; once the key works the work shows again and the part comes",
          .timeLimit(.minutes(1)), arguments: tiers)
    func aPausedPartShowsNoWork(rejected: String) async throws {
        try await withEnv(.writes(rejecting: rejected)) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1) { queue in
                let id = try #require(try await env.pool.read { try MessageHeader.fetchOne($0)?.id })
                func row(_ email: String? = nil) async throws -> MessageHeader {
                    let key = email ?? id
                    return try #require(try await env.pool.read { try MessageHeader.fetchOne($0, key: key) })
                }
                func hasTheOthers(_ row: MessageHeader) -> Bool {
                    rejected == "interactive" ? row.summaryBlurb != nil && row.actionTag != nil : row.cachedReply != nil
                }
                // The inbox row's rule, as the chat asks it. The rejected Light key leaves an email its reply, so the tag alone is asked.
                func working(_ row: MessageHeader, _ givenUp: AIGivenUp) -> Bool {
                    AIWorkingRule.isWorking(tagged: row.actionTag != nil || givenUp.tags.contains(row.id),
                                            replyProcessed: ActiveAIQueue.replyDone(row, forChat: false) || givenUp.replies.contains(row.id),
                                            inInbox: true, aiSourceEnabled: true, subscribed: true)
                }
                let changes = ArchiveAISummaryTests.DataChangeRecorder()
                // Another email's answers can't be read: that stays so, whatever the key does.
                queue.tellGivenUp(ActiveAIQueue.AIJob(headerId: "unreadable", accountId: "limit", jobType: .reply))
                let over = queue.givenUp
                await queue.launchForTesting(aiService: env.service)
                try await arrives { let now = try await row(); return await queue.isIdle && hasTheOthers(now) }
                let paused = try await row()
                #expect(working(paused, AIGivenUp()), "control: the part is missing")
                #expect(!working(paused, queue.givenUp), "paused")
                #expect(changes.ids.contains(id))
                let quiet = ArchiveAISummaryTests.DataChangeRecorder()
                await queue.repopulateFromDatabase()
                try await arrives { await queue.isIdle }
                #expect(!working(paused, queue.givenUp) && quiet.ids.isEmpty, "a sync start")
                #expect(queue.givenUp.replies.contains("unreadable"))
                // The other key answers for a new email.
                let new = try await addEmail(env, queue, subject: "Plans")
                await queue.repopulateFromDatabase()
                try await arrives { let now = try await row(new); return await queue.isIdle && hasTheOthers(now) }
                #expect(!working(paused, queue.givenUp) && !quiet.ids.contains(id), "a new email's answers")

                // The key works again, and what leaving Settings > API Keys runs. The answer takes its time.
                env.provider.set(.holds)
                env.limits.clearBYOKRejections()
                let resumed = ArchiveAISummaryTests.DataChangeRecorder()
                await queue.repopulateFromDatabase()
                let asked = try await reached(10) { working(paused, queue.givenUp) && resumed.ids.contains(id) }
                #expect(asked, "asked for again")
                let left = try await reached(10) { queue.givenUp == over }
                #expect(left, "the paused emails alone")
                await queue.cancelAllInFlight()
                env.provider.set(.writes(rejecting: nil))
                await queue.repopulateFromDatabase()
                let complete = try await reached(10) { let now = try await row(); return now.actionTag != nil && now.cachedReply != nil }
                #expect(complete)
            }
        }
    }

    @Test("AI turned on again while the key stays rejected leaves its part paused, and the email without work", .timeLimit(.minutes(1)))
    func aPausedPartStaysPausedWhenAIIsTurnedOn() async throws {
        try await withEnv(.writes(rejecting: "interactive")) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1) { queue in
                let id = try #require(try await env.pool.read { try MessageHeader.fetchOne($0)?.id })
                await queue.launchForTesting(aiService: env.service)
                try await arrives { await queue.isIdle && queue.givenUp.replies.contains(id) }
                await queue.aiReenabled(chatViewActive: false)
                try await arrives { await queue.isIdle }
                #expect(queue.givenUp.replies.contains(id))
            }
        }
    }

    @Test("while a key stays rejected nothing repeats for an email whose other part is there: left alone, at a sync start, a return and a relaunch the working key is asked nothing more, also with Device Sync",
          .timeLimit(.minutes(1)), arguments: tiers, [false, true])
    func aRejectedKeyRepeatsNothing(rejected: String, deviceSync: Bool) async throws {
        let read = Counter()
        try await withEnv(.writes(rejecting: rejected), probed: { read.add() }) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            let provider = env.provider
            let good = { @Sendable () -> Int in rejected == "interactive" ? provider.others : provider.replies }
            try await withMailQueue(env, emails: 3, deviceSync: { deviceSync }) { queue in
                func isWritten() async throws -> Bool {
                    try await env.pool.read { db in
                        try MessageHeader.fetchAll(db).allSatisfy {
                            rejected == "interactive" ? $0.summaryBlurb != nil && $0.actionTag != nil : $0.cachedReply != nil
                        }
                    }
                }
                func staysQuiet(_ when: String) async throws {
                    let (sent, reads) = (provider.count, read.value)
                    try await Task.sleep(for: .seconds(2))
                    #expect(provider.count == sent, "\(when): \(provider.count - sent) requests")
                    // With Device Sync the other devices are asked for the missing part, as with AI off.
                    if !deviceSync {
                        #expect(read.value == reads, "\(when): \(read.value - reads) emails read")
                        #expect(await queue.isIdle, "\(when)")
                    }
                }
                await queue.launchForTesting(aiService: env.service)
                try await arrives { try await isWritten() }
                try await Task.sleep(for: .seconds(1))
                let asked = good()
                try #require(asked > 0 && provider.count > asked, "control: both keys were asked")
                try await staysQuiet("left alone")
                await queue.repopulateFromDatabase()
                try await staysQuiet("a sync start")
                await queue.cancelAllInFlight()
                await queue.repopulateFromDatabase()
                try await staysQuiet("a return after a freeze")

                // A relaunch forgets the rejection, so the rejected key is asked again; the other one is not.
                await queue.cancelAllInFlight()
                await queue.clearForTesting()
                env.limits.clearBYOKRejections()
                let before = provider.count
                let relaunched = ActiveAIQueue(limits: env.limits, deviceSyncConnected: { deviceSync }, whenDrained: {})
                await relaunched.setDispatchSuppressedForTesting(true)
                await relaunched.launchForTesting(aiService: env.service)
                await relaunched.repopulateFromDatabase()
                let found = try await reached(10) { provider.count > before }
                try await Task.sleep(for: .seconds(2))
                #expect(found, "control: the relaunched queue finds the emails")
                #expect(good() == asked, "after a relaunch: \(good() - asked) more")
                await relaunched.cancelAllInFlight()
                await relaunched.clearForTesting()
            }
        }
    }

    @Test("with both keys rejected nothing goes out, no job stays or fails, and each email's views are told once it shows no work", .timeLimit(.minutes(1)))
    func bothRejectedKeysHoldEverything() async throws {
        let started = Counter()
        try await withEnv(.answers, probed: { started.add() }) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            for tier in Self.tiers { env.limits.noteAnswer(errorCode: "byok_key_rejected", tier: tier, byok: AIService.shared.byokBundle) }
            try await withMailQueue(env, emails: 5) { queue in
                let ids = try await env.pool.read { try String.fetchSet($0, sql: "SELECT id FROM messageHeader") }
                // What a view reads when it is told of a change. No key answers, so nothing else is announced.
                let told = Mutex<[String: AIGivenUp]>([:])
                let observer = NotificationCenter.default.addObserver(forName: .messageDataDidChange, object: nil, queue: nil) { note in
                    guard let id = note.object as? String else { return }
                    told.withLock { $0[id] = queue.givenUp }
                }
                defer { NotificationCenter.default.removeObserver(observer) }
                await queue.launchForTesting(aiService: env.service)
                try await Task.sleep(for: .seconds(2))
                #expect(env.provider.count == 0)
                #expect(started.value == 0)
                #expect(await queue.isIdle)
                let views = told.withLock { $0 }
                #expect(Set(views.keys) == ids && ids.count == 5)
                for (id, givenUp) in views {
                    #expect(givenUp.tags.contains(id) && givenUp.texts.contains(id) && givenUp.replies.contains(id))
                }
            }
        }
    }

    @Test("a request already out when its key is rejected is not sent a second time once the user has been to Settings > API Keys", .timeLimit(.minutes(1)))
    func aRequestAlreadyOutIsNotAskedTwice() async throws {
        try await withEnv(.holds) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count == 2 }
                env.limits.noteAnswer(errorCode: "byok_key_rejected", tier: "background", byok: AIService.shared.byokBundle)
                await queue.launchCandidatesForTesting()
                env.limits.clearBYOKRejections()
                await queue.repopulateFromDatabase()
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == 2)
            }
        }
    }

    private nonisolated static func writeSummaryAndTag(_ env: Env) async throws {
        try await env.pool.write { try $0.execute(sql: "UPDATE messageHeader SET summaryBlurb = 'Budget wanted', actionTag = 'reply'") }
    }

    private nonisolated static func reject(_ tier: String, _ env: Env) {
        env.limits.noteAnswer(errorCode: "byok_key_rejected", tier: tier, byok: AIService.shared.byokBundle)
    }

    @Test("jobs of a rejected key that were kept for Device Sync are dropped once it is gone, and the queue is done then: new mail's reminders come")
    func aLaunchThatDropsTheLastJobsEndsTheQueue() async throws {
        let drained = Counter(), disconnected = Counter()
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1, deviceSync: { disconnected.value == 0 }, whenDrained: { drained.add() }) { queue in
                Self.reject("interactive", env)
                let jobs = await queue.takePendingIntoFlightForTesting()
                try await Self.writeSummaryAndTag(env)
                for job in jobs { await queue.finishInFlightWithNotificationsOffForTesting(job) }
                let kept = await queue.queuedJobsForTesting
                try #require(kept.map(\.jobType) == [.reply] && drained.value == 0, "control: the reply waits while Device Sync is connected")

                disconnected.add()
                await queue.launchCandidatesForTesting()
                try await arrives { drained.value > 0 }
                try await Task.sleep(for: .seconds(2))
                #expect(drained.value == 1)
                #expect(await queue.isIdle)
            }
        }
    }

    @Test("a launch that drops only the rejected key's jobs does not end the queue's work, neither while the others wait nor while they run; that comes once, after them")
    func aLaunchThatDropsSomeJobsDoesNotEndTheQueue() async throws {
        let drained = Counter()
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1, whenDrained: { drained.add() }) { queue in
                Self.reject("interactive", env)
                let before = await queue.queuedJobsForTesting
                let reply = try #require(before.first { $0.jobType == .reply })
                await queue.launchCandidatesForTesting()
                let waiting = await queue.queuedJobsForTesting
                try #require(!waiting.isEmpty && !waiting.contains(reply), "control: only the reply is dropped")
                try await Task.sleep(for: .milliseconds(300))
                #expect(drained.value == 0, "ended while the other jobs wait")

                var running = await queue.takePendingIntoFlightForTesting()
                await queue.enqueue(headerId: reply.headerId, accountId: reply.accountId, windowExempt: true)
                let offered = await queue.queuedJobsForTesting
                try #require(offered.contains(reply), "control: the reply waits again beside the running jobs")
                await queue.launchCandidatesForTesting()
                let left = await queue.queuedJobsForTesting
                try #require(!left.contains(reply), "control: it is dropped again")
                try await Task.sleep(for: .milliseconds(300))
                #expect(drained.value == 0, "ended while the other jobs run")

                try await Self.writeSummaryAndTag(env)
                for _ in 0..<5 {
                    for job in running { await queue.finishInFlightWithNotificationsOffForTesting(job) }
                    running = await queue.takePendingIntoFlightForTesting()
                }
                #expect(drained.value == 1)
                #expect(await queue.isIdle)
            }
        }
    }

    @Test("an email that misses only what the rejected key writes does not keep the queue from being done, once per round of work")
    func whatTheRefillFindsForARejectedKeyDoesNotHoldTheQueue() async throws {
        let drained = Counter()
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1, whenDrained: { drained.add() }) { queue in
                Self.reject("interactive", env)
                try await Self.writeSummaryAndTag(env)
                // The refill also offers the tag, which is there: a second round.
                for _ in 0..<5 {
                    for job in await queue.takePendingIntoFlightForTesting() { await queue.finishInFlightWithNotificationsOffForTesting(job) }
                }
                #expect(drained.value == 1)
                #expect(await queue.isIdle)
            }
        }
    }

    /// The model writes `answer` for the part asked with `prompt`, and every other part as it should.
    private static func unreadable(_ prompt: String, _ answer: String) -> Provider.Mode {
        .gives { body, tier in
            guard body.contains("\"\(prompt)\"") else { return written(for: body, tier: tier) }
            let final: [String: Any] = ["assistant": answer, "byok_routed": true, "byok_provider": "anthropic", "byok_tier": tier]
            return stream(String(decoding: (try? JSONSerialization.data(withJSONObject: final)) ?? Data(), as: UTF8.self))
        }
    }

    @Test("an answer that came but can't be read is asked for once: not again by itself, at a sync start or at a return; the other parts are written, no work is shown, and AI turned on again asks once more",
          .timeLimit(.minutes(1)), arguments: [
              ("system_prompt_summary", ""), ("system_prompt_summary", #"{"summary":"","todos":[]}"#), ("system_prompt_action", ""),
              ("system_prompt_action", #"{"action":"follow up"}"#), ("system_prompt_compose", ""), ("system_prompt_compose", "Here it is."),
              ("system_prompt_compose", #"{"subject":"Re: Plans"}"#)])
    func anUnreadableAnswerIsAskedForOnce(prompt: String, answer: String) async throws {
        try await withEnv(Self.unreadable(prompt, answer)) { env in
            let provider = env.provider
            let asked = { @Sendable () -> Int in provider.bodies.count { $0.contains("\"\(prompt)\"") } }
            try await withMailQueue(env, emails: 1) { queue in
                func row() async throws -> MessageHeader { try #require(try await env.pool.read { try MessageHeader.fetchOne($0) }) }
                func parts(_ row: MessageHeader) -> [Bool] { [row.summaryBlurb != nil, row.actionTag != nil, row.cachedReply != nil] }
                // A tag is chosen from the summary, so without one there is none.
                let expected = switch prompt {
                case "system_prompt_summary": [false, false, true]
                case "system_prompt_action": [true, false, true]
                default: [true, true, false]
                }
                await queue.launchForTesting(aiService: env.service)
                try await arrives { let now = try await row(); return asked() > 0 && parts(now) == expected }
                try await Task.sleep(for: .milliseconds(3500))
                #expect(asked() == 1, "left alone: \(asked())")
                await queue.repopulateFromDatabase()
                try await Task.sleep(for: .milliseconds(1500))
                #expect(asked() == 1, "a sync start: \(asked())")
                await queue.cancelAllInFlight()
                await queue.repopulateFromDatabase()
                try await Task.sleep(for: .milliseconds(2500))
                #expect(asked() == 1, "a return: \(asked())")
                let now = try await row()
                #expect(parts(now) == expected)
                #expect(await queue.isIdle)
                let id = now.id
                let isReply = prompt == "system_prompt_compose"
                #expect(queue.givenUp.tags.contains(id) == !isReply)
                #expect(queue.givenUp.texts.contains(id) == (prompt == "system_prompt_summary"))
                #expect(queue.givenUp.replies.contains(id) == isReply)

                provider.set(.writes(rejecting: nil))
                await queue.aiReenabled(chatViewActive: false)
                let complete = try await reached(10) { parts(try await row()) == [true, true, true] }
                #expect(complete, "AI turned on again asks for it once more")
                #expect(queue.givenUp == AIGivenUp())
            }
        }
    }

    @Test("a chat text that can't be read does not end the tag of an email that has its summary", .timeLimit(.minutes(1)))
    func aStoredSummaryKeepsItsTag() async throws {
        try await withEnv(Self.unreadable("system_prompt_summary", "")) { env in
            try await withMailQueue(env, emails: 1) { queue in
                let id = try await env.pool.write { db in
                    var row = try #require(try MessageHeader.fetchOne(db))
                    row.summaryBlurb = "Budget wanted"
                    try row.update(db)
                    return row.id
                }
                _ = await queue.admitOrUpgrade(ActiveAIQueue.AIJob(
                    headerId: id, accountId: "limit", jobType: .summary, windowExempt: true, forChat: true))
                await queue.launchForTesting(aiService: env.service)
                try await arrives { queue.givenUp.texts.contains(id) }
                #expect(queue.givenUp.tags.isEmpty)
                let ended = await queue.unreadableJobs.map(\.jobType)
                #expect(ended == [.summary])
            }
        }
    }

    @Test("every part given up tells the shown email to look again, and so does AI turned on again", .timeLimit(.minutes(1)))
    func givingUpIsAnnounced() async throws {
        let nothing = Provider.Mode.gives { _, tier in
            Self.stream(#"{"assistant":"","byok_routed":true,"byok_provider":"anthropic","byok_tier":"\#(tier)"}"#)
        }
        try await withEnv(nothing) { env in
            try await withMailQueue(env, emails: 1) { queue in
                let id = try #require(try await env.pool.read { try MessageHeader.fetchOne($0)?.id })
                // No part is written here, so only the ends of the jobs can post.
                let ends = ArchiveAISummaryTests.DataChangeRecorder()
                await queue.launchForTesting(aiService: env.service)
                try await arrives { queue.givenUp.texts.contains(id) && queue.givenUp.replies.contains(id) }
                try await arrives { ends.ids.count { $0 == id } >= 2 }

                env.provider.set(.holds)
                let again = ArchiveAISummaryTests.DataChangeRecorder()
                await queue.aiReenabled(chatViewActive: false)
                #expect(again.ids == [id], "AI turned on again")
                #expect(queue.givenUp == AIGivenUp())
            }
        }
    }

    /// An error line without a code, beside an empty text.
    nonisolated static let failsWithAText = Provider.Mode.gives { _, tier in
        stream(#"{"assistant":"","error":"internal_error",\#(usage),"byok_routed":true,"byok_provider":"anthropic","byok_tier":"\#(tier)"}"#)
    }

    @Test("a request that got no answer is asked again: the provider fails, with and without a code or beside an empty text, or the server does",
          .timeLimit(.minutes(1)), arguments: [Provider.Mode.fails(nil), .fails("byok_other"), failsWithAText, .breaks])
    func noAnswerIsAskedAgain(_ mode: Provider.Mode) async throws {
        try await withEnv(mode) { env in
            let provider = env.provider
            try await withMailQueue(env, emails: 1) { queue in
                await queue.launchForTesting(aiService: env.service)
                for prompt in ["system_prompt_summary", "system_prompt_compose"] {
                    let again = try await reached(10) { provider.bodies.count { $0.contains("\"\(prompt)\"") } > 1 }
                    #expect(again, "\(prompt)")
                }
                #expect(await queue.unreadableJobs.isEmpty)
            }
        }
    }

    @Test("an opened email keeps its summary when its tag can't be read")
    func anUnreadableTagKeepsTheSummary() async throws {
        try await withEnv(Self.unreadable("system_prompt_action", "")) { env in
            let none = PrivacyEncodedText(text: "", values: .empty)
            let result = try await env.service.process(
                messageId: "opened", rfc822MessageId: nil, accountEmail: "me@example.com", subject: "Plans", from: "Sender",
                fromAddress: "sender@example.com", date: Date(), bodyText: "Can you send the budget?", htmlContent: nil,
                hasExistingAction: false, userName: "Me", kbText: none, actionPrompt: none, recipientStatus: "", isSentByUser: false)
            let (summary, action, _) = try #require(result)
            #expect(summary.blurb == "Budget wanted")
            #expect(action == nil)
            #expect(env.provider.count == 2, "control: both were asked")
        }
    }

    @Test("a job dropped for a rejected key starts without its old pause once the key works")
    func aDroppedJobLosesItsPause() async throws {
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1) { queue in
                let first = await queue.takePendingIntoFlightForTesting()
                let reply = try #require(first.first { $0.jobType == .reply })
                for job in first { await queue.finishInFlightWithNotificationsOffForTesting(job) }
                let paused = await queue.nextTryForTesting(reply)
                try #require(paused != nil, "control: it failed and waits")
                Self.reject("interactive", env)
                await queue.launchCandidatesForTesting()
                let left = await queue.nextTryForTesting(reply)
                #expect(left == nil)

                env.limits.clearBYOKRejections()
                await queue.enqueue(headerId: reply.headerId, accountId: reply.accountId, windowExempt: true)
                let again = await queue.takePendingIntoFlightForTesting()
                try #require(again.contains(reply), "control: it is found again")
                await queue.finishInFlightWithNotificationsOffForTesting(reply)
                let next = try #require(await queue.nextTryForTesting(reply))
                #expect(next.timeIntervalSinceNow < 1.5, "the first pause again, 1 second")
            }
        }
    }

    @Test("a chat's request that waits for the same job already running goes with it when the key is rejected, and the queue is done at once")
    func aChatRequestOnARejectedKeyDoesNotHoldTheQueue() async throws {
        let drained = Counter()
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            try await withMailQueue(env, emails: 1, whenDrained: { drained.add() }) { queue in
                let stored = try await env.pool.read { try MessageHeader.fetchOne($0) }
                let email = try #require(stored)
                let running = await queue.takePendingIntoFlightForTesting()
                await queue.enqueueChatSummaries([email], newestId: email.id, requestBodies: { _ in })
                let queued = await queue.queuedJobsForTesting
                try #require(queued.allSatisfy { !$0.forChat }, "control: the chat's requests wait for the running jobs")
                for tier in Self.tiers { Self.reject(tier, env) }
                for job in running { await queue.finishInFlightWithNotificationsOffForTesting(job) }
                #expect(drained.value == 1)
                #expect(await queue.isIdle)
            }
        }
    }

    @Test("one key with two models: with one model rejected, the other is asked once itself before it is held", .timeLimit(.minutes(1)), arguments: tiers)
    func theOtherModelIsAskedOnceItself(rejected: String) async throws {
        try await withEnv(.rejects) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            env.limits.noteAnswer(errorCode: "byok_key_rejected", tier: rejected, byok: AIService.shared.byokBundle)
            try await withMailQueue(env, emails: 1) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count > 0 }
                try await Task.sleep(for: .seconds(3))
                #expect(env.provider.count == 1)
                #expect(env.provider.replies == (rejected == "interactive" ? 0 : 1))
                #expect(await queue.isIdle)
            }
        }
    }

    @Test("Settings > API Keys names the rejected key and what it pauses; with both rejected, or one model for both, all automatic AI")
    func theLineNamesTheRejectedKey() {
        let end = " until you change the key or the model, or fix it with the provider and come back here."
        let light = "The API key for your Light model was rejected by its provider. Automatic summaries and tags are paused" + end
        let heavy = "The API key for your Heavy model was rejected by its provider. Prepared replies are paused" + end
        let all = "Your API key was rejected by its provider. Automatic AI is paused" + end
        let one = BYOKTierConfig(provider: "anthropic", api_key: "key-a", model: "model-a")
        func line(_ byok: BYOKConfig, _ tiers: [String]) -> String? {
            let limits = AIRequestLimits()
            for tier in tiers { limits.noteAnswer(errorCode: "byok_key_rejected", tier: tier, byok: byok) }
            return APIKeysView.rejectedLine(limits, byok)
        }
        #expect(line(Self.twoModels, []) == nil)
        #expect(line(Self.twoModels, ["background"]) == light)
        #expect(line(Self.twoModels, ["interactive"]) == heavy)
        #expect(line(Self.twoModels, Self.tiers) == all)
        #expect(line(BYOKConfig(background: one, interactive: one), ["interactive"]) == all)
        // The other model is TabMail's own.
        #expect(line(BYOKConfig(background: one), ["background"]) == light)
    }

    @Test("after the wait one job goes first for each key: two keys, two jobs; one key for both, one", .timeLimit(.minutes(1)), arguments: [true, false])
    func oneGoesFirstForEachKey(oneKey: Bool) async throws {
        let started = Counter()
        try await withEnv(.holds, probed: { started.add() }) { env in
            try Self.configure(key: "key-a", interactiveModel: oneKey ? "model-a" : "model-b")
            let past = Date().addingTimeInterval(-60)
            for tier in Self.tiers {
                env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: tier, byok: AIService.shared.byokBundle, retryAfter: 5, sentAt: past, now: past)
            }
            try await withMailQueue(env, emails: 20) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count == (oneKey ? 1 : 2) }
                try await Task.sleep(for: .seconds(2))
                #expect(env.provider.count == (oneKey ? 1 : 2))
                if !oneKey { #expect(env.provider.replies == 1) }
                #expect(started.value <= (oneKey ? 2 : 4), "jobs started only to be refused: \(started.value)")
            }
        }
    }

    @Test("when only one key's wait ends, its jobs go on and the other's stay", .timeLimit(.minutes(1)))
    func theShorterWaitEndsFirst() async throws {
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.twoModels, retryAfter: 600)
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "interactive", byok: Self.twoModels, retryAfter: 4)
            try await withMailQueue(env, emails: 3) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == 0)
                try await arrives { env.provider.replies >= 3 }
                #expect(env.provider.others == 0)
            }
        }
    }

    @Test("while a request of another queue goes first, the mail queue waits, and then goes on by itself", .timeLimit(.minutes(1)))
    func theMailQueueGoesOnAfterAnothersTurn() async throws {
        try await withEnv(.holds) { env in
            let past = Date().addingTimeInterval(-60)
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-a"), retryAfter: 5, sentAt: past, now: past)
            let first = Task { try await Self.send(.direct, env.backend, automatic: true) }
            try await arrives { env.provider.count == 1 }
            try await withMailQueue(env, emails: 1) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == 1, "asked while the first one was out")
                env.provider.release()
                _ = try await first.value
                let goesOn = try await reached { env.provider.count > 1 }
                #expect(goesOn, "nothing else starts the queue: it looks again by itself")
            }
        }
    }

    @Test("while the backend cannot reach the provider after a wait, the mail queue asks one at a time and does not stop; the first good answer lets all go",
          .timeLimit(.minutes(2)))
    func theMailQueueGoesOnThroughFailures() async throws {
        try await withEnv(.fails(nil)) { env in
            let past = Date().addingTimeInterval(-60)
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-a"), retryAfter: 5, sentAt: past, now: past)
            try await withMailQueue(env, emails: 5) { queue in
                await queue.launchForTesting(aiService: env.service)
                let goesOn = try await reached(40) { env.provider.count >= 2 }
                #expect(goesOn, "a failure gave the turn away for good")
                let asked = env.provider.count
                env.provider.set(.holds)
                try await Task.sleep(for: .seconds(8))
                #expect(env.provider.count - asked <= 1, "asked together: \(env.provider.count - asked)")
                env.provider.release()
                let all = try await reached(40) { env.provider.count >= asked + 5 }
                #expect(all, "asked after the good answer: \(env.provider.count - asked)")
            }
        }
    }

    @Test("an email whose request always fails does not take every turn after a wait: the ones behind it are asked, and it is asked again later")
    func anEmailThatAlwaysFailsDoesNotHoldTheOthers() async throws {
        let failing = "Quarterly"
        try await withEnv(.failsFor(failing)) { env in
            let past = Date().addingTimeInterval(-60)
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-a"), retryAfter: 5, sentAt: past, now: past)
            try await withMailQueue(env, emails: 4, first: failing) { queue in
                await queue.launchForTesting(aiService: env.service)
                let othersAsked = try await reached(20) { env.provider.bodies.contains { !$0.contains(failing) } }
                let firstFailed = env.provider.bodies.first?.contains(failing) == true
                #expect(firstFailed, "the failing email did not go first")
                #expect(othersAsked, "requests, all for the failing email: \(env.provider.count)")
                let tries = env.provider.bodies.count { $0.contains(failing) }
                let triedAgain = try await reached(40) { env.provider.bodies.count { $0.contains(failing) } > tries }
                #expect(triedAgain, "the failing email was dropped")
            }
        }
    }

    @Test("the app goes away while the first request is out: after the return the next one goes", .timeLimit(.minutes(1)))
    func aReturnToTheAppFreesTheTurn() async throws {
        try await withEnv(.holds) { env in
            let past = Date().addingTimeInterval(-60)
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-a"), retryAfter: 5, sentAt: past, now: past)
            try await withMailQueue(env, emails: 5) { queue in
                await queue.launchForTesting(aiService: env.service)
                try await arrives { env.provider.count == 1 }
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == 1, "control: the others wait for it")
                await queue.cancelAllInFlight()
                await queue.repopulateFromDatabase()
                try await arrives { env.provider.count == 2 }
            }
        }
    }

    @Test("with Device Sync connected a job still asks the other devices, and sends nothing to the provider")
    func deviceSyncStillAsksTheOtherDevices() async throws {
        let counter = Counter()
        try await withEnv(.answers, probed: { counter.add() }) { env in
            env.limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-a"), retryAfter: 600)
            try await withMailQueue(env, emails: 1, deviceSync: { true }) { queue in
                await queue.launchForTesting(aiService: env.service)
                let asked = try await reached(10) { counter.value > 0 }
                #expect(asked)
                try await Task.sleep(for: .seconds(1))
                #expect(env.provider.count == 0)
            }
        }
    }

    nonisolated final class Counter: Sendable {
        private let count = Mutex(0)
        func add() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    // MARK: - The requests

    enum Entry: String, CaseIterable, Sendable { case completions, tools, direct }

    private static func send(_ entry: Entry, _ backend: BackendClient, automatic: Bool, byok: BYOKConfig = bundle("key-a")) async throws -> CompletionsResponse {
        try await AIRequestLimits.$queueJob.withValue(automatic) {
            switch entry {
            case .completions: try await backend.sendCompletions(Self.request(byok), privacy: nil)
            case .tools: try await backend.sendCompletionsWithTools(Self.request(byok), privacy: try PrivacyToolLoop(.text, scope: .single()))
            case .direct: try await backend.sendCompletionsDirect(Self.request(byok), privacy: nil)
            }
        }
    }

    @Test("on every path a request obeys the limit of the key it runs on, not the other key's, and gives back that key's turn",
          arguments: Entry.allCases, tiers)
    func aRequestObeysItsOwnKey(entry: Entry, tier: String) async throws {
        let provider = Provider(.breaks)
        defer { provider.release(); provider.http.close() }
        let limits = AIRequestLimits()
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { false }, limits: limits)
        let other = try #require(Self.tiers.first { $0 != tier })
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: other, byok: Self.twoModels, retryAfter: 600)
        await AIRequestLimits.$queueTier.withValue(tier) {
            _ = try? await Self.send(entry, backend, automatic: true, byok: Self.twoModels)
            #expect(provider.count == 1, "the other key's limit does not hold it")
            let past = Date().addingTimeInterval(-60)
            limits.noteAnswer(errorCode: "byok_rate_limited", tier: tier, byok: Self.twoModels, retryAfter: 5, sentAt: past, now: past)
            _ = try? await Self.send(entry, backend, automatic: true, byok: Self.twoModels)
            #expect(provider.count == 2)
            #expect(limits.providerTurn(Self.twoModels) == .firstTry, "the turn is back")
            limits.noteAnswer(errorCode: "byok_rate_limited", tier: tier, byok: Self.twoModels, retryAfter: 600)
            await #expect(throws: BYOKRateLimitedError.self) { _ = try await Self.send(entry, backend, automatic: true, byok: Self.twoModels) }
            #expect(provider.count == 2)
        }
    }

    @Test("a refusal's wait holds the next automatic request on every path; what the user starts goes out at once, and its answer ends the wait",
          arguments: Entry.allCases)
    func theUsersOwnRequestGoesOut(entry: Entry) async throws {
        let provider = Provider(.limits(wait: 600))
        defer { provider.http.close() }
        let limits = AIRequestLimits()
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { false }, limits: limits)
        _ = try await Self.send(entry, backend, automatic: true)
        let refused = await #expect(throws: BYOKRateLimitedError.self) { _ = try await Self.send(entry, backend, automatic: true) }
        let until = try #require(refused?.until)
        #expect(abs(until.timeIntervalSinceNow - 600) < 30)
        #expect(provider.count == 1)

        _ = try await Self.send(entry, backend, automatic: false)
        #expect(provider.count == 2, "the user's own request is sent")
        provider.set(.answers)
        _ = try await Self.send(entry, backend, automatic: false)
        #expect(limits.providerTurn(Self.bundle("key-a")) == .open)
        _ = try await Self.send(entry, backend, automatic: true)
        #expect(provider.count == 4)
    }

    @Test("while the first request after a wait is out no other goes; when it ends with no answer the next one may go first",
          arguments: Entry.allCases)
    func aFirstRequestWithNoAnswerFreesTheTurn(entry: Entry) async throws {
        let provider = Provider(.breaks)
        defer { provider.release(); provider.http.close() }
        let limits = AIRequestLimits()
        let past = Date().addingTimeInterval(-60)
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-a"), retryAfter: 5, sentAt: past, now: past)
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { false }, limits: limits)
        try #require(limits.providerTurn(Self.bundle("key-a")) == .firstTry)
        _ = try? await Self.send(entry, backend, automatic: true)
        #expect(provider.count == 1)
        #expect(limits.providerTurn(Self.bundle("key-a")) == .firstTry)

        provider.set(.holds)
        let first = Task { try await Self.send(entry, backend, automatic: true) }
        try await arrives { provider.count == 2 }
        let refused = await #expect(throws: BYOKRateLimitedError.self) { _ = try await Self.send(entry, backend, automatic: true) }
        #expect(refused != nil && refused?.until == nil)
        #expect(provider.count == 2)
        provider.release()
        _ = try await first.value
        #expect(limits.providerTurn(Self.bundle("key-a")) == .open)
    }

    @Test("the provider cannot be reached, or fails, when the first request after a wait asks it: the wait is not over for the others, one still goes first, and a new limit waits longer than the last",
          arguments: Entry.allCases, [nil, "byok_provider_down", "byok_other"] as [String?])
    func aFailureDoesNotEndTheLimit(entry: Entry, code: String?) async throws {
        let provider = Provider(.fails(code))
        defer { provider.release(); provider.http.close() }
        let limits = AIRequestLimits()
        let key = Self.bundle("key-a")
        let past = Date().addingTimeInterval(-60)
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, sentAt: past, now: past)
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { false }, limits: limits)
        try #require(limits.providerTurn(key) == .firstTry)
        _ = try? await Self.send(entry, backend, automatic: true)
        #expect(provider.count == 1)
        #expect(limits.providerTurn(key) == .firstTry)
        // The same for the answer to a request the user started.
        _ = try? await Self.send(entry, backend, automatic: false)
        #expect(provider.count == 2)
        #expect(limits.providerTurn(key) == .firstTry)

        let now = Date()
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, now: now)
        #expect(Self.isHeld(limits.providerTurn(key, now: now), until: now.addingTimeInterval(SyncConfig.backfillAIBackoffInitial * 2)))
    }

    @Test("after such a failure the next automatic request gets the turn, alone, and a good answer to it ends the wait",
          arguments: Entry.allCases, [nil, "byok_provider_down", "byok_other"] as [String?])
    func aFailureGivesTheTurnBack(entry: Entry, code: String?) async throws {
        let provider = Provider(.fails(code))
        defer { provider.release(); provider.http.close() }
        let limits = Self.limitsWithAWaitThatIsOver()
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { false }, limits: limits)
        _ = try? await Self.send(entry, backend, automatic: true)
        provider.set(.holds)
        let next = Task { try await Self.send(entry, backend, automatic: true) }
        try await arrives { provider.count == 2 }
        await #expect(throws: BYOKRateLimitedError.self) { _ = try await Self.send(entry, backend, automatic: true) }
        #expect(provider.count == 2)
        provider.release()
        _ = try await next.value
        #expect(limits.providerTurn(Self.bundle("key-a")) == .open)
    }

    /// A wait on "key-a" that is over: the next automatic request goes first.
    private static func limitsWithAWaitThatIsOver() -> AIRequestLimits {
        let limits = AIRequestLimits()
        let past = Date().addingTimeInterval(-60)
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: bundle("key-a"), retryAfter: 5, sentAt: past, now: past)
        return limits
    }

    enum Ending: String, CaseIterable, Sendable { case connectionLost, cancelled, aiTurnedOff }

    @Test("the request that goes first gives its turn back when it ends with no answer: the next one goes",
          arguments: Entry.allCases, Ending.allCases)
    func theTurnComesBack(entry: Entry, ending: Ending) async throws {
        let provider = Provider(.holdsThenCutsOff)
        defer { provider.release(); provider.http.close() }
        let limits = Self.limitsWithAWaitThatIsOver()
        let aiOff = Mutex(ending == .aiTurnedOff)
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { aiOff.withLock { $0 } }, limits: limits)
        let first = Task { try await Self.send(entry, backend, automatic: true) }
        if ending != .aiTurnedOff {
            try await arrives { provider.count == 1 }
            #expect(limits.providerTurn(Self.bundle("key-a")) == .held(until: nil), "control: it holds the turn")
        }
        switch ending {
        case .connectionLost: provider.gate.signal()
        case .cancelled: first.cancel()
        case .aiTurnedOff: break
        }
        let result = await first.result
        #expect(throws: (any Error).self) { try result.get() }
        #expect(limits.providerTurn(Self.bundle("key-a")) == .firstTry)

        aiOff.withLock { $0 = false }
        provider.set(.answers)
        let before = provider.count
        _ = try await Self.send(entry, backend, automatic: true)
        #expect(provider.count == before + 1)
        #expect(limits.providerTurn(Self.bundle("key-a")) == .open)
    }

    @Test("a late answer to a request with the old key neither ends nor starts a wait for the new one", arguments: [true, false])
    func aLateAnswerWithTheOldKey(limited: Bool) async throws {
        let provider = Provider(limited ? .holdsThenLimits(wait: 600) : .holds)
        defer { provider.release(); provider.http.close() }
        let limits = Self.limitsWithAWaitThatIsOver()
        let backend = BackendClient(llmSession: provider.http.session, isAIOff: { false }, limits: limits)
        let first = Task { try await Self.send(.completions, backend, automatic: true) }
        try await arrives { provider.count == 1 }
        // The key is changed to "key-b" meanwhile; its turn is not the one the old key's request holds.
        #expect(limits.providerTurn(Self.bundle("key-b")) == .open)
        if !limited { limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: Self.bundle("key-b"), retryAfter: 300) }
        let newKey = limits.providerTurn(Self.bundle("key-b"))
        provider.gate.signal()
        _ = try await first.value
        #expect(limits.providerTurn(Self.bundle("key-b")) == newKey)
        if limited {
            guard case .held(until: .some) = limits.providerTurn(Self.bundle("key-a")) else { Issue.record("control: the old key is held"); return }
        } else {
            #expect(limits.providerTurn(Self.bundle("key-a")) == .open, "control: the old key's wait is over")
        }
    }

    // MARK: - The limit itself

    private static func isHeld(_ turn: AIRequestLimits.ProviderTurn, until: Date) -> Bool {
        guard case .held(let end?) = turn else { return false }
        return abs(end.timeIntervalSince(until)) < 0.001
    }

    @Test("with no wait named, each wait is twice the last up to the cap; refusals of one burst count once; an answer starts over")
    func unnamedWaitsDouble() {
        let limits = AIRequestLimits()
        let key = Self.bundle("key-a")
        var now = Date()
        var expected = SyncConfig.backfillAIBackoffInitial
        for _ in 0..<10 {
            for _ in 0..<3 { limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, now: now) }
            #expect(Self.isHeld(limits.providerTurn(key, now: now), until: now.addingTimeInterval(expected)))
            now = now.addingTimeInterval(expected)
            #expect(limits.providerTurn(key, now: now) == .firstTry)
            expected = min(expected * 2, SyncConfig.backfillAIBackoffCap)
        }
        #expect(expected == SyncConfig.backfillAIBackoffCap, "control: the cap is reached")
        limits.noteAnswer(errorCode: nil, tier: "background", byok: key, sentAt: now)
        #expect(limits.providerTurn(key, now: now) == .open)
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, now: now)
        #expect(Self.isHeld(limits.providerTurn(key, now: now), until: now.addingTimeInterval(SyncConfig.backfillAIBackoffInitial)))
    }

    @Test("a new limit while the first request is still out frees no turn: also after its wait the next goes only once that request is over")
    func aNewLimitLeavesTheTurnTaken() throws {
        let limits = Self.limitsWithAWaitThatIsOver()
        let key = Self.bundle("key-a")
        let now = Date()
        let goesFirst = try limits.takeProviderTurn(key, tier: "background", now: now)
        #expect(goesFirst)
        // The answer to a request the user started meanwhile.
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, retryAfter: 5, now: now)
        #expect(limits.providerTurn(key, now: now.addingTimeInterval(6)) == .held(until: nil))
        limits.endFirstTry(key)
        #expect(limits.providerTurn(key, now: now.addingTimeInterval(6)) == .firstTry)
    }

    @Test("a limit that names no tier holds every key the request carried; one that names a tier holds that key, and the other tier too when it has the same one")
    func whichKeysALimitHolds() {
        let now = Date()
        for (named, held) in [(nil, Self.tiers), ("background", ["background"]), ("interactive", ["interactive"])] as [(String?, [String])] {
            let limits = AIRequestLimits()
            limits.noteAnswer(errorCode: "byok_rate_limited", tier: named, byok: Self.twoModels, retryAfter: 60, now: now)
            for tier in Self.tiers {
                #expect((limits.providerTurn(Self.twoModels, tier: tier, now: now) != .open) == held.contains(tier), "\(named ?? "none"), \(tier)")
            }
        }
        let same = BYOKTierConfig(provider: "anthropic", api_key: "key-a", model: "model-a")
        let limits = AIRequestLimits()
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "interactive", byok: BYOKConfig(background: same, interactive: same), retryAfter: 60, now: now)
        #expect(limits.providerTurn(BYOKConfig(background: same, interactive: same), tier: "background", now: now) != .open)
        // Only a background key: the replies run on TabMail's own models.
        #expect(limits.providerTurn(BYOKConfig(background: same), tier: "interactive", now: now) == .open)
    }

    @Test("a named wait is kept as named, the longest of several counts, and an answer to a request sent before it does not end it")
    func namedWaits() {
        let limits = AIRequestLimits()
        let key = Self.bundle("key-a")
        let now = Date()
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, retryAfter: 37, now: now)
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, retryAfter: 3, now: now)
        limits.noteAnswer(errorCode: "byok_rate_limited", tier: "background", byok: key, now: now)
        #expect(Self.isHeld(limits.providerTurn(key, now: now), until: now.addingTimeInterval(37)))
        limits.noteAnswer(errorCode: nil, tier: "background", byok: key, sentAt: now.addingTimeInterval(-1))
        #expect(Self.isHeld(limits.providerTurn(key, now: now), until: now.addingTimeInterval(37)))
        // TabMail's own models answered: that says nothing about the key.
        limits.noteAnswer(errorCode: nil, tier: nil, byok: key, sentAt: now.addingTimeInterval(1))
        #expect(Self.isHeld(limits.providerTurn(key, now: now), until: now.addingTimeInterval(37)))
        for other in [Self.bundle("key-b"), Self.bundle("key-a", provider: "openai"), Self.bundle("key-a", model: "model-b")] {
            #expect(limits.providerTurn(other, now: now) == .open)
        }
        #expect(limits.providerTurn(nil, now: now) == .open)
        limits.noteAnswer(errorCode: nil, tier: "background", byok: key, sentAt: now.addingTimeInterval(1))
        #expect(!limits.hasProviderLimit)
    }

    // MARK: - What the assistant still has to learn

    enum Kind: String, CaseIterable, Sendable { case action, notes }
    enum Refusal: String, CaseIterable, Sendable { case limited, limitedNoWait, rejected }

    private static func rowKey(_ kind: Kind) -> String { kind == .action ? "actionRefine:msg-1:delete" : "kbRefine:chat-1" }

    private func store(_ kind: Kind, _ env: Env) async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let row: PendingAIRefinement
        switch kind {
        case .action:
            row = try PendingAIRefinement.make(ActionRefineSnapshot(
                messageStableId: "msg-1", accountId: "acc-1", subject: "Quarterly planning", from: "sender@example.com",
                summaryBlurb: "Planning notes.", summaryTodos: nil, originalAction: "archive", userManualTag: "delete",
                tabMailUserId: "user-a"), now: now)
        case .notes:
            let turns = (0..<3).flatMap { _ in
                [KBRefineSnapshot.Turn(role: "user", type: "normal", text: "question"),
                 KBRefineSnapshot.Turn(role: "assistant", type: "normal", text: "answer", values: "[]")]
            }
            row = try PendingAIRefinement.make(KBRefineSnapshot(sessionId: "chat-1", enqueuedAt: 0, turns: turns, tabMailUserId: "user-a"), now: now)
        }
        try await env.pool.write { try row.insert($0) }
    }

    private func learningQueue(_ env: Env) -> BackfillAIQueue {
        BackfillAIQueue(ai: env.service, kbRefiner: KBRefinementService(backendClient: env.backend), signedInUser: { .user("user-a") })
    }

    private func rows(_ env: Env) async throws -> Int { try await env.pool.read { try PendingAIRefinement.fetchCount($0) } }

    @Test("a limit or a rejected key uses up none of an entry's tries and sends nothing more; with another key it goes out at once and is done",
          .timeLimit(.minutes(1)), arguments: Kind.allCases, Refusal.allCases)
    func anEntryOutlastsTheRefusal(kind: Kind, refusal: Refusal) async throws {
        let mode: Provider.Mode = switch refusal {
        case .limited: .limits(wait: 600)
        case .limitedNoWait: .limits(wait: nil)
        case .rejected: .rejects
        }
        try await withEnv(mode) { env in
            try await store(kind, env)
            let queue = learningQueue(env)
            let key = Self.rowKey(kind)
            let started = Date()
            await queue.processOne(dedupKey: key)
            #expect(env.provider.count == 1)
            let next = try #require(await queue.backoff[key])
            let wait = refusal == .limited ? 600 : SyncConfig.backfillAIBackoffInitial
            #expect(next.timeIntervalSince(started) >= wait - 0.5 && next.timeIntervalSince(started) < wait + 20)
            for _ in 0..<(SyncConfig.maxQueueRetries + 3) { await queue.processOne(dedupKey: key) }
            #expect(try await rows(env) == 1, "the entry stays")
            #expect(env.provider.count == 1, "asked again with a key known to be refused: \(env.provider.count - 1)")
            // Back on Settings > API Keys and out again with the same key: a limit goes on.
            env.provider.set(.answers)
            if refusal == .limited {
                await queue.retryNow()
                await queue.awaitDrain()
                #expect(env.provider.count == 1)
            }

            try Self.configure(key: "key-b")
            await queue.retryNow()
            let done = try await reached { try await rows(env) == 0 }
            #expect(done, "sent with the new key, the entry is done")
            #expect(env.provider.count == 2)
            await queue.cancelAllInFlight()
        }
    }

    enum Rejected: String, CaseIterable, Sendable { case chatKey, chatKeyAlone, backgroundKey }

    @Test("a rejected key stops the learning only when the learning runs on it, not when only the chat uses it",
          .timeLimit(.minutes(1)), arguments: Kind.allCases, Rejected.allCases)
    func onlyItsOwnRejectedKeyStopsTheLearning(kind: Kind, rejected: Rejected) async throws {
        try await withEnv(.answers) { env in
            try Self.configure(key: "key-a", interactiveModel: "model-b")
            // The learning runs on TabMail's own models.
            if rejected == .chatKeyAlone { UserDefaults.standard.removeObject(forKey: AIService.byokProviderKey(tier: "background")) }
            let byok = try #require(env.service.byokBundle)
            #expect((byok.background == nil) == (rejected == .chatKeyAlone), "control")
            env.limits.noteAnswer(errorCode: "byok_key_rejected", tier: rejected == .backgroundKey ? "background" : "interactive", byok: byok)
            #expect(env.limits.isRejected(byok, tier: rejected == .backgroundKey ? "background" : "interactive"), "control")
            try await store(kind, env)
            let queue = learningQueue(env)
            await queue.processOne(dedupKey: Self.rowKey(kind))
            let goes = rejected != .backgroundKey
            #expect(env.provider.count == (goes ? 1 : 0))
            #expect(try await rows(env) == (goes ? 0 : 1))
            await queue.cancelAllInFlight()
        }
    }

    @Test("left to itself, the queue asks again once the provider's wait is over", .timeLimit(.minutes(1)))
    func theLearningQueueGoesOnByItself() async throws {
        try await withEnv(.limits(wait: 3)) { env in
            try await store(.notes, env)
            let queue = learningQueue(env)
            await queue.repopulateFromDatabase()
            try await arrives { env.provider.count == 1 }
            env.provider.set(.answers)
            let done = try await reached(30) { try await rows(env) == 0 }
            #expect(done)
            let times = env.provider.times
            try #require(times.count == 2)
            #expect(times[1].timeIntervalSince(times[0]) >= 2.9)
            await queue.cancelAllInFlight()
        }
    }
}
