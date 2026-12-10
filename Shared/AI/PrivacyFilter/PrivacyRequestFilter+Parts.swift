/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

extension PrivacyRequestFilter {
    /// One piece of a request: a plain text, or a JSON value whose string values are filtered where they sit (a
    /// packed field before its builder serializes it, a tool output that is JSON).
    enum Part {
        case text(String)
        /// A JSON tree and the keys whose values are never touched (`PrivacyJSONValues`).
        case json(Any, structural: Set<String>)

        /// The texts the part holds: a text part's text, or a JSON part's string values in `PrivacyJSONValues` order.
        var strings: [String] {
            switch self {
            case .text(let text): return [text]
            case .json(let tree, let structural): return PrivacyJSONValues.strings(in: tree, structural: structural)
            }
        }
    }

    struct FilteredParts {
        /// The parts in the order given, each filtered.
        let parts: [Part]
        /// Every part's `strings`, filtered, in the order given.
        let filtered: Filtered
    }

    /// Filters every part in one call, so a value cued in one part is hidden in all of them.
    func filter(parts: [Part], scanOnly: [String] = [], context: PrivacyFilterContext) throws -> FilteredParts {
        let pieces = parts.map(\.strings)
        let filtered = try filter(texts: Array(pieces.joined()), scanOnly: scanOnly, context: context)
        var rebuilt: [Part] = []
        var start = 0
        for (part, read) in zip(parts, pieces) {
            let written = Array(filtered.texts[start..<(start + read.count)])
            start += read.count
            switch part {
            case .text: rebuilt.append(.text(written[0]))
            case .json(let tree, let structural):
                rebuilt.append(.json(PrivacyJSONValues.replacing(in: tree, structural: structural, with: written), structural: structural))
            }
        }
        return FilteredParts(parts: rebuilt, filtered: filtered)
    }

    /// A tool output as a request part: an output whose bytes parse as a JSON object or array is read in its decoded
    /// string values; any other output (`482193` alone included, which JSON would read as a number) is a text.
    static func part(toolOutput output: String) -> Part {
        if let tree = try? JSONSerialization.jsonObject(with: Data(output.utf8)) {
            return .json(tree, structural: [])
        }
        return .text(output)
    }

    /// Filters one round's tool outputs in one call, with the round's scan-only texts. A JSON output is encoded again
    /// from the values the filter read (sorted keys), so the model reads exactly what was filtered.
    func filter(toolOutputs: [String], scanOnly: [String] = [], context: PrivacyFilterContext) throws
        -> (outputs: [String], filtered: Filtered) {
        let result = try filter(parts: toolOutputs.map(Self.part(toolOutput:)), scanOnly: scanOnly, context: context)
        let outputs = try result.parts.map { part -> String in
            switch part {
            case .text(let text):
                return text
            case .json(let tree, _):
                return String(decoding: try JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys]), as: UTF8.self)
            }
        }
        return (outputs, result.filtered)
    }
}
