/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import CryptoKit
import Foundation

/// The account's privacy key: 256 random bits that make each hidden value's id. An id is a keyed hash, so it is the
/// same on every device of the account (they share the key through Device Sync) and the model, which never sees the
/// key, cannot try a short value's every spelling against it. Never logged, never sent to the backend.
struct PrivacyKey: Sendable, Equatable {
    /// Crockford base32 in lower case: digits, then letters without i, l, o and u. The order is the encoding.
    static let alphabet = "0123456789abcdefghjkmnpqrstvwxyz"
    static let byteCount = 32
    static let idLength = 10

    private let bytes: Data

    /// nil unless `bytes` is exactly 32 bytes.
    init?(bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    /// A new key from the system's secure random source.
    static func generate() -> PrivacyKey {
        // 32 bytes, so the initializer cannot fail.
        PrivacyKey(bytes: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })!
    }

    /// The key's bytes, for the Keychain and the Device Sync exchange only.
    var data: Data { bytes }

    /// The id `value` stands under as `kind`: HMAC-SHA256 over the kind in UTF-8, one 0x00 byte and the value's
    /// UTF-16LE code units (so two spellings that only render alike are two ids), its first 50 bits written high bits
    /// first, 5 bits a character. The shared vectors pin the bytes (`keyedIds`).
    func id(kind: String, value: [UInt16]) -> String {
        var message = Data(kind.utf8)
        message.append(0)
        message.reserveCapacity(message.count + value.count * 2)
        for unit in value {
            message.append(UInt8(unit & 0xFF))
            message.append(UInt8(unit >> 8))
        }
        let digest = Array(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: bytes)))
        var bits: UInt64 = 0
        for byte in digest.prefix(7) { bits = bits << 8 | UInt64(byte) }
        bits >>= 6
        let letters = Array(Self.alphabet)
        return String((0..<Self.idLength).map { letters[Int((bits >> UInt64(5 * (Self.idLength - 1 - $0))) & 31)] })
    }
}
