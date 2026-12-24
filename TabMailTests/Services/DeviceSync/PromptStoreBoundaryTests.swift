/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

// Invariant tests at the prompt store's boundaries (§12.3): every operation that awaits is interrupted by
// a lease expiry, a reset, and a newer local edit, and the newer edit is kept, nothing older lands on a
// newer state, and an uninterrupted control succeeds. They run on the test host's real prompt store.

@MainActor
@Suite("Prompt store boundaries", .serialized, .processGlobalState)
struct PromptStoreBoundaryTests {
    private let store = PromptStore.shared

    private func read(_ field: BulletField) async throws -> PromptCapture {
        guard case .read(let capture) = await store.readBeforeAI(field, "boundary read") else {
            throw DeviceSyncTestError("no read of \(field.rawValue)")
        }
        return capture
    }

    // MARK: - DS-AI: a write that read before a change is dropped, whatever the change was

    @Test("An AI write is dropped after a newer local edit, which is kept; a fresh read writes (DS-AI)")
    func aiWriteAfterLocalEdit() async throws {
        let tag = PromptStoreTestCleanup.tag()
        let capture = try await read(.kb)
        let local = await store.edit("local edit") { try $0.addBullet("\(tag) local", to: .knowledgeBase) }
        #expect(local == .saved)
        let dropped = await store.writeAfterRead(capture, text: capture.text + "\n- \(tag) ai", "boundary write")
        #expect(dropped == .dropped)
        #expect(store.rawKB.contains("\(tag) local"))
        #expect(!store.rawKB.contains("\(tag) ai"))

        let fresh = try await read(.kb)
        let saved = await store.writeAfterRead(fresh, text: fresh.text + "\n- \(tag) ai", "boundary write")
        #expect(saved == .saved, "the uninterrupted control writes")
        #expect(store.rawKB.contains("\(tag) ai"))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A bullet lacking its entry, deleted or replaced by the user while an AI rewrite runs, stays as the user left it", arguments: [true, false])
    func aiWriteAfterTheUserChangedALeftOutBullet(replaced: Bool) async throws {
        let tag = PromptStoreTestCleanup.tag()
        let seeded = await store.edit("seed") { try $0.addBullet("\(tag) gate [CODE_k3m9q2x7wd]", to: .knowledgeBase) }
        #expect(seeded == .saved)
        guard case .read(let capture) = await store.readBeforeAI(.kb, "boundary read") else {
            Issue.record("not read")
            return
        }
        #expect(!capture.text.contains(tag), "control: the bullet is left out")
        let shown = try #require(store.shown(.knowledgeBase).first { $0.text.contains(tag) })
        #expect(await store.edit("user delete") { try $0.deleteShown(shown, from: .knowledgeBase) } == .saved)
        if replaced {
            #expect(await store.edit("user add") { try $0.addBullet("\(tag) gate by the lift", to: .knowledgeBase) } == .saved)
        }
        #expect(await store.writeAfterRead(capture, text: capture.text + "\n- \(tag) ai", "boundary write") == .dropped)
        #expect(store.shown(.knowledgeBase).map(\.text).filter { $0.contains(tag) } == (replaced ? ["\(tag) gate by the lift"] : []))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("An AI write is dropped after a reset, which is kept (DS-AI, DS-RESET)")
    func aiWriteAfterReset() async throws {
        let tag = PromptStoreTestCleanup.tag()
        let added = await store.edit("add") { try $0.addBullet("\(tag) rule", to: .deleteRules) }
        #expect(added == .saved)
        let capture = try await read(.action)
        let reset = await store.edit("reset") { try $0.reset(.action); return .saved }
        #expect(reset == .saved)
        let afterReset = store.rawAction
        let dropped = await store.writeAfterRead(capture, text: capture.text + "\n- \(tag) ai", "boundary write")
        #expect(dropped == .dropped)
        #expect(store.rawAction == afterReset, "nothing older lands on the reset")
        #expect(!store.rawAction.contains(tag))
        let fresh = try await read(.action)
        #expect(await store.writeAfterRead(fresh, text: fresh.text, "boundary write") != .dropped, "the uninterrupted control isn't dropped")
    }

    @Test("An AI write is dropped after a restore, which is kept (DS-AI, DS-RESTORE)")
    func aiWriteAfterRestore() async throws {
        let tag = PromptStoreTestCleanup.tag()
        let capture = try await read(.kb)
        let entry = PromptHistoryEntry(id: UUID().uuidString, timestamp: Date().ISO8601Format(), source: "local_edit",
                                       fields: ["kb"], composition: store.rawComposition, action: store.rawAction,
                                       kb: capture.text + "\n- \(tag) restored", templatesJSON: "[]")
        let restored = await store.edit("restore") { try $0.restoreFromHistory(entry); return .saved }
        #expect(restored == .saved)
        #expect(store.rawKB.contains("\(tag) restored"))
        let dropped = await store.writeAfterRead(capture, text: capture.text + "\n- \(tag) ai", "boundary write")
        #expect(dropped == .dropped, "a restore moves the counter (DS-COUNTER)")
        #expect(store.rawKB.contains("\(tag) restored"))
        #expect(!store.rawKB.contains("\(tag) ai"))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("Nothing but a saved change moves the counter: an unchanged edit and a refused one leave it")
    func counterMovesOnlyOnSavedChanges() async throws {
        let before = store.semaphore.counter
        let unchanged = await store.edit("no change") { try $0.editText(.kb) { _ in nil } }
        #expect(unchanged == .unchanged)
        #expect(store.semaphore.counter == before)
        let tag = PromptStoreTestCleanup.tag()
        let saved = await store.edit("add") { try $0.addBullet("\(tag) counter", to: .knowledgeBase) }
        #expect(saved == .saved)
        #expect(store.semaphore.counter != before)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    // MARK: - DS-LEASE: an expired holder saves nothing, wherever it was

    /// One operation of each kind that writes, and the same one's read of the stored state.
    private func operations(tag: String, capture: PromptCapture, shown: ShownBullet) -> [(name: String, run: (PromptAccess) throws -> Void)] {
        [
            ("add", { _ = try $0.addBullet("\(tag) lease add", to: .knowledgeBase) }),
            ("editText", { _ = try $0.editText(.kb) { PrivacyEncodedText(text: $0.text + "\n- \(tag) lease edit\n", values: $0.values) } }),
            ("commitEdit", { _ = try $0.commitEdit(capture, text: capture.text + "\n- \(tag) lease commit\n") }),
            ("commitAIEdit", { _ = try $0.commitAIEdit(capture, text: capture.text + "\n- \(tag) lease ai\n") }),
            ("deleteShown", { _ = try $0.deleteShown(shown, from: .knowledgeBase) }),
            ("reset", { try $0.reset(.kb) }),
            ("receive", { _ = try $0.receive(Self.object(ForeignBulletMessage.kb("\(tag) lease receive"))) }),
            ("sendAll", { try $0.sendAll() }),
            ("recordHistory", { try $0.recordHistory(source: "local_edit", fields: ["kb"]) }),
            ("saveHistory", { try $0.saveHistory([]) }),
            ("loadHistory", { _ = try $0.loadHistory() }),
            ("readForEdit", { _ = try $0.readForEdit(.kb) }),
            // Last: its live control replaces the knowledge base with the entry's text.
            ("restoreFromHistory", { try $0.restoreFromHistory(restoreEntry(tag: tag)) }),
        ]
    }

    /// A history entry whose knowledge base differs from the current one, so a restore that is not refused
    /// is seen in the stored state; the other texts and the templates are the current ones.
    private func restoreEntry(tag: String) -> PromptHistoryEntry {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let templates = (try? encoder.encode(store.templates)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return PromptHistoryEntry(id: UUID().uuidString, timestamp: Date().ISO8601Format(), source: "local_edit", fields: ["kb"],
                                  composition: store.rawComposition, action: store.rawAction,
                                  kb: "- \(tag) lease restore\n", templatesJSON: templates)
    }

    private static func object(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    @Test("A hold past its lease saves and reads nothing, on every operation (DS-LEASE, I4)")
    func expiredHolderWritesNothing() async throws {
        let defaults = UserDefaults.standard
        let tag = PromptStoreTestCleanup.tag()
        let seeded = await store.edit("seed") { try $0.addBullet("\(tag) seed", to: .knowledgeBase) }
        #expect(seeded == .saved)
        let capture = try await read(.kb)
        let shown = try #require(store.shown(.knowledgeBase).first { $0.text.contains(tag) })
        // The seed's own debounced history entry (2 s) lands first, so the baselines below are settled.
        try await Task.sleep(for: .milliseconds(2500))
        let config = store.semaphore.config
        store.semaphore.config = PromptSemaphore.Config(leaseSeconds: 0.05, acquireWaitSeconds: config.acquireWaitSeconds)
        defer { store.semaphore.config = config }
        let ops = operations(tag: tag, capture: capture, shown: shown)
        for (name, run) in ops {
            let storedBefore = defaults.data(forKey: UserDefaultsBulletStore.stateKey)
            let rawBefore = [store.rawComposition, store.rawAction, store.rawKB]
            let historyBefore = defaults.data(forKey: "prompt_history")
            do {
                try await store.withPromptStore("lease \(name)") { access in
                    try await Task.sleep(for: .milliseconds(200))
                    try run(access)
                }
                Issue.record("\(name): an expired hold wasn't refused")
            } catch PromptRefusal.changed {
                // refused
            }
            #expect(defaults.data(forKey: UserDefaultsBulletStore.stateKey) == storedBefore, "\(name): the stored state changed")
            #expect([store.rawComposition, store.rawAction, store.rawKB] == rawBefore, "\(name): the rendered text changed")
            #expect(defaults.data(forKey: "prompt_history") == historyBefore, "\(name): the history changed")
        }
        store.semaphore.config = config
        // The uninterrupted control: the same operations in a live hold are not refused.
        for (name, run) in ops where !["reset", "deleteShown", "commitAIEdit", "commitEdit"].contains(name) {
            do {
                try await store.withPromptStore("control \(name)") { try run($0) }
            } catch {
                Issue.record("\(name): the uninterrupted control failed: \(error)")
            }
        }
        // The history read's live control has something to read: the entry the recordHistory control wrote.
        let live = try await store.withPromptStore("control history read") { try $0.loadHistory() }
        #expect(!live.isEmpty, "a live history read returns the stored entries")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A hung AI call holds nothing: another edit saves while the model runs, and the late write is dropped (DS-AI, I4)")
    func aHungAICallDoesNotBlockTheStore() async throws {
        let tag = PromptStoreTestCleanup.tag()
        let capture = try await read(.kb)
        // The model call is out and never answers in this test; it must hold neither the semaphore nor a second queue.
        try await Task.sleep(for: .milliseconds(1500))
        let started = ContinuousClock.now
        let local = await store.edit("while the model runs") { try $0.addBullet("\(tag) while", to: .knowledgeBase) }
        #expect(local == .saved)
        #expect(ContinuousClock.now - started < .seconds(1))
        let otherField = await store.edit("other field") { try $0.addBullet("\(tag) rule", to: .noneRules) }
        #expect(otherField == .saved)
        #expect(await store.writeAfterRead(capture, text: capture.text + "\n- \(tag) late", "late write") == .dropped)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    // MARK: - DS-SEMAPHORE request order: the user's later gesture wins

    /// The knowledge base's bullet texts as a person sees them.
    private func kbTexts() -> [String] {
        store.shown(.knowledgeBase).map(\.text)
    }

    @Test("An older delete of a line and a newer add of it, both refused while the store is held, end with the line present (request order)")
    func deleteThenAddEndsAdded() async throws {
        let tag = PromptStoreTestCleanup.tag()
        let line = "\(tag) inversion"
        #expect(await store.edit("seed") { try $0.addBullet(line, to: .knowledgeBase) } == .saved)
        guard let shown = store.shown(.knowledgeBase).first(where: { $0.text == line }) else {
            Issue.record("the seeded line is not shown")
            return
        }
        let holder = await PromptStoreHolder(store)
        let config = store.semaphore.config
        store.semaphore.config = PromptSemaphore.Config(leaseSeconds: config.leaseSeconds, acquireWaitSeconds: 5)
        defer { store.semaphore.config = config }
        // The older gesture: a page delete of the line it showed.
        let older = Task { @MainActor in await store.edit("older delete") { try $0.deleteShown(shown, from: .knowledgeBase) } }
        try await Task.sleep(for: .milliseconds(50))
        // The newer gesture: a tool add of the same line (it found the line still there before the delete landed).
        let newer = Task { @MainActor in await store.edit("newer add") { try $0.addBullet(line, to: .knowledgeBase) } }
        try await Task.sleep(for: .milliseconds(50))
        try await holder.end()
        #expect(await older.value == .saved)
        _ = await newer.value
        #expect(kbTexts().contains(line), "the newer add landed last and the line is present")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("An older add of a line and a newer delete of it by a tool that reads inside its hold end with the line absent (request order)")
    func addThenDeleteEndsDeleted() async throws {
        let tag = PromptStoreTestCleanup.tag()
        let line = "\(tag) inversion"
        let holder = await PromptStoreHolder(store)
        let config = store.semaphore.config
        store.semaphore.config = PromptSemaphore.Config(leaseSeconds: config.leaseSeconds, acquireWaitSeconds: 5)
        defer { store.semaphore.config = config }
        let older = Task { @MainActor in await store.edit("older add") { try $0.addBullet(line, to: .knowledgeBase) } }
        try await Task.sleep(for: .milliseconds(50))
        let newer = Task { @MainActor in
            await store.edit("newer tool delete") { access in
                try access.editText(.kb) { text in
                    let kept = text.text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.contains(line) }
                    return PrivacyEncodedText(text: kept.joined(separator: "\n"), values: text.values)
                }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        try await holder.end()
        #expect(await older.value == .saved)
        _ = await newer.value
        #expect(!kbTexts().contains(line), "the newer delete landed last and the line is absent")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A reset records the text it replaces in the history, before it replaces it (DS-HISTORY)")
    func resetRecordsTheReplacedText() async throws {
        let tag = PromptStoreTestCleanup.tag()
        #expect(await store.edit("seed") { try $0.addBullet("\(tag) before reset", to: .knowledgeBase) } == .saved)
        // Let the debounced local-edit entry land first, so the entry looked for is the reset's.
        try await Task.sleep(for: .milliseconds(2600))
        #expect(await store.edit("reset") { try $0.reset(.kb); return .saved } == .saved)
        let history = try await store.withPromptStore("read history") { try $0.loadHistory() }
        let entry = history.last { $0.source == "reset" && $0.kb.contains("\(tag) before reset") }
        #expect(entry != nil, "a reset entry holds the text the reset replaced")
        #expect(!store.rawKB.contains(tag))
    }

    @Test("Disconnect and a nested call never wait: the second is refused at once (I4, DS-NESTED)")
    func neverAnInfiniteBlock() async throws {
        let holder = await PromptStoreHolder(store)
        let config = store.semaphore.config
        store.semaphore.config = PromptSemaphore.Config(leaseSeconds: config.leaseSeconds, acquireWaitSeconds: 0.05)
        defer { store.semaphore.config = config }
        let started = ContinuousClock.now
        let outcome = await store.edit("busy") { _ in .saved }
        #expect(outcome == .busy)
        #expect(ContinuousClock.now - started < .seconds(2))
        // Disconnecting while the store is held returns at once and holds nothing.
        DeviceSyncService.shared.disconnect()
        try await holder.end()
        store.semaphore.config = config
        #expect(await store.edit("free") { _ in .unchanged } == .unchanged)
    }
}
