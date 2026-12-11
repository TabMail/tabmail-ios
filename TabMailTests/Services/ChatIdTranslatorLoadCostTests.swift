/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Darwin
import Foundation
import GRDB
import Testing
@testable import TabMail

/// What counting the saved turns at the translator's first load costs (#1886): the
/// first load and the first assistant reply after a relaunch, before (the load
/// reads the stored numbers only) against after (it also reads and counts the saved
/// turns), old and new interleaved on fresh translators. Two states: chat history at
/// its cap (`ChatStore.maxExchanges` x 2 turns, `maxExchanges` x `charsPerExchange`
/// characters) with a full map (`ChatIdTranslator.Config.maxMappings` numbers), and a
/// typical one. Runs only when the test runner sets `TABMAIL_DB_PROOF_DIR`; writes
/// `<dir>/ios-1886/report.txt`. The same test runs in a Debug and a Release build.
@Suite("ChatIdTranslator first-load cost with saved-turn counting", .serialized, .processGlobalState,
       .enabled(if: DBProof.outputDirectory != nil))
struct ChatIdTranslatorLoadCostTests {

    struct State {
        let name: String
        let turns: Int
        let chars: Int
        let mappings: Int
    }

    static let states = [
        State(name: "cap, full map", turns: ChatStore.maxExchanges * 2,
              chars: ChatStore.maxExchanges * ChatStore.charsPerExchange,
              mappings: ChatIdTranslator.Config.maxMappings),
        State(name: "typical", turns: 20, chars: 5_000, mappings: 100),
    ]
    static let repeats = 21
    static let pillsPerAssistantTurn = 5

    /// Seeds `state` into the swapped database: the stored numbers 1...mappings, and
    /// alternating user and assistant turns, `chars` characters in all, each assistant
    /// turn naming `pillsPerAssistantTurn` of the numbers.
    static func seed(_ state: State, pool: DatabasePool) throws {
        try pool.write { db in
            for n in 1...state.mappings {
                try db.execute(sql: "INSERT INTO chatIdMapping (numericId, realId) VALUES (?, ?)",
                               arguments: [n, MessageIdentity.headerId(accountId: "acct-cost", folderPath: "INBOX", messageId: "\(n)")])
            }
            let perTurn = state.chars / state.turns
            for t in 0..<state.turns {
                let assistant = t % 2 == 1
                var text: String
                if assistant {
                    let pills = (0..<pillsPerAssistantTurn).map { "[Email](\((t * pillsPerAssistantTurn + $0) % state.mappings + 1))" }
                    text = "Here is what I found: " + pills.joined(separator: ", ") + ". "
                } else {
                    text = "Which emails mention the quarterly plan? "
                }
                while text.count < perTurn { text += "More words in this turn. " }
                text = String(text.prefix(perTurn))
                let turn = ChatTurn(
                    id: ChatTurn.generateId(), timestamp: Double(1_700_000_000_000 + t), role: assistant ? "assistant" : "user",
                    content: assistant ? text : "chat_converse", userMessage: assistant ? nil : text, type: "normal",
                    chars: text.count, renderedContent: nil, sessionId: "inbox:cost",
                    remindersSnapshot: nil, emailContextJSON: nil, thinkingContent: nil)
                try turn.insert(db)
            }
        }
    }

    static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    struct Run { var loadMs: [Double] = []; var replyMs: [Double] = []; var bytes: [Int64] = [] }

    static func median<T: Comparable>(_ values: [T]) -> T? {
        let sorted = values.sorted()
        return sorted.isEmpty ? nil : sorted[sorted.count / 2]
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test("First load and first reply after a relaunch: before against after")
    func firstLoadCost() async throws {
        guard let output = DBProof.outputDirectory else { return }
        let dir = output.appendingPathComponent("ios-1886", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if DEBUG
        let build = "Debug"
        #else
        let build = "Release"
        #endif
        var lines = ["ChatIdTranslator first load, before (stored numbers only) against after (plus the saved turns' counts)",
                     "Build: \(build). \(Self.repeats) runs each, old and new interleaved, each on a fresh translator.", ""]
        let reply = "I found these: [Email](1), [Email](2) and [Email](3). The second one asks about [Email](4)."
        for state in Self.states {
            let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
            defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
            try Self.seed(state, pool: pool)
            var runs: [Bool: Run] = [false: Run(), true: Run()]
            let clock = ContinuousClock()
            for index in 0..<(Self.repeats + 1) {
                for counts in [false, true] {
                    let loader = ChatIdTranslator(countsSavedTurnsAtLoad: counts)
                    let before = Self.footprint()
                    let loadStart = clock.now
                    _ = await loader.toRealId(1)
                    let load = loadStart.duration(to: clock.now)
                    let after = Self.footprint()
                    let replier = ChatIdTranslator(countsSavedTurnsAtLoad: counts)
                    let renderStart = clock.now
                    _ = await replier.processResponseForDisplay(reply)
                    let render = renderStart.duration(to: clock.now)
                    let stats = await loader.getStats()
                    #expect(stats.mappings == state.mappings)
                    if counts { #expect(stats.refCounted > 0, "the new load counted nothing") }
                    guard index > 0 else { continue }  // warm-up
                    runs[counts]?.loadMs.append(Self.ms(load))
                    runs[counts]?.replyMs.append(Self.ms(render))
                    runs[counts]?.bytes.append(after - before)
                }
            }
            func fmt(_ v: Double?) -> String { v.map { String(format: "%.3f ms", $0) } ?? "-" }
            lines.append("\(state.name): \(state.turns) turns, \(state.chars) chars, \(state.mappings) stored numbers")
            for (label, key) in [("first load", \Run.loadMs), ("first reply", \Run.replyMs)] {
                let old = Self.median(runs[false]?[keyPath: key] ?? []), new = Self.median(runs[true]?[keyPath: key] ?? [])
                lines.append("  \(label): before \(fmt(old)), after \(fmt(new)), after - before \(fmt(new.flatMap { n in old.map { n - $0 } }))")
            }
            let oldBytes = Self.median(runs[false]?.bytes ?? []) ?? -1, newBytes = Self.median(runs[true]?.bytes ?? []) ?? -1
            lines.append("  footprint growth over the first load (median): before \(oldBytes) bytes, after \(newBytes) bytes")
            lines.append("")
        }
        let report = lines.joined(separator: "\n")
        try report.write(to: dir.appendingPathComponent("report-\(build.lowercased()).txt"), atomically: true, encoding: .utf8)
    }
}
