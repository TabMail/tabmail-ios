/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A value an AI request hid that stands in the text its answer was stored as (a summary, the knowledge base): stored
/// beside that text, so a later request that sends the text, in any context, hides the value again (`seeded`). Its
/// kind is one of the config's kinds (never the literal kind); its value is the original exactly as the stored text
/// holds it. No placeholder is stored: a seeding context issues its own.
///
/// Two entries are equal only when their kinds and values have the same UTF-16 code units, never by canonical
/// equivalence: two spellings that only render alike are two values, as they are two originals in a context.
struct PrivacyHiddenValue: Hashable, Sendable {
    let kind: String
    let value: String

    static func == (left: PrivacyHiddenValue, right: PrivacyHiddenValue) -> Bool {
        left.kind.utf16.elementsEqual(right.kind.utf16) && left.value.utf16.elementsEqual(right.value.utf16)
    }

    func hash(into hasher: inout Hasher) {
        for unit in kind.utf16 { hasher.combine(unit) }
        hasher.combine(-1)
        for unit in value.utf16 { hasher.combine(unit) }
    }

    /// Whether `self` sorts before `other`: by kind, then by value, each compared by UTF-16 code units, as every app
    /// sorts a list (JavaScript's default string order), so equal lists encode to equal strings.
    func precedes(_ other: PrivacyHiddenValue) -> Bool {
        if !kind.utf16.elementsEqual(other.kind.utf16) { return kind.utf16.lexicographicallyPrecedes(other.kind.utf16) }
        return value.utf16.lexicographicallyPrecedes(other.value.utf16)
    }

    /// `values` sorted and without duplicates: the one form a list is stored, compared and sent in.
    static func list(_ values: some Sequence<PrivacyHiddenValue>) -> [PrivacyHiddenValue] {
        Array(Set(values)).sorted { $0.precedes($1) }
    }

    /// A list as stored: a JSON array of `{"kind": K, "value": V}` objects in `list` order, slashes as written; nil for
    /// an empty list (an absent list and an empty one are the same).
    static func encoded(_ values: some Sequence<PrivacyHiddenValue>) -> String? {
        let sorted = list(values)
        guard !sorted.isEmpty else { return nil }
        let objects = sorted.map { ["kind": $0.kind, "value": $0.value] }
        guard let data = try? JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// A stored list read back, in `list` form. Whatever does not read as a list is no list (an empty one), and an
    /// entry that is not an object with a string kind and a string value is left out; any other entry is kept as it is
    /// (a kind this build does not know included), and `seeded` judges it when a request is filtered.
    static func decoded(_ text: String?) -> [PrivacyHiddenValue] {
        guard let text, let array = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] else { return [] }
        return list(array.compactMap { item in
            guard let object = item as? [String: Any], let kind = object["kind"] as? String,
                  let value = object["value"] as? String else { return nil }
            return PrivacyHiddenValue(kind: kind, value: value)
        })
    }
}
