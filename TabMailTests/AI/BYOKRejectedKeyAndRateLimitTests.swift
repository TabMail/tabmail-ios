/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// The times at which a fake backend received its requests, measured from the test's start.
private final class Arrivals: Sendable {
    private let start = Date()
    private let times = Mutex<[TimeInterval]>([])

    /// Records this request and returns its number, from 1.
    func record() -> Int {
        times.withLock { $0.append(Date().timeIntervalSince(start)); return $0.count }
    }

    var all: [TimeInterval] { times.withLock { $0 } }
}

/// Automatic AI requests stop when the provider rejects a bring-your-own-key key, and wait out the backend's rate limit
/// (ios#1969): without both, a client kept sending requests with a rejected key, then requests the rate limiter
/// refused. Each client here gets its own `AIRequestLimits`, so no state crosses between tests; two clients sharing
/// one show that the limits hold for the whole process.
@Suite(.serialized)
struct BYOKRejectedKeyAndRateLimitTests {

    private static let primer = ":" + String(repeating: " ", count: 600) + "\n\n"

    /// The backend's stream with its `final` event.
    private static func stream(_ final: String) -> FakeHTTP.CannedResponse {
        .bytes(Data((primer + "event: final\ndata: " + final + "\n\n").utf8), contentType: "text/event-stream")
    }

    /// How the backend answers a request whose BYOK key the provider rejected: HTTP 200, no answer, an error code.
    private static let rejected = stream(#"{"assistant":null,"error":null,"byok_routed":true,"error_code":"byok_key_rejected"}"#)
    private static let answer = stream(#"{"assistant":"Here is the answer."}"#)

    /// The backend's rate limit, with the wait it asks for.
    private static func rateLimited(retryAfter: Int) -> FakeHTTP.CannedResponse {
        .raw(statusCode: 429, headers: ["Retry-After": "\(retryAfter)", "Content-Type": "application/json"],
             body: Data(#"{"error":"rate_limited","reason":"prompt","retry_after_seconds":\#(retryAfter)}"#.utf8))
    }

    /// A rejection naming the tier the backend routed the request to.
    private static func rejected(tier: String) -> FakeHTTP.CannedResponse {
        stream(#"{"assistant":null,"error":null,"byok_routed":true,"byok_tier":"\#(tier)","error_code":"byok_key_rejected"}"#)
    }

    private static func answered(tier: String) -> FakeHTTP.CannedResponse {
        stream(#"{"assistant":"Here is the answer.","byok_routed":true,"byok_tier":"\#(tier)"}"#)
    }

    /// A round asking for one client tool call, with the assistant turn the backend keeps in the conversation state.
    private static func toolRound(_ name: String) -> FakeHTTP.CannedResponse {
        let call = #"{"id":"call-1","function":{"name":"\#(name)","arguments":"{}"}}"#
        return stream(#"{"tool_calls":[\#(call)],"conversation_state":{"harmony_messages":[{"role":"assistant","content":"","tool_calls":[\#(call)]}],"current_round":1}}"#)
    }

    private static func tier(_ key: String, model: String = "model-a") -> BYOKTierConfig {
        BYOKTierConfig(provider: "google", api_key: key, model: model)
    }

    private static func bundle(key: String) -> BYOKConfig {
        BYOKConfig(background: BYOKTierConfig(provider: "google", api_key: key, model: "model-a"),
                   interactive: BYOKTierConfig(provider: "google", api_key: key, model: "model-a"))
    }

    private static func request(_ byok: BYOKConfig?) -> CompletionsRequest {
        CompletionsRequest(messages: [], client_timezone: "UTC", disable_tools: nil, web_search_enabled: false, byok: byok)
    }

    private func client(_ http: FakeHTTP.Scenario, _ limits: AIRequestLimits) -> BackendClient {
        BackendClient(llmSession: http.session, isAIOff: { false }, limits: limits)
    }

    /// Runs `body` as an AI queue job does: the only requests held (`AIRequestLimits.queueJob`).
    private func asQueueJob<T>(_ body: () async throws -> T) async rethrows -> T {
        try await AIRequestLimits.$queueJob.withValue(true) { try await body() }
    }

    // MARK: - A rejected key

    @Test("after the provider rejects a BYOK key, automatic requests with it are not sent; a new key, and the user's own requests, still are")
    func aRejectedKeyStopsAutomaticRequests() async throws {
        try await asQueueJob {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/completions/chat", method: "POST") { request in
                let body = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                return body.contains("rejected-key") ? Self.rejected : Self.answer
            }
            let limits = AIRequestLimits()
            let backend = client(http, limits)
            let rejectedKey = Self.bundle(key: "rejected-key")

            // The queue asks again and again, as it did for each email without a summary.
            var refused = 0
            for _ in 0..<20 {
                do { _ = try await backend.sendCompletions(Self.request(rejectedKey), privacy: nil) }
                catch is BYOKKeyRejectedError { refused += 1 }
            }
            #expect(http.recordedCalls().count == 1, "requests sent with a rejected key: \(http.recordedCalls().count)")
            #expect(refused == 19)
            // The tool loop, which the reply job uses, is held as well.
            await #expect(throws: BYOKKeyRejectedError.self) {
                _ = try await backend.sendCompletionsWithTools(Self.request(rejectedKey), privacy: try PrivacyToolLoop(.text, scope: .single()))
            }
            #expect(http.recordedCalls().count == 1)

            // A request the user starts is still sent, and shows the provider's error.
            let direct = try await AIRequestLimits.$queueJob.withValue(false) {
                try await backend.sendCompletionsDirect(Self.request(rejectedKey), privacy: nil)
            }
            #expect(direct.error_code == "byok_key_rejected")
            #expect(http.recordedCalls().count == 2)

            // A new key is another bundle: automatic requests go out again.
            let fixed = try await backend.sendCompletions(Self.request(Self.bundle(key: "new-key")), privacy: nil)
            #expect(fixed.assistant == "Here is the answer.")
            #expect(http.recordedCalls().count == 3)
            // TabMail's own models carry no bundle and are never held.
            #expect(!limits.isRejected(nil))
        }
    }

    @Test("a rejected key is held for every client of the process")
    func aRejectedKeyIsHeldForEveryClient() async throws {
        try await asQueueJob {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            http.register(path: "/completions/chat", method: "POST", response: Self.rejected)
            let limits = AIRequestLimits()
            let rejectedKey = Self.bundle(key: "rejected-key")
            _ = try await client(http, limits).sendCompletions(Self.request(rejectedKey), privacy: nil)
            await #expect(throws: BYOKKeyRejectedError.self) {
                _ = try await client(http, limits).sendCompletions(Self.request(rejectedKey), privacy: nil)
            }
            #expect(http.recordedCalls().count == 1)
        }
    }

    @Test("a rejection that comes while automatic requests wait for a slot stops them: none of them is sent",
          arguments: [false, true])
    func aRejectionWhileWaitingForASlotStopsTheWaitingRequests(toolLoop: Bool) async throws {
        try await asQueueJob {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let gate = DispatchSemaphore(value: 0)
            let slots = SyncConfig.maxConcurrentLLMCalls
            // After the refusals: requests with another key, each answered only once every slot holds one of them.
            let freshArrived = Mutex(0)
            let freshTimedOut = Mutex(false)
            http.register(path: "/completions/chat", method: "POST") { request in
                let body = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                guard body.contains("fresh-key") else { return .parked { gate.wait(); return Self.rejected } }
                freshArrived.withLock { $0 += 1 }
                return .parked {
                    let deadline = Date().addingTimeInterval(5)
                    while freshArrived.withLock({ $0 }) < slots && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                    if freshArrived.withLock({ $0 }) < slots { freshTimedOut.withLock { $0 = true } }
                    return Self.answer
                }
            }
            let backend = client(http, AIRequestLimits())
            let rejectedKey = Self.bundle(key: "rejected-key")

            // The queue launches its backlog at once: every slot is taken, and more requests wait for one. Each outcome
            // says whether the request was refused unsent.
            let outcomes = Task {
                await withTaskGroup(of: Bool.self) { group -> [Bool] in
                    for _ in 0..<(slots + 3) {
                        group.addTask {
                            do {
                                if toolLoop {
                                    _ = try await backend.sendCompletionsWithTools(Self.request(rejectedKey), privacy: try PrivacyToolLoop(.text, scope: .single()))
                                } else {
                                    _ = try await backend.sendCompletions(Self.request(rejectedKey), privacy: nil)
                                }
                                return false
                            } catch { return error is BYOKKeyRejectedError }
                        }
                    }
                    return await group.reduce(into: []) { $0.append($1) }
                }
            }
            for _ in 0..<500 where http.recordedCalls().count < slots {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(http.recordedCalls().count == slots, "control: every slot sent its request")
            for _ in 0..<slots { gate.signal() }
            let results = await outcomes.value

            #expect(http.recordedCalls().count == slots, "requests sent after the key was rejected: \(http.recordedCalls().count - slots)")
            #expect(results.count == slots + 3)
            #expect(results.filter { $0 }.count == 3, "the requests that waited for a slot are refused unsent")

            // A refusal after taking a slot gives it back: every slot can still hold a request at once.
            let freshKey = Self.bundle(key: "fresh-key")
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<slots {
                    group.addTask {
                        if toolLoop {
                            _ = try? await backend.sendCompletionsWithTools(Self.request(freshKey), privacy: try PrivacyToolLoop(.text, scope: .single()))
                        } else {
                            _ = try? await backend.sendCompletions(Self.request(freshKey), privacy: nil)
                        }
                    }
                }
            }
            #expect(freshArrived.withLock { $0 } == slots)
            #expect(!freshTimedOut.withLock { $0 }, "fewer than \(slots) slots were left after the refusals")
        }
    }

    @Test("a rejected tier config holds every bundle that carries it, and only an answer to that config lets it go")
    func aRejectionIsHeldPerTierConfig() async throws {
        let limits = AIRequestLimits()
        let both = BYOKConfig(background: Self.tier("background-key"), interactive: Self.tier("interactive-key"))
        limits.noteAnswer(errorCode: "byok_key_rejected", tier: "interactive", byok: both)
        #expect(limits.isRejected(both))
        // Another key or model for that tier is another config.
        #expect(!limits.isRejected(BYOKConfig(background: Self.tier("background-key"), interactive: Self.tier("new-key"))))
        #expect(!limits.isRejected(BYOKConfig(background: Self.tier("background-key"), interactive: Self.tier("interactive-key", model: "model-b"))))
        #expect(!limits.isRejected(BYOKConfig(background: Self.tier("background-key"), interactive: nil)))
        // An answer for the other tier's config does not let it go; one for the held config does.
        limits.noteAnswer(errorCode: nil, tier: "background", byok: both)
        #expect(limits.isRejected(both))
        // An answer from TabMail's own models names no BYOK tier, and one for a tier the app has no config for proves
        // nothing about the held key: neither lets it go.
        limits.noteAnswer(errorCode: nil, tier: nil, byok: both)
        #expect(limits.isRejected(both))
        limits.noteAnswer(errorCode: nil, tier: "autocomplete", byok: both)
        #expect(limits.isRejected(both))
        limits.noteAnswer(errorCode: nil, tier: "interactive", byok: both)
        #expect(!limits.isRejected(both))
        // A rejection that names no tier holds every config the request carried.
        limits.noteAnswer(errorCode: "byok_key_rejected", tier: nil, byok: both)
        #expect(limits.isRejected(BYOKConfig(background: Self.tier("background-key"), interactive: nil)))
        #expect(limits.isRejected(BYOKConfig(background: nil, interactive: Self.tier("interactive-key"))))
        limits.clearBYOKRejections()
        #expect(!limits.isRejected(both))
    }

    @Test("the user's own request answered with the held key lets automatic requests go again")
    func aUsersAnsweredRequestReleasesTheHold() async throws {
        try await asQueueJob {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let fixedAtProvider = Mutex(false)
            http.register(path: "/completions/chat", method: "POST") { _ in
                fixedAtProvider.withLock { $0 } ? Self.answered(tier: "interactive") : Self.rejected(tier: "interactive")
            }
            let limits = AIRequestLimits()
            let backend = client(http, limits)
            let key = Self.bundle(key: "the-key")
            // The reply job's tool loop records the rejection as well.
            _ = try? await backend.sendCompletionsWithTools(Self.request(key), privacy: try PrivacyToolLoop(.text, scope: .single()))
            await #expect(throws: BYOKKeyRejectedError.self) {
                _ = try await backend.sendCompletions(Self.request(key), privacy: nil)
            }
            #expect(http.recordedCalls().count == 1)
            // The user's own tool loop is still sent with the held key.
            _ = try? await backend.sendCompletionsWithToolsDirect(Self.request(key), privacy: try PrivacyToolLoop(.text, scope: .single()))
            #expect(http.recordedCalls().count == 2)

            // The user grants access at the provider; their next request is answered.
            fixedAtProvider.withLock { $0 = true }
            _ = try await AIRequestLimits.$queueJob.withValue(false) {
                try await backend.sendCompletionsDirect(Self.request(key), privacy: nil)
            }
            let automatic = try await backend.sendCompletions(Self.request(key), privacy: nil)
            #expect(automatic.assistant == "Here is the answer.")
        }
    }

    @Test("the hold keeps no key, only a digest that tells provider, model and key apart")
    func theHoldKeepsADigestNotTheKey() {
        let digest = AIRequestLimits.digest(Self.tier("secret-key-value"))
        #expect(!digest.contains("secret-key-value"))
        #expect(digest.count == 64)
        #expect(digest != AIRequestLimits.digest(Self.tier("secret-key-valuf")))
        #expect(digest != AIRequestLimits.digest(Self.tier("secret-key-value", model: "model-b")))
        #expect(digest != AIRequestLimits.digest(BYOKTierConfig(provider: "openai", api_key: "secret-key-value", model: "model-a")))
    }

    @Test("the AI queue holds its jobs for a rejected key only while Device Sync is not connected", arguments: [false, true])
    func theQueueHoldsOnlyWithoutDeviceSync(deviceSyncConnected: Bool) {
        let limits = AIRequestLimits()
        let key = Self.bundle(key: "rejected-key")
        #expect(!ActiveAIQueue.holdsForRejectedKey(deviceSyncConnected: deviceSyncConnected, limits: limits, bundle: key))
        limits.noteAnswer(errorCode: "byok_key_rejected", tier: "background", byok: key)
        #expect(ActiveAIQueue.holdsForRejectedKey(deviceSyncConnected: deviceSyncConnected, limits: limits, bundle: key) == !deviceSyncConnected)
        #expect(!ActiveAIQueue.holdsForRejectedKey(deviceSyncConnected: false, limits: limits, bundle: Self.bundle(key: "new-key")))
        #expect(!ActiveAIQueue.holdsForRejectedKey(deviceSyncConnected: false, limits: limits, bundle: nil))
    }

    // MARK: - The backend's rate limit

    @Test("an automatic tool loop answered with 429 is not retried in place, and the next request of any client waits for Retry-After")
    func anAutomaticRequestWaitsOutTheRateLimit() async throws {
        try await asQueueJob {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let arrivals = Arrivals()
            http.register(path: "/completions/chat", method: "POST") { _ in
                arrivals.record() == 1 ? Self.rateLimited(retryAfter: 2) : Self.answer
            }
            let limits = AIRequestLimits()

            await #expect(throws: BackendError.self) {
                _ = try await client(http, limits).sendCompletionsWithTools(Self.request(nil), privacy: try PrivacyToolLoop(.text, scope: .single()))
            }
            #expect(arrivals.all.count == 1, "requests while rate limited: \(arrivals.all)")

            // Another client's automatic request goes out only after the backend's wait.
            let next = try await client(http, limits).sendCompletions(Self.request(nil), privacy: nil)
            #expect(next.assistant == "Here is the answer.")
            let times = arrivals.all
            try #require(times.count == 2)
            // The backend's own wait, not the fallback for a 429 that names none.
            #expect(times[1] - times[0] >= 1.9, "sent \(times[1] - times[0])s after a 429 asking for 2s")
            #expect(times[1] - times[0] < SyncConfig.llmRateLimitFallbackSeconds - 0.5, "waited the fallback, not the 2s asked for")
        }
    }

    @Test("a request the user starts, answered with 429, is retried only after Retry-After")
    func aUserRequestRetriesAfterTheRateLimit() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let arrivals = Arrivals()
        http.register(path: "/completions/chat", method: "POST") { _ in
            arrivals.record() == 1 ? Self.rateLimited(retryAfter: 3) : Self.answer
        }
        let response = try await client(http, AIRequestLimits())
            .sendCompletionsWithToolsDirect(Self.request(nil), privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(response.assistant == "Here is the answer.")
        let times = arrivals.all
        try #require(times.count == 2)
        // Longer than the in-place backoff (at most 2 s), so only the backend's own wait passes.
        #expect(times[1] - times[0] >= 2.9, "retried \(times[1] - times[0])s after a 429 asking for 3s")
    }

    @Test("a request the user starts is not held by another request's 429")
    func aUserRequestIsNotHeldByAnotherRequestsRateLimit() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST", response: Self.answer)
        let limits = AIRequestLimits()
        limits.noteRateLimited(retryAfter: 30)
        let backend = client(http, limits)
        let start = Date()
        _ = try await backend.sendCompletionsDirect(Self.request(nil), privacy: nil)
        _ = try await backend.sendCompletionsWithToolsDirect(Self.request(nil), privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(Date().timeIntervalSince(start) < 5, "the user's requests waited out another request's 30 s limit")
        #expect(http.recordedCalls().count == 2)
    }

    @Test("an automatic tool loop whose later round is answered with 429 retries that round, never asking round 1 again")
    func aLaterRoundsRateLimitIsRetriedInPlace() async throws {
        try await asQueueJob {
            let tool = await LoopTool { _, _ in "The tool's result." }.register()
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let arrivals = Arrivals()
            http.register(path: "/completions/chat", method: "POST") { _ in
                switch arrivals.record() {
                case 1: return Self.toolRound(tool.name)
                case 2: return Self.rateLimited(retryAfter: 3)
                default: return Self.answer
                }
            }
            let response = try await client(http, AIRequestLimits())
                .sendCompletionsWithTools(Self.request(nil), privacy: try PrivacyToolLoop(.text, scope: .single()))
            #expect(response.assistant == "Here is the answer.")
            let times = arrivals.all
            #expect(times.count == 3, "round 1, round 2's 429, round 2 again: \(times.count) requests")
            guard times.count == 3 else { return }
            #expect(times[2] - times[1] >= 2.9, "round 2 retried \(times[2] - times[1])s after a 429 asking for 3s")
            #expect(tool.received.count == 1, "round 1's tool ran \(tool.received.count) times")
        }
    }

    @Test("a launch pass of the AI queue holds its jobs while the current bundle's key is rejected, and only then")
    func aLaunchHoldsTheQueueForARejectedKey() async throws {
        let limits = AIRequestLimits()
        let key = Self.bundle(key: "rejected-key")
        let queue = ActiveAIQueue(limits: limits, byokBundle: { key })
        await queue.setDispatchSuppressedForTesting(true)
        await queue.enqueue(headerId: "byok-hold-header", accountId: "byok-hold-account", windowExempt: true)
        let admitted = await queue.queuedJobsForTesting
        try #require(!admitted.isEmpty, "control: the window-exempt offer is admitted")

        await queue.launchCandidatesForTesting()
        let unheld = await queue.queuedJobsForTesting
        #expect(unheld.count == admitted.count, "no key rejected: nothing is held")

        limits.noteAnswer(errorCode: "byok_key_rejected", tier: "background", byok: key)
        await queue.launchCandidatesForTesting()
        let held = await queue.queuedJobsForTesting
        #expect(held.isEmpty, "jobs left to send with the rejected key: \(held.count)")

        // With Device Sync connected the same launch holds nothing: the queue reads the connection itself.
        let synced = ActiveAIQueue(limits: limits, byokBundle: { key }, deviceSyncConnected: { true })
        await synced.setDispatchSuppressedForTesting(true)
        await synced.enqueue(headerId: "byok-hold-header", accountId: "byok-hold-account", windowExempt: true)
        let syncedAdmitted = await synced.queuedJobsForTesting
        try #require(!syncedAdmitted.isEmpty)
        await synced.launchCandidatesForTesting()
        let notHeld = await synced.queuedJobsForTesting
        #expect(notHeld.count == syncedAdmitted.count, "Device Sync connected: nothing is held")
    }

    @Test("leaving Settings > API Keys lets every held key go and finds the queue's jobs again")
    func leavingAPIKeysReleasesTheHold() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("TabMail/Views/Settings/APIKeysView.swift"), encoding: .utf8)
        let start = try #require(text.range(of: ".onDisappear {"))
        let end = try #require(text.range(of: "\n        }", range: start.upperBound..<text.endIndex))
        let block = String(text[start.upperBound..<end.lowerBound])
        #expect(block.contains("AIRequestLimits.shared.clearBYOKRejections()"))
        #expect(block.contains("ActiveAIQueue.shared.repopulateFromDatabase()"))
        #expect(block.contains("BackfillAIQueue.shared.retryNow()"))
    }

    @Test("a request no queue job sends, through the queue's entry points, is sent with a held key, and its answer lets the key go")
    func aUserStartedRequestIsSentWithAHeldKey() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let fixed = Mutex(false)
        http.register(path: "/completions/chat", method: "POST") { _ in
            fixed.withLock { $0 } ? Self.answered(tier: "background") : Self.rejected(tier: "background")
        }
        let limits = AIRequestLimits()
        let backend = client(http, limits)
        let key = Self.bundle(key: "the-key")
        _ = try await backend.sendCompletions(Self.request(key), privacy: nil)
        #expect(limits.isRejected(key), "control: the rejection is held")
        await #expect(throws: BYOKKeyRejectedError.self, "control: a queue job's request is refused") {
            _ = try await asQueueJob { try await backend.sendCompletions(Self.request(key), privacy: nil) }
        }
        #expect(http.recordedCalls().count == 1)

        // Opening the message: the summary request is sent and shows the provider's error.
        let opened = try await backend.sendCompletions(Self.request(key), privacy: nil)
        #expect(opened.error_code == "byok_key_rejected")
        #expect(http.recordedCalls().count == 2)
        // The user fixed access at the provider; the next open is answered and lets the key go.
        fixed.withLock { $0 = true }
        _ = try await backend.sendCompletionsWithTools(Self.request(key), privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(!limits.isRejected(key))
    }

    @Test("a request no queue job sends, through the queue's entry points, is sent during another request's 429, and retries its own in place once the rate limit ends")
    func aUserStartedRequestRetriesItsOwnRateLimit() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let arrivals = Arrivals()
        http.register(path: "/completions/chat", method: "POST") { _ in
            arrivals.record() == 1 ? Self.rateLimited(retryAfter: 3) : Self.answer
        }
        let limits = AIRequestLimits()
        limits.noteRateLimited(retryAfter: 30)
        let response = try await client(http, limits).sendCompletionsWithTools(Self.request(nil), privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(response.assistant == "Here is the answer.")
        let times = arrivals.all
        try #require(times.count == 2, "Compose's recompute gave up on its own 429")
        #expect(times[0] < 5, "the recompute waited out another request's 30 s limit")
        #expect(times[1] - times[0] >= 2.9, "retried \(times[1] - times[0])s after a 429 asking for 3s")
    }

    @Test("under a lasting rate limit a backlog larger than the slots sends no more than the slots in one window")
    func aBacklogUnderALastingRateLimitWaitsPerWindow() async throws {
        await asQueueJob {
            let http = FakeHTTP.Scenario()
            defer { http.close() }
            let arrivals = Arrivals()
            let window = 3
            http.register(path: "/completions/chat", method: "POST") { _ in
                let number = arrivals.record()
                let sentAt = arrivals.all[number - 1]
                return sentAt < Double(window) - 0.5 ? Self.rateLimited(retryAfter: window) : Self.answer
            }
            let backend = client(http, AIRequestLimits())
            let slots = SyncConfig.maxConcurrentLLMCalls
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<(slots + 8) {
                    group.addTask { _ = try? await backend.sendCompletions(Self.request(nil), privacy: nil) }
                }
            }
            let times = arrivals.all
            #expect(times.count == slots + 8, "every request is sent once: \(times.count)")
            let firstWindow = times.filter { $0 < Double(window) - 0.5 }.count
            #expect(firstWindow <= slots, "requests sent into the rate limit's window: \(firstWindow)")
        }
    }

    @Test("queue jobs waiting out a rate limit hold no slot: a request the user starts meanwhile is sent at once")
    func waitingQueueJobsHoldNoSlot() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let window = 3
        let start = Date()
        let userSentAt = Mutex<TimeInterval?>(nil)
        let queueSends = Mutex<[TimeInterval]>([])
        let firstQueueSend = Mutex(true)
        http.register(path: "/completions/chat", method: "POST") { request in
            let at = Date().timeIntervalSince(start)
            let body = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if body.contains("user-started") {
                userSentAt.withLock { $0 = at }
                return Self.answer
            }
            queueSends.withLock { $0.append(at) }
            if firstQueueSend.withLock({ value in defer { value = false }; return value }) {
                return Self.rateLimited(retryAfter: window)
            }
            // The other requests already out are answered a second later, after the 429 came.
            return .parked { Thread.sleep(forTimeInterval: 1); return Self.answer }
        }
        let backend = client(http, AIRequestLimits())
        let slots = SyncConfig.maxConcurrentLLMCalls
        async let backlog: Void = asQueueJob {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<(slots * 2 + 16) {
                    group.addTask { _ = try? await backend.sendCompletions(Self.request(nil), privacy: nil) }
                }
            }
        }
        // While the jobs that took the freed slots would wait out the 429, the user opens a message.
        try await Task.sleep(for: .seconds(1.5))
        let user = CompletionsRequest(messages: [], client_timezone: "user-started", disable_tools: nil,
                                      web_search_enabled: false, byok: nil)
        _ = try await backend.sendCompletions(user, privacy: nil)
        await backlog
        let sentAt = try #require(userSentAt.withLock { $0 })
        #expect(sentAt < Double(window) - 0.5, "the user's request waited for a slot until \(sentAt)s")
        let intoTheWindow = queueSends.withLock { $0 }.filter { $0 >= 0.5 && $0 < Double(window) - 0.1 }
        #expect(intoTheWindow.isEmpty, "queue jobs sent into the rate limit's window: \(intoTheWindow.count)")
    }

    @Test("the app's clients and its AI queue share the process's limits")
    func productionSharesTheProcessLimits() async {
        let clientLimits = await BackendClient(llmSession: FakeHTTP.makeSession(), isAIOff: { false }).limits
        #expect(clientLimits === AIRequestLimits.shared)
        let queueLimits = await ActiveAIQueue.shared.limitsForTesting
        #expect(queueLimits === AIRequestLimits.shared)
        let freshQueueLimits = await ActiveAIQueue().limitsForTesting
        #expect(freshQueueLimits === AIRequestLimits.shared)
    }

    @Test("a 429 with no Retry-After waits the configured fallback")
    func aRateLimitWithoutRetryAfterWaitsTheFallback() {
        let limits = AIRequestLimits()
        let now = Date()
        #expect(limits.rateLimitWait(now: now) == 0)
        limits.noteRateLimited(retryAfter: nil, now: now)
        #expect(abs(limits.rateLimitWait(now: now) - SyncConfig.llmRateLimitFallbackSeconds) < 0.001)
        // A shorter wait never cuts a longer one short.
        limits.noteRateLimited(retryAfter: 1, now: now)
        #expect(abs(limits.rateLimitWait(now: now) - SyncConfig.llmRateLimitFallbackSeconds) < 0.001)
    }
}
