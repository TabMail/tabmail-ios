/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A tool round's recorder: the handle grammar, the split of a round's outputs at its handles into the parts of one
/// filter call and its failures (the shared `toolRounds` vectors), per-call registrations, a cut's unheld end, and a
/// round filtered through the chain.
struct PrivacyToolRoundTests {
    static let nonce = "k3x9q2m7w4p8z1v6"

    static func round(_ config: PrivacyFilterConfig, nonce: String = nonce) -> PrivacyToolRound {
        PrivacyToolRound(config: config, nonce: nonce)
    }

    // MARK: - Shared vectors

    /// A vector string with `{hN}`, `{open}`, `{close}` and `{nonce}` spelled out for the round.
    static func expanded(_ text: String, _ round: PrivacyToolRound) -> String {
        var text = text
        for index in 0..<8 { text = text.replacingOccurrences(of: "{h\(index)}", with: round.handle(index)) }
        return text.replacingOccurrences(of: "{open}", with: round.format.handleOpen)
            .replacingOccurrences(of: "{close}", with: round.format.handleClose)
            .replacingOccurrences(of: "{nonce}", with: round.nonce)
    }

    /// A vector value with every string expanded.
    static func expandedValue(_ raw: Any, _ round: PrivacyToolRound) -> Any {
        switch raw {
        case let text as String: return expanded(text, round)
        case let array as [Any]: return array.map { expandedValue($0, round) }
        case let object as [String: Any]: return object.mapValues { expandedValue($0, round) }
        default: return raw
        }
    }

    static func piece(_ raw: Any) throws -> PrivacyRequestFilter.Piece {
        let object = try #require(raw as? [String: Any])
        if let text = object["cut"] as? String {
            return .cut(text, limit: try #require(object["limit"] as? Int), keepingEnd: try #require(object["keepingEnd"] as? Bool),
                        unheldEnd: try #require(object["unheldEnd"] as? Bool))
        }
        return try PrivacyPiecesTests.piece(raw)
    }

    /// A piece as a vector spells it.
    static func spelled(_ piece: PrivacyRequestFilter.Piece) -> Any {
        switch piece {
        case .text(let text): return ["text": text]
        case .cut(let text, let limit, let keepingEnd, let unheldEnd):
            return ["cut": text, "limit": limit, "keepingEnd": keepingEnd, "unheldEnd": unheldEnd]
        case .excerpt(let excerpt, let sources, _, let withheld, _):
            return ["excerpt": excerpt, "sources": sources, "withheld": withheld]
        case .encoded(let encoded):
            return ["encoded": encoded.text]
        }
    }

    static func spelledTree(_ tree: Any) -> Any {
        switch tree {
        case let pieces as PrivacyRequestFilter.Pieces: return ["$pieces": pieces.pieces.map(spelled)]
        case let array as [Any]: return array.map(spelledTree)
        case let object as [String: Any]: return object.mapValues(spelledTree)
        default: return tree
        }
    }

    /// A part as a vector spells it.
    static func spelled(_ part: PrivacyRequestFilter.Part) -> Any {
        switch part {
        case .text(let text): return ["text": text]
        case .pieces(let pieces): return ["pieces": pieces.map(spelled)]
        case .json(let tree, let structural): return ["json": spelledTree(tree), "structural": structural.sorted()]
        case .encoded(let encoded): return ["encoded": encoded.text]
        }
    }

    /// Each vector: the pieces recorded (some dropped), the round's outputs, and the parts they split into, or the
    /// round failing before anything is filtered.
    @Test func toolRoundVectors() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let vectors = try PrivacyFilterChainTests.section("toolRounds")
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let round = Self.round(config, nonce: try #require(vector["nonce"] as? String, "\(name)"))
            let records = try #require(vector["records"] as? [Any], "\(name)")
            for record in records {
                switch try Self.piece(Self.expandedValue(record, round)) {
                case .cut(let text, let limit, let keepingEnd, let unheldEnd):
                    _ = round.cut(text, limit: limit, keepingEnd: keepingEnd, unheldEnd: unheldEnd)
                case .excerpt(let excerpt, let sources, let marks, let withheld, _):
                    _ = round.excerpt(excerpt, sources: sources, marks: marks, withheld: withheld)
                case .text, .encoded:
                    Issue.record("\(name): a text is not recorded")
                }
            }
            if let dropFrom = vector["dropFrom"] as? Int { round.drop(from: dropFrom) }
            let outputs = try #require(vector["outputs"] as? [String], "\(name)").map { Self.expanded($0, round) }
            if try #require(vector["fails"] as? Bool, "\(name)") {
                #expect(throws: PrivacyFilterError.toolRoundHandles, "\(name)") { _ = try round.parts(outputs: outputs) }
                continue
            }
            let wanted = Self.expandedValue(try #require(vector["parts"] as? [Any], "\(name)"), round)
            let parts = try round.parts(outputs: outputs).map(Self.spelled)
            #expect((parts as NSArray).isEqual(to: try #require(wanted as? [Any])), "\(name): \(parts)")
        }
    }

    // MARK: - The recorder

    @Test func aHandleIsTheDelimitersTheNonceAndTheIndex() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let round = Self.round(config)
        #expect(round.cut("Body text.", limit: 4, keepingEnd: false) == "\u{E000}\(Self.nonce)0\u{E001}")
        #expect(round.excerpt("x", sources: ["x"], marks: PrivacyExcerptTests.marks, withheld: "") == "\u{E000}\(Self.nonce)1\u{E001}")
    }

    /// Each recorder draws its own nonce of the configured length from the configured alphabet.
    @Test func eachRoundDrawsItsOwnNonce() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let nonces = (0..<8).map { _ in PrivacyToolRound(config: config).nonce }
        for nonce in nonces {
            #expect(nonce.count == config.toolRound.nonceLength)
            #expect(nonce.allSatisfy(config.toolRound.nonceAlphabet.contains))
        }
        #expect(Set(nonces).count == nonces.count)
        // Another round's handle is plain text to this one.
        let other = PrivacyToolRound(config: config)
        let handle = other.cut("Body text.", limit: 4, keepingEnd: false)
        let round = PrivacyToolRound(config: config)
        let parts = try round.parts(outputs: ["x \(handle)"])
        guard case .text(let text) = try #require(parts.first) else { Issue.record("a foreign handle was split"); return }
        #expect(text == "x \(handle)")
    }

    /// A dropped call's indices are never reused: a later call's piece gets a new index, so a handle the dropped call
    /// wrote can never name it.
    @Test func droppedIndicesAreNeverReused() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let round = Self.round(config)
        let kept = round.cut("Kept text.", limit: 4, keepingEnd: false)
        let mark = round.registrationCount
        let dropped = round.cut("Dropped text.", limit: 4, keepingEnd: false)
        round.drop(from: mark)
        #expect(round.registrationCount == 2)
        let later = round.cut("Later text.", limit: 4, keepingEnd: false)
        #expect(later != dropped)
        #expect(throws: PrivacyFilterError.toolRoundHandles) { _ = try round.parts(outputs: [kept, dropped, later]) }
        #expect(try round.parts(outputs: [kept, later]).count == 2)
    }

    /// Dropping back to the count read before a call keeps every earlier call's pieces: an earlier call's handle in the
    /// same round still resolves.
    @Test func droppingACallKeepsEarlierCallsPieces() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let round = Self.round(config)
        let earlier = round.cut("Earlier text.", limit: 4, keepingEnd: false)
        let mark = round.registrationCount
        _ = round.cut("Failed text.", limit: 4, keepingEnd: false)
        round.drop(from: mark)
        let parts = try round.parts(outputs: [earlier])
        guard case .pieces(let pieces) = try #require(parts.first), case .cut(let text, _, _, _) = try #require(pieces.first) else {
            Issue.record("the earlier call's piece was dropped")
            return
        }
        #expect(text == "Earlier text.")
    }

    /// JSON encoding writes the private-use delimiters as they are, so a handle survives a tool's JSON output.
    @Test func aHandleSurvivesJSONEncoding() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let round = Self.round(config)
        let handle = round.cut("Body text.", limit: 4, keepingEnd: false)
        let data = try JSONSerialization.data(withJSONObject: ["snippet": "a \(handle) b"], options: [.sortedKeys])
        let output = String(decoding: data, as: UTF8.self)
        #expect(output.contains(handle))
        #expect(try round.parts(outputs: [output]).count == 1)
    }

    // MARK: - A round filtered

    /// A round's cut and excerpt are resolved in the round's one call: a value cued in one output is hidden in the
    /// other, the JSON output keeps its other keys and their types, and no value is sent.
    @Test func aRoundIsFilteredInOneCall() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let round = Self.round(config)
        let source = "Your verification code is 482193. Thanks."
        let excerpt = round.excerpt("…\u{1}482193\u{2}. Thanks.", sources: [source], marks: PrivacyExcerptTests.marks,
                                    withheld: "(withheld)")
        let cut = round.cut("Reminder: 482193 expires soon, then more text follows here.", limit: 20, keepingEnd: false)
        let outputs = [#"{"count":1,"results":[{"id":7,"snippet":"\#(excerpt)"}]}"#, "Page: \(cut)"]
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Find my code.")])
        let result = try chain.round(toolParts: try round.parts(outputs: outputs))
        #expect(result.outputs.count == 2)
        for output in result.outputs {
            #expect(!output.contains("482193"))
            #expect(!output.contains(round.format.handleOpen))
            #expect(!output.contains("\u{1}"))
        }
        let decoded = try #require(try JSONSerialization.jsonObject(with: Data(result.outputs[0].utf8)) as? [String: Any])
        #expect(decoded["count"] as? Int == 1)
        let first = try #require((decoded["results"] as? [[String: Any]])?.first)
        #expect(first["id"] as? Int == 7)
        // The excerpt's start moves past the code its cue makes known; the cut keeps the value only the other output
        // cues, hidden.
        let snippet = try #require(first["snippet"] as? String)
        #expect(snippet != "(withheld)")
        #expect(snippet.hasSuffix(". Thanks."))
        #expect(result.outputs[1].hasPrefix("Page: Reminder: [CODE_"))
    }

    // MARK: - A cut's unheld end

    static let lookAheadPage = "Intro line. " + String(repeating: "Plain words here. ", count: 40)

    /// With an unheld end, the kept prefix stops the look-ahead short of the end even under the limit, so a cue past
    /// the read's end never meets a value the cut keeps; with a held end, a text within the limit is kept whole.
    @Test func anUnheldEndKeepsTheLookAheadBack() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let page = Self.lookAheadPage + "Enter 482193"
        let limit = page.utf16.count + 10
        let held = try filter.filter(parts: [.pieces([.cut(page, limit: limit, keepingEnd: false)])],
                                     context: PrivacyFilterContext(config: config))
        #expect(held.cuts == [0..<page.utf16.count])
        let unheld = try filter.filter(parts: [.pieces([.cut(page, limit: limit, keepingEnd: false, unheldEnd: true)])],
                                       context: PrivacyFilterContext(config: config))
        let kept = try #require(unheld.cuts.first)
        #expect(kept.upperBound <= page.utf16.count - config.unheldEndLookAhead)
        #expect(!unheld.filtered.texts[0].contains("482193"))
        #expect(!unheld.filtered.texts[0].contains("Enter"))
    }

    /// The look-ahead is measured on the text after deletion: deleted control characters padding the end cannot
    /// cancel it.
    @Test func theLookAheadIsMeasuredAfterDeletion() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let padding = String(repeating: "\u{1}", count: config.unheldEndLookAhead * 2)
        let page = Self.lookAheadPage + "Enter 482193" + padding
        let result = try filter.filter(parts: [.pieces([.cut(page, limit: page.utf16.count, keepingEnd: false, unheldEnd: true)])],
                                       context: PrivacyFilterContext(config: config))
        let sent = PrivacyTextDeletion.delete(from: page, config: config.deletion)
        let kept = try #require(result.cuts.first)
        #expect(kept.upperBound <= sent.utf16.count - config.unheldEndLookAhead)
        #expect(!result.filtered.texts[0].contains("482193"))
    }

    /// The look-ahead is the longest password (512 units), larger than the code cue window: pinned as a number, so a
    /// look-ahead taken from either term alone, or the smaller one, fails here as well as in the shared vectors.
    @Test func theLookAheadIsTheLargerOfTheCueWindowAndTheLongestPassword() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        #expect(config.unheldEndLookAhead == 512)
        #expect(config.detection.code.cueWindow < config.unheldEndLookAhead)
    }

    /// A held end over the limit is cut at the limit with no look-ahead: the kept text is exactly the limit when no
    /// value sits at the edge.
    @Test func aHeldEndIsCutAtTheLimitAlone() throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let page = Self.lookAheadPage
        let limit = 200
        let result = try filter.filter(parts: [.pieces([.cut(page, limit: limit, keepingEnd: false)])],
                                       context: PrivacyFilterContext(config: config))
        #expect(result.cuts == [0..<limit])
    }

    // MARK: - Config

    static func config(toolRound: String) throws -> Result<PrivacyFilterConfig, PrivacyFilterError> {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        let json = try #require(String(data: try Data(contentsOf: url), encoding: .utf8))
        let start = try #require(json.range(of: #""toolRound": {"#))
        let end = try #require(json.range(of: "}", range: start.upperBound..<json.endIndex))
        return PrivacyFilterConfig.decode(Data(json.replacingCharacters(in: start.lowerBound..<end.upperBound,
                                                                        with: #""toolRound": "# + toolRound).utf8))
    }

    /// The handle format's fixed points: one private-use scalar per delimiter, two different ones, an ASCII nonce
    /// alphabet with no repeats, and a nonce of at least 16 characters.
    @Test func theHandleFormatIsChecked() throws {
        let alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
        func format(_ open: String, _ close: String, _ length: Int, _ letters: String) -> String {
            #"{"handleOpen": "\#(open)", "handleClose": "\#(close)", "nonceLength": \#(length), "nonceAlphabet": "\#(letters)"}"#
        }
        guard case .success = try Self.config(toolRound: format(#""#, #""#, 16, alphabet)) else {
            Issue.record("the bundled format was refused")
            return
        }
        let broken: [(String, String)] = [
            (format("a", #""#, 16, alphabet), "tool round delimiters"),
            (format(#""#, #""#, 16, alphabet), "tool round delimiters"),
            (format(#""#, #""#, 16, alphabet), "tool round delimiters"),
            (format(#""#, #""#, 15, alphabet), "tool round nonce length"),
            (format(#""#, #""#, 16, "aab"), "tool round nonce alphabet"),
            (format(#""#, #""#, 16, "ab-"), "tool round nonce alphabet"),
            (format(#""#, #""#, 16, "a"), "tool round nonce alphabet"),
            (format(#"豈"#, #""#, 16, alphabet), "tool round delimiters"),
        ]
        for (toolRound, problem) in broken {
            #expect(try Self.config(toolRound: toolRound) == .failure(.invalidConfig(problem)), "\(toolRound)")
        }
    }
}
