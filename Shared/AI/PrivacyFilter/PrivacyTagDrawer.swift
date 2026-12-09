/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Draws placeholder tags: random, never derived from the value, so a tag says nothing about what it hides. The
/// source is `SystemRandomNumberGenerator` (cryptographically secure on Apple platforms, with no failure path), and
/// each character is picked with `random(in:)`, which has no modulo bias. Tests inject their own generator.
struct PrivacyTagDrawer {
    let config: PrivacyFilterConfig.Tag

    /// A tag that holds at least the configured number of digits and is not in `used` (the tags the scope already
    /// issued). A draw that misses either is drawn again, up to the configured cap; past it the step fails.
    func draw<Generator: RandomNumberGenerator>(excluding used: Set<String>, using generator: inout Generator) throws -> String {
        let first = Array(config.firstAlphabet)
        let rest = Array(config.alphabet)
        let digits = Set(config.digits)
        for _ in 0..<config.maximumDraws {
            var tag = String(first[Int.random(in: 0..<first.count, using: &generator)])
            for _ in 1..<config.length {
                tag.append(rest[Int.random(in: 0..<rest.count, using: &generator)])
            }
            if tag.filter({ digits.contains($0) }).count >= config.minimumDigits, !used.contains(tag) {
                return tag
            }
        }
        throw PrivacyFilterError.tagDrawExhausted
    }

    func draw(excluding used: Set<String>) throws -> String {
        var generator = SystemRandomNumberGenerator()
        return try draw(excluding: used, using: &generator)
    }
}
