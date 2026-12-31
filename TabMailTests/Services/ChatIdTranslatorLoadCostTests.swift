/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Darwin
import Foundation
import GRDB
import Testing
@testable import TabMail

/// What counting the saved turns at the translator's first load costs (#1886), in
/// three timings on the same seeded database, interleaved: the load before #1886
/// (the stored numbers read and mapped, as the old load did), the work #1886 adds
/// (the saved turns read and counted: `ChatTurn.fetchAll` and
/// `ChatIdTranslator.numbersNamed(in:)`), and the translator's real first load, which also
/// drops the numbers no saved turn names (#2445), and
/// first assistant reply on a fresh translator. Three states: chat history at its cap
/// (`ChatStore.maxExchanges` x 2 turns, `maxExchanges` x `charsPerExchange`
/// characters) with 500 numbers, a typical one, and a typical one after a long run that
/// gave 5,000 numbers. Runs only when the test runner sets `TABMAIL_DB_PROOF_DIR`; writes
/// `<dir>/ios-1886/report-debug.txt` or `report-release.txt`. The same test runs in
/// a Debug and a Release build.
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
        State(name: "cap, 500 numbers", turns: ChatStore.maxExchanges * 2,
              chars: ChatStore.maxExchanges * ChatStore.charsPerExchange,
              mappings: 500),
        State(name: "typical", turns: 20, chars: 5_000, mappings: 100),
        State(name: "typical, after a long run", turns: 20, chars: 5_000, mappings: 5_000),
    ]
    static let repeats = 21
    static let pillsPerAssistantTurn = 5
    static let thinkingPerTurnFactor = 2
    static let emailContextChars = 2_000

    /// Seeds `state` into the swapped database: the stored numbers 1...mappings, and
    /// alternating user and assistant turns, `chars` characters in all, each assistant
    /// turn naming `pillsPerAssistantTurn` of the numbers. The large optional columns
    /// the load decodes with every turn are filled too: each assistant turn's display
    /// text (`renderedContent`) and reasoning (`thinkingContent`, `thinkingPerTurnFactor`
    /// times its text), and the first turn's email context (`emailContextJSON`, first turn only, as `ChatStore` writes it).
    static func seed(_ state: State, pool: DatabasePool) throws {
        try storeNumbers(state, pool: pool)
        try pool.write { db in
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
                let rendered = assistant
                    ? text.replacing(/\[Email\]\((\d+)\)/) { "[📧 Quarterly plan review](tabmail://email/\($0.1))" }
                    : text
                let thinking = assistant
                    ? String(String(repeating: "Weighing which emails answer the question. ", count: perTurn * thinkingPerTurnFactor / 40 + 1)
                        .prefix(perTurn * thinkingPerTurnFactor))
                    : nil
                let context = t != 0
                    ? nil
                    : "{\"subject\":\"Quarterly plan\",\"from\":\"someone@example.com\",\"body\":\""
                        + String(repeating: "x", count: emailContextChars) + "\"}"
                let turn = ChatTurn(
                    id: ChatTurn.generateId(), timestamp: Double(1_700_000_000_000 + t), role: assistant ? "assistant" : "user",
                    content: assistant ? text : "chat_converse", userMessage: assistant ? nil : text, type: "normal",
                    chars: text.count, renderedContent: rendered, sessionId: "inbox:cost",
                    remindersSnapshot: nil, emailContextJSON: context, thinkingContent: thinking)
                try turn.insert(db)
            }
        }
    }

    /// Stores the numbers 1...mappings, those a load dropped again.
    static func storeNumbers(_ state: State, pool: DatabasePool) throws {
        try pool.write { db in
            for n in 1...state.mappings {
                try db.execute(sql: "INSERT OR IGNORE INTO chatIdMapping (numericId, realId) VALUES (?, ?)",
                               arguments: [n, MessageIdentity.headerId(accountId: "acct-cost", folderPath: "INBOX", messageId: "\(n)")])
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

    struct Run {
        var oldLoadMs: [Double] = []; var addedMs: [Double] = []; var loadMs: [Double] = []; var replyMs: [Double] = []
        var addedBytes: [Int64] = []; var loadBytes: [Int64] = []
    }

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
        var lines = ["ChatIdTranslator first load: the load before #1886, the work #1886 adds, and the real first load",
                     "Build: \(build). \(Self.repeats) runs each after one warm-up, interleaved; the real load and reply each on a fresh translator.", ""]
        let reply = "I found these: [Email](1), [Email](2) and [Email](3). The second one asks about [Email](4)."
        for state in Self.states {
            let (pool, tmp, previous) = try FolderEpochTestFixture.makeAppDB()
            defer { AppDatabase.shared.withLock { $0 = previous }; TestDatabaseTeardown.retire(pool: pool, directory: tmp) }
            try Self.seed(state, pool: pool)
            var run = Run()
            let clock = ContinuousClock()
            for index in 0..<(Self.repeats + 1) {
                // The load before #1886: the stored numbers, read and mapped.
                let oldStart = clock.now
                let rows = try await pool.read { db in
                    try Row.fetchAll(db, sql: "SELECT numericId, realId FROM chatIdMapping").map { row -> (Int, String) in
                        (row["numericId"], row["realId"])
                    }
                }
                var idMap: [Int: String] = [:], reverseMap: [String: Int] = [:], nextId = 1
                for (numericId, realId) in rows {
                    idMap[numericId] = realId; reverseMap[realId] = numericId; nextId = max(nextId, numericId + 1)
                }
                let oldLoad = oldStart.duration(to: clock.now)
                #expect(idMap.count == state.mappings && reverseMap.count == state.mappings && nextId == state.mappings + 1)
                // The work #1886 adds: the saved turns, read and counted.
                let addedBefore = Self.footprint()
                let addedStart = clock.now
                let turns = try await pool.read { db in try ChatTurn.fetchAll(db) }
                let named = ChatIdTranslator.numbersNamed(in: turns)
                let added = addedStart.duration(to: clock.now)
                let addedAfter = Self.footprint()
                #expect(turns.count == state.turns && !named.isEmpty, "the saved turns were not read or counted")
                // The real first load and first reply, each on a fresh translator.
                let loader = ChatIdTranslator(dropsUnnamedNumbers: true)
                let loadBefore = Self.footprint()
                let loadStart = clock.now
                _ = await loader.toRealId(1)
                let load = loadStart.duration(to: clock.now)
                let loadAfter = Self.footprint()
                try Self.storeNumbers(state, pool: pool)
                let replier = ChatIdTranslator(dropsUnnamedNumbers: true)
                let replyStart = clock.now
                _ = await replier.processResponseForDisplay(reply)
                let render = replyStart.duration(to: clock.now)
                let stats = await loader.getStats()
                #expect(stats.mappings == Set(named).union([state.mappings]).count && stats.nextId == state.mappings + 1)
                try Self.storeNumbers(state, pool: pool)
                guard index > 0 else { continue }  // warm-up
                run.oldLoadMs.append(Self.ms(oldLoad)); run.addedMs.append(Self.ms(added))
                run.loadMs.append(Self.ms(load)); run.replyMs.append(Self.ms(render))
                run.addedBytes.append(addedAfter - addedBefore); run.loadBytes.append(loadAfter - loadBefore)
            }
            func fmt(_ v: Double?) -> String { v.map { String(format: "%.3f ms", $0) } ?? "-" }
            lines.append("\(state.name): \(state.turns) turns, \(state.chars) chars, \(state.mappings) stored numbers (medians)")
            lines.append("  load before #1886 (stored numbers read and mapped): \(fmt(Self.median(run.oldLoadMs)))")
            lines.append("  work #1886 adds (saved turns read and counted): \(fmt(Self.median(run.addedMs)))")
            lines.append("  first load now (fresh translator): \(fmt(Self.median(run.loadMs)))")
            lines.append("  first reply now (fresh translator, includes its load): \(fmt(Self.median(run.replyMs)))")
            lines.append("  footprint growth: over the added work \(Self.median(run.addedBytes) ?? -1) bytes, over the first load \(Self.median(run.loadBytes) ?? -1) bytes")
            lines.append("")
        }
        let report = lines.joined(separator: "\n")
        try report.write(to: dir.appendingPathComponent("report-\(build.lowercased()).txt"), atomically: true, encoding: .utf8)
    }
}
