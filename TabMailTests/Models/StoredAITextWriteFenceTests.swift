/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing

/// Stored AI text is kept as answered, each hidden value its token, and the row keeps the entries that decode its
/// tokens. A write of that text that does not keep the entries leaves tokens nothing can decode, which the
/// user then sees as ids. So every function in the app and extension sources that writes one of the stored AI text
/// fields, by a Swift assignment or an SQL `SET`, calls `keepValues` or `keepStagedValues`, or is listed below with
/// its exact count and the reason it needs no entries. The second test plants writes into the real sources and
/// checks the fence fails the unkept one and passes the kept one.
@Suite("Every write of stored AI text keeps the row's hidden-value entries")
struct StoredAITextWriteFenceTests {
    typealias Fence = ThreadIdWriteFenceTests

    static let fields = "(summaryBlurb|summaryTodos|reminderContent|summaryTextMessage|cachedReply|replyTextMessage|replyChangeCommand)"
    /// A Swift assignment (a declaration is not one), matched in code with comments and strings blanked.
    static let assigned = #"(?<![A-Za-z0-9_$])(?<!let )(?<!var )"# + fields + #"\s*=(?!=)"#
    /// An SQL `SET` of a field, matched in code with string contents kept.
    static let sqlSet = #"(?is)\bSET\s(?:(?!\bWHERE\b|\bFROM\b|;).){0,400}?\b"# + fields + #"\s*=(?!=)"#
    /// A function or initializer declaration: group 1 a function's name, group 2 `init`.
    static let declaration = #"\bfunc\s+(\w+)|(?<![.\w])(init)[?!]?\s*[(<]"#
    static let keeps = ["keepValues(", "keepStagedValues("]
    static let mustKeep = "a write of stored AI text keeps the row's entries in the same write (keepValues / keepStagedValues), or is listed with the reason it needs none"

    /// Writes that keep no entries, by file and function (`<top>` outside any), with their counts.
    static let allowed: [String: [String: Int]] = [
        // Setters of one value whose callers keep the entries in the same write.
        "TabMail/Models/MessageAICache.swift": ["storeSuggestion": 3],
        "TabMail/Models/MessageHeader.swift": ["replaceSuggestion": 3],
        // In-memory values, never stored: the inbox projections, the staged row's header (it carries the staged
        // row's entries), the parsed summary, and the extension's notification copy (restored text).
        "TabMail/Models/MessageSnapshot.swift": ["init": 2],
        "TabMail/ViewModels/InboxListComposer.swift": ["applyAICarryOver": 1],
        "TabMail/Models/StagedInboxRow.swift": ["toMessageHeader": 1],
        "TabMail/Services/AI/AISummary.swift": ["init": 2],
        "Shared/Notifications/EmailNotificationBuilder.swift": ["init": 2],
        "TabMailNotificationService/NotificationService.swift": ["process": 3],
        // The extension's staged summary: the same UPDATE writes its `privacyValues` column.
        "TabMailNotificationService/NSEStagingDB.swift": ["stageSummary": 1],
        // The fixed local no-content summary: no token.
        "TabMail/Services/Account/AccountManagerAI.swift": ["processOpenedMessage": 2],
        "TabMail/Services/Sync/BodyFetchProcessor.swift": ["process": 1, "persistDisplayableBody": 1],
        "TabMail/Services/Sync/SyncEngineBackfill.swift": ["resetCrawlState": 1],
        // Device Sync: the cache answer, never a stored row, carries its texts' entries in its own `values`: the
        // answer this app builds for a peer's probe, and the answer's wire field read back by its decoder.
        "TabMail/Services/DeviceSyncService.swift": ["init": 1, "result": 1],
        // Fixed demo, preview and UI-test text: no token.
        "TabMail/Services/Demo/DemoSeed.swift": ["seedMessages": 5],
        "TabMail/Views/Previews/PreviewMocks.swift": ["seedInbox": 2],
        "TabMail/Views/Chat/ChatSwipeTestScene.swift": ["seed": 2],
        "TabMail/Views/Chat/SearchChatWordsTestScene.swift": ["seed": 2],
    ]

    /// Each declared function's name and body range (characters), in code with comments and strings blanked.
    static func functions(in code: [Character]) -> [(name: String, body: Range<Int>)] {
        let text = String(code)
        let regex = try! NSRegularExpression(pattern: declaration)
        var found: [(name: String, body: Range<Int>)] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            let group = match.range(at: 1).location != NSNotFound ? 1 : 2
            let name = (text as NSString).substring(with: match.range(at: group))
            let start = Fence.characterOffset(match.range.location + match.range.length, in: text)
            guard let open = code[start...].firstIndex(of: "{") else { continue }
            var depth = 0
            for index in open..<code.count {
                if code[index] == "{" { depth += 1 }
                if code[index] == "}" {
                    depth -= 1
                    if depth == 0 { found.append((name, open..<(index + 1))); break }
                }
            }
        }
        return found
    }

    /// The writes in `source` whose innermost function keeps no entries, counted by function.
    static func unkeptWrites(in source: String) -> [String: Int] {
        guard source.range(of: fields, options: .regularExpression) != nil else { return [:] }
        let code = Fence.stripped(source)
        let withStrings = Fence.stripped(source, keepStrings: true)
        var offsets: [Int] = []
        for (pattern, chars) in [(assigned, code), (sqlSet, withStrings)] {
            let text = String(chars)
            let regex = try! NSRegularExpression(pattern: pattern)
            for match in regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
                offsets.append(Fence.characterOffset(match.range.location, in: text))
            }
        }
        let declared = functions(in: code)
        var counts: [String: Int] = [:]
        for offset in offsets {
            let around = declared.filter { $0.body.contains(offset) }.min { $0.body.count < $1.body.count }
            if let around, keeps.contains(where: { String(code[around.body]).contains($0) }) { continue }
            counts[around?.name ?? "<top>", default: 0] += 1
        }
        return counts
    }

    static func violations(in sources: [String: String]) -> [String] {
        var found: [String] = []
        for path in Set(sources.keys).union(allowed.keys).sorted() {
            let counts = sources[path].map(unkeptWrites) ?? [:]
            let listed = allowed[path] ?? [:]
            for function in Set(counts.keys).union(listed.keys).sorted() where counts[function] != listed[function] {
                found.append("\(path) \(function): \(counts[function] ?? 0) unkept writes, \(listed[function] ?? 0) listed; \(mustKeep)")
            }
        }
        return found
    }

    @Test("Every write of stored AI text in the app and extension keeps the entries, or is listed")
    func everyWriteKeepsTheEntries() throws {
        let violations = Self.violations(in: try Fence.productSources())
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
    }

    @Test("A planted write that keeps no entries fails the fence; the same write keeping them passes")
    func plantedWritesAreCaught() throws {
        let sources = try Fence.productSources()
        let path = "TabMail/Services/Account/AccountManagerAI.swift"
        let source = try #require(sources[path])
        let plants = [
            ("func plantedStore(_ msg: inout MessageHeader) { msg.cachedReply = \"x\" }", true),
            ("func plantedSQL(db: Database) throws { try db.execute(sql: \"UPDATE messageHeader SET summaryTodos = ? WHERE id = ?\", arguments: [\"x\", \"1\"]) }", true),
            ("func plantedKept(_ msg: inout MessageHeader) throws { msg.summaryBlurb = \"x\"; msg.keepValues(adding: .empty, patterns: try MessageHeader.storedPatterns()) }", false),
        ]
        for (plant, caught) in plants {
            var planted = sources
            planted[path] = source + "\nextension AccountManager {\n    static \(plant)\n}\n"
            let violations = Self.violations(in: planted)
            #expect(violations.isEmpty == !caught, "\(plant): \(violations)")
            #expect(violations.allSatisfy { $0.hasPrefix(path + " planted") })
        }
    }
}
