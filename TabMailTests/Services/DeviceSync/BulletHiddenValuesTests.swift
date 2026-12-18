/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The knowledge base's hidden values (`FieldState.hidden`): kept with the field, pruned to its text on every write,
/// and carried on every part of its `bullet_state` messages.
@MainActor
@Suite("The knowledge base keeps its hidden values with its bullets")
struct BulletHiddenValuesTests {
    private func sync(_ device: DeviceDefaults, budget: Int = BulletSyncConfig.messageMaxBytes) -> BulletSync {
        BulletSync(store: UserDefaultsBulletStore(defaults: device.defaults),
                   options: .init(fields: [.kb], skeleton: { _ in .none }, newName: { "ffff0000ffff0000" },
                                  newID: { UUID().uuidString }, budget: { budget },
                                  error: { _ in }, catalog: .init(defaults: [])))
    }

    private let code = PrivacyHiddenValue(kind: "CODE", value: "482193")

    @Test("Every part of a split field carries the hidden values, written after the seen map")
    func everyPartCarriesHidden() throws {
        let names = (1...40).map { String(format: "%016x", $0) }
        let bullets = names.enumerated().map { Bullet(section: "", text: "item \($0.offset) door code 482193", name: $0.element, n: 1) }
        let device = DeviceDefaults()
        defer { device.dispose() }
        device.storeStates([.kb: (bullets, Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }))], hidden: [.kb: [code]])
        guard case .messages(let parts) = sync(device, budget: 1200).outgoing(.kb) else { Issue.record("not sent"); return }
        #expect(parts.count > 1, "control: the field is split")
        for text in parts {
            #expect(text.utf8.count <= 1200)
            #expect(text.hasSuffix(#","hidden":[{"kind":"CODE","value":"482193"}]}"#))
            let message = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            #expect(BulletJSON.hidden(message["hidden"]) == [code])
        }
        // Control: a field with no hidden value sends no `hidden` key.
        let plain = DeviceDefaults()
        defer { plain.dispose() }
        plain.storeStates([.kb: (bullets, Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }))])
        guard case .messages(let plainParts) = sync(plain, budget: 1200).outgoing(.kb) else { Issue.record("not sent"); return }
        #expect(plainParts.allSatisfy { !$0.contains("\"hidden\"") })
    }

    @Test("A state stored before hidden values existed reads with none, and its bullets are kept")
    func storedBeforeHiddenReads() throws {
        let value: [String: Any] = ["head": [String](), "tail": [String](), "bullets": [["", "Door code 482193", "ffff0000ffff0001", 1] as [Any]],
                                    "seen": ["ffff0000ffff0001": 1]]
        let state = try #require(UserDefaultsBulletStore.decode(value))
        #expect(state.bullets.map(\.text) == ["Door code 482193"])
        #expect(state.hidden.isEmpty)
        // Round trip with a value.
        var kept = state
        kept.hidden = [code]
        #expect(UserDefaultsBulletStore.decode(UserDefaultsBulletStore.encode(kept))?.hidden == [code])
    }

    @Test("A commit keeps a value only while it stands whole in the text, each value found on its own")
    func commitPrunesEachValueOnItsOwn() {
        let device = DeviceDefaults()
        defer { device.dispose() }
        let long = PrivacyHiddenValue(kind: "CODE", value: "4821930")
        let short = PrivacyHiddenValue(kind: "CODE", value: "482193")
        let a = Bullet(section: "", text: "Long 4821930", name: "ffff0000ffff0001", n: 1)
        let b = Bullet(section: "", text: "Short 482193", name: "ffff0000ffff0002", n: 1)
        device.storeStates([.kb: ([a, b], [a.name: 1, b.name: 1])], hidden: [.kb: [long, short]])
        let engine = sync(device)
        _ = engine.add(.kb, [BulletItem(section: "", text: "Another note")])
        #expect(engine.state(.kb).hidden == [short, long], "both stand; sorted by code units")
        _ = engine.delete(.kb, labels: [b])
        #expect(engine.state(.kb).hidden == [long], "the short value's bullet is gone")
        _ = engine.delete(.kb, labels: [a])
        #expect(engine.state(.kb).hidden.isEmpty)
    }

    @Test("A value standing whole only inside a longer listed value is kept")
    func valueInsideALongerValueIsKept() {
        let device = DeviceDefaults()
        defer { device.dispose() }
        let long = PrivacyHiddenValue(kind: "CODE", value: "482193-77")
        let short = PrivacyHiddenValue(kind: "CODE", value: "482193")
        let a = Bullet(section: "", text: "Ref 482193-77", name: "ffff0000ffff0001", n: 1)
        device.storeStates([.kb: ([a], [a.name: 1])], hidden: [.kb: [long, short]])
        let engine = sync(device)
        _ = engine.add(.kb, [BulletItem(section: "", text: "Another note")])
        // One search over both values finds only the longer one where both start; each value is searched on its own.
        #expect(engine.state(.kb).hidden == [short, long])
    }

    @Test("A user edit that removes a value drops it; a reset empties the set")
    func editAndResetPrune() {
        let device = DeviceDefaults()
        defer { device.dispose() }
        let a = Bullet(section: "", text: "Door code 482193", name: "ffff0000ffff0001", n: 1)
        device.storeStates([.kb: ([a], [a.name: 1])], hidden: [.kb: [code]])
        let engine = sync(device)
        let captured = engine.capture(.kb)
        _ = engine.commitCapture([BulletChange(field: .kb, captured: captured.captured ?? [], result: [BulletItem(section: "", text: "Door code 482193 (side door)")], skeleton: nil)])
        #expect(engine.state(.kb).hidden == [code], "control: an edit that keeps the value keeps it")
        let again = engine.capture(.kb)
        _ = engine.commitCapture([BulletChange(field: .kb, captured: again.captured ?? [], result: [BulletItem(section: "", text: "Door code changed")], skeleton: nil)])
        #expect(engine.state(.kb).hidden.isEmpty)
        device.storeStates([.kb: ([a], [a.name: 1])], hidden: [.kb: [code]])
        let fresh = sync(device)
        #expect(fresh.state(.kb).hidden == [code], "control: stored")
        _ = fresh.reset([.kb])
        #expect(fresh.state(.kb).hidden.isEmpty)
    }
}
