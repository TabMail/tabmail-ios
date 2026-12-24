/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A bullet holding an id without its entry on this device (DS-ENTRIES-ASK): the exact messages the app sends for it on
/// connect and on Sync Now, and what an AI writer's read leaves out. The outcome between devices is in the shared
/// vectors (`entries-ask…`); the writers themselves are in PrivacyBulletEntryWritersTests.
@MainActor
@Suite("A bullet lacking its entry")
struct MissingEntriesTests {
    static let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")
    static let text = "Gate [CODE_k3m9q2x7wd]"
    static let writer = "ffffffff00000001"
    static let emptyFields = [
        #"{"type":"bullet_state","v":1,"field":"composition","sender":"id-1","snap":"id-S","part":1,"parts":1,"bullets":[],"seen":{}}"#,
        #"{"type":"bullet_state","v":1,"field":"action","sender":"id-1","snap":"id-S","part":1,"parts":1,"bullets":[],"seen":{}}"#,
    ]

    /// The app's own sender on a store holding `bullets` in the knowledge base, its ids `id-1` (the sender), `id-2`…
    private func sender(_ bullets: [Bullet], _ defaults: DeviceDefaults, sent: @escaping (String) -> Void) -> PromptBulletSync {
        defaults.storeStates([.kb: (bullets, [Self.writer: bullets.count])])
        var ids = 0
        let prompts = PromptBulletSync(
            store: UserDefaultsBulletStore(defaults: defaults.defaults), catalog: DefaultCatalog(defaults: []), skeleton: PromptStore.skeleton,
            newName: { "eeeeeeee00000001" },
            newID: {
                ids += 1
                return "id-\(ids)"
            })
        prompts.send = sent
        return prompts
    }

    private func bullet(_ text: String, _ n: Int, _ values: PrivacyValues = .empty) -> Bullet {
        Bullet(section: "", text: text, name: Self.writer, n: n, values: values)
    }

    /// `emptyFields` with their snapshot ids.
    private func empties(_ snaps: String...) -> [String] {
        zip(Self.emptyFields, snaps).map { $0.replacingOccurrences(of: "id-S", with: $1) }
    }

    @Test("A device with every entry sends, byte for byte, its three states and nothing else")
    func completeDeviceSendsItsStates() {
        let defaults = DeviceDefaults()
        defer { defaults.dispose() }
        var sent: [String] = []
        let prompts = sender([bullet("Plain [NOTE] [CODE_short]", 1), bullet(Self.text, 2, PrivacyValues([Self.gate]))], defaults) { sent.append($0) }
        prompts.connected()
        #expect(sent == [
            #"{"type":"bullet_state","v":1,"field":"kb","sender":"id-1","snap":"id-2","part":1,"parts":1,"bullets":[["","Plain [NOTE] [CODE_short]","ffffffff00000001",1],["","Gate [CODE_k3m9q2x7wd]","ffffffff00000001",2]],"seen":{"ffffffff00000001":2},"values":[["ffffffff00000001",2,[{"kind":"CODE","id":"k3m9q2x7wd","value":"731904"}]]]}"#,
        ] + empties("id-3", "id-4"))

        // The three fields sent in one call, as before the ask was added, are the same messages.
        let other = DeviceDefaults()
        defer { other.dispose() }
        var together: [String] = []
        sender([bullet("Plain [NOTE] [CODE_short]", 1), bullet(Self.text, 2, PrivacyValues([Self.gate]))], other) { together.append($0) }
            .sendBulletState(BulletField.allCases)
        #expect(sent == together)
    }

    @Test("An entry is found for an id in any letter case, and for a link with its site; another kind's or id's entry is none")
    func whatLacksAnEntry() {
        let link = PrivacyValue(kind: "LINK", id: "k3m9q2x7wd", value: "https://example.com/a")
        #expect(!Bullets.lacksEntry(bullet("Gate [CODE_K3M9Q2X7WD]", 1, PrivacyValues([Self.gate]))))
        #expect(!Bullets.lacksEntry(bullet("Page [LINK_k3m9q2x7wd example.com]", 1, PrivacyValues([link]))))
        #expect(!Bullets.lacksEntry(bullet("No id here", 1)))
        #expect(Bullets.lacksEntry(bullet("Page [LINK_k3m9q2x7wd example.com]", 1, PrivacyValues([Self.gate]))))
        #expect(Bullets.lacksEntry(bullet("Two [CODE_k3m9q2x7wd] [CODE_a1b2c3d4e5]", 1, PrivacyValues([Self.gate]))))
    }

    @Test("A text that only looks like an id is asked for once per connect and never changes, on either device")
    func idShapedTextAsksOncePerConnect() throws {
        let relay = BulletRelay()
        let devices = ["A", "B"].map { id in
            BulletDevice(id: id, store: DeviceDefaults(), relay: relay, name: { "\(String(repeating: id.lowercased(), count: 15))\($0)" },
                         budget: BulletSyncConfig.messageMaxBytes, catalog: DefaultCatalog(defaults: []))
        }
        defer { for device in devices { device.store.dispose() } }
        func settle() throws { while try relay.deliverOldest() {} }
        let (typed, other) = (devices[0], devices[1])
        for device in devices { device.start() }
        typed.add(.kb, "", "Mine [CODE_a1b2c3d4e5]")
        for device in devices { device.connect() }
        try settle()
        let labels = typed.state(.kb).bullets.map(BulletJSON.tuple)
        #expect(other.state(.kb).bullets.map(BulletJSON.tuple) == labels)
        for _ in 0..<3 {
            let before = (typed: relay.sent("A", "kb"), other: relay.sent("B", "kb"))
            typed.disconnect()
            typed.connect()
            try settle()
            #expect(relay.sent("A", "kb") - before.typed == 2, "the ask and the state")
            #expect(relay.sent("B", "kb") - before.other == 1, "one answer")
            for device in devices { #expect(device.state(.kb).bullets.map(BulletJSON.tuple) == labels) }
        }
        #expect(typed.prompts.readForEdit(.kb, forAI: true).captured?.isEmpty == true)
    }

    @Test("A device lacking an entry sends first an empty snapshot of that field, with nothing seen and its own id, then its three states; again on Sync Now, and not after a change")
    func lackingDeviceAsksFirst() {
        let defaults = DeviceDefaults()
        defer { defaults.dispose() }
        var sent: [String] = []
        let prompts = sender([bullet(Self.text, 1)], defaults) { sent.append($0) }
        func ask(_ snap: String) -> String {
            #"{"type":"bullet_state","v":1,"field":"kb","sender":"id-1","snap":"\#(snap)","part":1,"parts":1,"bullets":[],"seen":{}}"#
        }
        func state(_ snap: String) -> String {
            #"{"type":"bullet_state","v":1,"field":"kb","sender":"id-1","snap":"\#(snap)","part":1,"parts":1,"bullets":[["","Gate [CODE_k3m9q2x7wd]","ffffffff00000001",1]],"seen":{"ffffffff00000001":1}}"#
        }
        prompts.connected()
        #expect(sent == [ask("id-2"), state("id-3")] + empties("id-4", "id-5"))
        sent = []
        // Sync Now sends through the same call (`PromptAccess.sendAll`).
        prompts.connected()
        #expect(sent == [ask("id-6"), state("id-7")] + empties("id-8", "id-9"))
        sent = []
        prompts.add(.kb, [BulletItem(section: "", text: "New")])
        #expect(sent.count == 1, "a change sends its state alone")
        #expect(sent.allSatisfy { !$0.contains(#""seen":{}"#) })
    }

    @Test("An AI writer's read leaves out the bullet lacking its entry, its text and its label, in every field; any other read keeps it")
    func aiReadLeavesItOut() throws {
        let relay = BulletRelay()
        let device = BulletDevice(id: "A", store: DeviceDefaults(), relay: relay, name: { "aaaaaaaa0000000\($0)" },
                                  budget: BulletSyncConfig.messageMaxBytes, catalog: DefaultCatalog(defaults: []))
        defer { device.store.dispose() }
        device.start()
        for field in BulletField.allCases {
            let section = try #require(Bullets.displayedSections(field).first)
            device.add(field, section, "Kept [CODE_k3m9q2x7wd]", values: PrivacyValues([Self.gate]))
            device.add(field, section, "Lacking [CODE_a1b2c3d4e5]")
            let all = device.prompts.readForEdit(field)
            #expect(all.text.contains("Lacking [CODE_a1b2c3d4e5]"), "\(field)")
            #expect(all.captured?.map(\.text).contains("Lacking [CODE_a1b2c3d4e5]") == true, "\(field)")
            let read = device.prompts.readForEdit(field, forAI: true)
            #expect(read.text.contains("Kept [CODE_k3m9q2x7wd]"), "\(field)")
            #expect(!read.text.contains("Lacking"), "\(field)")
            #expect(read.captured?.map(\.text).contains("Kept [CODE_k3m9q2x7wd]") == true, "\(field)")
            #expect(read.captured?.map(\.text).contains("Lacking [CODE_a1b2c3d4e5]") == false, "\(field)")
            // A writer that keeps none of what it read deletes only what it read.
            device.prompts.commitEdit(field, captured: try #require(read.captured), text: Bullets.render(field, FieldState(
                head: PromptStore.skeleton(field).head, tail: PromptStore.skeleton(field).tail, bullets: [], seen: [:])))
            #expect(device.shown(field, section) == ["Lacking [CODE_a1b2c3d4e5]"], "\(field)")
        }
    }
}
