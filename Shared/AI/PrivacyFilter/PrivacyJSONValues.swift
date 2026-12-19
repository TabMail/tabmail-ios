/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The string values of a JSON tree (a `JSONSerialization` object or a builder's dictionaries and arrays), read and
/// written back in one order: an array's items in order, an object's keys sorted by their UTF-16 code units (the
/// order every app's port uses), and a structural key's value skipped whole at any depth. The filter reads each string
/// value decoded, so a link the encoder wrote as `https:\/\/` is read as a link.
enum PrivacyJSONValues {
    /// An object's keys sorted by their UTF-16 code units.
    static func sortedKeys(_ object: [String: Any]) -> [String] {
        object.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    }

    static func strings(in tree: Any, structural: Set<String>) -> [String] {
        texts(in: tree, structural: structural).map(\.text)
    }

    /// The string values in `strings(in:structural:)` order, each a fresh text, or an encoded one where the tree holds
    /// stored AI text read back with its entries (a `PrivacyEncodedText`, which an assembled tool output puts there).
    static func texts(in tree: Any, structural: Set<String>) -> [PrivacyRequestText] {
        var found: [PrivacyRequestText] = []
        func walk(_ value: Any) {
            switch value {
            case let string as String:
                found.append(.fresh(string))
            case let encoded as PrivacyEncodedText:
                found.append(.encoded(encoded))
            case let array as [Any]:
                array.forEach(walk)
            case let object as [String: Any]:
                for key in sortedKeys(object) where !structural.contains(key) {
                    if let item = object[key] { walk(item) }
                }
            default:
                break
            }
        }
        walk(tree)
        return found
    }

    /// `tree` with its string values, in `strings(in:structural:)` order, replaced by `replacements`, which holds one
    /// string for each.
    static func replacing(in tree: Any, structural: Set<String>, with replacements: [String]) -> Any {
        var next = replacements.makeIterator()
        func walk(_ value: Any) -> Any {
            switch value {
            case is String, is PrivacyEncodedText:
                guard let replacement = next.next() else { preconditionFailure("one replacement for each string value") }
                return replacement
            case let array as [Any]:
                return array.map(walk)
            case let object as [String: Any]:
                var rebuilt = object
                for key in sortedKeys(object) where !structural.contains(key) {
                    if let item = object[key] { rebuilt[key] = walk(item) }
                }
                return rebuilt
            default:
                return value
            }
        }
        return walk(tree)
    }
}

/// The request fields that carry JSON a builder serializes into one string, with the keys in their items the filter
/// never touches: the ones the backend reads as data. Every other key's value is filtered before the builder
/// serializes it, decoded, as the backend decodes the field before the model reads it.
enum PrivacyPackedFields {
    static let structuralKeys: [String: Set<String>] = [
        "user_reminders_json": ["dueDate", "dueTime", "type", "source", "uniqueId", "messageId"],
        "recipients_json": [],
    ]
}
