/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One hidden value of a stored text: the token `[KIND_id]` the text holds and the value it stands for. `id` is the
/// value's keyed id (`PrivacyKey.id`), lower case.
struct PrivacyValue: Codable, Hashable, Sendable {
    let kind: String
    let id: String
    let value: String
}

/// The entries a stored text keeps beside it: sorted by id, one entry per id. Stored as one JSON array
/// (`[{"id", "kind", "value"}]`), the shape every app writes and the search helper keeps for a memory row.
struct PrivacyValues: Equatable, Sendable {
    let entries: [PrivacyValue]

    static let empty = PrivacyValues([])

    /// An id given twice keeps its first entry: one id stands for one value, and a reader refuses a second value under
    /// an id it already holds.
    init(_ values: some Sequence<PrivacyValue>) {
        var byId: [String: PrivacyValue] = [:]
        for value in values where byId[value.id] == nil { byId[value.id] = value }
        entries = byId.values.sorted { $0.id < $1.id }
    }

    /// The stored JSON read back. Malformed JSON, or any element that is not an object with a string `kind`, `id` and
    /// `value`, reads as no entry, never an error: a text whose entries are gone shows its ids as ids.
    init(json: String?) {
        guard let json, let array = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any] else {
            self = .empty
            return
        }
        self.init(array.compactMap { element in
            guard let object = element as? [String: Any], let kind = object["kind"] as? String,
                  let id = object["id"] as? String, let value = object["value"] as? String else { return nil }
            return PrivacyValue(kind: kind, id: id, value: value)
        })
    }

    var isEmpty: Bool { entries.isEmpty }

    /// The JSON to store, nil when there are no entries, so the column stays NULL. Keys sorted and slashes as written,
    /// so the same entries always store the same bytes.
    var json: String? {
        guard !entries.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(entries) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// These entries and `other`'s; an id both hold keeps this one's.
    func merging(_ other: PrivacyValues) -> PrivacyValues {
        PrivacyValues(entries + other.entries)
    }

    /// The entries whose kind and id stand as a token in any of `texts`, read by the one token rule every reader uses
    /// (`PrivacyPlaceholderPatterns.tokens(in:)`, any letter case): what a row keeps after a write changes its texts.
    func kept(in texts: [String], patterns: PrivacyPlaceholderPatterns) -> PrivacyValues {
        struct Key: Hashable { let kind: String; let id: String }
        let standing = Set(texts.flatMap { patterns.tokens(in: $0).map { Key(kind: $0.placeholder.kind, id: $0.placeholder.id) } })
        return PrivacyValues(entries.filter { standing.contains(Key(kind: $0.kind, id: $0.id)) })
    }
}

/// An AI text as it is stored: each hidden value written as its token, and the entries for those tokens.
struct PrivacyEncodedText: Equatable, Sendable {
    let text: String
    let values: PrivacyValues
}
