/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import Synchronization
@testable import TabMail

// Tests for AIService.byokBundle — the synchronous resolver that
// BackendClient.augmentRequestWithDefaults reads to attach a per-tier BYOK
// config onto every outbound completions request.
//
// Storage layout under test:
//   UserDefaults["byok.background.provider"] / .model
//   UserDefaults["byok.interactive.provider"] / .model
//   Keychain (BYOK accessors): account="background" / "interactive"

@Suite("AIService BYOK bundle resolver", .serialized, .processGlobalState)
struct AIServiceBYOKBundleTests {

    /// Clear all BYOK state so tests can start from a known baseline. Each
    /// test calls this in setUp + tearDown.
    ///
    /// Also clears any lingering demo session — the simulator Keychain
    /// persists across test runs, and AIService.byokBundle returns nil while
    /// a demo session exists (see DemoTokenManager.hasSession defense-in-depth).
    /// If a prior run left a demo JWT, every "expect non-nil bundle" assertion
    /// silently fails.
    static func clearAllBYOK() {
        DemoTokenManager.clearSession()
        for tier in ["background", "interactive"] {
            UserDefaults.standard.removeObject(forKey: AIService.byokProviderKey(tier: tier))
            for provider in ["openai", "anthropic", "google"] {
                UserDefaults.standard.removeObject(forKey: AIService.byokModelKey(tier: tier, provider: provider))
            }
        }
        for provider in ["openai", "anthropic", "google"] {
            KeychainHelper.deleteBYOK(provider: provider)
        }
    }

    @Test("Returns nil when no tier is configured (defaults to TabMail pool)")
    func nilWhenUnconfigured() {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        #expect(AIService.shared.byokBundle == nil)
    }

    @Test("Returns nil when both tiers explicitly set to 'tabmail' sentinel")
    func nilWhenAllTabMail() {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("tabmail", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("tabmail", forKey: AIService.byokProviderKey(tier: "interactive"))
        #expect(AIService.shared.byokBundle == nil)
    }

    @Test("Returns config with only background when only background is configured")
    func onlyBackgroundConfigured() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("gpt-5.5", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        try KeychainHelper.saveBYOK("sk-test-bg", provider: "openai")

        let bundle = try #require(AIService.shared.byokBundle)
        #expect(bundle.background?.provider == "openai")
        #expect(bundle.background?.model == "gpt-5.5")
        #expect(bundle.background?.api_key == "sk-test-bg")
        #expect(bundle.interactive == nil)
    }

    @Test("Returns nil when provider set but model missing (partial config)")
    func partialConfigSkipped() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("anthropic", forKey: AIService.byokProviderKey(tier: "interactive"))
        // model is intentionally NOT set
        try KeychainHelper.saveBYOK("sk-ant-test", provider: "anthropic")

        // Partial → skipped, bundle empty → nil
        #expect(AIService.shared.byokBundle == nil)
    }

    @Test("Returns nil when key missing in Keychain")
    func missingKeySkipped() {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("google", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("gemini-3-flash-preview", forKey: AIService.byokModelKey(tier: "background", provider: "google"))
        // Keychain deliberately empty
        #expect(AIService.shared.byokBundle == nil)
    }

    @Test("Returns full config with both tiers when both are configured")
    func bothTiersConfigured() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("gpt-5.5", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        try KeychainHelper.saveBYOK("sk-bg-key", provider: "openai")

        UserDefaults.standard.set("anthropic", forKey: AIService.byokProviderKey(tier: "interactive"))
        UserDefaults.standard.set("claude-opus-4-7", forKey: AIService.byokModelKey(tier: "interactive", provider: "anthropic"))
        try KeychainHelper.saveBYOK("sk-ant-int-key", provider: "anthropic")

        let bundle = try #require(AIService.shared.byokBundle)
        #expect(bundle.background?.provider == "openai")
        #expect(bundle.interactive?.provider == "anthropic")
        #expect(bundle.background?.api_key == "sk-bg-key")
        #expect(bundle.interactive?.model == "claude-opus-4-7")
    }

    @Test("Returns nil during a demo session, even with BYOK fully configured")
    func nilDuringDemo() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }

        // Configure BYOK fully so the only path back to nil is the demo gate.
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("gpt-5.5", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        try KeychainHelper.saveBYOK("sk-test", provider: "openai")
        // Sanity: without a demo session, the bundle resolves.
        #expect(AIService.shared.byokBundle != nil)

        // Simulate a demo session by writing a fake JSON envelope at the demo
        // Keychain key. DemoTokenManager.hasSession() only checks for the
        // presence of the key — content doesn't need to be a real session.
        let fakeSession = """
        {"accessToken":"demo-fake","sub":"00000000-0000-4000-8000-44454d4f0000","expiresAt":9999999999}
        """.data(using: .utf8)!
        try KeychainHelper.save(fakeSession, for: "demo_session")
        defer { KeychainHelper.delete(key: "demo_session") }

        // With a demo session present, bundle must be nil.
        #expect(AIService.shared.byokBundle == nil)
    }

    @Test("Mixing 'tabmail' sentinel for one tier returns only the BYOK tier")
    func mixedSentinelAndBYOK() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("tabmail", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("google", forKey: AIService.byokProviderKey(tier: "interactive"))
        UserDefaults.standard.set("gemini-3.1-pro-preview", forKey: AIService.byokModelKey(tier: "interactive", provider: "google"))
        try KeychainHelper.saveBYOK("AIzaTestKey-with-correct-length-padding", provider: "google")

        let bundle = try #require(AIService.shared.byokBundle)
        #expect(bundle.background == nil)
        #expect(bundle.interactive?.provider == "google")
    }

    @Test("Switching active provider picks up the other provider's shared key + per-tier model")
    func switchingProvidersPicksUpOtherProvidersConfig() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }

        // Pre-stage per-provider keys (one each) and per-(tier, provider) models.
        try KeychainHelper.saveBYOK("sk-oai", provider: "openai")
        try KeychainHelper.saveBYOK("sk-ant", provider: "anthropic")
        UserDefaults.standard.set("gpt-5.5", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        UserDefaults.standard.set("claude-opus-4-7", forKey: AIService.byokModelKey(tier: "background", provider: "anthropic"))

        // Active provider = OpenAI. Resolver picks OpenAI's shared key + tier model.
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        var bundle = try #require(AIService.shared.byokBundle)
        #expect(bundle.background?.provider == "openai")
        #expect(bundle.background?.model == "gpt-5.5")
        #expect(bundle.background?.api_key == "sk-oai")

        // Flip → Anthropic. Resolver picks Anthropic's shared key + tier model.
        UserDefaults.standard.set("anthropic", forKey: AIService.byokProviderKey(tier: "background"))
        bundle = try #require(AIService.shared.byokBundle)
        #expect(bundle.background?.provider == "anthropic")
        #expect(bundle.background?.model == "claude-opus-4-7")
        #expect(bundle.background?.api_key == "sk-ant")
    }

    @Test("One key services BOTH tiers when both route to the same provider")
    func sharedKeyAcrossTiers() throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }

        // Single OpenAI key, two different OpenAI models per-tier.
        try KeychainHelper.saveBYOK("sk-shared-oai", provider: "openai")
        UserDefaults.standard.set("gpt-5.4-mini", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        UserDefaults.standard.set("gpt-5.5-pro", forKey: AIService.byokModelKey(tier: "interactive", provider: "openai"))

        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "interactive"))

        let bundle = try #require(AIService.shared.byokBundle)
        #expect(bundle.background?.api_key == "sk-shared-oai")
        #expect(bundle.interactive?.api_key == "sk-shared-oai")
        #expect(bundle.background?.model == "gpt-5.4-mini")
        #expect(bundle.interactive?.model == "gpt-5.5-pro")
    }

    /// A request carries no bundle of its own until `BackendClient` attaches the configured one
    /// (`augmentRequestWithDefaults`), on the queue's path and the user's alike: the configured key a
    /// rejection names is held for the queue's next request, and the user's answered request lets it go
    /// (ios#1969). Here, beside the other tests that set the configured keys, so none of them clears these
    /// while this runs.
    @Test("The configured bundle a request takes is the one a rejection holds and an answer lets go")
    func theConfiguredBundleIsHeldAndReleased() async throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("gpt-5.5", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        try KeychainHelper.saveBYOK("sk-test-bg", provider: "openai")
        let configured = try #require(AIService.shared.byokBundle)

        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let fixedAtProvider = Mutex(false)
        http.register(path: "/completions/chat", method: "POST") { _ in
            let final = fixedAtProvider.withLock { $0 }
                ? #"{"assistant":"Here is the answer.","byok_routed":true,"byok_tier":"background"}"#
                : #"{"assistant":null,"error":null,"byok_routed":true,"byok_tier":"background","error_code":"byok_key_rejected"}"#
            return .bytes(Data(("event: final\ndata: " + final + "\n\n").utf8), contentType: "text/event-stream")
        }
        let limits = AIRequestLimits()
        let backend = BackendClient(llmSession: http.session, isAIOff: { false }, limits: limits)
        let request = CompletionsRequest(messages: [], client_timezone: "UTC", disable_tools: nil,
                                         web_search_enabled: false, byok: nil)

        // The user's own request is answered with the rejection: the configured key is held.
        _ = try await backend.sendCompletionsDirect(request, privacy: nil)
        #expect(limits.isRejected(configured), "the rejection holds the configured key")
        // A queue job's request, with no bundle of its own, is refused unsent.
        await #expect(throws: BYOKKeyRejectedError.self) {
            _ = try await AIRequestLimits.$queueJob.withValue(true) {
                try await backend.sendCompletions(request, privacy: nil)
            }
        }
        // The reply job's tool loop takes the configured bundle as well.
        await #expect(throws: BYOKKeyRejectedError.self) {
            _ = try await AIRequestLimits.$queueJob.withValue(true) {
                try await backend.sendCompletionsWithTools(request, privacy: try PrivacyToolLoop(.text, scope: .single()))
            }
        }
        #expect(http.recordedCalls().count == 1)
        // The provider takes the key again; the user's next request is answered and lets it go.
        fixedAtProvider.withLock { $0 = true }
        _ = try await backend.sendCompletionsDirect(request, privacy: nil)
        #expect(!limits.isRejected(configured))
    }

    /// The AI queue as the app builds it reads the configured bundle and Device Sync's connection itself: a
    /// rejection of the configured key holds the jobs that run on it (ios#1969, ios#2249).
    @Test("The queue's own readers hold its jobs for a rejected configured key")
    func theQueuesDefaultReadersHoldForTheConfiguredKey() async throws {
        Self.clearAllBYOK()
        defer { Self.clearAllBYOK() }
        UserDefaults.standard.set("openai", forKey: AIService.byokProviderKey(tier: "background"))
        UserDefaults.standard.set("gpt-5.5", forKey: AIService.byokModelKey(tier: "background", provider: "openai"))
        try KeychainHelper.saveBYOK("sk-test-bg", provider: "openai")
        let configured = try #require(AIService.shared.byokBundle)
        try #require(!DeviceSyncService.checkConnected(), "control: Device Sync is not connected in tests")

        let limits = AIRequestLimits()
        let queue = ActiveAIQueue(limits: limits)
        await queue.setDispatchSuppressedForTesting(true)
        await queue.enqueue(headerId: "byok-default-header", accountId: "byok-default-account", windowExempt: true)
        let admitted = await queue.queuedJobsForTesting
        try #require(!admitted.isEmpty, "control: the window-exempt offer is admitted")
        limits.noteAnswer(errorCode: "byok_key_rejected", tier: "background", byok: configured)
        await queue.launchCandidatesForTesting()
        let left = await queue.queuedJobsForTesting
        // The prepared reply runs on TabMail's own model here.
        #expect(left.map(\.jobType) == [.reply], "jobs left: \(left.map(\.jobType))")
    }
}
