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
