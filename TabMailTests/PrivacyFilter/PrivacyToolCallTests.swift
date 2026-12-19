/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A tool call the model wrote with placeholders: the arguments it runs with (restored on a copy), the free text it
/// forwards as written, and each refusal (the shared `toolCalls` vectors), plus the iOS tool names the rules name.
struct PrivacyToolCallTests {

    static func outcomeName(_ outcome: PrivacyToolCall.Outcome) -> String {
        switch outcome {
        case .run: "run"
        case .refused(.undecodable): "undecodable"
        case .refused(.privateLink): "privateLink"
        case .refused(.privateName): "privateName"
        case .refused(.unavailable): "unavailable"
        }
    }

    static func decoded(_ json: String) throws -> NSObject {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSObject)
    }

    /// Each vector: the request's texts through the filter, then a call whose arguments are written with `{n}` for
    /// placeholder n (as the restore vectors spell an answer), and what preparing it gives.
    @Test func toolCallVectors() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let calls = try PrivacyToolCall(config: config)
        let vectors = try PrivacyFilterChainTests.section("toolCalls")
        #expect(vectors.count >= 20)
        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let texts = try #require(vector["texts"] as? [String], "\(name)")
            let tool = try #require(vector["tool"] as? String, "\(name)")
            let context = PrivacyFilterContext(config: config)
            let written = try filter.filter(texts: texts, scanOnly: [], context: context).written
            let carried = try PrivacyRestore.Carried(Set(written), context: context)
            let arguments = try PrivacyFilterVectorTests.spell(try #require(vector["arguments"] as? String, "\(name)"), written: written)
            let outcome = calls.prepare(tool: tool, arguments: arguments, carried: carried)
            #expect(Self.outcomeName(outcome) == vector["outcome"] as? String, "\(name)")
            guard case .run(let prepared) = outcome else { continue }
            let restored = try Self.decoded(try #require(vector["restored"] as? String, "\(name)"))
            #expect(prepared.arguments as NSDictionary == restored, "\(name)")
            // The caller encodes the execution copy again; it stays valid JSON.
            #expect(JSONSerialization.isValidJSONObject(prepared.arguments), "\(name)")
            let forwarded = try PrivacyFilterVectorTests.spell(try #require(vector["forwarded"] as? String, "\(name)"), written: written)
            #expect(prepared.forwarded as NSDictionary == (try Self.decoded(forwarded)), "\(name)")
        }
    }

    /// Every refusal returns its own fixed result from the config, and none repeats what the model wrote.
    @Test func eachRefusalReturnsItsResult() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let calls = try PrivacyToolCall(config: config)
        let results = config.toolCalls.results
        #expect(calls.result(.undecodable) == results.undecodable)
        #expect(calls.result(.privateLink) == results.privateLink)
        #expect(calls.result(.privateName) == results.privateName)
        #expect(calls.result(.unavailable) == results.unavailable)
        #expect(Set([results.undecodable, results.privateLink, results.privateName, results.unavailable]).count == 4)
        for result in [results.undecodable, results.privateLink, results.privateName, results.unavailable] {
            #expect(!result.contains("["), "a result holds nothing placeholder-shaped: \(result)")
        }
    }

    /// The rules name tools by the backend's names. Every name they list for iOS is a registered iOS tool, so a renamed
    /// tool cannot fall out of its rule unnoticed (`web_open` is Voice's; `task_add` and `task_edit` are Thunderbird's).
    @Test func theRulesNameRegisteredTools() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let registered = Set(ToolRegistry.makeDefaultTools().map(\.name))
        let rules = config.toolCalls
        let named = Set(rules.deviceURLArguments.keys).union(rules.nameArguments.keys).union(rules.modelFormArguments.keys)
        let otherApps: Set<String> = ["web_open", "task_add", "task_edit"]
        #expect(named.subtracting(otherApps).isSubset(of: registered), "\(named.subtracting(otherApps).subtracting(registered))")
        #expect(registered.isDisjoint(with: otherApps))
        #expect(registered.contains("web_read"))
    }
}
