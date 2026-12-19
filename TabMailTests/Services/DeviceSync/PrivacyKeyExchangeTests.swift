/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The shared vectors' `privacyKey` section (Thunderbird and Voice read the same file): which key a device keeps,
/// what it sends, and which messages it ignores.
@Suite struct PrivacyKeyExchangeTests {
    static var section: [String: Any] { DeviceSyncSharedFiles.vectors["privacyKey"] as! [String: Any] }

    /// The shared key named `name` (`K1`, `K2`, `K3`).
    static func key(_ name: String) -> Data? {
        ((section["keys"] as? [String: Any])?[name] as? String).flatMap { Data(base64Encoded: $0) }
    }

    static func stored(_ object: Any?) -> PrivacyKeyStore.Stored? {
        guard let object = object as? [String: Any], let key = object["key"] as? String,
              let created = (object["created"] as? NSNumber)?.int64Value, let data = Data(base64Encoded: key) else { return nil }
        return PrivacyKeyStore.Stored(key: data, created: created)
    }

    @Test func receiveCases() throws {
        let cases = try #require(Self.section["receive"] as? [[String: Any]])
        #expect(cases.count == 7)
        for item in cases {
            let id = item["id"] as? String ?? "?"
            let received = try #require(Self.stored(item["received"]), "\(id)")
            let held = Self.stored(item["held"])
            let store = try #require(Self.stored(item["store"]), "\(id)")
            let reply = try #require(item["reply"] as? Bool, "\(id)")
            let outcome = PrivacyKeyExchange.receive(held: held, received: received)
            switch outcome {
            case .keep: #expect(held == store && !reply, "\(id)")
            case .adopt(let adopted): #expect(adopted == store && !reply, "\(id)")
            case .answer: #expect(held == store && reply, "\(id)")
            }
        }
    }

    @Test func malformedMessagesAreIgnored() throws {
        let cases = try #require(Self.section["malformed"] as? [[String: Any]])
        #expect(cases.count == 10)
        for item in cases {
            let message = try #require(item["message"] as? [String: Any])
            #expect(PrivacyKeyExchange.received(message) == nil, "\(item["id"] ?? "?")")
        }
    }

    /// Every case's keys, sent and read back, come back the same: the message round-trips.
    @Test func aSentKeyIsReadBack() throws {
        for name in ["K1", "K2", "K3"] {
            let key = try #require(Self.key(name))
            let stored = PrivacyKeyStore.Stored(key: key, created: 1_767_225_600_000)
            let text = try #require(PrivacyKeyExchange.message(stored))
            let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8))
            let object = try #require(parsed as? [String: Any])
            #expect(PrivacyKeyExchange.received(object) == stored)
        }
    }

    /// Every device connects and sends its key; each message reaches every other device, which handles it with
    /// `receive`. Every device ends on `final`, within `maxMessages`, and nothing is left to send.
    @Test func devicesConverge() throws {
        let cases = try #require(Self.section["converge"] as? [[String: Any]])
        #expect(cases.count == 3)
        for item in cases {
            let id = item["id"] as? String ?? "?"
            var devices = try #require(item["devices"] as? [Any]).map(Self.stored)
            let final = try #require(Self.stored(item["final"]), "\(id)")
            let limit = try #require(item["maxMessages"] as? Int)
            var queue: [(from: Int, key: PrivacyKeyStore.Stored)] = devices.indices.compactMap { index in
                devices[index].map { (index, $0) }
            }
            var sent = queue.count
            while !queue.isEmpty, sent <= limit {
                let message = queue.removeFirst()
                for index in devices.indices where index != message.from {
                    switch PrivacyKeyExchange.receive(held: devices[index], received: message.key) {
                    case .keep: break
                    case .adopt(let adopted): devices[index] = adopted
                    case .answer:
                        if let own = devices[index] {
                            queue.append((index, own))
                            sent += 1
                        }
                    }
                }
            }
            #expect(queue.isEmpty, "\(id)")
            #expect(sent <= limit, "\(id): \(sent) messages")
            #expect(devices.allSatisfy { $0 == final }, "\(id)")
        }
    }

    /// A tie is decided by the key's bytes, never by which device sent first; an earlier `created` always wins first.
    @Test func theOrderIsCreatedThenTheKeysHash() throws {
        let smallerName = try #require((Self.section["keys"] as? [String: Any])?["smallerSha256"] as? String)
        let smaller = try #require(Self.key(smallerName))
        let other = try #require(Self.key(smallerName == "K1" ? "K2" : "K1"))
        let a = PrivacyKeyStore.Stored(key: smaller, created: 2), b = PrivacyKeyStore.Stored(key: other, created: 2)
        #expect(PrivacyKeyExchange.wins(a, over: b))
        #expect(!PrivacyKeyExchange.wins(b, over: a))
        let older = PrivacyKeyStore.Stored(key: other, created: 1)
        #expect(PrivacyKeyExchange.wins(older, over: a))
    }
}
