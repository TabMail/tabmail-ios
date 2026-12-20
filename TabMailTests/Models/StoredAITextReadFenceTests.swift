/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing

/// Stored AI text keeps each hidden value as its token, with the row's entries beside it. A read of it is one of:
/// - decode: a screen, a notification or an action reads it decoded from the row's own entries (`shown`,
///   `suggestionAsShown`, `PrivacyStoredText.decode`, `decoded(with:)`, `Reminder.shownContent`);
/// - encode or record: a request or a tool output sends it with its entries (`PrivacyEncodedText`, the round's
///   recorder through `MemoryStoredText.piece`, a `SummaryResult` or `Reminder` given the row's values);
/// - carry: a copy to another stored row, which keeps the entries with it (`keepValues`, `keepStagedValues`,
///   `privacyValues`);
/// - none: a presence or length check, or a fixed text, which reads no token.
/// A read that is none of these shows the user ids, or sends a token as a literal. So every function in the app and
/// extension sources that reads one of the fields through a member access calls one of the helpers, or is listed
/// below with its exact count and the reason it needs none (TB: `test/storedTextReaders.test.js`). The second test
/// plants reads into the real sources and checks the fence fails the bare one and passes the decoded one.
@Suite("Every read of stored AI text decodes, encodes or carries the row's entries")
struct StoredAITextReadFenceTests {
    typealias Fence = ThreadIdWriteFenceTests

    static let fields = "(summaryBlurb|summaryTodos|reminderContent|summaryTextMessage|cachedReply|replyTextMessage|replyChangeCommand|suggestion)"
    /// A member read (not an assignment), matched in code with comments and string literals blanked.
    static let read = #"[.\\]"# + fields + #"\b(?!\s*=(?!=))"#
    static let helpers = [
        ".shown(", "suggestionAsShown", "PrivacyStoredText.decode(", ".decoded(with:", "shownContent",
        "PrivacyEncodedText(", "MemoryStoredText.piece(", "storedPrivacyValues", "privacyValues", "keepValues(",
        "keepStagedValues(",
    ]
    /// A function, operator, initializer or computed property declaration: group 1 a function's or operator's name,
    /// group 2 `init`, group 3 a computed property's name (its body follows its type).
    static let declaration = #"\bfunc\s+([^\s(<]+)|(?<![.\w])(init)[?!]?\s*[(<]|\bvar\s+(\w+)\s*:[^=\n{]*(?=\{)"#
    static let mustHandle = "a read of stored AI text decodes it from the row's entries, sends it with them, or carries them (see the suite's doc), or is listed with the reason it needs none"

    /// Reads that handle no entries, by file and function (`<top>` outside any), with their counts.
    static let allowed: [String: [String: Int]] = [
        // Presence, emptiness, a fixed text or a length: no token is read.
        "TabMail/Models/ChatThread.swift": ["oneCopyEach": 2],
        "TabMail/Services/AI/ActiveAIQueue+ChatSummaries.swift": ["enqueueChatSummaries": 1, "restoreSummariesFromCache": 1],
        "TabMail/Services/AI/ActiveAIQueue.swift": ["summaryDone": 2, "replyDone": 2, "executeJob": 8],
        "TabMail/Services/Account/AccountManagerAI.swift": ["processOpenedMessage": 3, "applyManualTag": 2],
        "TabMail/Services/NSEDataBridge.swift": ["stageKey": 3],
        "TabMail/Views/Chat/ChatReplyField.swift": ["suggestionPhase": 1],
        "TabMail/Views/Chat/ChatThreadView.swift": ["memberKey": 1, "logReadyCard": 1, "init": 1, "==": 2],
        "TabMail/Views/Message/MessageCardView.swift": ["bodyContent": 1],
        "TabMail/Views/Message/MessageDetailView+Helpers.swift": ["showShimmer": 1],
        "TabMail/Views/Message/SummaryBubbleView.swift": ["body": 1],
        "TabMailNotificationService/NotificationService.swift": ["applyPartialOrBareFallback": 1],
        // In-memory projections read for presence (the inbox rows).
        "TabMail/ViewModels/InboxListComposer.swift": ["applyAICarryOver": 2],
        // Values their producer already decoded or carries: the notification signal (its callers decode), the parsed
        // summary (its caller passes the values), a sent summary written with its values, the chat's text messages
        // (`ChatThread`, `SentEmailSummary.texts`), and a compose request's suggestion (read as shown).
        "Shared/Notifications/EmailNotificationBuilder.swift": ["fill": 2],
        "TabMail/Services/AI/AISummary.swift": ["init": 1],
        "TabMail/Services/AI/SentEmailSummary.swift": ["write": 1],
        "TabMail/Views/Chat/AISummariesNotice.swift": ["reportContent": 2],
        "TabMail/Views/Chat/ChatNewThread.swift": ["card": 1],
        // Device Sync: a peer's summary, and the answer to a peer's probe, travel as restored text until the peer
        // entries are carried. (`executeJob`'s count above holds its peer path too.)
        "TabMail/Services/AI/AIService.swift": ["process": 2],
        "TabMail/Views/RootView.swift": ["body": 12],
        // Fixed demo and screenshot text, and a contact suggestion (not AI text).
        "TabMail/Services/Demo/DemoSeed.swift": ["seedMessages": 9],
        "TabMail/App/ScreenshotMode.swift": ["seedIfNeeded": 3],
        "TabMail/Views/Settings/KeyboardFocusTestScene.swift": ["body": 3],
    ]

    /// Each declared function's or computed property's name and body range (characters), in code with comments and
    /// strings blanked.
    static func functions(in code: [Character]) -> [(name: String, body: Range<Int>)] {
        let text = String(code)
        let regex = try! NSRegularExpression(pattern: declaration)
        var found: [(name: String, body: Range<Int>)] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            guard let group = (1...3).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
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

    /// The reads in `source` whose innermost function handles no entries, counted by function.
    static func unhandledReads(in source: String) -> [String: Int] {
        guard source.range(of: fields, options: .regularExpression) != nil else { return [:] }
        let code = Fence.stripped(source)
        let text = String(code)
        let regex = try! NSRegularExpression(pattern: read)
        let declared = functions(in: code)
        var counts: [String: Int] = [:]
        for match in regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            let offset = Fence.characterOffset(match.range.location, in: text)
            let around = declared.filter { $0.body.contains(offset) }.min { $0.body.count < $1.body.count }
            if let around, helpers.contains(where: { String(code[around.body]).contains($0) }) { continue }
            counts[around?.name ?? "<top>", default: 0] += 1
        }
        return counts
    }

    static func violations(in sources: [String: String]) -> [String] {
        var found: [String] = []
        for path in Set(sources.keys).union(allowed.keys).sorted() {
            let counts = sources[path].map(unhandledReads) ?? [:]
            let listed = allowed[path] ?? [:]
            for function in Set(counts.keys).union(listed.keys).sorted() where counts[function] != listed[function] {
                found.append("\(path) \(function): \(counts[function] ?? 0) unhandled reads, \(listed[function] ?? 0) listed; \(mustHandle)")
            }
        }
        return found
    }

    @Test("Every read of stored AI text in the app and extension decodes, encodes or carries the entries, or is listed")
    func everyReadHandlesTheEntries() throws {
        let violations = Self.violations(in: try Fence.productSources())
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
    }

    @Test("A planted read shown bare fails the fence; the same read decoded passes")
    func plantedReadsAreCaught() throws {
        let sources = try Fence.productSources()
        let path = "TabMail/Services/Account/AccountManagerAI.swift"
        let source = try #require(sources[path])
        let plants = [
            ("func plantedShow(_ msg: MessageHeader) -> String? { msg.summaryBlurb }", true),
            ("func plantedReply(_ msg: MessageHeader) -> ReplyResult? { msg.suggestion }", true),
            ("func plantedShown(_ msg: MessageHeader) -> String? { msg.shown(msg.summaryBlurb) }", false),
            ("func plantedSent(_ msg: MessageHeader) -> PrivacyEncodedText { PrivacyEncodedText(text: msg.summaryTodos ?? \"\", values: msg.storedPrivacyValues) }", false),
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
