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

/// The entries a stored text keeps beside it: sorted by id then kind, one entry per kind and id (an id is a value's id
/// for its kind, so one id may stand under two kinds). Stored as one JSON array (`[{"id", "kind", "value"}]`), the
/// shape every app writes and the search helper keeps for a memory row.
struct PrivacyValues: Equatable, Sendable {
    let entries: [PrivacyValue]

    static let empty = PrivacyValues([])

    private struct Key: Hashable {
        let kind: String
        let id: String
    }

    /// A kind and id given twice keep their first entry: one token stands for one value, and a reader refuses a second
    /// value under a token it already holds.
    init(_ values: some Sequence<PrivacyValue>) {
        var byKey: [Key: PrivacyValue] = [:]
        for value in values where byKey[Key(kind: value.kind, id: value.id)] == nil {
            byKey[Key(kind: value.kind, id: value.id)] = value
        }
        entries = byKey.values.sorted { ($0.id, $0.kind) < ($1.id, $1.kind) }
    }

    /// The stored JSON read back (`init(parsed:)`); text that is not JSON reads as no entries.
    init(json: String?) {
        self.init(parsed: json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) })
    }

    /// A parsed `values` field read back, by the rule every app reads it with (the Thunderbird add-on's `readValues`).
    /// Anything malformed (not an array, or any element that is not an object with a non-empty string `kind` and `id`
    /// and a string `value`), or one kind and id given two different values, reads as no entries, never an error: a
    /// text whose entries are gone shows its ids as ids. An id is read in ASCII lower case (a model may upper-case it;
    /// no other letter changes), and a repeated entry is kept once.
    init(parsed: Any?) {
        guard let array = parsed as? [Any] else {
            self = .empty
            return
        }
        var byKey: [Key: PrivacyValue] = [:]
        for element in array {
            guard let object = element as? [String: Any], let kind = object["kind"] as? String,
                  let written = object["id"] as? String, let value = object["value"] as? String,
                  !kind.isEmpty, !written.isEmpty else {
                self = .empty
                return
            }
            let id = PrivacyURLParts.asciiLowercased(written.utf16)
            if let held = byKey[Key(kind: kind, id: id)] {
                guard held.value == value else {
                    self = .empty
                    return
                }
                continue
            }
            byKey[Key(kind: kind, id: id)] = PrivacyValue(kind: kind, id: id, value: value)
        }
        self.init(byKey.values)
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

    /// These entries and `other`'s; a kind and id both hold keep this one's.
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
    /// A run of `text` (UTF-16 units) read back with its own entries: a token there whose kind and id are in `values`
    /// is a hidden value. Text outside every region is fresh, so one stored text's entries never vouch for a token in
    /// another text joined beside it.
    struct Region: Equatable, Sendable {
        let range: Range<Int>
        let values: PrivacyValues
    }

    let text: String
    /// Every region's entries.
    let values: PrivacyValues
    let regions: [Region]

    /// A stored text read back whole: one region, the whole text, when it has entries.
    init(text: String, values: PrivacyValues) {
        self.text = text
        self.values = values
        regions = values.isEmpty ? [] : [Region(range: 0..<text.utf16.count, values: values)]
    }

    private init(text: String, regions: [Region]) {
        self.text = text
        values = regions.reduce(PrivacyValues.empty) { $0.merging($1.values) }
        self.regions = regions
    }

    /// `segments` joined in order: an encoded text whose regions are its encoded segments' regions where they now
    /// stand, or a fresh text when no segment has entries.
    static func joined(_ segments: [PrivacyRequestText]) -> PrivacyRequestText {
        var text = ""
        var length = 0
        var regions: [Region] = []
        for segment in segments {
            if case .encoded(let encoded) = segment {
                regions += encoded.regions.map {
                    Region(range: ($0.range.lowerBound + length)..<($0.range.upperBound + length), values: $0.values)
                }
            }
            text += segment.text
            length += segment.text.utf16.count
        }
        return regions.isEmpty ? .fresh(text) : .encoded(PrivacyEncodedText(text: text, regions: regions))
    }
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

    /// The runs of the text that vouch for their tokens, each with its entries: none for a fresh text.
    var regions: [PrivacyEncodedText.Region] {
        switch self {
        case .fresh: return []
        case .encoded(let encoded): return encoded.regions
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
