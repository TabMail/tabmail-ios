/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The shared vectors of the values stored beside an AI answer: which values a request hid that its stored text
/// holds (`hiddenValues`), how a later request seeds them (`seeds`), and the one form a list is stored and compared in
/// (`hiddenListEncoding`, `hiddenListDecoding`).
struct PrivacySeedVectorTests {
    struct Entry: Decodable {
        let kind: String
        let value: String

        var hidden: PrivacyHiddenValue { PrivacyHiddenValue(kind: kind, value: value) }
    }

    struct Vectors: Decodable {
        struct HiddenValues: Decodable {
            let name: String
            let texts: [String]
            let stored: [String]
            let hidden: [Entry]
        }
        /// A request's texts filtered with `seeded`, after a chain sent `sentBefore` (none when absent): `filtered` and
        /// `written` as in `requestFilter`, and, where given, how many originals the context holds after the call.
        struct Seeds: Decodable {
            let name: String
            let texts: [String]
            let seeded: [Entry]
            let sentBefore: [String]?
            let filtered: [String]
            let written: [PrivacyFilterVectorTests.Vectors.RequestFilter.Written]
            let contextEntries: Int?
        }
        struct Encoding: Decodable {
            let name: String
            let entries: [Entry]
            let encoded: String?
        }
        struct Decoding: Decodable {
            let name: String
            let stored: String?
            let entries: [Entry]
        }
        let hiddenValues: [HiddenValues]
        let seeds: [Seeds]
        let hiddenListEncoding: [Encoding]
        let hiddenListDecoding: [Decoding]
    }

    private final class Token {}

    static func vectors() throws -> Vectors {
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    /// Lists compared by code units, in order: the stored form.
    static func units(_ values: [PrivacyHiddenValue]) -> [[[UInt16]]] {
        values.map { [Array($0.kind.utf16), Array($0.value.utf16)] }
    }

    @Test func hiddenValues() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let restore = try PrivacyRestore(config: config)
        let vectors = try Self.vectors().hiddenValues
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let context = PrivacyFilterContext(config: config)
            let written = try filter.filter(texts: vector.texts, context: context).written
            let carried = try PrivacyRestore.Carried(Set(written), context: context)
            let listed = restore.hiddenValues(in: vector.stored, carried: carried)
            #expect(Self.units(listed) == Self.units(vector.hidden.map(\.hidden)), "\(vector.name)")
        }
    }

    /// Each vector through the parts path a chain uses, and, with no earlier texts, through the plain texts path too.
    @Test func seeds() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let vectors = try Self.vectors().seeds
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let seeded = vector.seeded.map(\.hidden)
            let context = PrivacyFilterContext(config: config)
            let result = try filter.filter(parts: vector.texts.map { .text($0) }, seeded: seeded,
                                           sentBefore: vector.sentBefore ?? [], context: context).filtered
            Self.check(result, context: context, vector: vector, path: "parts")
            if vector.sentBefore == nil {
                let plain = PrivacyFilterContext(config: config)
                Self.check(try filter.filter(texts: vector.texts, seeded: seeded, context: plain), context: plain, vector: vector,
                           path: "texts")
            }
        }
    }

    private static func check(_ result: PrivacyRequestFilter.Filtered, context: PrivacyFilterContext, vector: Vectors.Seeds,
                              path: String) {
        let label = "\(vector.name) (\(path))"
        let originals = Dictionary(uniqueKeysWithValues: context.snapshot.byOriginal.map { ($0.value, $0.key) })
        var texts = result.texts
        for (number, placeholder) in result.written.enumerated() {
            texts = texts.map { $0.replacingOccurrences(of: placeholder.text, with: "{\(number + 1)}") }
        }
        #expect(texts.map { Array($0.utf16) } == vector.filtered.map { Array($0.utf16) }, "\(label)")
        #expect(result.written.map(\.kind) == vector.written.map(\.kind), "\(label)")
        #expect(result.written.map { originals[$0] } == vector.written.map { Array($0.original.utf16) }, "\(label)")
        #expect(result.written.map(\.site) == vector.written.map(\.site), "\(label)")
        if let entries = vector.contextEntries {
            #expect(context.snapshot.byOriginal.count == entries, "\(label)")
        }
    }

    @Test func hiddenListEncoding() throws {
        let vectors = try Self.vectors().hiddenListEncoding
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let encoded = PrivacyHiddenValue.encoded(vector.entries.map(\.hidden))
            #expect(encoded.map { Array($0.utf16) } == vector.encoded.map { Array($0.utf16) }, "\(vector.name)")
            // A stored list reads back as the same list.
            #expect(Self.units(PrivacyHiddenValue.decoded(encoded)) == Self.units(PrivacyHiddenValue.list(vector.entries.map(\.hidden))),
                    "\(vector.name)")
        }
    }

    @Test func hiddenListDecoding() throws {
        let vectors = try Self.vectors().hiddenListDecoding
        #expect(!vectors.isEmpty)
        for vector in vectors {
            #expect(Self.units(PrivacyHiddenValue.decoded(vector.stored)) == Self.units(vector.entries.map(\.hidden)), "\(vector.name)")
        }
    }
}
