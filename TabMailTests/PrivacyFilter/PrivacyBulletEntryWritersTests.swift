/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Stored AI text in the knowledge base and the rules, through each writer and reader that keeps it: a hidden value is
/// stored as its id with its entry (never written out), and reads as the exact value wherever a person or a request
/// reads it.
///
/// THE PROPERTIES pinned here:
///  1. The knowledge-base tools, run by the chat loop on a flagged request, store the model's form with its entry.
///  2. The knowledge-base refine keeps a stored bullet's entry and stores a new fact with its entry. The refine and both
///     action-rule writers never send, reword or delete a bullet whose entry this device lacks.
///  3. The extension's prompt mirror carries the entries, and the extension reads them back with the text.
///  4. A history entry keeps the entries: a restore brings a deleted bullet back with its entry, and the history reads
///     decoded; an entry recorded before entries were kept reads as written.
///  5. An action-rules patch matches its lines as a person reads them: a DEL or a duplicate ADD naming a value by its
///     id finds the rule holding the value written out, and the other way round.
@MainActor
@Suite("Stored AI text in the knowledge base and rules, each writer and reader", .serialized, .processGlobalState)
struct PrivacyBulletEntryWritersTests {
    typealias Caller = PrivacySingleShotCallerTests
    typealias Loop = PrivacyToolLoopTests
    typealias Shot = PrivacySingleShotTests
    let store = PromptStore.shared

    /// A value stored as its id with its entry, as a writer before the test left it.
    static let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")
    static let actionHeader = "# Emails to be marked as `delete` (DO NOT EDIT/DELETE THIS SECTION HEADER)"

    /// Device Sync off for the test; returns the restore.
    private func quiet() -> () -> Void {
        let key = "device_sync_auto_enabled"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        DeviceSyncService.shared.disconnect()
        return { UserDefaults.standard.set(saved, forKey: key) }
    }

    private func withAIOn<T>(_ body: () async throws -> T) async rethrows -> T {
        let restore = AITestSetting.save()
        defer { restore() }
        AITestSetting.set(aiOff: false)
        return try await body()
    }

    /// The first line of `field` holding `marker`: as stored, and as a person reads it.
    private func line(_ field: BulletField, _ marker: String) -> (stored: String, shown: String) {
        let snapshot = PromptStore.storedSnapshot(field)
        let stored = snapshot.text.split(separator: "\n").map(String.init).first { $0.contains(marker) } ?? ""
        return (stored, PrivacyStoredText.decode(stored, values: snapshot.values))
    }

    /// A knowledge-base bullet stored with the gate code's id and entry.
    private func seedKB(_ tag: String, values: PrivacyValues = PrivacyValues([Self.gate])) async -> PromptEditOutcome {
        await store.edit("seed kb") { hold in
            try hold.editText(.kb) { current in
                PrivacyEncodedText(text: current.text + "\n- \(tag) gate [CODE_k3m9q2x7wd]",
                                   values: current.values.merging(values))
            }
        }
    }

    // MARK: - 1. The knowledge-base tools

    @Test("kb_add and reminder_add, run by the chat loop on a flagged request, store the model's form: the line holds the id and no value, and reads as the value")
    func knowledgeBaseToolsStoreTheModelForm() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        await ToolRegistry.shared.ensureDefaultToolsRegistered()
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let rounds = Rounds()
        http.register(path: "/completions/chat", method: "POST") { request in
            guard rounds.next() == 1 else { return Loop.stream(["assistant": "Done."]) }
            let p = Loop.firstPlaceholder(request.body)
            return Loop.toolRound([
                ("call-1", "kb_add", #"{"statement":"\#(tag) door code \#(p)"}"#),
                ("call-2", "reminder_add", #"{"text":"\#(tag) call about \#(p)"}"#),
            ])
        }
        _ = try await withAIOn {
            try await Loop.client(http).sendCompletionsWithToolsDirect(Loop.chatRequest(Loop.codeText),
                                                                       privacy: try Loop.sessionLoop(),
                                                                       invocation: CardAnswerSink(accept: true).invocation)
        }
        #expect(http.recordedCalls().count == 2, "control: the tool round and the answer")
        for marker in ["\(tag) door code", "\(tag) call about"] {
            let (stored, shown) = line(.kb, marker)
            #expect(stored.contains(marker + " [CODE_"), "the stored line holds the id: \(stored)")
            #expect(!stored.contains(Loop.code), "the stored line holds no value: \(stored)")
            #expect(shown.contains(marker + " " + Loop.code), "the line reads as the value: \(shown)")
        }
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    // MARK: - 2. The knowledge-base refine

    /// The knowledge-base refine, run on a chat holding the code.
    private func refineKB(_ http: FakeHTTP.Scenario) async {
        await withAIOn {
            let service = KBRefinementService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }))
            func turn(_ role: String) -> ChatTurn {
                ChatTurn(id: ChatTurn.generateId(), timestamp: Date().timeIntervalSince1970 * 1000, role: role,
                         content: Loop.codeText, userMessage: role == "user" ? Loop.codeText : nil, type: "normal", chars: 4,
                         renderedContent: nil, sessionId: nil, remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil, privacyValues: role == "user" ? nil : "[]")
            }
            try? await service.refineKB(sessionTurns: [turn("user"), turn("assistant"), turn("user"), turn("assistant"), turn("user"), turn("assistant")])
        }
    }

    @Test("The knowledge-base refine keeps a stored bullet's entry and stores a new fact as its id with its entry")
    func refineKeepsEntries() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await seedKB(tag) == .saved)
        // The refined knowledge base: every bullet sent (ids as carried) and one new fact holding the chat's code.
        let sent = PromptStore.storedSnapshot(.kb).text
        let http = Caller.echoing { p in ["refined_kb": sent + "\n- \(tag) new code \(p)"] }
        defer { http.close() }
        await refineKB(http)
        #expect(http.recordedCalls().count == 1)
        let kept = line(.kb, "\(tag) gate")
        #expect(kept.stored.contains("[CODE_k3m9q2x7wd]"), "the stored bullet keeps its id: \(kept.stored)")
        #expect(kept.shown.contains("\(tag) gate 731904"), "and reads as its value: \(kept.shown)")
        let added = line(.kb, "\(tag) new code")
        #expect(added.stored.contains("\(tag) new code [CODE_"), "the new fact is stored as its id: \(added.stored)")
        #expect(!added.stored.contains(Loop.code), "the new fact holds no value")
        #expect(added.shown.contains("\(tag) new code \(Loop.code)"), "and reads as the value: \(added.shown)")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    /// The bullets shown in `section` whose text holds a marker: their texts and labels.
    private struct ShownBullets: Equatable {
        let texts: [String]
        let labels: [BulletLabelKey]
    }

    private func bullets(_ section: PromptSection, _ marker: String) -> ShownBullets {
        let shown = store.shown(section).filter { $0.text.contains(marker) }
        return ShownBullets(texts: shown.map(\.text), labels: shown.flatMap(\.labels).map { BulletLabelKey($0) })
    }

    @Test("The knowledge-base refine never sends a bullet lacking its entry: the bullet keeps its text and label with no copy beside it, and the rest is refined")
    func refineLeavesABulletLackingItsEntry() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await seedKB(tag, values: .empty) == .saved)
        let before = bullets(.knowledgeBase, "\(tag) gate")
        #expect(before.texts == ["\(tag) gate [CODE_k3m9q2x7wd]"], "control: the bullet is there")
        // The model gives back every line exactly as it was sent, and one new fact.
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let kb = Caller.message(request.body)?["current_user_kb_md"] as? String ?? ""
            return Shot.finalEvent(["refined_kb": kb + "\n- \(tag) new fact"])
        }
        await refineKB(http)
        #expect(http.recordedCalls().count == 1)
        let sent = try #require(Caller.message(http.recordedCalls().first?.body)?["current_user_kb_md"] as? String)
        #expect(!sent.contains("\(tag) gate"), "the bullet is not sent")
        #expect(bullets(.knowledgeBase, "\(tag) gate") == before, "it keeps its text and label, with no copy")
        #expect(bullets(.knowledgeBase, "\(tag) new fact").texts.count == 1, "the rest is refined")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("An action rule lacking its entry is never sent to the compaction or to the rule refine, and keeps its text and label", arguments: [true, false])
    func actionWritersLeaveARuleLackingItsEntry(compact: Bool) async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        let seeded = await store.edit("seed rules") { hold in
            try hold.editText(.action) { current in
                ActionPatchApplier.applyActionPatch(content: current.text, patchText: "ADD\ndelete\n\(tag) gate [CODE_k3m9q2x7wd]")
                    .map { PrivacyEncodedText(text: $0, values: current.values) }
            }
        }
        #expect(seeded == .saved)
        #expect(await store.edit("seed rule") { try $0.addBullet("\(tag) newsletters", to: .deleteRules) } == .saved)
        let before = bullets(.deleteRules, "\(tag) gate")
        #expect(before.texts.count == 1, "control: the rule is there")
        // The model merges away the gate rule when it is sent one, and the newsletters rule otherwise.
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(path: "/completions/chat", method: "POST") { request in
            let rules = Caller.message(request.body)?["current_user_action_md"] as? String ?? ""
            let gate = rules.split(separator: "\n").first { $0.contains("\(tag) gate") }
            let rule = gate.map { String($0.dropFirst(2)) } ?? "\(tag) newsletters"
            let patch = try! JSONSerialization.data(withJSONObject: ["patch": "DEL\ndelete\n\(rule)", "reason": "merged"])
            return Shot.finalEvent(["assistant": String(decoding: patch, as: UTF8.self)])
        }
        await withAIOn {
            if compact {
                _ = await Caller.service(http).compactActionRulesNow()
            } else if case .read(let capture) = await store.readBeforeAI(.action, "action-rule refine") {
                try? await Caller.service(http).autoUpdateUserPromptOnTag(
                    subject: "Weekly news", from: "news@example.com", summaryBlurb: "News", summaryTodos: "", summaryValues: .empty,
                    originalAction: "none", userManualTag: "delete", actionCapture: capture, emailBody: nil)
            }
        }
        #expect(http.recordedCalls().count == 1)
        #expect(!Caller.sentText(http).contains("\(tag) gate"), "the rule is not sent")
        #expect(bullets(.deleteRules, "\(tag) gate") == before, "it keeps its text and label")
        #expect(bullets(.deleteRules, "\(tag) newsletters").texts.isEmpty, "the rest is compacted")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    // MARK: - 3. The extension's mirror

    @Test("The extension's mirror carries the knowledge base's and the action rules' entries, and the extension reads them back with the text")
    func mirrorCarriesEntries() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await seedKB(tag) == .saved)
        let rule = await store.edit("seed rule") { hold in
            try hold.editText(.action) { current in
                ActionPatchApplier.applyActionPatch(content: current.text, patchText: "ADD\ndelete\n\(tag) gate [CODE_k3m9q2x7wd]")
                    .map { PrivacyEncodedText(text: $0, values: current.values.merging(PrivacyValues([Self.gate]))) }
            }
        }
        #expect(rule == .saved)

        NSEDataBridge.mirrorPrompts()

        for (name, prompt) in [("knowledge base", NSEState.getKBText()), ("action rules", NSEState.getActionPrompt())] {
            let stored = prompt.text.split(separator: "\n").map(String.init).first { $0.contains(tag) } ?? ""
            #expect(stored.contains("\(tag) gate [CODE_k3m9q2x7wd]"), "the \(name) mirror keeps the id: \(stored)")
            #expect(PrivacyStoredText.decode(stored, values: prompt.values).contains("\(tag) gate 731904"),
                    "the \(name) mirror's entry decodes it")
        }
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        NSEDataBridge.mirrorPrompts()
    }

    @Test("The extension sends a stored prompt variable as its id with its entry, never the value, and reads an answer naming the id as the value")
    nonisolated func extensionSendsStoredTextWithItsEntries() async throws {
        // A local copy: the suite's statics are main-actor isolated.
        let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")
        let (answer, requests) = try await Shot.withExtensionBackend({ _ in "Open [CODE_k3m9q2x7wd]." }) {
            try await BackendNSEClient.sendCompletions(
                promptAlias: "system_prompt_action",
                variables: BackendNSEClient.Vars([
                    "body": "See you at lunch.",
                    "user_action_prompt": PrivacyEncodedText(text: "- Gate [CODE_k3m9q2x7wd]", values: PrivacyValues([gate])),
                ]),
                authToken: "synthetic-token", privacy: try PrivacyExchange.fresh(.text))
        }
        #expect(requests.count == 1)
        let object = try Shot.object(requests.first)
        let message = try #require((object["messages"] as? [[String: Any]])?.first)
        let rules = try #require(message["user_action_prompt"] as? String)
        #expect(rules.contains("[CODE_k3m9q2x7wd]"), "the id goes as stored: \(rules)")
        let raw = String(decoding: try #require(requests.first), as: UTF8.self)
        #expect(!raw.contains(gate.value), "the value never leaves")
        #expect(object["redacted_placeholders"] as? Bool == true, "the request is flagged")
        #expect(answer?.assistant == "Open \(gate.value).", "an answer naming the id reads as the value")
    }

    // MARK: - 4. Prompt history

    @Test("A history restore brings a deleted bullet back with its entry: it reads as the value, never as an id, and the history reads decoded")
    func historyRestoreKeepsEntries() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await seedKB(tag) == .saved)
        #expect(await store.edit("record history") { try $0.recordHistory(source: "local_edit", fields: ["kb"]); return .saved } == .saved)
        let history = try await store.withPromptStore("load history") { try $0.loadHistory() }
        let entry = try #require(history.last { $0.kb.contains("\(tag) gate") })
        #expect(entry.shown(.kb).contains("\(tag) gate 731904"), "the history reads decoded")
        #expect(entry.kb.contains("\(tag) gate [CODE_k3m9q2x7wd]"), "control: the entry keeps the stored text")

        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        #expect(line(.kb, tag).stored.isEmpty, "control: the bullet is deleted, and its entry with it")
        #expect(await store.edit("restore history") { try $0.restoreFromHistory(entry); return .saved } == .saved)

        let restored = line(.kb, "\(tag) gate")
        #expect(restored.stored.contains("[CODE_k3m9q2x7wd]"), "the restored bullet keeps its id: \(restored.stored)")
        #expect(restored.shown.contains("\(tag) gate 731904"), "the restored bullet reads as its value: \(restored.shown)")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A history entry recorded before entries were kept reads and restores its text as written")
    func olderHistoryEntryReadsAsWritten() throws {
        let json = #"{"id":"h1","timestamp":"2026-01-01T00:00:00Z","source":"local_edit","fields":["kb"],"composition":"","action":"","kb":"- Gate [CODE_k3m9q2x7wd]","templatesJSON":"[]"}"#
        let entry = try JSONDecoder().decode(PromptHistoryEntry.self, from: Data(json.utf8))
        #expect(entry.stored(.kb) == PrivacyEncodedText(text: "- Gate [CODE_k3m9q2x7wd]", values: .empty))
        #expect(entry.shown(.kb) == "- Gate [CODE_k3m9q2x7wd]")
    }

    // MARK: - 5. Action-rules patches

    @Test("An action patch matches each line as a person reads it: a DEL or a duplicate ADD naming the value by its id finds the rule holding it written out, and the other way round")
    func actionPatchMatchesDecodedLines() {
        let values = PrivacyValues([Self.gate])
        // Stored rules end in a period (PatchApplierUtils.normalizeContent).
        let plain = "\(Self.actionHeader)\n- Gate code 731904.\n- Newsletters."
        let encoded = "\(Self.actionHeader)\n- Gate code [CODE_k3m9q2x7wd].\n- Newsletters."
        let rest = "\(Self.actionHeader)\n- Newsletters."
        #expect(ActionPatchApplier.applyActionPatch(content: plain, patchText: "DEL\ndelete\nGate code [CODE_k3m9q2x7wd]", values: values) == rest)
        #expect(ActionPatchApplier.applyActionPatch(content: encoded, patchText: "DEL\ndelete\nGate code 731904", values: values) == rest)
        #expect(ActionPatchApplier.applyActionPatch(content: plain, patchText: "DEL\ndelete\nGate code [CODE_k3m9q2x7wd]") == nil,
                "control: without the entry the id names nothing")
        #expect(ActionPatchApplier.applyActionPatch(content: plain, patchText: "ADD\ndelete\nGate code [CODE_k3m9q2x7wd]", values: values) == plain,
                "a duplicate ADD by id adds nothing")
        #expect(ActionPatchApplier.applyActionPatch(content: encoded, patchText: "ADD\ndelete\nGate code 731904", values: values) == encoded,
                "a duplicate ADD of the value written out adds nothing to the rule stored by its id")
        #expect(ActionPatchApplier.applyActionPatch(content: encoded, patchText: "DEL\ndelete\nNewsletters", values: values)
                == "\(Self.actionHeader)\n- Gate code [CODE_k3m9q2x7wd].", "every other line stays as stored")
    }

    @Test("The rule compaction removes a rule stored with its value written out when the model names the value by its id")
    func compactionDeletesAPlainRuleByItsId() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await store.edit("seed rule") { try $0.addBullet("\(tag) \(Caller.passwordText)", to: .deleteRules) } == .saved)
        #expect(line(.action, tag).stored.contains(Caller.password), "control: the rule is stored with its value written out")
        let http = Caller.echoing { p in ["assistant": #"{"patch": "DEL\ndelete\n\#(tag) Password: \#(p)", "reason": "merged"}"#] }
        defer { http.close() }
        let result = await withAIOn { await Caller.service(http).compactActionRulesNow() }
        guard case .applied = result else {
            Issue.record("not applied: \(result)")
            await PromptStoreTestCleanup.remove(tag: tag, from: store)
            return
        }
        #expect(!Caller.sentText(http).contains(Caller.password), "control: the rule left filtered")
        #expect(line(.action, tag).stored.isEmpty, "the rule the model named by its id is removed")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }
}
