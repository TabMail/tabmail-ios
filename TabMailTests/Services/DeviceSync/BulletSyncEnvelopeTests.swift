/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Nothing `BulletSync.outgoing` returns is over the relay's budget (DS-WIRE, DS-CHUNK, DS-OVERSIZE): not a part
/// of a split field, and not the reply of a field with no live bullet whose seen list alone is too big.
@MainActor
@Suite("A message is never over the relay's budget")
struct BulletSyncEnvelopeTests {
    private func sync(_ device: DeviceDefaults) -> BulletSync {
        BulletSync(store: UserDefaultsBulletStore(defaults: device.defaults),
                   options: .init(fields: [.kb], skeleton: { _ in .none }, newName: { "ffff0000ffff0000" },
                                  newID: { UUID().uuidString }, budget: { BulletSyncConfig.messageMaxBytes },
                                  error: { _ in }, catalog: .init(defaults: [])))
    }

    /// Each state kept as the device keeps it (`UserDefaultsBulletStore.encode`, then `decode` on read), in memory: the
    /// budget sweep below makes a receiving device per budget, well over a thousand.
    private final class MemoryBulletStore: BulletStore {
        var kept: [BulletField: [String: Any]] = [:]
        func read(_ field: BulletField) -> FieldState? { kept[field].flatMap(UserDefaultsBulletStore.decode) }
        func legacyText(_ field: BulletField) -> String? { nil }
        func write(_ states: [BulletField: FieldState], kind: BulletCommitKind) -> Bool {
            for (field, state) in states { kept[field] = UserDefaultsBulletStore.encode(state) }
            return true
        }
    }

    private func sync(_ store: MemoryBulletStore, budget: Int) -> BulletSync {
        BulletSync(store: store,
                   options: .init(fields: [.kb], skeleton: { _ in .none }, newName: { "ffff0000ffff0000" },
                                  newID: { UUID().uuidString }, budget: { budget },
                                  error: { _ in }, catalog: .init(defaults: [])))
    }

    @Test("A field whose bullets carry entries splits into parts each within the budget, at every budget, and the parts merge back with their entries")
    func partsWithEntriesFitAtEveryBudget() throws {
        // Twenty bullets, each holding one id with its entry (a valid keyed id: the key's alphabet, ten long).
        let alphabet = Array(PrivacyKey.alphabet)
        let bullets = (0..<20).map { index -> Bullet in
            let id = "k3m9q2x" + String([alphabet[index / 1024 % 32], alphabet[index / 32 % 32], alphabet[index % 32]])
            return Bullet(section: "", text: "Gate \(index) [CODE_\(id)]", name: String(format: "%016x", index + 1), n: 1,
                          values: PrivacyValues([PrivacyValue(kind: "CODE", id: id, value: "73190\(index % 10)")]))
        }
        let source = MemoryBulletStore()
        _ = source.write([.kb: FieldState(head: [], tail: [], bullets: bullets,
                                          seen: Dictionary(uniqueKeysWithValues: bullets.map { ($0.name, 1) }))], kind: .sync)
        #expect(source.read(.kb)?.bullets.map(\.values) == bullets.map(\.values), "control: the source keeps every entry")
        guard case .messages(let whole) = sync(source, budget: BulletSyncConfig.messageMaxBytes).outgoing(.kb), let one = whole.first else {
            Issue.record("control: the field did not send whole")
            return
        }
        #expect(whole.count == 1, "control: under the relay's budget the field is one message")
        // Every budget from one that holds only a few bullets per part to one that holds the whole field: some part
        // lands within a byte or two of each budget.
        var split = 0
        for budget in (one.utf8.count / 6)...one.utf8.count {
            guard case .messages(let parts) = sync(source, budget: budget).outgoing(.kb) else { continue }
            if parts.count > 1 { split += 1 }
            #expect(parts.allSatisfy { $0.utf8.count <= budget }, "a part over the budget \(budget) would be refused by the relay")
            let messages = try parts.map { try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
            let sent = messages.reduce(0) { $0 + BulletJSON.labelValues($1["values"]).count }
            #expect(sent == bullets.count, "budget \(budget): every bullet's entry is in its part")
            let receiver = sync(MemoryBulletStore(), budget: budget)
            for message in messages { _ = receiver.receive(message) }
            let merged = receiver.state(.kb).bullets.sorted { $0.name < $1.name }
            #expect(merged.map(\.text) == bullets.map(\.text), "budget \(budget): every bullet arrived")
            #expect(merged.map(\.values) == bullets.map(\.values), "budget \(budget): every bullet arrived with its entry")
        }
        #expect(split > 100, "control: most budgets split the field into parts")
    }

    @Test("A field with no live bullet and a seen list over the budget sends nothing; an ordinary empty field still sends")
    func emptyFieldWithOversizeSeenListSendsNothing() throws {
        let names = (1...5500).map { String(format: "%016x", $0) }
        let incoming = names.enumerated().map { Bullet(section: "", text: "item \($0.offset)", name: $0.element, n: 1) }
        let source = DeviceDefaults()
        defer { source.dispose() }
        source.storeStates([.kb: (incoming, Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }))])
        // The receiver deleted all of them, at newer counters.
        let target = DeviceDefaults()
        defer { target.dispose() }
        target.storeStates([.kb: ([], Dictionary(uniqueKeysWithValues: names.map { ($0, 10000) }))])
        let older = sync(source)
        let newer = sync(target)
        guard case .messages(let parts) = older.outgoing(.kb) else { Issue.record("the older device did not send"); return }
        #expect(!parts.isEmpty)
        #expect(parts.allSatisfy { $0.utf8.count <= BulletSyncConfig.messageMaxBytes }, "control: the older device's parts fit")
        for text in parts {
            let message = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            _ = newer.receive(message)
        }
        #expect(newer.state(.kb).bullets.isEmpty, "no deleted label came back")
        switch newer.outgoing(.kb) {
        case .oversize(let bytes, let budget):
            #expect(bytes > budget)
        case .messages(let replies):
            #expect(replies.allSatisfy { $0.utf8.count <= BulletSyncConfig.messageMaxBytes }, "a reply over the relay's budget would be dropped")
        }
        // Control: an ordinary empty field sends one message that fits.
        let empty = DeviceDefaults()
        defer { empty.dispose() }
        empty.storeStates([:])
        guard case .messages(let control) = sync(empty).outgoing(.kb) else { Issue.record("an empty field did not send"); return }
        #expect(control.count == 1)
        #expect(control.allSatisfy { $0.utf8.count <= BulletSyncConfig.messageMaxBytes })
    }
}
