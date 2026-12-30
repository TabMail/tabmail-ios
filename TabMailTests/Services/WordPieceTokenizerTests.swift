/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

@Suite("WordPieceTokenizer")
struct WordPieceTokenizerTests {

    // Note: WordPieceTokenizer requires tokenizer.json in the bundle.
    // In test environment the resource may not be available, so we test
    // the init returns nil gracefully when the resource is missing.

    @Test("Init returns nil when tokenizer.json is missing")
    func initNilWhenMissing() {
        let tokenizer = WordPieceTokenizer(resourceName: "nonexistent_tokenizer")
        #expect(tokenizer == nil)
    }

    @Test("Init with default resource name attempts to load tokenizer.json")
    func initDefault() {
        // This test documents the expected behavior: either loads successfully
        // (if the resource is bundled in the test target) or returns nil gracefully.
        let tokenizer = WordPieceTokenizer()
        // Either outcome is valid — just ensuring no crash
        if let tokenizer {
            #expect(tokenizer.vocab.count > 0)
            #expect(tokenizer.clsTokenId >= 0)
            #expect(tokenizer.sepTokenId >= 0)
        }
    }

    @Test("If tokenizer loads, tokenize produces valid output shape")
    func tokenizeOutputShape() {
        guard let tokenizer = WordPieceTokenizer() else { return } // Skip if no resource
        let (inputIds, attentionMask) = tokenizer.tokenize("Hello world")
        #expect(inputIds.count == SearchConfig.maxTokens)
        #expect(attentionMask.count == SearchConfig.maxTokens)
        // First token should be [CLS]
        #expect(inputIds[0] == Int32(tokenizer.clsTokenId))
        // Attention mask should start with 1s
        #expect(attentionMask[0] == 1)
    }

    @Test("If tokenizer loads, empty string produces [CLS][SEP] only")
    func tokenizeEmptyString() {
        guard let tokenizer = WordPieceTokenizer() else { return }
        let (inputIds, attentionMask) = tokenizer.tokenize("")
        #expect(inputIds[0] == Int32(tokenizer.clsTokenId))
        #expect(inputIds[1] == Int32(tokenizer.sepTokenId))
        // Rest should be padding
        #expect(attentionMask[2] == 0)
    }

    @Test("Known words get the model's own numbers")
    func knownNumbers() throws {
        let tokenizer = try #require(WordPieceTokenizer())
        #expect(Array(tokenizer.tokenize("Hello world").inputIds.prefix(5)) == [101, 7592, 2088, 102, 0])
    }

    /// Lowercased words, a punctuation mark being a word of its own.
    private static let texts: [(String, [String])] = [
        ("an ordinary sentence", "thanks for the notes on tuesday ' s budget meeting , see you at 10 : 30 !".components(separatedBy: " ")),
        ("the vocabulary's longest entry, alone, continued and within a word",
         ["telecommunications", "telecommunicationsx", "xtelecommunications", "interdisciplinary"]),
        ("other scripts, accents and signs", ["café", "straße", "привет", "ありがとう", "สวัสดี", "한국어", "Ωmega", "漢", "字", "👋", "👩‍💻ok"].map { $0.lowercased() }),
        ("letters with several accents, at a word's start and within it",
         ["a" + String(repeating: "\u{301}", count: 20) + "bout", "re" + String(repeating: "\u{301}", count: 20) + "ad", "cafe\u{301}"]),
        ("a word of 300 letters", ["see", String(repeating: "conversation", count: 25), "below"]),
        ("more words than places", Array(repeating: "budget", count: 300)),
        ("a long word that takes the last places", Array(repeating: "budget", count: 240) + [String(repeating: "xq", count: 60), "end"]),
        ("exactly as many words as places", Array(repeating: "budget", count: 254)),
    ]

    @Test("Every word is cut into its longest known pieces, up to the last place", arguments: texts.indices)
    func longestPieces(_ index: Int) throws {
        let (name, words) = Self.texts[index]
        let tokenizer = try #require(WordPieceTokenizer())
        let places = SearchConfig.maxTokens - 2
        let pieces = Array(words.flatMap { Self.pieces(of: $0, tokenizer) }.prefix(places))
        let expected = [tokenizer.clsTokenId] + pieces + [tokenizer.sepTokenId]
        let padding = SearchConfig.maxTokens - expected.count

        let (inputIds, attentionMask) = tokenizer.tokenize(words.joined(separator: " "))

        #expect(inputIds == (expected + Array(repeating: tokenizer.padTokenId, count: padding)).map(Int32.init), "\(name)")
        #expect(attentionMask == Array(repeating: 1, count: expected.count) + Array(repeating: 0, count: padding), "\(name)")
    }

    @Test("Control characters are dropped, and nothing else with them",
          arguments: [("\u{7}bud\u{1F}get\u{7F} meeting", "budget meeting"), ("cafe\u{7}\u{301}", "cafe\u{301}")])
    func controlCharacters(_ written: String, _ plain: String) throws {
        let tokenizer = try #require(WordPieceTokenizer())
        let got = tokenizer.tokenize(written)
        let expected = tokenizer.tokenize(plain)
        #expect(got.inputIds == expected.inputIds)
        #expect(got.attentionMask == expected.attentionMask)
    }

    /// The app's rule, word by word: the longest entry that begins the rest, or one unknown character.
    private static func pieces(of word: String, _ tokenizer: WordPieceTokenizer) -> [Int] {
        var ids: [Int] = []
        var rest = Array(word)
        while !rest.isEmpty {
            let mark = ids.isEmpty ? "" : "##"
            let length = (1...rest.count).last { tokenizer.vocab[mark + String(rest.prefix($0))] != nil }
            ids.append(length.flatMap { tokenizer.vocab[mark + String(rest.prefix($0))] } ?? tokenizer.unkTokenId)
            rest.removeFirst(length ?? 1)
        }
        return ids
    }
}
