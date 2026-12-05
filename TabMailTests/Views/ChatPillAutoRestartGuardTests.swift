/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing

/// The pill's after-answer dictation restart is private view code with no seam (its
/// `DictationController` is the view's own state), so its guards are pinned in source: the
/// restart needs the pill expanded, and refuses while the host's own sheet or cover is up, both
/// when the turn ends and when the delayed start fires (#1747).
@Suite struct ChatPillAutoRestartGuardTests {
    private static let pillPath = "TabMail/Views/Inbox/DynamicIslandChatButton.swift"

    private func pillSource() throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: projectRoot.appendingPathComponent(Self.pillPath), encoding: .utf8)
    }

    /// The `onChange(of: isWorking)` handler, split at its delayed task: the check made when
    /// the turn ends, and the check made when the delayed start fires.
    private func restartChecks() throws -> (immediate: Substring, delayed: Substring) {
        let source = try pillSource()
        let start = try #require(source.range(of: ".onChange(of: isWorking) { wasWorking, nowWorking in"))
        let rest = source[start.upperBound...]
        let end = try #require(rest.range(of: "\n        .task {"))
        let handler = rest[..<end.lowerBound]
        let task = try #require(handler.range(of: "autoStartTask = Task {"))
        let delayed = handler[task.upperBound...]
        let call = try #require(delayed.range(of: "startDictation(auto: true)"))
        return (handler[..<task.lowerBound], delayed[..<call.lowerBound])
    }

    /// The condition of each `guard ... else` in `text`.
    private func guards(_ text: Substring) -> [String] {
        text.components(separatedBy: "guard ").dropFirst().compactMap { part in
            part.range(of: " else").map { String(part[..<$0.lowerBound]) }
        }
    }

    @Test("The after-answer restart needs the pill expanded, at the turn's end and when it fires")
    func restartNeedsThePillExpanded() throws {
        let checks = try restartChecks()
        #expect(guards(checks.immediate).contains { $0.contains(", isExpanded,") })
        #expect(guards(checks.delayed).contains { $0.contains(", isExpanded,") })
    }

    @Test("The after-answer restart refuses while the host's sheet or cover is up, at the turn's end and when it fires")
    func restartRefusesUnderTheHostsCover() throws {
        let checks = try restartChecks()
        #expect(guards(checks.immediate).contains { $0.contains("!composeHostCovered") })
        #expect(guards(checks.delayed).contains { $0.contains("!hostCoveredNow") })
    }

    /// The delayed start reads live state: a `let` captured by the task would keep the value
    /// from when the task was made (not covered) and record under a card that opened since.
    @Test("The delayed check reads the host's cover state as live view state, kept current from the host's value")
    func delayedCheckReadsLiveState() throws {
        let source = try pillSource()
        #expect(source.contains("@State private var hostCoveredNow = false"))
        let watch = try #require(source.range(of: ".onChange(of: composeHostCovered, initial: true) { _, covered in"))
        let body = try #require(source[watch.upperBound...].split(separator: "}", maxSplits: 1).first)
        #expect(body.trimmingCharacters(in: .whitespacesAndNewlines) == "hostCoveredNow = covered")
        let writes = source.replacingOccurrences(of: "var hostCoveredNow = ", with: "")
            .components(separatedBy: "hostCoveredNow = ").count - 1
        #expect(writes == 1, "one writer besides the declaration")
    }
}
