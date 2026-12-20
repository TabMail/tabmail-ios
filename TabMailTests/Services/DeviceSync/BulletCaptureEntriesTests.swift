/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A refine or compaction that keeps a bullet's text, holding an id the bullet has no entry for (it arrived by sync
/// from a device without the entry), gives the kept bullet the answer's entry: the bullet keeps its label and reads
/// as the value from then on.
@Suite("A kept bullet gains the answer's entries")
struct BulletCaptureEntriesTests {
    static let gate = PrivacyValue(kind: "CODE", id: "k3m9q2x7wd", value: "731904")
    static let text = "Gate [CODE_k3m9q2x7wd]"
    static var labels: BulletLabels { BulletLabels(next: { (name: "writer-b", n: 1) }) }

    static func state(_ bullet: Bullet) -> FieldState {
        FieldState(head: [], tail: [], bullets: [bullet], seen: [bullet.name: bullet.n])
    }

    @Test("A captured bullet with no entry, kept by a result carrying its entry, keeps its label and gains the entry")
    func keptBulletGainsTheEntry() throws {
        let bullet = Bullet(section: "", text: Self.text, name: "writer-a", n: 1)
        let next = Bullets.commitCapture(Self.state(bullet), captured: [bullet],
                                         result: [BulletItem(section: "", text: Self.text, values: PrivacyValues([Self.gate]))],
                                         Self.labels)
        #expect(next.bullets.count == 1, "the kept text is one bullet")
        let kept = try #require(next.bullets.first)
        #expect(kept.name == "writer-a", "the kept bullet keeps its label")
        #expect(kept.values == PrivacyValues([Self.gate]), "the kept bullet gains the answer's entry")
        #expect(PrivacyStoredText.decode(kept.text, values: kept.values) == "Gate 731904")
    }

    @Test("A result with no entries leaves a kept bullet as it was")
    func keptBulletWithoutEntriesIsUnchanged() throws {
        let bullet = Bullet(section: "", text: Self.text, name: "writer-a", n: 1, values: PrivacyValues([Self.gate]))
        let next = Bullets.commitCapture(Self.state(bullet), captured: [bullet],
                                         result: [BulletItem(section: "", text: Self.text)], Self.labels)
        let kept = try #require(next.bullets.first)
        #expect(next.bullets.count == 1)
        #expect(kept.name == "writer-a")
        #expect(kept.values == PrivacyValues([Self.gate]), "the bullet's own entry stays")
    }
}
