/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// One tool round's recorder. A tool that cuts a text or sends a search excerpt records it here instead of writing the
/// raw text, and writes the handle it gets back where the text goes. Tools keep returning strings, so the ID
/// translator and the JSON encoders pass a handle through unchanged. After the round, `parts(outputs:)` splits the
/// outputs at their handles into the parts of the round's one filter call, so every cut and excerpt is resolved in
/// the same transaction that filters the round.
///
/// A handle is exactly: the opening delimiter, the round's nonce, the piece's index in decimal digits, and the closing
/// delimiter (`PrivacyFilterConfig.ToolRound`). It is found by an exact search, on Unicode scalars, for the opening
/// delimiter followed by this round's nonce; a lone delimiter in content, or a scalar that clusters with one, never
/// forms or hides a handle, and content cannot form one without the nonce, which is random per round.
///
/// A recorder lives for one round and is never stored or logged: it holds the user's text in memory only.
final class PrivacyToolRound: Sendable {
    typealias Piece = PrivacyRequestFilter.Piece
    typealias Part = PrivacyRequestFilter.Part

    let format: PrivacyFilterConfig.ToolRound
    let nonce: String
    private let opening: [Unicode.Scalar]
    private let closing: Unicode.Scalar
    private let state = Mutex(State())

    private struct State {
        /// The recorded pieces of calls that returned, by index. Indices are never reused, so a handle a dropped call
        /// wrote can never name a later call's piece.
        var pieces: [Int: Piece] = [:]
        /// The values each call that returned seeded, by the index it drew, so a dropped call's go with its pieces.
        var seeds: [Int: [PrivacyHiddenValue]] = [:]
        var next = 0
    }

    /// A recorder with a nonce drawn from the config's alphabet with the system's secure generator.
    convenience init(config: PrivacyFilterConfig) {
        let format = config.toolRound
        let alphabet = Array(format.nonceAlphabet)
        var generator = SystemRandomNumberGenerator()
        let nonce = String((0..<format.nonceLength).map { _ in alphabet[Int(generator.next(upperBound: UInt(alphabet.count)))] })
        self.init(config: config, nonce: nonce)
    }

    /// A recorder with the given nonce; tests inject one, as they inject the tag drawer.
    init(config: PrivacyFilterConfig, nonce: String) {
        let format = config.toolRound
        precondition(nonce.count == format.nonceLength && nonce.allSatisfy(format.nonceAlphabet.contains),
                     "a nonce of the config's length and alphabet")
        self.format = format
        self.nonce = nonce
        opening = Array(format.handleOpen.unicodeScalars) + Array(nonce.unicodeScalars)
        closing = format.handleClose.unicodeScalars.first!
    }

    /// Records `text` to be cut as a `.cut` piece is, and returns the handle to write in its place.
    func cut(_ text: String, limit: Int, keepingEnd: Bool, unheldEnd: Bool = false) -> String {
        record(.cut(text, limit: limit, keepingEnd: keepingEnd, unheldEnd: unheldEnd))
    }

    /// Records a search excerpt and its sources, aligned as an `.excerpt` piece is (`withheld` is sent in its place
    /// when it is withheld), and returns the handle to write in its place.
    func excerpt(_ snippet: String, sources: [String], marks: PrivacyRequestFilter.ExcerptMarks, withheld: String) -> String {
        record(.excerpt(snippet, sources: sources, marks: marks, withheld: withheld))
    }

    /// Records the values stored beside a text the call returns (a summary's list), which the round seeds
    /// (`PrivacyRequestFilter.seeding`). Writes nothing into the output.
    func seed(_ values: [PrivacyHiddenValue]) {
        guard !values.isEmpty else { return }
        state.withLock { state in
            state.seeds[state.next] = values
            state.next += 1
        }
    }

    /// Every value the round's calls that returned seeded, in `PrivacyHiddenValue.list` form.
    var seeded: [PrivacyHiddenValue] {
        PrivacyHiddenValue.list(state.withLock { $0.seeds.values.joined() })
    }

    /// The handle of the piece at `index`.
    func handle(_ index: Int) -> String {
        format.handleOpen + nonce + String(index) + format.handleClose
    }

    /// The index the next recorded piece gets. A loop reads it before each tool call and, when the call does not
    /// return normally, passes it to `drop(from:)`, so the round judges only calls that returned.
    var registrationCount: Int { state.withLock { $0.next } }

    /// Drops every piece and seed recorded from `count` on: a call that threw or was declined made them.
    func drop(from count: Int) {
        state.withLock { state in
            state.pieces = state.pieces.filter { $0.key < count }
            state.seeds = state.seeds.filter { $0.key < count }
        }
    }

    /// The round's outputs as the parts of its one filter call, split at this round's handles: an output with no handle
    /// is the part `PrivacyRequestFilter.part(toolOutput:)` makes of it; a text output with handles is a `.pieces` part,
    /// and in a JSON output each string value holding a handle is a `Pieces` value. Text between handles is a text piece.
    /// Throws `toolRoundHandles`, before anything is filtered or sent, when a recorded piece's handle is missing from
    /// the outputs or found twice, or a handle of this round names no recorded piece (a dropped call's, or none), or sits
    /// in a JSON key, or is malformed.
    func parts(outputs: [String]) throws -> [Part] {
        let pieces = state.withLock { $0.pieces }
        var found: [Int] = []
        let parts = try outputs.map { output -> Part in
            switch PrivacyRequestFilter.part(toolOutput: output) {
            case .text(let text):
                guard let split = try split(text, pieces: pieces, found: &found) else { return .text(text) }
                return .pieces(split)
            case .json(let tree, let structural):
                return .json(try splitting(tree, pieces: pieces, found: &found), structural: structural)
            case .pieces:
                preconditionFailure("a tool output is a text or JSON part")
            }
        }
        guard found.count == Set(found).count, Set(found) == Set(pieces.keys) else { throw PrivacyFilterError.toolRoundHandles }
        return parts
    }

    private func record(_ piece: Piece) -> String {
        let index = state.withLock { state in
            let index = state.next
            state.pieces[index] = piece
            state.next += 1
            return index
        }
        return handle(index)
    }

    /// `tree` with each string value that holds a handle replaced by its `Pieces` value. A handle in a key throws: a
    /// key is never filtered.
    private func splitting(_ tree: Any, pieces: [Int: Piece], found: inout [Int]) throws -> Any {
        switch tree {
        case let string as String:
            guard let split = try split(string, pieces: pieces, found: &found) else { return string }
            return PrivacyRequestFilter.Pieces(pieces: split)
        case let array as [Any]:
            return try array.map { try splitting($0, pieces: pieces, found: &found) }
        case let object as [String: Any]:
            var rebuilt: [String: Any] = [:]
            for key in PrivacyJSONValues.sortedKeys(object) {
                if try split(key, pieces: pieces, found: &found) != nil { throw PrivacyFilterError.toolRoundHandles }
                if let value = object[key] { rebuilt[key] = try splitting(value, pieces: pieces, found: &found) }
            }
            return rebuilt
        default:
            return tree
        }
    }

    /// `text` split at this round's handles into text pieces and the recorded pieces the handles name, each handle's
    /// index added to `found`; nil when `text` holds no handle of this round.
    private func split(_ text: String, pieces: [Int: Piece], found: inout [Int]) throws -> [Piece]? {
        let scalars = Array(text.unicodeScalars)
        var result: [Piece] = []
        var textStart = 0
        var position = 0
        while position + opening.count <= scalars.count {
            guard scalars[position..<(position + opening.count)].elementsEqual(opening) else {
                position += 1
                continue
            }
            // This round's nonce follows the delimiter: only a whole handle naming a recorded piece may be here.
            var end = position + opening.count
            var digits = ""
            while end < scalars.count, ("0"..."9").contains(scalars[end]) {
                digits.unicodeScalars.append(scalars[end])
                end += 1
            }
            guard end < scalars.count, scalars[end] == closing, let index = Self.index(digits), let piece = pieces[index] else {
                throw PrivacyFilterError.toolRoundHandles
            }
            if textStart < position { result.append(.text(Self.string(scalars[textStart..<position]))) }
            result.append(piece)
            found.append(index)
            position = end + 1
            textStart = position
        }
        guard !result.isEmpty else { return nil }
        if textStart < scalars.count { result.append(.text(Self.string(scalars[textStart..<scalars.count]))) }
        return result
    }

    /// The index `digits` spells as a handle writes it (no leading zero, at most 18 digits), or nil.
    private static func index(_ digits: String) -> Int? {
        guard !digits.isEmpty, digits.count <= 18, digits == "0" || !digits.hasPrefix("0") else { return nil }
        return Int(digits)
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var string = ""
        string.unicodeScalars.append(contentsOf: scalars)
        return string
    }
}
