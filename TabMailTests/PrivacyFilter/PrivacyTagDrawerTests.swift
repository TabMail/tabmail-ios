/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Tags are random, hold a digit, start with a letter and never repeat in a scope; a source that cannot give one
/// within the cap fails the step.
struct PrivacyTagDrawerTests {
    /// Yields its values in order, then the last one again. Finite in effect: the drawer's cap ends every draw.
    struct ScriptedGenerator: RandomNumberGenerator {
        var values: [UInt64]
        var position = 0
        mutating func next() -> UInt64 {
            let value = values[min(position, values.count - 1)]
            position += 1
            return value
        }
    }

    /// A generator value that `Int.random(in: 0..<count, using:)` maps to `index`: the middle of that index's share
    /// of the 64-bit range, so the multiply-high pick lands on it with no rejection.
    static func value(index: Int, of count: Int) -> UInt64 {
        let share = UInt64.max / UInt64(count)
        return share * UInt64(index) + share / 2
    }

    /// The values that draw `tag` with the bundled alphabets.
    static func values(for tag: String, config: PrivacyFilterConfig.Tag) -> [UInt64] {
        let first = Array(config.firstAlphabet), rest = Array(config.alphabet)
        var values: [UInt64] = []
        for (offset, character) in tag.enumerated() {
            let alphabet = offset == 0 ? first : rest
            values.append(value(index: alphabet.firstIndex(of: character)!, of: alphabet.count))
        }
        return values
    }

    @Test func drawsHaveTheTagShape() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().tag
        let drawer = PrivacyTagDrawer(config: config)
        let shape = try Regex("^[a-z][a-z0-9]{4}$")
        var seen = Set<String>()
        for _ in 0..<10_000 {
            let tag = try drawer.draw(excluding: [])
            #expect(tag.wholeMatch(of: shape) != nil)
            let holdsDigit = tag.contains(where: \.isNumber)
            #expect(holdsDigit)
            seen.insert(tag)
        }
        #expect(seen.count > 9_900)
    }

    /// A drawn tag the scope already holds, then one with no digit, are both drawn again.
    @Test func usedAndDigitFreeTagsAreDrawnAgain() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().tag
        let scripted = Self.values(for: "ab12c", config: config) + Self.values(for: "abcde", config: config)
            + Self.values(for: "ab34c", config: config)
        var generator = ScriptedGenerator(values: scripted)
        let tag = try PrivacyTagDrawer(config: config).draw(excluding: ["ab12c"], using: &generator)
        #expect(tag == "ab34c")
    }

    @Test func scriptedValuesDrawTheirTag() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().tag
        var generator = ScriptedGenerator(values: Self.values(for: "ab12c", config: config))
        let tag = try PrivacyTagDrawer(config: config).draw(excluding: [], using: &generator)
        #expect(tag == "ab12c")
    }

    /// The last character of each alphabet can be drawn, so the whole alphabet is in the space.
    @Test func theLastCharacterOfEachAlphabetIsDrawn() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().tag
        var generator = ScriptedGenerator(values: Self.values(for: "z9z9z", config: config))
        let tag = try PrivacyTagDrawer(config: config).draw(excluding: [], using: &generator)
        #expect(tag == "z9z9z")
    }

    /// The system-random draw honours the scope's issued tags: with one possible tag, already issued, it fails at the
    /// cap rather than issuing it again.
    @Test func theSystemRandomDrawExcludesIssuedTags() {
        let config = PrivacyFilterConfig.Tag(length: 2, firstAlphabet: "a", alphabet: "a1", digits: "1", minimumDigits: 1, maximumDraws: 64)
        #expect(throws: PrivacyFilterError.tagDrawExhausted) {
            try PrivacyTagDrawer(config: config).draw(excluding: ["a1"])
        }
    }

    /// A tag with exactly the minimum number of digits is accepted.
    @Test func aTagWithTheMinimumDigitsIsAccepted() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().tag
        #expect(config.minimumDigits == 1)
        var generator = ScriptedGenerator(values: Self.values(for: "abc1d", config: config))
        let tag = try PrivacyTagDrawer(config: config).draw(excluding: [], using: &generator)
        #expect(tag == "abc1d")
    }

    @Test func aSourceWithNoUsableTagFailsAtTheCap() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig().tag
        var generator = ScriptedGenerator(values: Self.values(for: "abcde", config: config))
        #expect(throws: PrivacyFilterError.tagDrawExhausted) {
            try PrivacyTagDrawer(config: config).draw(excluding: [], using: &generator)
        }
        #expect(generator.position == config.maximumDraws * config.length)
    }
}
