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

    nonisolated static func stream(_ final: String) -> FakeHTTP.CannedResponse {
        .bytes(Data((":" + String(repeating: " ", count: 2048) + "\n\nevent: keepalive\ndata: {}\n\nevent: final\ndata: " + final + "\n\n").utf8),
               contentType: "text/event-stream")
    }

    /// The provider: how it answers now, and when each request came, with its body.
    nonisolated final class Provider: Sendable {
        enum Mode: Sendable { case answers, limits(wait: Int?), rejects, fails(String?), failsFor(String), breaks, holds, holdsThenLimits(wait: Int), holdsThenCutsOff }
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
                case .answers: return OwnKeyProviderLimitTests.answered(tier)
                case .limits(let wait): return OwnKeyProviderLimitTests.refusal("byok_rate_limited", wait: wait, notes: notes, tier: tier)
                case .rejects: return OwnKeyProviderLimitTests.refusal("byok_key_rejected", notes: notes, tier: tier)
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
    private func withMailQueue(_ env: Env, emails: Int, first: String = "Plans", deviceSync: Bool = false, _ body: @MainActor (ActiveAIQueue) async throws -> Void) async throws {
        _ = try FolderEpochTestFixture.makeAccount(id: "limit", provider: .gmail, pool: env.pool)
        try FolderEpochTestFixture.insertFolder(accountId: "limit", path: "INBOX", role: .inbox, pool: env.pool)
        let queue = ActiveAIQueue(limits: env.limits, deviceSyncConnected: { deviceSync })
        await queue.setDispatchSuppressedForTesting(true)
        var keys: [ContentKey] = []
        for number in 0..<emails {
            let id = UUID().uuidString
            var header = MessageHeader(
                messageId: "limit-\(id)", subject: number == 0 ? first : "Plans", from: "Sender", fromAddress: "sender@example.com",
                to: "other@example.com", date: Date(), snippet: "", folderId: "limit:INBOX",
                accountId: "limit", folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = "<\(id)@example.com>"
            header.headerComplete = true
            header.bodyComplete = true
            let seeded = header
            try await env.pool.write { try seeded.insert($0) }
            try await ChatSummaryExecutionTests.index(seeded, body: "Can you send the budget?")
            keys.append(ContentKey(rawValue: seeded.id))
            await queue.enqueue(headerId: seeded.id, accountId: "limit", windowExempt: true)
        }
        let result: Result<Void, any Error>
        do { try await body(queue); result = .success(()) } catch { result = .failure(error) }
        // Jobs still running send nothing more, so none meets the closed session.
        env.ended.add()
        env.provider.release()
        await queue.cancelAllInFlight()
        await queue.clearForTesting()
        try? await Task.sleep(for: .seconds(1))
        try? await SearchIndex.shared.removeMessages(contentKeys: keys)
        try result.get()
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
            try await withMailQueue(env, emails: 1, deviceSync: true) { queue in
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
            #expect(env.limits.isRejected(byok), "control")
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
