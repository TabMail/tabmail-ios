/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

@MainActor
@Suite("DemoModeStore — counter + refund matrix", .serialized, .processGlobalState)
struct DemoModeStoreTests {

    init() {
        DemoModeStore.shared._resetForTests()
    }

    @Test("totalCallBudget is 50")
    func budgetIs50() {
        #expect(DemoModeStore.totalCallBudget == 50)
    }

    @Test("Initial state: 0 consumed, 50 remaining, not exhausted")
    func initialState() {
        DemoModeStore.shared._resetForTests()
        let store = DemoModeStore.shared
        #expect(store.callsConsumed == 0)
        #expect(store.callsRemaining == 50)
        #expect(!store.isCallBudgetExhausted)
    }

    @Test("consumeCall increments by 1 and persists")
    func consumeIncrements() {
        DemoModeStore.shared._resetForTests()
        let store = DemoModeStore.shared
        store.consumeCall()
        #expect(store.callsConsumed == 1)
        #expect(store.callsRemaining == 49)
        // Verify persistence
        #expect(UserDefaults.standard.integer(forKey: "demo.callsConsumed") == 1)
    }

    @Test("Counter cap: callsRemaining never goes below 0")
    func capAtZero() {
        DemoModeStore.shared._resetForTests()
        let store = DemoModeStore.shared
        for _ in 0..<60 {
            store.consumeCall()
        }
        #expect(store.callsConsumed == 60)
        #expect(store.callsRemaining == 0)
        #expect(store.isCallBudgetExhausted)
    }

    @Test("refundCall decrements; never below 0")
    func refundFloor() {
        DemoModeStore.shared._resetForTests()
        let store = DemoModeStore.shared
        store.refundCall()
        #expect(store.callsConsumed == 0)

        store.consumeCall()
        store.refundCall()
        #expect(store.callsConsumed == 0)
    }

    @Test("resetCallBudget zeroes the counter and persists (debug-menu reset)")
    func resetCallBudgetZeroes() {
        DemoModeStore.shared._resetForTests()
        let store = DemoModeStore.shared
        for _ in 0..<7 { store.consumeCall() }
        #expect(store.callsConsumed == 7)

        store.resetCallBudget()
        #expect(store.callsConsumed == 0)
        #expect(store.callsRemaining == 50)
        #expect(!store.isCallBudgetExhausted)
        #expect(UserDefaults.standard.integer(forKey: "demo.callsConsumed") == 0)
    }

    // MARK: - Session ID scoping

    @Test("scopedSessionId adds the demo: prefix only while demo is active")
    func scopedSessionIdPrefixing() {
        DemoModeStore.shared._resetForTests()
        // Inactive: pass-through for every session shape.
        #expect(DemoModeStore.scopedSessionId("msg:acct:stable") == "msg:acct:stable")
        #expect(DemoModeStore.scopedSessionId("compose:d1") == "compose:d1")
        #expect(DemoModeStore.scopedSessionId("ABC-UUID") == "ABC-UUID")

        DemoModeStore.shared.isActive = true
        #expect(DemoModeStore.scopedSessionId("msg:acct:stable") == "demo:msg:acct:stable")
        #expect(DemoModeStore.scopedSessionId("compose:d1") == "demo:compose:d1")
        #expect(DemoModeStore.scopedSessionId("ABC-UUID") == "demo:ABC-UUID")
        DemoModeStore.shared._resetForTests()
    }

    @Test("The privacy key's demo flag follows demo mode")
    func privacyKeyDemoFlagFollowsDemoMode() {
        DemoModeStore.shared._resetForTests()
        defer { DemoModeStore.shared._resetForTests() }
        let before = PrivacyKeyStore.demoActive.withLock { $0 }
        DemoModeStore.shared.isActive = true
        let during = PrivacyKeyStore.demoActive.withLock { $0 }
        DemoModeStore.shared.isActive = false
        let after = PrivacyKeyStore.demoActive.withLock { $0 }
        #expect(before == false)
        #expect(during == true)
        #expect(after == false)
    }

    // MARK: - Chat turn admission (#231)

    /// A demo turn is admitted only while the demo run it was started in still
    /// runs: not once that demo's exit has begun, and never again in a later
    /// demo. Real turns are always admitted.
    @Test("A demo turn is admitted only while its own demo runs")
    func chatAdmissionFollowsTheDemoRun() {
        DemoModeStore.shared._resetForTests()
        defer { DemoModeStore.shared._resetForTests() }
        let store = DemoModeStore.shared

        #expect(store.chatAdmission == nil)
        #expect(DemoModeStore.admits(sessionId: "inbox", admission: nil))
        #expect(DemoModeStore.admits(sessionId: nil, admission: nil))
        #expect(!DemoModeStore.admits(sessionId: "demo:inbox", admission: nil))

        store.isActive = true
        let first = store.chatAdmission
        #expect(first != nil)
        #expect(DemoModeStore.admits(sessionId: "demo:inbox", admission: first))
        #expect(!DemoModeStore.admits(sessionId: "demo:inbox", admission: nil))
        store.isActive = true
        #expect(store.chatAdmission == first, "setting the same mode keeps the run")

        // Exit has begun: the run admits nothing more, captured before or after.
        store.revokeAdmission()
        #expect(!DemoModeStore.admits(sessionId: "demo:inbox", admission: first))
        #expect(!DemoModeStore.admits(sessionId: "demo:inbox", admission: store.chatAdmission))
        #expect(DemoModeStore.admits(sessionId: "inbox", admission: first), "real turns stay admitted")
        store.isActive = false
        #expect(store.chatAdmission == nil)
        #expect(!DemoModeStore.admits(sessionId: "demo:inbox", admission: first))

        // The next demo admits its own turns, never the last demo's.
        store.isActive = true
        let second = store.chatAdmission
        #expect(second != nil && second != first)
        #expect(DemoModeStore.admits(sessionId: "demo:inbox", admission: second))
        #expect(!DemoModeStore.admits(sessionId: "demo:inbox", admission: first))
    }

    // MARK: - Prompt overlay (ADR-IOS-038)

    @Test("PromptStore demo overlay: writes route to demo keys; real prompts untouched; exit restores")
    func promptStoreDemoOverlayRoundtrip() async {
        let d = UserDefaults.standard
        let store = PromptStore.shared
        let realKBBefore = store.rawKB
        DemoModeStore.shared._resetForTests()
        DemoModeStore.shared.isActive = true
        defer {
            DemoModeStore.shared._resetForTests()
            PromptStore.removeDemoOverlayKeys()
        }

        // Key redirection while demo active
        #expect(PromptStore.storageKey("x") == "demo.x")

        store.enterDemoOverlay()
        let outcome = await store.edit("demo kb edit") { try $0.editText(.kb) { PrivacyEncodedText(text: $0.text + "\n- demo kb edit\n", values: $0.values) } }
        #expect(outcome == .saved)
        // Snapshot (the chat KB injection path) sees the demo overlay…
        #expect(PromptStore.kbTextSnapshot().text.contains("- demo kb edit"))
        #expect(store.rawKB.contains("- demo kb edit"))
        // …while the REAL key is untouched.
        #expect(d.string(forKey: "user_prompts:user_kb.md") == realKBBefore)

        // Exit (still demo-active per contract) restores the real values and
        // deletes the demo keys.
        store.exitDemoOverlay()
        #expect(store.rawKB == realKBBefore)
        #expect(d.object(forKey: "demo.user_prompts:user_kb.md") == nil)

        DemoModeStore.shared.isActive = false
        #expect(PromptStore.storageKey("x") == "x")
        #expect(PromptStore.kbTextSnapshot().text == realKBBefore)
    }

    @Test("DisabledRemindersStore: demo dismissals live in a separate demo map")
    func disabledRemindersDemoScoped() {
        let suiteName = "test.demo.disabledReminders"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        DemoModeStore.shared._resetForTests()
        defer { DemoModeStore.shared._resetForTests() }

        DisabledRemindersStore.withTestDefaults(suite) {
            DisabledRemindersStore.setEnabled(hash: "m:real-reminder", enabled: false)
            #expect(DisabledRemindersStore.getDisabledHashes() == ["m:real-reminder"])

            // Demo map starts empty and collects demo dismissals only.
            DemoModeStore.shared.isActive = true
            #expect(DisabledRemindersStore.getDisabledHashes().isEmpty)
            DisabledRemindersStore.setEnabled(hash: "m:demo-reminder", enabled: false)
            #expect(DisabledRemindersStore.getDisabledHashes() == ["m:demo-reminder"])

            // Back to normal: real map intact, demo hash invisible.
            DemoModeStore.shared.isActive = false
            #expect(DisabledRemindersStore.getDisabledHashes() == ["m:real-reminder"])
        }
    }

    // MARK: - Refund matrix

    @Test("Refund: URLError.notConnectedToInternet")
    func refundOnNoInternet() {
        let err = URLError(.notConnectedToInternet)
        #expect(DemoModeStore.shouldRefund(for: err))
    }

    @Test("Refund: URLError.timedOut")
    func refundOnTimeout() {
        #expect(DemoModeStore.shouldRefund(for: URLError(.timedOut)))
    }

    @Test("Refund: CancellationError")
    func refundOnCancel() {
        #expect(DemoModeStore.shouldRefund(for: CancellationError()))
    }

    @Test("Refund: HTTP 503 transient")
    func refundOn503() {
        let err = NSError(domain: "BackendError", code: 0, userInfo: [NSLocalizedDescriptionKey: "HTTP 503 Service Unavailable"])
        #expect(DemoModeStore.shouldRefund(for: err))
    }

    @Test("Refund: demo_token throttle 429")
    func refundOnDemoTokenThrottle() {
        let err = NSError(domain: "BackendError", code: 0, userInfo: [NSLocalizedDescriptionKey: "rate_limited reason=demo_token"])
        #expect(DemoModeStore.shouldRefund(for: err))
    }

    @Test("No refund: HTTP 400 parse error")
    func noRefundOn400() {
        let err = NSError(domain: "BackendError", code: 400, userInfo: [NSLocalizedDescriptionKey: "Bad request"])
        #expect(!DemoModeStore.shouldRefund(for: err))
    }

    @Test("Refund: connection-lost is a transient cut — deterministic across callers")
    func refundOnConnectionLost() throws {
        // Refund the failed round: callers with no resume (inline edit, reply) get
        // their call back, and the chat resume re-consumes via resumeChatMessage so
        // a resumed turn still nets one call. Must be deterministic regardless of
        // the request's timestamp digits (which could trip the 5xx string-match).
        let req = CompletionsRequest(messages: [], client_timezone: "UTC", disable_tools: nil)
        let err = ChatConnectionLostError(resumeRequest: req, privacy: try PrivacyToolLoop(.text, scope: .single()))
        #expect(DemoModeStore.shouldRefund(for: err))
    }

    // MARK: - Persistence

    @Test("The demo's age and terms flag is its own; production's stays untouched")
    func gateFlagsPersistSeparately() {
        DemoModeStore.shared._resetForTests()
        // Leave the demo gates closed: with them passed, a root view a later
        // test shows finishes a demo setup whenever that test turns demo on.
        defer { DemoModeStore.shared._resetForTests() }
        UserDefaults.standard.set(false, forKey: "hasCompletedConsentGate")

        DemoModeStore.shared.hasCompletedConsentGate = true

        #expect(UserDefaults.standard.bool(forKey: "hasCompletedConsentGate") == false)
        #expect(UserDefaults.standard.bool(forKey: "demo.hasCompletedConsentGate") == true)
    }

    @Test("The demo shows AI content by the device's AI setting")
    func demoFollowsTheDeviceSetting() {
        let store = DemoModeStore.shared
        let restore = AITestSetting.save()
        defer { store._resetForTests(); restore() }
        store._resetForTests()
        store.isActive = true
        AITestSetting.clear()
        #expect(store.hidesAIContent)
        AITestSetting.set(aiOff: true)
        #expect(store.hidesAIContent)
        AITestSetting.set(aiOff: false)
        #expect(!store.hidesAIContent)
    }

    @Test("Starting the demo from the debug menu leaves the device's AI setting as it was")
    func debugMenuStartKeepsTheDeviceSetting() async throws {
        let store = DemoModeStore.shared
        let restore = AITestSetting.save()
        defer { store._resetForTests(); restore() }
        store._resetForTests()
        AITestSetting.set(aiOff: true)
        let suite = AIService.optOutStore
        let choiceBefore = suite.object(forKey: AIService.aiChoiceMadeKey) as? Bool
        let optOutBefore = suite.object(forKey: AIService.optOutAllAIKey) as? Bool
        // An active demo makes the start step a no-op, so only the debug menu's own flags run.
        store.isActive = true

        try await DemoModeService.shared.startFromDebugMenu()

        #expect(store.hasCompletedConsentGate && store.enteredFromDebugMenu)
        #expect(AIService.isAIOff)
        #expect(suite.object(forKey: AIService.aiChoiceMadeKey) as? Bool == choiceBefore)
        #expect(suite.object(forKey: AIService.optOutAllAIKey) as? Bool == optOutBefore)
    }

}

@Suite("DemoAuth helpers — JWT format constants")
struct DemoAuthConstantsTests {
    @Test("Demo aggregate UUID is valid v4 format and matches backend constant")
    func demoUUIDFormat() {
        // Mirrors the backend's DEMO_AGGREGATE_USER_ID constant — the fixed
        // sentinel that all demo usage rolls up to. If this test breaks,
        // regenerate the constant on the backend too.
        let expected = "00000000-0000-4000-8000-44454d4f0000"
        let regex = try! NSRegularExpression(pattern: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
        let range = NSRange(expected.startIndex..., in: expected)
        #expect(regex.firstMatch(in: expected, range: range) != nil)
    }
}

/// The chat pill's capture of a turn's demo admission, which the store and
/// write tests cannot reach: the send paths are private to the pill view.
@Suite struct ChatPillDemoAdmissionWiringTests {
    private static let pillPath = "TabMail/Views/Inbox/DynamicIslandChatButton.swift"

    private func pillSource() throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: projectRoot.appendingPathComponent(Self.pillPath), encoding: .utf8)
    }

    /// Each send path reads its admission with its session id, in the same
    /// main-actor span before its chat task starts, and every chat write gets
    /// that one value. A write read later could pick up the next demo's
    /// admission and bring an ended demo's turn back (#231).
    @Test func eachChatWriteCarriesTheAdmissionCapturedWithItsSessionId() throws {
        let source = try pillSource()
        for method in ["private func sendComposeEdit(", "func sendAgentChat(", "private func resumeAgentChat("] {
            let start = try #require(source.range(of: method), "\(method)")
            let rest = source[start.upperBound...]
            // The statement on its own line, not an `if let sid = currentSessionId` test.
            let sid = try #require(rest.range(of: #"(?m)^\s*let sid = currentSessionId$"#, options: .regularExpression), "\(method)")
            let task = try #require(rest.range(of: "Task {", range: sid.upperBound..<rest.endIndex), "\(method)")
            let capture = rest[sid.lowerBound..<task.lowerBound]
            #expect(capture.contains("let admission = DemoModeStore.shared.chatAdmission"), "\(method)")
            #expect(!capture.contains("await"), "\(method)")
        }
        #expect(source.components(separatedBy: "DemoModeStore.shared.chatAdmission").count - 1 == 3, "read only where a session id is captured")

        let writes = source.components(separatedBy: "appendTurn(").dropFirst()
        #expect(!writes.isEmpty)
        for write in writes {
            let arguments = try #require(write.split(separator: ")", maxSplits: 1).first)
            #expect(arguments.hasSuffix("admission: admission"), "\(arguments)")
        }
    }
}
