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

    /// The stored JSON read back, by the rule every app reads it with. Anything malformed (not an array, or any element
    /// that is not an object with a string `kind`, `id` and `value`), or one id given two different entries, reads as
    /// no entries, never an error: a text whose entries are gone shows its ids as ids. A repeated entry is kept once.
    init(json: String?) {
        guard let json, let array = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any] else {
            self = .empty
            return
        }
        var byId: [String: PrivacyValue] = [:]
        for element in array {
            guard let object = element as? [String: Any], let kind = object["kind"] as? String,
                  let id = object["id"] as? String, let value = object["value"] as? String else {
                self = .empty
                return
            }
            let entry = PrivacyValue(kind: kind, id: id, value: value)
            if let held = byId[id], held != entry {
                self = .empty
                return
            }
            byId[id] = entry
        }
        self.init(byId.values)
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

/// A text a request sends, marked with where it came from (D13 section 1, literals and provenance). In an encoded text
/// a token whose kind and id are in its own entries is a hidden value: sent as written, carried, and restored in the
/// answer; its value also joins the request's context, so a bare repeat elsewhere in the request is hidden too. Every
/// other token, and every token in a fresh text, is a literal. Fresh is everything not read from stored or synced AI
/// text: mail, web pages, tool output built from mail, what the user types.
enum PrivacyRequestText: Sendable {
    case fresh(String)
    case encoded(PrivacyEncodedText)

    var text: String {
        switch self {
        case .fresh(let text): return text
        case .encoded(let encoded): return encoded.text
        }
    }

    /// The entries the text vouches for: none for a fresh text.
    var values: PrivacyValues {
        switch self {
        case .fresh: return .empty
        case .encoded(let encoded): return encoded.values
        }
    }
}

/// Stored AI text read back for a person or an action: the one decode every reader of stored AI text goes through.
enum PrivacyStoredText {
    /// `text` for showing, for comparing with what was shown, or for acting on: each token whose kind and id have an
    /// entry in `values` becomes that entry's value (any id letter case; a link token's site goes with it), and a token
    /// with no entry stays exactly as written. One pass, so a value that holds a token is never decoded again. With no
    /// readable bundled config the text is returned as it is: its tokens show, nothing leaks.
    static func decode(_ text: String, values: PrivacyValues) -> String {
        guard !values.isEmpty, let patterns else { return text }
        return decode(text, values: values, patterns: patterns)
    }

    static func decode(_ text: String, values: PrivacyValues, patterns: PrivacyPlaceholderPatterns) -> String {
        struct Key: Hashable { let kind: String; let id: String }
        var byKey: [Key: String] = [:]
        for entry in values.entries { byKey[Key(kind: entry.kind, id: entry.id)] = entry.value }
        let units = Array(text.utf16)
        var out: [UInt16] = []
        var cursor = 0
        for token in patterns.tokens(in: text) {
            guard let value = byKey[Key(kind: token.placeholder.kind, id: token.placeholder.id)] else { continue }
            out += units[cursor..<token.range.lowerBound]
            out += value.utf16
            cursor = token.range.upperBound
        }
        guard cursor > 0 else { return text }
        out += units[cursor...]
        return String(decoding: out, as: UTF16.self)
    }

    /// The bundled config's token patterns, read once.
    private static let patterns: PrivacyPlaceholderPatterns? = try? PrivacyExchange.Engine.bundled.get().restore.check.patterns
}
