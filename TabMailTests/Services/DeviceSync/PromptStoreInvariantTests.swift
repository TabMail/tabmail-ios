/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Observation
import Synchronization
import Testing
@testable import TabMail

/// The invariants of the prompt store that the per-operation tests did not assert, each checked on persisted
/// state with a positive control: the counter an accepted restore renews (DS-COUNTER), the observation
/// dependency of the displayed bullets (DS-DISPLAYED), the demo never touching the real store (DS-DEMO), the
/// identities a received message must carry before it waits in line (DS-VALIDATE), and the section markers
/// a model's patch can never write.
@MainActor
@Suite("Prompt store invariants", .serialized, .processGlobalState)
struct PromptStoreInvariantTests {
    let store = PromptStore.shared
    private final class ObservationFlag: Sendable { let value = Mutex(false) }

    private func quiet() {
        UserDefaults.standard.set(false, forKey: "device_sync_auto_enabled")
        DeviceSyncService.shared.disconnect()
    }

    private func read() async throws -> PromptCapture {
        guard case .read(let capture) = await store.readBeforeAI(.kb, "invariant read") else { throw DeviceSyncTestError("read refused") }
        return capture
    }

    /// Every real key the store writes: the bullets' state, the three rendered texts, the templates and the
    /// history. The demo's keys are not among them.
    private func realStorage() -> [String: Data?] {
        let defaults = UserDefaults.standard
        let keys = [UserDefaultsBulletStore.stateKey] + Array(UserDefaultsBulletStore.renderedKeys.values)
            + ["user_templates", "prompt_history"]
        return Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, defaults.data(forKey: key) ?? defaults.string(forKey: key)?.data(using: .utf8))
        })
    }

    /// Runs `body` in the demo, entered and left as the app does (one operation on the semaphore each), and
    /// leaves the demo as it was found.
    private func inDemo(_ body: () async throws -> Void) async throws {
        DemoModeStore.shared._resetForTests()
        try await store.enterDemo()
        do {
            try await body()
        } catch {
            if DemoModeStore.isDemoActive { try? await store.leaveDemo() }
            throw error
        }
        if DemoModeStore.isDemoActive { try await store.leaveDemo() }
    }

    @Test("A saved change invalidates a view that read the displayed bullets (DS-DISPLAYED)")
    func shownBulletChangesInvalidateTheView() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let changed = ObservationFlag()
        let control = ObservationFlag()
        let before = withObservationTracking { store.shown(.knowledgeBase).map(\.text) } onChange: { changed.value.withLock { $0 = true } }
        _ = withObservationTracking { store.rawKB } onChange: { control.value.withLock { $0 = true } }
        #expect(!before.contains(tag))
        #expect(await store.edit("invariant add") { try $0.addBullet(tag, to: .knowledgeBase) } == .saved)
        #expect(store.shown(.knowledgeBase).contains { $0.text == tag })
        #expect(control.value.withLock { $0 }, "positive control: the rendered text is observable")
        #expect(changed.value.withLock { $0 }, "the list read is invalidated by the saved change")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A bullet that only gets its missing entry invalidates a view that read the displayed bullets, once and for its field; a connect, a Sync Now or a merge that brings no entry doesn't (DS-ENTRIES-ASK)",
          arguments: [PromptSection.knowledgeBase, .deleteRules])
    func arrivingEntryInvalidatesTheView(section: PromptSection) async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let field = section.field
        #expect(await store.edit("invariant seed") { try $0.addBullet("\(tag) gate [CODE_k3m9q2x7wd]", to: section) } == .saved)
        var healed = try #require(store.bullets.engine.state(field).bullets.first { $0.text.contains(tag) })
        #expect(healed.values.isEmpty, "control: the bullet lacks its entry")
        healed.values = PrivacyValues([PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")])
        func receive(_ bullets: [Bullet], seen: [String: Int], _ snap: String) async throws {
            let message = BulletJSON.message(field: field, sender: "c1c1000000000001", snap: snap, part: 1, parts: 1, bullets: bullets,
                                             seen: seen.map { (name: $0.key, n: $0.value) })
            let object = try #require(try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any])
            _ = try await store.withPromptStore("invariant receive") { try $0.receive(object) }
        }
        let textBefore = field == .kb ? store.rawKB : store.rawAction
        let before = store.entriesArrived
        let changed = ObservationFlag()
        _ = withObservationTracking { store.shown(section).map(\.text) } onChange: { changed.value.withLock { $0 = true } }
        try await receive([healed], seen: [healed.name: healed.n], "d1d1000000000001")
        #expect((field == .kb ? store.rawKB : store.rawAction) == textBefore, "control: the rendered text is the same")
        #expect(store.shown(section).map(\.decoded).contains("\(tag) gate 731904"))
        #expect(changed.value.withLock { $0 }, "the list read is invalidated by the entry")
        var expected = before
        expected[field, default: 0] += 1
        #expect(store.entriesArrived == expected, "counted for its field alone")

        // An ordinary connect and Sync Now between devices with equal states, and a merge that only learns a seen count.
        for round in 2...3 {
            _ = try await store.withPromptStore("invariant connect") { try $0.sendAll() }
            let state = store.bullets.engine.state(field)
            try await receive(state.bullets, seen: state.seen, "d1d100000000000\(round)")
        }
        let writer = "b1b1" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
        try await receive([], seen: [writer: 1], "d1d1000000000004")
        #expect(store.bullets.engine.state(field).seen[writer] == 1, "control: the merge was saved")
        #expect(store.entriesArrived == expected)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    /// Read from the source: the chat button is mounted by no test.
    @Test("The chat's reminders are rebuilt for a changed knowledge base text and for a value that arrives (DS-ENTRIES-ASK)")
    func remindersFollowAnArrivingEntry() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TabMail/Views/Inbox/DynamicIslandChatButton.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        _ = try #require(source.range(
            of: "var knowledgeBaseVersion: [String] { [PromptStore.shared.rawKB, String(PromptStore.shared.entriesArrived[.kb] ?? 0)] }"))
        let watched = try #require(source.range(of: ".onChange(of: knowledgeBaseVersion) { _, _ in"))
        let body = source[watched.upperBound...].prefix { $0 != "}" }
        #expect(source[body.endIndex...].hasPrefix("} regenerateReminders() }") && body.hasSuffix("guard isInboxChat else { return "), "\(body)")
    }

    @Test("An accepted restore of identical text still refuses an AI write read before it (DS-COUNTER)")
    func identicalRestoreInvalidatesOlderAI() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let capture = try await read()
        let oldCounter = store.semaphore.counter
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let templates = String(decoding: try encoder.encode(store.templates), as: UTF8.self)
        let entry = PromptHistoryEntry(id: UUID().uuidString, timestamp: Date().ISO8601Format(), source: "local_edit", fields: ["kb"],
                                       composition: store.rawComposition, action: store.rawAction, kb: store.rawKB, templatesJSON: templates)
        #expect(await store.edit("invariant restore") { try $0.restoreFromHistory(entry); return .saved } == .saved)
        #expect(store.semaphore.counter != oldCounter, "every accepted restore moves the counter")
        #expect(await store.writeAfterRead(capture, text: capture.text + "\n- " + tag, "invariant late AI") == .dropped)
        #expect(!store.rawKB.contains(tag), "an older AI result does not land after the restore")
        // Positive control: an AI write read after the restore lands.
        let fresh = try await read()
        #expect(await store.writeAfterRead(fresh, text: fresh.text + "\n- " + tag, "invariant fresh AI") == .saved)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A gesture queued before the demo is entered runs in the real mode and the demo shows none of it (DS-DEMO)")
    func gestureQueuedBeforeEntryRunsReal() async throws {
        quiet()
        DemoModeStore.shared._resetForTests()
        let tag = PromptStoreTestCleanup.tag()
        let holder = await PromptStoreHolder(store)
        let pending = store.gesture("real gesture") { try $0.addBullet(tag, to: .knowledgeBase) }
        try await Task.sleep(for: .milliseconds(100))
        let entering = Task { @MainActor in try await store.enterDemo() }
        try await Task.sleep(for: .milliseconds(100))
        try await holder.end()
        #expect(await pending.value == .saved, "it ran first, in the mode that was live in its hold")
        try await entering.value
        #expect(!store.rawKB.contains(tag), "the demo shows no real text")
        #expect(UserDefaults.standard.string(forKey: "demo.user_prompts:user_kb.md")?.contains(tag) != true, "nothing reached the demo's key")
        try await store.leaveDemo()
        #expect(store.rawKB.contains(tag), "the real text is shown again on exit")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A gesture queued before the demo is left runs in the demo and writes nothing real (DS-DEMO)")
    func gestureQueuedBeforeExitRunsDemo() async throws {
        quiet()
        DemoModeStore.shared._resetForTests()
        let tag = PromptStoreTestCleanup.tag()
        let realBefore = realStorage()
        try await store.enterDemo()
        let holder = await PromptStoreHolder(store)
        let pending = store.gesture("demo gesture") { try $0.addBullet(tag, to: .knowledgeBase) }
        try await Task.sleep(for: .milliseconds(100))
        let leaving = Task { @MainActor in try await store.leaveDemo() }
        try await Task.sleep(for: .milliseconds(100))
        try await holder.end()
        #expect(await pending.value == .saved, "it ran first, in the demo")
        try await leaving.value
        #expect(realStorage() == realBefore, "demo work never becomes real device data")
        #expect(!store.rawKB.contains(tag))
        // Positive control: the same gesture made outside the demo saves.
        #expect(await store.gesture("real gesture") { try $0.addBullet(tag, to: .knowledgeBase) }.value == .saved)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("An AI result read before the demo was entered is dropped after it and saves nothing in either store; a fresh one saves (DS-DEMO, DS-AI)")
    func aiResultReadBeforeEntryIsDropped() async throws {
        quiet()
        DemoModeStore.shared._resetForTests()
        let tag = PromptStoreTestCleanup.tag()
        let capture = try await read()
        let realBefore = realStorage()
        try await store.enterDemo()
        let overlay = store.rawKB
        let demoKey = UserDefaults.standard.string(forKey: "demo.user_prompts:user_kb.md")
        #expect(await store.writeAfterRead(capture, text: capture.text + "\n- \(tag)\n", "real AI write") == .dropped)
        #expect(realStorage() == realBefore, "the real store is unchanged")
        #expect(store.rawKB == overlay, "the demo shows no change")
        #expect(UserDefaults.standard.string(forKey: "demo.user_prompts:user_kb.md") == demoKey, "the demo's key is unchanged")
        try await store.leaveDemo()
        #expect(!store.rawKB.contains(tag))
        // Control: read and write with no switch between saves.
        let fresh = try await read()
        #expect(await store.writeAfterRead(fresh, text: fresh.text + "\n- \(tag)\n", "fresh AI write") == .saved)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("An AI result read in the demo is dropped after the demo was left and saves nothing real; a fresh one saves (DS-DEMO, DS-AI)")
    func aiResultReadBeforeExitIsDropped() async throws {
        quiet()
        DemoModeStore.shared._resetForTests()
        let tag = PromptStoreTestCleanup.tag()
        try await store.enterDemo()
        let demoCapture = try await read()
        try await store.leaveDemo()
        let realBefore = realStorage()
        #expect(await store.writeAfterRead(demoCapture, text: demoCapture.text + "\n- \(tag) demo\n", "demo AI write") == .dropped)
        #expect(realStorage() == realBefore, "the real store is unchanged")
        #expect(UserDefaults.standard.string(forKey: "demo.user_prompts:user_kb.md") == nil, "no demo key came back")
        // Control: read and write with no switch between saves.
        let fresh = try await read()
        #expect(await store.writeAfterRead(fresh, text: fresh.text + "\n- \(tag)\n", "fresh AI write") == .saved)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A demo switch is one hold on the semaphore: it waits its turn behind a holder and moves the counter (DS-DEMO)")
    func switchIsASemaphoreOperation() async throws {
        quiet()
        DemoModeStore.shared._resetForTests()
        let before = store.semaphore.counter
        let holder = await PromptStoreHolder(store)
        let entering = Task { @MainActor in try await store.enterDemo() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!DemoModeStore.isDemoActive, "the switch waits behind the holder")
        #expect(store.semaphore.counter == before)
        try await holder.end()
        try await entering.value
        #expect(DemoModeStore.isDemoActive)
        #expect(store.semaphore.counter != before, "entering moved the counter")
        let inside = store.semaphore.counter
        try await store.leaveDemo()
        #expect(!DemoModeStore.isDemoActive)
        #expect(store.semaphore.counter != inside, "leaving moved the counter")
    }

    @Test("A demo switch that finds the semaphore busy asks again, and gives up with the mode unchanged after its attempts (DS-DEMO)")
    func switchRetriesWhenBusy() async throws {
        quiet()
        DemoModeStore.shared._resetForTests()
        let config = store.semaphore.config
        store.semaphore.config.acquireWaitSeconds = 0.3
        defer { store.semaphore.config = config }
        // A holder that ends after one wait but within the attempts: the second ask gets the semaphore.
        let brief = await PromptStoreHolder(store)
        let entering = Task { @MainActor in try await store.enterDemo() }
        try await Task.sleep(for: .milliseconds(450))
        try await brief.end()
        try await entering.value
        #expect(DemoModeStore.isDemoActive, "the switch asked again and entered")
        try await store.leaveDemo()
        // A holder that outlasts every attempt: the switch is refused and the mode is as it was.
        let long = await PromptStoreHolder(store)
        let refused = Task { @MainActor in try await store.enterDemo() }
        try await Task.sleep(for: .seconds(Double(config.switchAttempts) * 0.3 + 0.6))
        let outcome = await refused.result
        try await long.end()
        if case .success = outcome { Issue.record("the switch entered with the semaphore held throughout") }
        #expect(!DemoModeStore.isDemoActive, "a refused switch leaves the mode as it was")
    }

    @Test("Entering the demo seeds all three rendered texts, so the background snapshots read the overlay (DS-DEMO)")
    func demoEntrySeedsTheSnapshots() async throws {
        quiet()
        try await inDemo {
            #expect(!store.rawKB.isEmpty)
            #expect(PromptStore.kbTextSnapshot().text == store.rawKB)
            #expect(PromptStore.actionMarkdownSnapshot().text == store.rawAction)
            #expect(UserDefaults.standard.string(forKey: "demo.user_prompts:user_composition.md") == store.rawComposition)
        }
    }

    @Test("No demo writer touches a real key or moves the counter, whichever way it writes (DS-DEMO)")
    func demoWritersNeverTouchTheRealStore() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let realBefore = realStorage()
        var writers: [(String, () async throws -> Void)] = []
        for section in PromptSection.allCases {
            writers.append(("add \(section.key)", { _ = await store.edit("demo add") { try $0.addBullet(tag, to: section) } }))
            writers.append(("add typed \(section.key)", { _ = await store.edit("demo add typed") { try await $0.addTyped("\(tag) Bank code: 482193", to: section) } }))
            writers.append(("delete \(section.key)", {
                for shown in store.shown(section) {
                    _ = await store.edit("demo delete") { try $0.deleteShown(shown, from: section) }
                }
            }))
        }
        for field in BulletField.allCases {
            writers.append(("editText \(field.rawValue)", { _ = await store.edit("demo edit") { try $0.editText(field) { PrivacyEncodedText(text: $0.text + "\n- \(tag)", values: $0.values) } } }))
            writers.append(("capture and commit \(field.rawValue)", {
                _ = await store.edit("demo commit") { access in
                    guard let capture = try access.readForEdit(field) else { return .unsaved }
                    return try access.commitEdit(capture, text: capture.text + "\n- \(tag)")
                }
            }))
            writers.append(("AI write \(field.rawValue)", {
                guard case .read(let capture) = await store.readBeforeAI(field, "demo AI read") else { return }
                _ = await store.writeAfterRead(capture, text: capture.text + "\n- \(tag)", "demo AI write")
            }))
            writers.append(("reset \(field.rawValue)", { _ = await store.edit("demo reset") { try $0.reset(field); return .saved } }))
        }
        writers.append(("restore", {
            let entry = PromptHistoryEntry(id: UUID().uuidString, timestamp: Date().ISO8601Format(), source: "local_edit", fields: ["kb"],
                                           composition: "", action: "", kb: "", templatesJSON: "[]")
            _ = await store.edit("demo restore") { try $0.restoreFromHistory(entry); return .saved }
        }))
        writers.append(("add template", { _ = store.addTemplate(ReplyTemplate()) }))
        writers.append(("reset templates", { store.resetTemplates() }))
        writers.append(("receive", {
            await #expect(throws: PromptRefusal.changed) {
                try await store.withPromptStore("demo receive") { _ = try $0.receive(ForeignJSON.kb(tag)) }
            }
        }))
        writers.append(("send all", {
            await #expect(throws: PromptRefusal.changed) { try await store.withPromptStore("demo send") { try $0.sendAll() } }
        }))

        try await inDemo {
            let counter = store.semaphore.counter   // after the switch: the writers below move nothing
            // Positive control: a demo writer writes, to the overlay.
            _ = await store.edit("demo control") { try $0.addBullet(tag, to: .knowledgeBase) }
            #expect(store.rawKB.contains(tag))
            for (name, writer) in writers {
                try await writer()
                #expect(realStorage() == realBefore, "\(name) left the real store as it was")
                #expect(store.semaphore.counter == counter, "\(name) left the counter as it was")
            }
        }
        #expect(realStorage() == realBefore)
    }

    @Test("Two bullets whose texts differ only by Unicode normalization are two rows with two identities (DS-DISPLAYED)")
    func canonicallyEquivalentBulletsAreTwoRows() async {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        #expect(await store.edit("add composed") { try $0.addBullet("\(tag) caf\u{E9}", to: .knowledgeBase) } == .saved)
        #expect(await store.edit("add decomposed") { try $0.addBullet("\(tag) cafe\u{301}", to: .knowledgeBase) } == .saved)
        let rows = store.shown(.knowledgeBase).filter { $0.text.contains(tag) }
        #expect(rows.count == 2, "the store keeps both")
        #expect(Set(rows.map(\.id)).count == 2, "a list of them has two row identities")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A write interrupted between the labelled state and the rendered text is repaired when the store opens (DS-ATOMIC)")
    func interruptedWriteIsRepairedAtOpen() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let defaults = UserDefaults.standard
        let key = "user_prompts:user_kb.md"
        let stale = try #require(defaults.string(forKey: key))
        #expect(await store.edit("interrupted add") { try $0.addBullet(tag, to: .knowledgeBase) } == .saved)
        let current = try #require(defaults.string(forKey: key))
        #expect(current.contains(tag))
        // The interruption: the labelled state holds the new bullet, the rendered text is the old one.
        defaults.set(stale, forKey: key)
        let catalog = try #require(Bundle.main.url(forResource: "device-sync-default-catalog", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }.flatMap { try? DefaultCatalog.decode($0) })
        PromptStore.syncRenderedKeys(UserDefaultsBulletStore(defaults: defaults), defaults: defaults, catalog: catalog)
        #expect(defaults.string(forKey: key) == current, "the rendered text is the labelled state's again")
        // Control: a store that is already consistent is left as it is.
        PromptStore.syncRenderedKeys(UserDefaultsBulletStore(defaults: defaults), defaults: defaults, catalog: catalog)
        #expect(defaults.string(forKey: key) == current)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A rendered text that differs from the labelled state only in canonically equivalent bytes is replaced by its exact bytes (DS-ATOMIC)")
    func repairReplacesByteDifferentCanonicallyEqualText() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let defaults = UserDefaults.standard
        let key = "user_prompts:user_kb.md"
        #expect(await store.edit("composed add") { try $0.addBullet("\(tag) caf\u{E9}", to: .knowledgeBase) } == .saved)
        let current = try #require(defaults.string(forKey: key))
        let decomposed = current.decomposedStringWithCanonicalMapping
        #expect(decomposed == current, "canonically equal")
        #expect(Array(decomposed.utf8) != Array(current.utf8), "but not the same bytes")
        defaults.set(decomposed, forKey: key)
        let catalog = try #require(Bundle.main.url(forResource: "device-sync-default-catalog", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }.flatMap { try? DefaultCatalog.decode($0) })
        PromptStore.syncRenderedKeys(UserDefaultsBulletStore(defaults: defaults), defaults: defaults, catalog: catalog)
        #expect(Array(try #require(defaults.string(forKey: key)).utf8) == Array(current.utf8), "the state's exact bytes are rendered again")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A message without a string sender, field and snapshot id is dropped before it waits in line (DS-VALIDATE)")
    func malformedIdentityCannotDisplaceValidReceive() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        let holder = await PromptStoreHolder(store)
        DeviceSyncService.shared.handleMessage(ForeignBulletMessage.kb(tag))
        let invalid = #"{"type":"bullet_state","v":1,"field":"kb","sender":7,"snap":"bad","part":1,"parts":1,"bullets":[],"seen":{}}"#
        for _ in 0..<BulletSyncConfig.maxWaitingReceives { DeviceSyncService.shared.handleMessage(invalid) }
        try await holder.end()
        try await Task.sleep(for: .seconds(1))
        #expect(store.rawKB.contains(tag), "the valid snapshot survives the invalid ones")
        // Positive control: a valid message received afterwards applies.
        let control = tag + " control"
        DeviceSyncService.shared.handleMessage(ForeignBulletMessage.kb(control))
        try await Task.sleep(for: .seconds(1))
        #expect(store.rawKB.contains(control))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A model's patch holding a section marker is refused, so no rule leaves another section")
    func actionPatchMarkerCannotDeleteOtherSections() async throws {
        quiet()
        let tag = PromptStoreTestCleanup.tag()
        #expect(await store.edit("invariant seed") { try $0.addBullet(tag, to: .archiveRules) } == .saved)
        let content = store.rawAction
        #expect(ActionPatchApplier.applyActionPatch(content: content, patchText: "ADD\ndelete\n" + Bullets.instructionsEnd) == nil)
        #expect(ActionPatchApplier.applyActionPatch(content: content, patchText: "ADD\ndelete\nrule " + Bullets.headerMark) == nil)
        #expect(store.bullets(.archiveRules).contains(tag), "an ADD cannot remove a rule from another section")
        // Positive control: an ordinary patch applies.
        #expect(ActionPatchApplier.applyActionPatch(content: content, patchText: "ADD\ndelete\n" + tag + " ordinary") != nil)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }
}

/// A `bullet_state` message as the JSON object the engine receives.
private enum ForeignJSON {
    @MainActor
    static func kb(_ text: String) -> [String: Any] {
        let object = try? JSONSerialization.jsonObject(with: Data(ForeignBulletMessage.kb(text).utf8))
        return object as? [String: Any] ?? [:]
    }
}
