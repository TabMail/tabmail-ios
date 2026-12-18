/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A value an earlier request hid, stored beside the text its answer was stored as, is hidden again by a later request
/// that sends that text in another context: through a tool loop's rounds, a single exchange and a cut. A seed never
/// fails a request.
struct PrivacySeededValuesTests {
    static let code = PrivacyHiddenValue(kind: "CODE", value: "482193")

    static func request(knowledgeBase: String) -> CompletionsRequest {
        CompletionsRequest(messages: [
            CompletionsMessage(role: "user", content: "chat_converse",
                               vars: ["user_message": .string("What is in my inbox?"), "user_kb": .string(knowledgeBase)]),
        ], client_timezone: "UTC", disable_tools: nil)
    }

    /// Round one sends the knowledge base as it is. Round two's tool returns a stored summary whose list holds a value
    /// round one sent and another one: the first seed is dropped and the turn goes on, the other is hidden in the tool
    /// output, restored in the answer, and listed for the answer's stored text.
    @Test func aSeedTheChainAlreadySentIsDroppedAndTheTurnGoesOn() throws {
        let loop = try PrivacyToolLoop(.text, scope: .single())
        _ = try loop.first(Self.request(knowledgeBase: "- Gym locker 739104\n- Prefers mornings"))
        let recorder = loop.recorder()
        recorder.seed([PrivacyHiddenValue(kind: "CODE", value: "739104"), Self.code])
        let outputs = try loop.round(outputs: ["Summary: put 739104 in the locker, then sign in with 482193."], recorder: recorder)

        try #require(outputs.count == 1)
        #expect(!outputs[0].contains("482193"))
        let placeholder = try #require(loop.carried.placeholders.first { $0.kind == "CODE" })
        #expect(outputs[0].contains(placeholder.text))
        #expect(loop.flagged)
        let answer = try loop.scope.engine.restore.restore(text: "Sign in with \(placeholder.text).", carried: loop.carried)
        #expect(answer == "Sign in with 482193.")
        #expect(loop.hiddenValues(stored: [answer]) == [Self.code])
        #expect(loop.hiddenValues(stored: ["Nothing to sign in with."]).isEmpty)
        try loop.check()
    }

    /// A first round seeds what its request holds: the knowledge base's stored value is hidden, and its other lines
    /// go as written.
    @Test func aFirstRoundHidesItsSeeds() throws {
        let loop = try PrivacyToolLoop(.text, scope: .single())
        let sent = try loop.first(Self.request(knowledgeBase: "- Office locker 482193\n- Prefers mornings"), seeded: [Self.code])
        guard case .string(let text)? = sent.messages.first?.vars["user_kb"] else {
            Issue.record("the knowledge base is a string")
            return
        }
        let placeholder = try #require(loop.carried.placeholders.first { $0.kind == "CODE" })
        #expect(text == "- Office locker \(placeholder.text)\n- Prefers mornings")
        #expect(loop.flagged)
    }

    /// A call that does not return normally takes its seeds with it, as it takes its pieces.
    @Test func aDroppedCallTakesItsSeeds() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let recorder = PrivacyToolRound(config: config)
        recorder.seed([Self.code])
        let before = recorder.registrationCount
        recorder.seed([PrivacyHiddenValue(kind: "CODE", value: "739104")])
        recorder.drop(from: before)
        #expect(recorder.seeded == [Self.code])
    }

    /// The round seeds what every call that returned recorded.
    @Test func everyCallsSeedsAreKept() throws {
        let recorder = PrivacyToolRound(config: try PrivacyFilterConfigTests.bundledConfig())
        let other = PrivacyHiddenValue(kind: "CODE", value: "739104")
        recorder.seed([other])
        recorder.seed([Self.code])
        #expect(recorder.seeded == [Self.code, other])
    }

    /// A later round whose tool output holds a cut seeds its assembled texts with what the chain sent before: a seed the
    /// chain already sent is dropped and the round goes on, and the other seed is hidden.
    @Test func aRoundWithACutDropsASeedTheChainAlreadySent() throws {
        let (config, filter) = try PrivacyFilterChainTests.engine()
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Earlier: 739104 was sent.")])
        let round = try chain.round(toolParts: [.pieces([.text("Summary: 739104 and 482193. Body: "),
                                                         .cut("Nothing to hide in this part of the body.", limit: 20, keepingEnd: false)])],
                                    seeded: [PrivacyHiddenValue(kind: "CODE", value: "739104"), Self.code])
        try #require(round.outputs.count == 1)
        #expect(!round.outputs[0].contains("482193"))
        #expect(chain.sent.count == 2)
        try chain.check()
    }

    /// An empty list records nothing and draws no index.
    @Test func anEmptySeedRecordsNothing() throws {
        let recorder = PrivacyToolRound(config: try PrivacyFilterConfigTests.bundledConfig())
        recorder.seed([])
        #expect(recorder.registrationCount == 0)
        #expect(recorder.seeded.isEmpty)
    }

    /// A single exchange (a summary, a rule update) seeds its request, restores the answer, and lists what the stored
    /// answer still holds.
    @Test func anExchangeSeedsItsRequestAndListsWhatItStores() throws {
        let exchange = try PrivacyExchange.fresh(.text, seeded: [Self.code])
        let (texts, sent) = try exchange.filter(texts: ["Earlier summary: use 482193 to sign in."])
        try #require(texts.count == 1)
        #expect(!texts[0].contains("482193"))
        #expect(sent.flagged)
        let placeholder = try #require(sent.carried.placeholders.first)
        let answer = try exchange.restore(text: "Sign in with \(placeholder.text) today.", sent: sent)
        #expect(answer == "Sign in with 482193 today.")
        #expect(exchange.hiddenValues(stored: [answer], sent: sent) == [Self.code])
        #expect(exchange.hiddenValues(stored: ["Nothing to sign in with."], sent: sent).isEmpty)
    }

    /// A cut never splits a seeded value: the kept text ends before it.
    @Test func aCutNeverSplitsASeed() throws {
        let (config, filter) = try PrivacyFilterChainTests.engine()
        let context = PrivacyFilterContext(config: config)
        let result = try filter.filter(parts: [.pieces([.cut("Use 482193 now", limit: 7, keepingEnd: false)])],
                                       seeded: [Self.code], context: context)
        #expect(result.filtered.texts.allSatisfy { !$0.contains("482") })
    }

    /// A seed in a text piece beside a cut piece is hidden in the assembled text: the call seeds the texts it sends,
    /// not only the cut sources.
    @Test func aSeedBesideACutIsHiddenInTheAssembledText() throws {
        let (config, filter) = try PrivacyFilterChainTests.engine()
        let context = PrivacyFilterContext(config: config)
        let result = try filter.filter(parts: [.pieces([.text("Summary: use 482193. Body: "),
                                                         .cut("Nothing to hide in this part of the body.", limit: 20, keepingEnd: false)])],
                                       seeded: [Self.code], context: context)
        #expect(result.filtered.texts.count == 1)
        #expect(result.filtered.texts.allSatisfy { !$0.contains("482193") })
        #expect(result.filtered.written.map(\.kind) == ["CODE"])
    }

    /// A chain that sent a value only inside a link, percent-encoded, does not fail a later round that seeds it: the
    /// seed is dropped, as the frozen-prefix check would find the link.
    @Test func aSeedTheChainSentInsideALinkDoesNotFailTheRound() throws {
        let (config, filter) = try PrivacyFilterChainTests.engine()
        let context = PrivacyFilterContext(config: config)
        var chain = try PrivacyFilterChain(filter: filter, context: context,
                                           parts: [.text("See https://example.com/page?ref=%3482193 today")])
        let round = try chain.round(toolOutputs: ["Summary: use 482193 now, then 739104."],
                                    seeded: [Self.code, PrivacyHiddenValue(kind: "CODE", value: "739104")])
        #expect(chain.sent.count == 2)
        try #require(round.outputs.count == 1)
        #expect(!round.outputs[0].contains("739104"), "a seed the chain did not send is hidden")
        try chain.check()
    }

    /// A first round past the bound on the session's context is filtered once more on a fresh one, with its seeds.
    @Test func aFirstRoundFilteredAgainOnAFreshContextKeepsItsSeeds() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 8, maximumBytes: 1_048_576)
        let session = PrivacySessionContext(engine: try PrivacyExchange.Engine(config: config))
        let six = (0..<6).map { PrivacyRequestFilterTests.code(String(520_000 + $0 * 7)) }.joined(separator: " ")
        _ = try PrivacyToolLoop(.text, scope: .session(session)).first(Self.request(knowledgeBase: six))
        let filled = session.context
        let seeds = (0..<3).map { PrivacyHiddenValue(kind: "CODE", value: String(730_000 + $0 * 7)) }
        let kb = seeds.map { "- Locker \($0.value)" }.joined(separator: "\n")
        let sent = try PrivacyToolLoop(.text, scope: .session(session)).first(Self.request(knowledgeBase: kb), seeded: seeds)
        #expect(session.context !== filled, "six held values and three seeds pass the bound of eight")
        guard case .string(let text)? = sent.messages.first?.vars["user_kb"] else {
            Issue.record("the knowledge base is a string")
            return
        }
        for seed in seeds { #expect(!text.contains(seed.value)) }
    }

    /// Only the seeds that stand in what a call sends count toward the context's bound: many stored values beside a
    /// short text that holds none of them pass a bound of two.
    @Test func seedsStandingInNoSentTextDoNotCountTowardTheBound() throws {
        let config = try PrivacyRequestFilterTests.config(maximumEntries: 2, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let seeds = (0..<5).map { PrivacyHiddenValue(kind: "CODE", value: String(810_000 + $0 * 7)) }
        let context = PrivacyFilterContext(config: config)
        let result = try filter.filter(texts: ["Use 810000 now."], seeded: seeds, context: context)
        #expect(result.written.map(\.kind) == ["CODE"])
        #expect(context.snapshot.byOriginal.count == 1)
    }

    /// A malformed list stored beside a text is read as no list, and the request is sent.
    @Test func aMalformedListIsSentAsNoList() throws {
        let exchange = try PrivacyExchange.fresh(.text, seeded: PrivacyHiddenValue.decoded("[{\"kind\":\"CODE\"}"))
        let (texts, sent) = try exchange.filter(texts: ["Hello there."])
        #expect(texts == ["Hello there."])
        #expect(!sent.flagged)
    }
}
