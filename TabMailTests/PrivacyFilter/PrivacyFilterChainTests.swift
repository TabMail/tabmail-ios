/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A request chain's rounds against one context (the frozen-prefix check), JSON values filtered where they sit, and
/// the shared `chain` and `requestParts` vectors.
struct PrivacyFilterChainTests {
    static let cue = "Your verification code is 482193."
    static let repeatText = "Reminder: 482193 expires soon."

    static func engine() throws -> (config: PrivacyFilterConfig, filter: PrivacyRequestFilter) {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        return (config, try PrivacyRequestFilter(config: config))
    }

    // MARK: - The chain

    /// A round that finds a value an earlier text holds bare is not sent and leaves the chain's texts as they were;
    /// the value stays in the context, so the next request's first round hides it.
    @Test func aFailedRoundRecordsNothingAndKeepsItsValues() throws {
        let (config, filter) = try Self.engine()
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Hello.")])
        let passed = try chain.round(toolOutputs: [Self.repeatText])
        #expect(passed.outputs == [Self.repeatText])
        #expect(chain.sent == ["Hello.", Self.repeatText])

        #expect(throws: PrivacyFilterError.frozenPrefix) { try chain.round(toolOutputs: [Self.cue]) }
        #expect(chain.sent == ["Hello.", Self.repeatText])
        #expect(context.snapshot.byOriginal[Array("482193".utf16)] != nil)

        let retry = try PrivacyFilterChain(filter: filter, context: context, parts: [.text(Self.repeatText)])
        let placeholder = try #require(context.snapshot.byOriginal[Array("482193".utf16)])
        #expect(retry.first.filtered.texts == ["Reminder: \(placeholder.text) expires soon."])
    }

    /// A value cued only in a round's scan-only text (an excerpt's source) that an earlier round sent bare stays in the
    /// context: the round fails and a retry hides the value. With no bare earlier copy the round passes and the context
    /// keeps nothing of the source.
    @Test func aSourceOnlyCueStaysWhenAnEarlierRoundSentTheValue() throws {
        let (config, filter) = try Self.engine()
        let bare = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: bare, parts: [.text("Hello.")])
        _ = try chain.round(toolOutputs: [Self.repeatText])
        #expect(throws: PrivacyFilterError.frozenPrefix) {
            try chain.round(toolOutputs: ["Nothing to hide here."], scanOnly: [Self.cue])
        }
        #expect(chain.sent == ["Hello.", Self.repeatText])
        let placeholder = try #require(bare.snapshot.byOriginal[Array("482193".utf16)])
        let retry = try PrivacyFilterChain(filter: filter, context: bare, parts: [.text(Self.repeatText)])
        #expect(retry.first.filtered.texts == ["Reminder: \(placeholder.text) expires soon."])

        let clean = PrivacyFilterContext(config: config)
        var passing = try PrivacyFilterChain(filter: filter, context: clean, parts: [.text("Hello.")])
        _ = try passing.round(toolOutputs: ["Nothing to hide here."], scanOnly: [Self.cue])
        #expect(passing.sent == ["Hello.", "Nothing to hide here."])
        #expect(clean.snapshot.byOriginal.isEmpty)
    }

    /// A kept link an earlier round sent that holds a value (percent-encoded, so only the link holds it) keeps that value
    /// when a later round's source alone cues it: the round fails and a retry hides it. Only that value stays: the
    /// source's other code and its tracked links leave.
    @Test func anEarlierLinkKeepsOnlyItsOwnValue() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 32, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let link = "See https://example.com/help/%34%38%32%31%39%33 today."
        let tracked = (0..<20).map { "Open https://example.com/track?token=a1b2c3d4e5f6\($0) now." }.joined(separator: " ")
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Hello.")])
        _ = try chain.round(toolOutputs: [link])
        #expect(chain.sent == ["Hello.", link])
        #expect(throws: PrivacyFilterError.frozenPrefix) {
            try chain.round(toolOutputs: ["Nothing to hide here."], scanOnly: [Self.cue + " " + tracked + " "
                                                                               + "Your verification code is 739104."])
        }
        let map = context.snapshot
        #expect(Array(map.byOriginal.keys) == [Array("482193".utf16)])
        #expect(Array(map.bySpread.keys) == [Array("482193".utf16)])
        #expect(map.tags.count == 1)
        #expect(map.bytes == 6)
        let retry = try PrivacyFilterChain(filter: filter, context: context, parts: [.text(link)])
        let retried = retry.first.filtered.texts.first ?? ""
        #expect(!retried.contains("%34%38%32%31%39%33"))

        let clean = PrivacyFilterContext(config: config)
        var passing = try PrivacyFilterChain(filter: filter, context: clean, parts: [.text("Hello.")])
        _ = try passing.round(toolOutputs: ["See https://example.com/help/start today."])
        _ = try passing.round(toolOutputs: ["Nothing to hide here."], scanOnly: [Self.cue + " " + tracked])
        #expect(clean.snapshot.byOriginal.isEmpty)
    }

    /// A request made inside a tool (a nested chain) reads the texts its enclosing chain sent: a value only its
    /// scan-only text cues that the outer chain sent bare stays, and the outer chain's next round fails. Without the
    /// outer texts the value leaves and the outer round passes.
    @Test func aNestedChainKeepsAValueTheOuterChainSentBare() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let bare = "Reminder: 482193 expires soon."

        let context = PrivacyFilterContext(config: config)
        var outer = try PrivacyFilterChain(filter: filter, context: context, parts: [.text(bare)])
        #expect(outer.sent == [bare])
        let nested = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Draft a reply.")],
                                            scanOnly: [Self.cue], outer: outer.sent)
        #expect(nested.first.filtered.texts == ["Draft a reply."])
        #expect(Array(context.snapshot.byOriginal.keys) == [Array("482193".utf16)])
        #expect(throws: PrivacyFilterError.frozenPrefix) { try outer.round(toolOutputs: ["Done."]) }

        let alone = PrivacyFilterContext(config: config)
        var passing = try PrivacyFilterChain(filter: filter, context: alone, parts: [.text(bare)])
        _ = try PrivacyFilterChain(filter: filter, context: alone, parts: [.text("Draft a reply.")], scanOnly: [Self.cue])
        #expect(alone.snapshot.byOriginal.isEmpty)
        _ = try passing.round(toolOutputs: ["Done."])
        #expect(passing.sent == [bare, "Done."])
    }

    /// A value a round hides only inside a link it sends (percent-encoded, so only the link holds it, and cued only by
    /// the round's source) was carried: it stays in the context, so a later round repeating the link without the cue
    /// still hides it.
    @Test func aValueHiddenOnlyInsideASentLinkStaysKnown() throws {
        let (config, filter) = try Self.engine()
        let encoded = "%34%38%32%31%39%33"
        let link = "See https://example.com/help/\(encoded) today."
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Hello.")])
        let first = try chain.round(toolOutputs: [link], scanOnly: [Self.cue])
        #expect(first.outputs.count == 1)
        #expect(!(first.outputs.first ?? encoded).contains(encoded))
        #expect(context.snapshot.byOriginal[Array("482193".utf16)] != nil)
        let second = try chain.round(toolOutputs: [link])
        #expect(second.outputs.count == 1)
        #expect(!(second.outputs.first ?? encoded).contains(encoded))
    }

    /// A nested chain's later round reads its caller's texts too: a value only that round's source cues, which the
    /// outer chain sent bare, stays, and the outer chain's next round fails. Without the outer texts the value leaves
    /// and the outer round passes.
    @Test func aNestedChainsLaterRoundKeepsAValueTheOuterChainSentBare() throws {
        let (config, filter) = try Self.engine()
        let bare = "Reminder: 482193 expires soon."

        let context = PrivacyFilterContext(config: config)
        var outer = try PrivacyFilterChain(filter: filter, context: context, parts: [.text(bare)])
        var nested = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Draft a reply.")],
                                            outer: outer.sent)
        #expect(context.snapshot.byOriginal.isEmpty)
        _ = try nested.round(toolOutputs: ["Nothing to hide here."], scanOnly: [Self.cue])
        #expect(Array(context.snapshot.byOriginal.keys) == [Array("482193".utf16)])
        #expect(throws: PrivacyFilterError.frozenPrefix) { try outer.round(toolOutputs: ["Done."]) }

        let alone = PrivacyFilterContext(config: config)
        var passing = try PrivacyFilterChain(filter: filter, context: alone, parts: [.text(bare)])
        var unlinked = try PrivacyFilterChain(filter: filter, context: alone, parts: [.text("Draft a reply.")])
        _ = try unlinked.round(toolOutputs: ["Nothing to hide here."], scanOnly: [Self.cue])
        #expect(alone.snapshot.byOriginal.isEmpty)
        _ = try passing.round(toolOutputs: ["Done."])
        #expect(passing.sent == [bare, "Done."])
    }

    /// The check alone sees a value another call on the shared context added after a later round passed, in that
    /// round's output.
    @Test func checkSeesAValueAnotherCallAdded() throws {
        let (config, filter) = try Self.engine()
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Hello.")])
        _ = try chain.round(toolOutputs: [Self.repeatText])
        try chain.check()
        _ = try filter.filter(texts: [Self.cue], context: context)
        #expect(throws: PrivacyFilterError.frozenPrefix) { try chain.check() }
    }

    /// Tags the seeded tests issue, in order, so a placeholder's spelling is known before the call.
    static let tags = ["h318h", "k2m9q", "q1zzz", "q2zzz", "q3zzz", "q4zzz", "q5zzz", "q6zzz", "q7zzz", "q8zzz", "q9zzz"]

    static func draw(_ used: Set<String>) throws -> String {
        try #require(tags.first { !used.contains($0) })
    }

    /// The check and a second filter pass agree on seeded texts of plain words, known values in several spellings,
    /// kept links and placeholder-shaped runs, each against its own fresh context holding the same values: a flagged
    /// text is one a second pass changes, and a text the second pass changes while detecting nothing new is flagged.
    /// A placeholder-shaped literal the second pass sends as a `TEXT` placeholder is no value (the check never looks
    /// for one), so the change is read with those literals written back.
    @Test func checkAgreesWithASecondFilterPass() throws {
        let (config, filter) = try Self.engine()
        func held() throws -> PrivacyFilterContext {
            let context = PrivacyFilterContext(config: config)
            _ = try filter.filter(texts: [Self.cue, "Password: Xk7/mQ2p9"], scanOnly: [], context: context, draw: Self.draw)
            return context
        }
        let pieces = ["Hello", "again,", "482193", "4821930", "482\u{200B}193", "A482193", "Xk7/mQ2p9", "Xk7", "739104",
                      "https://example.com/page?ref=482193", "https://example.com/help/%34%38%32%31%39%33",
                      "https://example.com/page?ref=739104", "[CODE_h318h]", "[CODE_a1b2c]", "[LINK_q9zzz 482193.example]",
                      "(482193)", "now."]
        var generator = SplitMix64(seed: 0x2B)
        var flagged = 0, clear = 0
        for _ in 0..<300 {
            let count = Int.random(in: 1...6, using: &generator)
            let text = (0..<count).map { _ in pieces.randomElement(using: &generator) ?? "" }.joined(separator: " ")
            let holds = filter.holdsKnownValue(in: [text], context: try held())
            let againContext = try held()
            let again = try filter.filter(texts: [text], scanOnly: [], context: againContext, draw: Self.draw)
            var unliteral = again.texts.first ?? ""
            for (original, placeholder) in againContext.snapshot.byOriginal where placeholder.kind == config.literalKind {
                unliteral = unliteral.replacingOccurrences(of: placeholder.text, with: String(decoding: original, as: UTF16.self))
            }
            let changed = unliteral != text
            let detects = !filter.detector.detect(inSentText: text).isEmpty
            if holds {
                flagged += 1
                #expect(changed, "\(text)")
            } else {
                clear += 1
                #expect(!changed || detects, "\(text)")
            }
        }
        #expect(flagged > 0)
        #expect(clear > 0)
    }

    // MARK: - JSON values

    /// String values are read and written back in one order (array items in order, object keys sorted), a structural
    /// key's value is skipped at any depth, and every other value is kept as it is.
    @Test func jsonValuesKeepOneOrderAndSkipStructuralKeys() throws {
        let tree: [String: Any] = ["b": ["x", 1, ["c": "y", "dueDate": "z"] as [String: Any]] as [Any], "a": "w", "n": NSNull(), "t": true]
        let strings = PrivacyJSONValues.strings(in: tree, structural: ["dueDate"])
        #expect(strings == ["w", "x", "y"])
        let rebuilt = PrivacyJSONValues.replacing(in: tree, structural: ["dueDate"], with: ["W", "X", "Y"])
        let expected: [String: Any] = ["b": ["X", 1, ["c": "Y", "dueDate": "z"] as [String: Any]] as [Any], "a": "W", "n": NSNull(), "t": true]
        let same = (rebuilt as AnyObject).isEqual(expected)
        #expect(same)
    }

    /// Keys sort by their UTF-16 code units: U+1F600 (a surrogate pair starting at 0xD83D) comes before U+FF21 (one
    /// unit), which a sort by scalar value puts the other way round.
    @Test func keysSortByUTF16CodeUnits() {
        let tree: [String: Any] = ["\u{1F600}": "astral", "\u{FF21}": "wide"]
        #expect(PrivacyJSONValues.strings(in: tree, structural: []) == ["astral", "wide"])
    }

    /// Many keys, so no unsorted order passes by chance: values come back in the keys' UTF-16 code unit order.
    @Test func manyKeysSortByUTF16CodeUnits() {
        let order = ["1", "B", "Z", "_", "a", "c", "\u{E9}", "\u{1F600}", "\u{FF21}"]
        var tree: [String: Any] = [:]
        for key in order.reversed() { tree[key] = "value \(key)" }
        let strings = PrivacyJSONValues.strings(in: tree, structural: [])
        #expect(strings == order.map { "value \($0)" })
    }

    /// A many-key JSON output is encoded again with its keys sorted, byte for byte.
    @Test func manyKeyToolOutputIsEncodedSorted() throws {
        let (config, filter) = try Self.engine()
        let output = #"{"h":"8","c":"3","f":"6","a":"1","g":"7","b":"2","e":"5","d":"4"}"#
        let result = try filter.filter(toolOutputs: [output], context: PrivacyFilterContext(config: config))
        #expect(result.outputs == [#"{"a":"1","b":"2","c":"3","d":"4","e":"5","f":"6","g":"7","h":"8"}"#])
    }

    /// Every JSON output is encoded again, sorted, from the values the filter read; the model never reads bytes the
    /// filter did not, a duplicated key's other value included.
    @Test func jsonToolOutputIsAlwaysEncodedAgain() throws {
        let (config, filter) = try Self.engine()
        let context = PrivacyFilterContext(config: config)
        let untouched = #"{ "b" : 1,   "a":"hello\/world" }"#
        let changed = #"{"b":"Your verification code is 482193.","a":"x"}"#
        // Parsers differ on which copy of a duplicated key they keep (first or last); every one drops the middle copy.
        let duplicated = #"{"a":"x","a":"Reminder: 482193 expires soon.","a":"x"}"#
        let result = try filter.filter(toolOutputs: [untouched, changed, duplicated], context: context)
        let placeholder = try #require(result.filtered.written.first)
        let outputs = result.outputs
        try #require(outputs.count == 3)
        #expect(outputs[0] == #"{"a":"hello\/world","b":1}"#)
        #expect(outputs[1] == #"{"a":"x","b":"Your verification code is \#(placeholder.text)."}"#)
        #expect(outputs[2] == #"{"a":"x"}"#)
    }

    /// Only a JSON object or array is read as JSON: a number, a string literal or plain text is a text.
    @Test func onlyAnObjectOrArrayIsReadAsJSON() {
        for output in ["482193", #""482193""#, "true", "Plain text"] {
            guard case .text(let text) = PrivacyRequestFilter.part(toolOutput: output) else {
                Issue.record("\(output) was read as JSON")
                continue
            }
            #expect(text == output)
        }
        for output in ["[1]", #"{"a":"b"}"#, " [\"x\"] "] {
            if case .text = PrivacyRequestFilter.part(toolOutput: output) { Issue.record("\(output) was read as a text") }
        }
    }

    /// The packed fields and the keys in their items the filter keeps, as the backend reads them.
    @Test func packedFieldsAreExactlyListed() {
        #expect(PrivacyPackedFields.structuralKeys == [
            "user_reminders_json": ["dueDate", "dueTime", "type", "source", "uniqueId", "messageId"],
            "recipients_json": [],
        ])
    }

    // MARK: - Shared vectors

    /// A vector part: `{"text": ...}` or `{"json": ..., "structural": [...]}`.
    static func part(_ raw: Any) throws -> PrivacyRequestFilter.Part {
        let object = try #require(raw as? [String: Any])
        if let text = object["text"] as? String { return .text(text) }
        let tree = try #require(object["json"])
        let structural = try #require(object["structural"] as? [String])
        return .json(tree, structural: Set(structural))
    }

    private final class Token {}

    static func section(_ name: String) throws -> [[String: Any]] {
        let url = try #require(Bundle(for: Token.self).url(forResource: "privacy-filter-vectors", withExtension: "json"))
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(root[name] as? [[String: Any]])
    }

    /// Placeholders numbered `{n}` in first-written order across every call of a vector.
    struct Numbering {
        var written: [PrivacyPlaceholder] = []
        mutating func add(_ placeholders: [PrivacyPlaceholder]) {
            for placeholder in placeholders where !written.contains(placeholder) { written.append(placeholder) }
        }
        func spell(_ text: String) -> String {
            var text = text
            for (number, placeholder) in written.enumerated() {
                text = text.replacingOccurrences(of: placeholder.text, with: "{\(number + 1)}")
            }
            return text
        }
        /// A part with every placeholder numbered, as a value comparable to a vector's part.
        func spell(_ part: PrivacyRequestFilter.Part) -> Any {
            switch part {
            case .text(let text): return ["text": spell(text)]
            case .json(let tree, let structural):
                let strings = PrivacyJSONValues.strings(in: tree, structural: []).map(spell)
                return ["json": PrivacyJSONValues.replacing(in: tree, structural: [], with: strings),
                        "structural": structural.sorted()]
            case .pieces:
                Issue.record("a filtered part holds no pieces")
                return [:]
            }
        }
    }

    /// A vector part with its structural keys sorted, so the comparison does not depend on their order.
    static func normalized(_ raw: Any) throws -> Any {
        var object = try #require(raw as? [String: Any])
        if let structural = object["structural"] as? [String] { object["structural"] = structural.sorted() }
        return object
    }

    /// Two tool outputs are the same when both are JSON with equal decoded values, or both are the same text.
    static func sameOutput(_ actual: String, _ expected: String) -> Bool {
        if case .json(let left, _) = PrivacyRequestFilter.part(toolOutput: actual),
           case .json(let right, _) = PrivacyRequestFilter.part(toolOutput: expected) {
            return (left as AnyObject).isEqual(right)
        }
        return Array(actual.utf16) == Array(expected.utf16)
    }

    @Test func chainVectors() throws {
        let (config, filter) = try Self.engine()
        let vectors = try Self.section("chain")
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let parts = try #require(vector["parts"] as? [Any], "\(name)").map(Self.part)
            let scanOnly = try #require(vector["scanOnly"] as? [String], "\(name)")
            let first = try #require(vector["first"] as? [Any], "\(name)")
            let rounds = try #require(vector["rounds"] as? [[String: Any]], "\(name)")
            var numbering = Numbering()
            var chain = try PrivacyFilterChain(filter: filter, context: PrivacyFilterContext(config: config), parts: parts,
                                               scanOnly: scanOnly)
            numbering.add(chain.first.filtered.written)
            let firstSpelled = chain.first.parts.map(numbering.spell)
            let firstWanted = try first.map(Self.normalized)
            let firstSame = (firstSpelled as NSArray).isEqual(to: firstWanted)
            #expect(firstSame, "\(name)")
            for round in rounds {
                let outputs = try #require(round["toolOutputs"] as? [String], "\(name)")
                // A round's scan-only texts; none when absent.
                let roundScanOnly = round["scanOnly"] as? [String] ?? []
                guard let wanted = round["outputs"] as? [String] else {
                    #expect(throws: PrivacyFilterError.frozenPrefix, "\(name)") {
                        try chain.round(toolOutputs: outputs, scanOnly: roundScanOnly)
                    }
                    break
                }
                let result = try chain.round(toolOutputs: outputs, scanOnly: roundScanOnly)
                numbering.add(result.filtered.written)
                // The outputs as sent hold no original the context holds, read as bytes (a value a JSON parser drops)
                // and as the model reads them (a JSON output's values decoded).
                let originals = chain.context.snapshot.byOriginal.keys.map { String(decoding: $0, as: UTF16.self) }
                for output in result.outputs {
                    let read = [output] + PrivacyRequestFilter.part(toolOutput: output).strings
                    let held = originals.filter { original in read.contains { $0.contains(original) } }
                    #expect(held.isEmpty, "\(name): \(output)")
                }
                let spelled = result.outputs.map(numbering.spell)
                #expect(spelled.count == wanted.count, "\(name)")
                for (actual, expected) in zip(spelled, wanted) {
                    let same = Self.sameOutput(actual, expected)
                    #expect(same, "\(name): \(actual)")
                }
            }
        }
    }

    @Test func requestPartsVectors() throws {
        let (config, filter) = try Self.engine()
        let vectors = try Self.section("requestParts")
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let parts = try #require(vector["parts"] as? [Any], "\(name)").map(Self.part)
            let scanOnly = try #require(vector["scanOnly"] as? [String], "\(name)")
            let wanted = try #require(vector["filtered"] as? [Any], "\(name)").map(Self.normalized)
            let result = try filter.filter(parts: parts, scanOnly: scanOnly, context: PrivacyFilterContext(config: config))
            var numbering = Numbering()
            numbering.add(result.filtered.written)
            let spelled = result.parts.map(numbering.spell)
            let same = (spelled as NSArray).isEqual(to: wanted)
            #expect(same, "\(name)")
        }
    }
}
