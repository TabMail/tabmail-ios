/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing

/// The unsigned build workflow (`.github/workflows/build-unsigned.yml`) runs in this public repository. It may only
/// start from a build tag, may never see a secret or an environment, uses only actions pinned to a full commit SHA,
/// and builds from the example settings alone.
struct UnsignedBuildWorkflowTests {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func workflow() throws -> String {
        try String(contentsOf: root.appendingPathComponent(".github/workflows/build-unsigned.yml"), encoding: .utf8)
    }

    /// The lines that are not comments, trailing spaces removed.
    private func lines() throws -> [String] {
        try workflow().split(separator: "\n", omittingEmptySubsequences: false).map { line in
            var text = String(line)
            while text.last == " " { text.removeLast() }
            return text
        }.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    }

    /// The lines of one top-level key's block, the key's own line excluded.
    private func block(_ key: String) throws -> [String] {
        let all = try lines()
        let start = try #require(all.firstIndex(of: "\(key):"))
        let rest = all[(start + 1)...]
        let end = rest.firstIndex { !$0.isEmpty && !$0.hasPrefix(" ") } ?? all.endIndex
        return all[(start + 1)..<end].filter { !$0.isEmpty }
    }

    @Test func itStartsOnlyFromABuildTagPush() throws {
        let trigger = try block("on").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(trigger == ["push:", "tags:", "- \"v*-build.*\""])
    }

    @Test func itNamesNoSecretAndNoEnvironment() throws {
        let text = try lines().joined(separator: "\n")
        #expect(!text.contains("secrets."))
        #expect(!text.contains("secrets["))
        #expect(!text.contains("inherit"))
        #expect(!text.contains("environment:"))
    }

    @Test func itGrantsNothingByDefault() throws {
        #expect(try lines().contains("permissions: {}"))
    }

    /// GitHub matches context names in any letter case, and `toJSON(secrets)` hands a step every secret at once, so
    /// every expression is read, lowercased, and must be one of the few this workflow needs.
    @Test func itsExpressionsNameNoSecret() throws {
        let text = try lines().joined(separator: "\n")
        var expressions: Set<String> = []
        var rest = text[...]
        while let start = rest.range(of: "${{") {
            let end = try #require(rest[start.upperBound...].range(of: "}}"))
            expressions.insert(rest[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespaces))
            rest = rest[end.upperBound...]
        }
        for expression in expressions {
            #expect(!expression.lowercased().contains("secrets"), "\(expression)")
        }
        let allowed: Set<String> = [
            "github.ref", "github.ref_name", "github.token", "steps.package.outputs.zip", "steps.attest.outputs.bundle-path",
        ]
        #expect(expressions == allowed)
    }

    /// The one job may write only what publishing the pre-release and its attestation needs.
    @Test func theJobGrantsOnlyWhatPublishingNeeds() throws {
        let all = try lines()
        let grants = all.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("permissions:") }
        #expect(grants.map { $0.trimmingCharacters(in: .whitespaces) } == ["permissions: {}", "permissions:"])
        let start = try #require(all.firstIndex(of: "    permissions:"))
        let granted = all[(start + 1)...].prefix { $0.hasPrefix("      ") }.map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(Set(granted) == ["contents: write", "id-token: write", "attestations: write"])
        #expect(granted.count == 3)
    }

    /// The run stops unless the runner has the exact Xcode build; it never falls back to another one.
    @Test func itRequiresTheExactXcode() throws {
        let all = try lines().map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(all.contains { $0.hasPrefix("XCODE_APP: /Applications/Xcode_") && $0.hasSuffix(".app") })
        #expect(all.contains { $0.hasPrefix("XCODE_BUILD: \"") && $0.count > "XCODE_BUILD: \"\"".count })
        #expect(all.contains("sudo xcode-select -s \"$XCODE_APP\""))
        #expect(all.contains("xcodebuild -version | grep -qx \"Build version $XCODE_BUILD\" || {"))
    }

    @Test func everyActionIsPinnedToAFullCommit() throws {
        let uses = try lines().map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            $0.hasPrefix("uses:") || $0.hasPrefix("- uses:")
        }
        #expect(uses.count >= 2)
        for line in uses {
            let reference = line.split(separator: "@", maxSplits: 1).last.map(String.init) ?? ""
            let sha = reference.split(separator: " ").first.map(String.init) ?? ""
            let isFullSHA = sha.count == 40 && sha.allSatisfy { $0.isHexDigit && !$0.isUppercase }
            #expect(isFullSHA, "\(line)")
        }
    }

    @Test func everyCheckoutDropsItsCredentials() throws {
        let all = try lines().map { $0.trimmingCharacters(in: .whitespaces) }
        let checkouts = all.indices.filter { all[$0].contains("uses: actions/checkout@") }
        #expect(!checkouts.isEmpty)
        for index in checkouts {
            let following = all[(index + 1)...].prefix { !$0.hasPrefix("- ") }
            #expect(following.contains("persist-credentials: false"))
        }
    }

    /// The private settings file is only ever written from the example, with the team removed.
    @Test func itBuildsFromTheExampleSettingsOnly() throws {
        let mentions = try lines().filter { $0.contains("Secrets.xcconfig") }
        #expect(mentions.count == 1)
        guard mentions.count == 1 else { return }
        let line = mentions[0].trimmingCharacters(in: .whitespaces)
        #expect(line == "grep -v '^DEVELOPMENT_TEAM' Secrets.xcconfig.example > Secrets.xcconfig")
    }
}
