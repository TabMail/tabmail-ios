/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The AI writers of the knowledge base keep, beside what they write, the values their request's filter hid in it:
/// `kb_add` and `reminder_add` in a filtered tool round, and the refine. Each runs for real (the tools in a real tool
/// loop round, the refine against a mock backend), and the tests read the field's stored set.
@MainActor
@Suite("Knowledge base writers keep the values their request hid", .serialized, .processGlobalState)
struct KBHiddenValuesWriterTests {
    let store = PromptStore.shared

    /// Device Sync off for the test; returns the restore.
    private func quiet() -> () -> Void {
        let key = "device_sync_auto_enabled"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        DeviceSyncService.shared.disconnect()
        return { UserDefaults.standard.set(saved, forKey: key) }
    }

    /// A chat session of six turns, each the words given.
    private static func turns(_ words: String) -> [ChatTurn] {
        ["user", "assistant", "user", "assistant", "user", "assistant"].map { role in
            ChatTurn(id: ChatTurn.generateId(), timestamp: Date().timeIntervalSince1970 * 1000, role: role,
                     content: words, userMessage: role == "user" ? words : nil, type: "normal", chars: words.count,
                     renderedContent: nil, sessionId: nil, remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil)
        }
    }

    private var hidden: [PrivacyHiddenValue] { store.bullets.engine.state(.kb).hidden }

    private static func code(_ value: String) -> PrivacyHiddenValue {
        PrivacyHiddenValue(kind: "CODE", value: value)
    }

    /// A request that hides two codes, each after its cue.
    private static func request(_ written: String, _ other: String) -> String {
        "My verification code is \(written). My other verification code is \(other)."
    }

    @Test("kb_add keeps the values the chain hid in the bullet it writes, and no other")
    func kbAddKeepsItsValues() async throws {
        let unquiet = quiet()
        defer { unquiet() }
        let tag = PromptStoreTestCleanup.tag()
        let (loop, output) = try await PrivacyToolHarness.round(
            of: KBAddTool(), arguments: ["statement": .string("\(tag) door code 482193")], request: Self.request("482193", "553311"))
        #expect(output == "Added to knowledge base.", "\(output)")
        #expect(!loop.hiddenValues(stored: ["553311"]).isEmpty, "control: the chain hid the other code too")
        #expect(hidden.contains(Self.code("482193")))
        #expect(!hidden.contains(Self.code("553311")), "a value the chain hid that the bullet does not hold is not kept")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        #expect(!hidden.contains(Self.code("482193")), "deleting the bullet drops its value")
    }

    @Test("reminder_add keeps the values the chain hid in the reminder it writes, and no other")
    func reminderAddKeepsItsValues() async throws {
        let unquiet = quiet()
        defer { unquiet() }
        let tag = PromptStoreTestCleanup.tag()
        let (loop, output) = try await PrivacyToolHarness.round(
            of: ReminderAddTool(), arguments: ["text": .string("\(tag) call about 618204"), "due_date": .string("2099/01/02")],
            request: Self.request("618204", "739125"))
        #expect(output.contains("ok"), "\(output)")
        #expect(!loop.hiddenValues(stored: ["739125"]).isEmpty, "control: the chain hid the other code too")
        #expect(hidden.contains(Self.code("618204")))
        #expect(!hidden.contains(Self.code("739125")))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        #expect(!hidden.contains(Self.code("618204")))
    }

    @Test("A duplicate kb_add is no change and adds no value")
    func duplicateAddsNothing() async throws {
        let unquiet = quiet()
        defer { unquiet() }
        let tag = PromptStoreTestCleanup.tag()
        let statement: [String: JSONValue] = ["statement": .string("\(tag) door code 482193")]
        #expect(try await KBAddTool().execute(arguments: statement) == "Added to knowledge base.")
        #expect(!hidden.contains(Self.code("482193")), "control: a write outside a filtered chain adds nothing")
        let (_, output) = try await PrivacyToolHarness.round(of: KBAddTool(), arguments: statement, request: Self.request("482193", "553311"))
        #expect(output == "No change (duplicate or unchanged).", "\(output)")
        #expect(!hidden.contains(Self.code("482193")))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("The refine keeps the values its request hid that stand in the refined knowledge base, with the real value stored")
    func refineKeepsItsValues() async throws {
        let unquiet = quiet()
        defer { unquiet() }
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        let tag = PromptStoreTestCleanup.tag()
        let current = store.rawKB
        let http = PrivacySingleShotCallerTests.echoing { placeholder in
            ["refined_kb": current + "\n- \(tag) door code \(placeholder)\n"]
        }
        defer { http.close() }
        let service = KBRefinementService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }))
        await service.refineKB(sessionTurns: Self.turns(Self.request("846215", "951326")))
        let sent = PrivacySingleShotCallerTests.sentText(http)
        #expect(!sent.contains("846215") && !sent.contains("951326"), "control: the request hid both codes")
        #expect(store.shown(.knowledgeBase).contains { $0.text == "\(tag) door code 846215" }, "the refined KB holds the real value")
        #expect(hidden.contains(Self.code("846215")))
        #expect(!hidden.contains(Self.code("951326")), "a value the request hid that the refined KB does not hold is not kept")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    /// The refine adds the values its request hid that stand in its answer even when the answer is the knowledge base
    /// as it was: the request hid a value the knowledge base already held, and the next request must hide it too.
    @Test("A refine that leaves the knowledge base as it was still keeps the values its request hid there")
    func refineUnchangedKeepsItsValues() async throws {
        let unquiet = quiet()
        defer { unquiet() }
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        let tag = PromptStoreTestCleanup.tag()
        #expect(try await KBAddTool().execute(arguments: ["statement": .string("\(tag) door code 846215")]) == "Added to knowledge base.")
        #expect(!hidden.contains(Self.code("846215")), "control: the value is not kept before the refine")
        let before = store.rawKB
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { request in
            let sentKB = PrivacySingleShotCallerTests.message(request.body)?["current_user_kb_md"] as? String ?? ""
            return PrivacySingleShotTests.finalEvent(["refined_kb": sentKB])
        }
        defer { http.close() }
        let service = KBRefinementService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }))
        await service.refineKB(sessionTurns: Self.turns(Self.request("846215", "951326")))
        #expect(http.recordedCalls().count == 1)
        #expect(!PrivacySingleShotCallerTests.sentText(http).contains("846215"), "control: the request hid the code")
        #expect(Bullets.same(store.rawKB, before), "the answer is the knowledge base as it was")
        #expect(hidden.contains(Self.code("846215")))
        #expect(!hidden.contains(Self.code("951326")))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("An AI write that leaves the text as it was but adds a value is saved and sent")
    func setOnlyWriteIsSavedAndSent() {
        let device = DeviceDefaults()
        defer { device.dispose() }
        let bullet = Bullet(section: "", text: "Door code 482193", name: "ffff0000ffff0001", n: 1)
        device.storeStates([.kb: ([bullet], [bullet.name: 1])])
        let prompts = PromptBulletSync(store: UserDefaultsBulletStore(defaults: device.defaults), catalog: .init(defaults: []),
                                       skeleton: PromptStore.skeleton)
        var sent: [String] = []
        prompts.send = { sent.append($0) }
        let read = prompts.readForEdit(.kb)
        guard let captured = read.captured else { Issue.record("no labels to commit against"); return }
        #expect(prompts.commitEdit(.kb, captured: captured, text: read.text).outcome == .unchanged, "control: no change, nothing sent")
        #expect(sent.isEmpty)
        let result = prompts.commitEdit(.kb, captured: captured, text: read.text, hidden: [Self.code("482193")])
        #expect(result.outcome == .saved)
        #expect(prompts.engine.state(.kb).hidden == [Self.code("482193")])
        #expect(sent.count == 1)
        #expect(sent.allSatisfy { $0.contains(#""hidden":[{"kind":"CODE","value":"482193"}]"#) })
    }
}
