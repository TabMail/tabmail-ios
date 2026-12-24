/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A line a person types into the knowledge base or the action rules in Settings, as it is stored: each hidden value as
/// its id with its entry, as an AI writer stores it, and the same value the field already holds under the id it has
/// there. The Thunderbird add-on's typed line is the reference.
///
/// THE PROPERTIES pinned here:
///  1. A cued value is stored as its id with one entry, and the stored line reads back as typed.
///  2. A value the field holds takes the id it has there, cued or not, even an id made under another key.
///  3. A held value is hidden whole: a detection standing inside it, or a longer secret running past it, leaves no part
///     of either bare.
///  4. An entry whose id the field text does not show lends no id.
///  5. Signed out (no key) a line is stored as typed; any other failure throws, so nothing is saved.
///  6. Through Settings: the knowledge base and the action rules store the encoded line, read against the field as
///     stored (a value the field holds keeps its id); the writing style stays as typed; a line a person already sees in
///     the same section, in any stored form, is not added again, and the same rule may stand in two sections.
///  7. Through Settings, a filter failure saves nothing, and a hold whose lease ran out while the filter ran writes
///     nothing.
@MainActor
@Suite("A line typed in Settings, as stored", .serialized, .processGlobalState)
struct PromptTypedLineTests {
    let store = PromptStore.shared

    /// A code the field holds under an id this key would not give it.
    static let held = PrivacyValue(kind: "CODE", id: "q7r8s9t0vw", value: "777111")
    static let heldField = PrivacyEncodedText(text: "- Bank code [CODE_q7r8s9t0vw].", values: PrivacyValues([held]))

    private func engine(key: @escaping @Sendable () throws -> PrivacyKey) throws -> PrivacyExchange.Engine {
        try PrivacyExchange.Engine(config: PrivacyFilterConfig.bundled.get(), key: key)
    }

    private func one(_ line: String, _ field: PrivacyEncodedText = .init(text: "", values: .empty)) async throws -> PrivacyEncodedText {
        let stored = try await PromptTypedLine.encoded([line], field: field)
        guard stored.count == 1 else {
            Issue.record("one line in, \(stored.count) out")
            return PrivacyEncodedText(text: "", values: .empty)
        }
        return stored[0]
    }

    private func decoded(_ stored: PrivacyEncodedText) -> String {
        PrivacyStoredText.decode(stored.text, values: stored.values)
    }

    @Test("A cued code is stored as its id with one entry, and reads back as typed")
    func cuedCode() async throws {
        let stored = try await one("Bank code: 482193")
        #expect(stored.text.range(of: #"^Bank code: \[CODE_[0-9a-z]{10}\]$"#, options: .regularExpression) != nil, "\(stored.text)")
        #expect(stored.values.entries.map(\.value) == ["482193"])
        #expect(decoded(stored) == "Bank code: 482193")
    }

    @Test("A value the field holds takes the id it has there, cue or none")
    func heldIdBack() async throws {
        #expect(try await one("remember 777111 please", Self.heldField)
                == PrivacyEncodedText(text: "remember [CODE_q7r8s9t0vw] please", values: PrivacyValues([Self.held])))
        #expect(try await one("Bank code: 777111", Self.heldField)
                == PrivacyEncodedText(text: "Bank code: [CODE_q7r8s9t0vw]", values: PrivacyValues([Self.held])))
    }

    @Test("A held value with a detection standing inside it is hidden whole, under its held id")
    func detectionInsideHeld() async throws {
        let password = PrivacyValue(kind: "PASSWORD", id: "a1b2c3d4e5", value: "hunter2!Xk9mQ2pZr4vBn7Tq")
        let field = PrivacyEncodedText(text: "- Wifi [PASSWORD_a1b2c3d4e5]", values: PrivacyValues([password]))
        let typed = "Guest wifi uses \(password.value) too"
        let alone = try PrivacyExchange.fresh(.text).filter(texts: [typed]).texts[0]
        #expect(alone.contains("hunter2!"), "control: alone, the filter hides only the run after the '!'")
        #expect(try await one(typed, field) == PrivacyEncodedText(text: "Guest wifi uses [PASSWORD_a1b2c3d4e5] too",
                                                                   values: PrivacyValues([password])))
    }

    @Test("A held value at the start of a longer secret leaves no part of the new secret bare")
    func heldInsideLonger() async throws {
        let password = PrivacyValue(kind: "PASSWORD", id: "a1b2c3d4e5", value: "7Kx9mQ2p")
        let field = PrivacyEncodedText(text: "- Pw [PASSWORD_a1b2c3d4e5]", values: PrivacyValues([password]))
        let typed = "New password: 7Kx9mQ2p!Zr4"
        let stored = try await one(typed, field)
        #expect(!stored.text.contains("7Kx9mQ2p") && !stored.text.contains("Zr4"), "\(stored.text)")
        #expect(decoded(stored) == typed)
    }

    @Test("An entry whose id the field text does not show lends no id; its value gets one of its own")
    func unshownEntryLendsNothing() async throws {
        let unshown = PrivacyValue(kind: "CODE", id: "z9y8x7w6v5", value: "888222")
        let field = PrivacyEncodedText(text: Self.heldField.text, values: PrivacyValues([Self.held, unshown]))
        let stored = try await one("codes 777111 and 888222", field)
        #expect(stored.text.hasPrefix("codes [CODE_q7r8s9t0vw] and [CODE_"), "\(stored.text)")
        #expect(!stored.text.contains("z9y8x7w6v5") && !stored.text.contains("888222"), "\(stored.text)")
        #expect(decoded(stored) == "codes 777111 and 888222")
    }

    @Test("A line with no cued value stays as typed, with no entries")
    func plainLine() async throws {
        #expect(try await one("Prefer short replies") == PrivacyEncodedText(text: "Prefer short replies", values: .empty))
    }

    @Test("A value cued in one typed line is hidden in another typed with it")
    func cueAcrossLines() async throws {
        let stored = try await PromptTypedLine.encoded(["Door code: 482193", "the door takes 482193"],
                                                       field: PrivacyEncodedText(text: "", values: .empty))
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { !$0.text.contains("482193") }, "\(stored.map(\.text))")
    }

    @Test("Signed out (no key), a line is stored as typed")
    func signedOut() async throws {
        let noKey = try engine { throw PrivacyFilterError.noKey }
        let stored = try await PromptTypedLine.encoded(["Bank code: 482193"], field: Self.heldField, engine: noKey)
        #expect(stored == [PrivacyEncodedText(text: "Bank code: 482193", values: .empty)])
    }

    @Test("Any other failure throws, so nothing is saved")
    func otherFailureThrows() async throws {
        let broken = try engine { throw PrivacyFilterError.invalidConfig("key") }
        await #expect(throws: PrivacyFilterError.self) {
            _ = try await PromptTypedLine.encoded(["Bank code: 482193"], field: Self.heldField, engine: broken)
        }
    }

    // MARK: - Through Settings

    /// Device Sync off for the test; returns the restore.
    private func quiet() -> () -> Void {
        let key = "device_sync_auto_enabled"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        DeviceSyncService.shared.disconnect()
        return { UserDefaults.standard.set(saved, forKey: key) }
    }

    private func type(_ text: String, into section: PromptSection) async -> PromptEditOutcome {
        guard case .adding(let adding) = BulletListEditorActions.add(text, to: section, in: store) else {
            Issue.record("Settings did not start adding \(text)")
            return .unsaved
        }
        return await adding.value
    }

    private func stored(_ section: PromptSection, _ tag: String) -> [ShownBullet] {
        store.shown(section).filter { $0.decoded.contains(tag) }
    }

    @Test("Settings stores a typed knowledge-base line with its code as an id, and shows it as typed")
    func settingsEncodesKnowledgeBase() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) Bank code: 482193", into: .knowledgeBase) == .saved)
        let lines = stored(.knowledgeBase, tag)
        #expect(lines.count == 1)
        #expect(lines.allSatisfy { !$0.text.contains("482193") && $0.decoded == "\(tag) Bank code: 482193" }, "\(lines.map(\.text))")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("Settings stores a typed action rule with its code as an id")
    func settingsEncodesActionRule() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) Gate code: 482193", into: .deleteRules) == .saved)
        let lines = stored(.deleteRules, tag)
        #expect(lines.count == 1 && lines.allSatisfy { !$0.text.contains("482193") }, "\(lines.map(\.text))")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("Settings keeps a typed writing-style line as typed: that field is read as stored, never decoded")
    func settingsKeepsWritingStylePlain() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) Sign with code: 482193", into: .writingStyle) == .saved)
        #expect(stored(.writingStyle, tag).map(\.text) == ["\(tag) Sign with code: 482193"])
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A typed line a person already sees in the section is not added again, whether kept by its id or written out")
    func settingsSkipsShownDuplicates() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) Bank code: 482193", into: .knowledgeBase) == .saved)
        #expect(await type("\(tag) Bank code: 482193", into: .knowledgeBase) == .unchanged, "kept by its id")
        #expect(await store.edit("seed plain") { try $0.addBullet("\(tag) Door code: 551234", to: .knowledgeBase) } == .saved)
        #expect(stored(.knowledgeBase, tag).contains { $0.text.contains("551234") }, "control: seeded written out")
        #expect(await type("\(tag) Door code: 551234", into: .knowledgeBase) == .unchanged, "written out")
        #expect(stored(.knowledgeBase, tag).count == 2)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    /// The token standing for the hidden value in `line`'s stored text.
    private func token(_ line: ShownBullet?) -> String? {
        guard let text = line?.text, let range = text.range(of: #"\[[A-Z]+_[0-9a-z]{10}\]"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    @Test("Settings reads a typed line against the field as stored: a value the field holds keeps its id, cue or none", arguments: [PromptSection.knowledgeBase, .deleteRules])
    func settingsKeepsAHeldValuesId(section: PromptSection) async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) Bank code: 482193", into: section) == .saved)
        #expect(await type("\(tag) remember 482193 please", into: section) == .saved)
        let lines = stored(section, tag)
        let first = lines.first { $0.decoded == "\(tag) Bank code: 482193" }
        let second = lines.first { $0.decoded == "\(tag) remember 482193 please" }
        #expect(lines.count == 2)
        #expect(token(first) != nil, "control: the cued code is stored as an id")
        #expect(token(second) == token(first), "the uncued value takes the id the field holds: \(lines.map(\.text))")
        #expect(second.map { !$0.text.contains("482193") } == true, "the held value is not stored bare")
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A typed line is not added again when the section shows it from a stored form the filter would not write")
    func settingsSkipsADuplicateStoredOtherwise() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        let seeded = await store.edit("seed upper-case id") { hold in
            try hold.editText(.kb) { current in
                PrivacyEncodedText(text: current.text + "\n- \(tag) Bank code [CODE_Q7R8S9T0VW]", values: current.values.merging(PrivacyValues([Self.held])))
            }
        }
        #expect(seeded == .saved)
        #expect(stored(.knowledgeBase, tag).map(\.decoded) == ["\(tag) Bank code 777111"], "control: the seeded line reads as typed below")
        // Control: the filter would store the typed line otherwise, so only the shown (decoded) check refuses it.
        let rewritten = try await PromptTypedLine.encoded(["\(tag) Bank code 777111"], field: PromptStore.storedSnapshot(.kb))
        #expect(rewritten.first?.text != "\(tag) Bank code [CODE_Q7R8S9T0VW]", "control: \(rewritten.map(\.text))")
        #expect(await type("\(tag) Bank code 777111", into: .knowledgeBase) == .unchanged)
        #expect(stored(.knowledgeBase, tag).count == 1)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("The same rule typed into two action sections stands in both")
    func settingsAddsTheSameRuleToTwoSections() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) Gate code: 482193", into: .deleteRules) == .saved)
        #expect(await type("\(tag) Gate code: 482193", into: .archiveRules) == .saved)
        #expect(stored(.deleteRules, tag).count == 1)
        #expect(stored(.archiveRules, tag).count == 1)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A typed text that only looks like an id lacks no entry: it reads as typed, and an AI writer reads it", arguments: [PromptSection.knowledgeBase, .deleteRules])
    func settingsKeepsATypedIdShapeWhole(section: PromptSection) async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        #expect(await type("\(tag) label [CODE_a1b2c3d4e5]", into: section) == .saved)
        let shown = store.shown(section).filter { $0.text.contains(tag) }
        #expect(shown.map(\.decoded) == ["\(tag) label [CODE_a1b2c3d4e5]"])
        #expect(!shown.flatMap(\.labels).contains(where: Bullets.lacksEntry))
        guard case .read(let capture) = await store.readBeforeAI(section == .knowledgeBase ? .kb : .action, "typed id shape") else {
            Issue.record("not read")
            return
        }
        #expect(capture.text.contains("\(tag) label"))
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("Through Settings, a filter failure saves nothing")
    func settingsSavesNothingOnAFilterFailure() async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        let before = PromptStore.storedSnapshot(.kb)
        let broken = try engine { throw PrivacyFilterError.invalidConfig("key") }
        #expect(await store.edit("typed, broken filter") { try await $0.addTyped("\(tag) Bank code: 482193", to: .knowledgeBase, engine: broken) } == .unsaved)
        #expect(PromptStore.storedSnapshot(.kb) == before, "nothing was written")
        #expect(stored(.knowledgeBase, tag).isEmpty)
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }

    @Test("A hold whose lease ran out while the filter ran writes nothing; the same filter in time saves", arguments: [true, false])
    func settingsLeaseRunsOutDuringTheFilter(slow: Bool) async throws {
        let restore = quiet()
        defer { restore() }
        let tag = PromptStoreTestCleanup.tag()
        let saved = store.semaphore.config
        store.semaphore.config = PromptSemaphore.Config(leaseSeconds: 1, acquireWaitSeconds: saved.acquireWaitSeconds)
        defer { store.semaphore.config = saved }
        let filter = try engine {
            if slow { Thread.sleep(forTimeInterval: 2.5) }
            return try PrivacyKeyStore.current()
        }
        let outcome = await store.edit("typed, slow filter") { try await $0.addTyped("\(tag) Bank code: 482193", to: .knowledgeBase, engine: filter) }
        if slow {
            #expect(outcome == .dropped)
            #expect(stored(.knowledgeBase, tag).isEmpty, "the expired hold wrote nothing")
        } else {
            #expect(outcome == .saved, "control: in time, the line is saved")
            #expect(stored(.knowledgeBase, tag).count == 1)
        }
        store.semaphore.config = saved
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
    }
}
