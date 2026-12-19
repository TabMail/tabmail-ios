/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import CryptoKit
import Foundation

/// Device Sync's `privacy_key` message (D13 section 3): every device of an account ends on the account's oldest key.
/// Each device sends its key when it connects. The earlier `created` wins, and equal times fall to the smaller SHA-256
/// of the key's 32 bytes. A device that holds no key adopts the one it receives; a device that receives a losing key
/// answers once with its own; a device that adopts sends nothing back and keeps the winner's `created`, so the exchange
/// always ends. The key is never logged.
enum PrivacyKeyExchange {
    static let type = "privacy_key"

    /// What a received key does to the device's own.
    enum Outcome: Equatable {
        /// Nothing changes and nothing is sent: the same key, whatever its `created`.
        case keep
        /// The received key wins (or the device holds none): it is stored, with its own `created`, and nothing is sent.
        case adopt(PrivacyKeyStore.Stored)
        /// The device's own key wins: it is sent once.
        case answer
    }

    /// The message that sends `stored`; nil for a key that is not 32 bytes.
    static func message(_ stored: PrivacyKeyStore.Stored) -> String? {
        guard stored.privacyKey != nil else { return nil }
        let object: [String: Any] = ["type": type, "key": stored.key.base64EncodedString(), "created": stored.created]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The key a `privacy_key` message carries: standard padded base64 of exactly 32 bytes, and a whole number of
    /// milliseconds above 0. Anything else is nil, and the message is ignored.
    static func received(_ object: [String: Any]) -> PrivacyKeyStore.Stored? {
        guard object["type"] as? String == type,
              let text = object["key"] as? String, let key = Data(base64Encoded: text), key.count == PrivacyKey.byteCount,
              key.base64EncodedString() == text,
              let number = object["created"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number), number.int64Value > 0 else { return nil }
        return PrivacyKeyStore.Stored(key: key, created: number.int64Value)
    }

    static func receive(held: PrivacyKeyStore.Stored?, received: PrivacyKeyStore.Stored) -> Outcome {
        guard let held else { return .adopt(received) }
        if held.key == received.key { return .keep }
        return wins(received, over: held) ? .adopt(received) : .answer
    }

    /// Whether `a` wins over `b`: the earlier `created`, then the smaller SHA-256 of the key's bytes.
    static func wins(_ a: PrivacyKeyStore.Stored, over b: PrivacyKeyStore.Stored) -> Bool {
        if a.created != b.created { return a.created < b.created }
        return Array(SHA256.hash(data: a.key)).lexicographicallyPrecedes(Array(SHA256.hash(data: b.key)))
    }
}
