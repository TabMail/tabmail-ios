/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Debug log lines carry names, ids, operations and lengths, never the text a
/// user or a model wrote: no subject, recipient, body, query, reminder, KB
/// statement, instruction, reply, response or request body. Debug logs are
/// exported with a bug report, so text there leaves the device.
///
/// This fence reads the sources of the code that handles that text (the AI
/// services and tools, search, the providers, the views, the view models, and
/// the outbox, sync, calendar-import and HTTP files in `scopeFiles`) and checks
/// every interpolation in every log call:
///
/// 1. A preview (`.prefix(n)` / `.suffix(n)`) is refused unless it shortens an id.
/// 2. A value named like text (`subject`, `query`, `body` …) is refused unless it
///    is reduced to a length, a count, an emptiness or a nil check.
///
/// 3. A local bound to such a value (`let head = text.prefix(80)`) is text too,
///    in the file that binds it, and so is a local bound to that local.
///
/// 4. A JavaScript log line in a view's script (`_log(…)`, `dl(…)`, `il(…)`,
///    `consoleLog.postMessage(…)`) logs no page text: no `JSON.stringify`, and
///    `innerText`, `textContent`, `innerHTML` and `outerHTML` only by length,
///    read there or in a `var` the line logs (as bound last above it), and a
///    link or image URL only by its origin.
///
/// What it cannot see, so review still must: text passed through a helper of
/// its own that wraps a log call, a URL inside sender markup a script logs
/// (an inline style or CSS rule) or `safeURL`'s reviewed host and path, text
/// held in a stored property or a list under a neutral name, and calls outside the scope below. A false positive
/// goes in `allowed` with its reason, by file and call text; an entry exempts
/// the whole call, so keep its text specific to that one line.
@Suite("Debug logs carry no user or model text")
struct DebugLogsNoUserTextFenceTests {

    /// Folders and files the fence reads, relative to the repository root.
    static let scopeFolders = [
        "TabMail/Services/AI/",
        "TabMail/Services/Search/",
        "TabMail/Providers/",
        "TabMail/Views/",
        "TabMail/ViewModels/",
    ]
    static let scopeFiles: Set<String> = [
        "TabMail/Services/BackendClient.swift",
        "TabMail/Services/TabMailAuthService.swift",
        "TabMail/Services/ActionPatchApplier.swift",
        "TabMail/Services/Account/AccountManagerAI.swift",
        "TabMail/Services/Account/AccountManagerOutbox.swift",
        "TabMail/Services/ICSCalendarImporter.swift",
        "TabMail/Services/StuckMessageDiagnostics.swift",
        "TabMail/Services/Sync/BodyFetchProcessor.swift",
        "TabMail/Services/Sync/SyncEngineFullSync.swift",
        sharedHTTPClient,
    ]
    /// Compiled into the app and the notification service, so outside the app's own folder.
    static let sharedHTTPClient = "Shared/HTTP/HTTPClient.swift"

    /// Every log sink a line can reach.
    static let callPattern = try! NSRegularExpression(
        pattern: #"(?<![\w.])(?:(?:BackgroundSyncLogger|DeviceSyncLogger|AuthDiagnostics)\.\w+|logDebug|print|NSLog)\("#)

    /// Names that hold text a user or a model wrote.
    static let textNames: Set<String> = [
        "subject", "currentSubject", "replySubject", "relatedSubject", "generatedSubject",
        "body", "bodyText", "bodyStr", "bodyPreview", "generatedBody", "explicitBody", "currentBody",
        "respStr", "capRespStr", "raw", "jsonStr", "jsonString",
        "text", "userText", "userMessage", "textMessage", "cleaned", "preview", "snippet",
        "query", "trimmed", "ftsQuery", "ftsMatchArg", "phrase",
        "statement", "content", "normalizedContent", "normalizedContentForComparison", "kbText",
        "instruction", "instructions", "compositionPrompt",
        "reply", "assistant", "assistantText", "output", "patchText",
        "summary", "blurb", "todos", "summaryBlurb", "summaryTodos",
        "title", "description", "displayname", "location", "entry", "matches", "replacement",
        "to", "cc", "bcc", "from", "recipients", "recipientsFormatted",
        "relatedFrom", "relatedTo", "relatedCc", "givenName", "familyName", "fromAddress", "userName",
        "head", "removedLine", "args",
        "processed", "replyText", "newSubject", "newBody", "editHistoryJSON", "html", "chunk", "bodyTag",
        // A thread id without the provider's own id is built from the subject
        // (`ThreadUtils.computeSubjectThreadId`), so it counts as text. `computedThreadId` never is:
        // it is a provider's thread id, a Message-ID or a row id.
        "threadId", "tid",
    ]

    /// Script variables that hold page text: the quote detector's text and lines.
    static let jsTextNames: Set<String> = ["_dt", "dt", "trimmed", "nextLine", "lines"]

    /// `let name = value` and `var name = value`, one line.
    static let binding = try! NSRegularExpression(
        pattern: #"\b(?:let|var)\s+(\w+)\s*(?::[^=\n]+)?=\s*([^\n]+)"#)

    /// An interpolation whose name says it is an id is not text; `threadId` is
    /// (see `textNames`).
    static let idName = try! NSRegularExpression(
        pattern: #"^(?!threadId$)(?:\w*(?:Id|ID|Ids|IDs|Uid|UID|Sid)|id|ids|uid|uuid|sid|rid|identifier|compoundKey|contentKey|oldKey|newKey)$"#)

    /// The parts of an expression reduced to a length, a count, an emptiness or
    /// a nil check. Only these parts are set aside: what is left must hold no
    /// text either (`relatedCc.isEmpty ? "(empty)" : relatedCc` still logs it).
    static let reduced = try! NSRegularExpression(
        pattern: #"\([^()]*\)\??\.(?:count|isEmpty)\b|[\w.?!\[\]"]+\.(?:count|isEmpty|\w+Count)\b|[\w.?!]+\s*[!=]=\s*nil\b|\bBool\([^()]*\)"#)

    /// Reviewed false positives: (file, text the call contains, reason).
    static let allowed: [(file: String, call: String, reason: String)] = [
        ("TabMail/Providers/IMAPProvider.swift", "a FETCH record carried no UID",
         "`from` and `to` are the UID bounds of the range"),
        ("TabMail/Providers/IMAPProvider.swift", "part.section.description",
         "a MIME section number such as 1.2"),
        ("TabMail/Providers/GmailProviderCatchUp.swift", "list stopped (",
         "`range.from` is a UID bound"),
        ("TabMail/Providers/ExchangeProviderCatchUp.swift", "listing failed (",
         "`range.from` is a UID bound"),
        ("TabMail/Providers/EmailProvider.swift", "synthetic placeholder ids leaked",
         "`synthetic` is a list of placeholder message ids"),
        ("TabMail/Providers/IMAPProvider.swift", "synthetic placeholder ids leaked",
         "`synthetic` is a list of placeholder message ids"),
        ("TabMail/Services/Search/MemoryIndex.swift", "pendingEmbeddingChatHistoryIds(limit=",
         "`preview` is the first chat-session ids"),
        ("TabMail/Services/Search/SearchIndex.swift", "FTS-only SQL:",
         "the SQL text only; every value is a bound argument"),
        ("TabMail/Services/BackendClient.swift", "key_prefix=",
         "a BYOK smoke test's key prefix: the provider's scheme plus at most a few characters, never the key"),
        ("TabMail/Views/Shared/AutoSizingHTMLView.swift", "body ContentKey changed",
         "`render` prints a content key's first 12 characters, an id"),
        ("TabMail/Views/Shared/AutoSizingHTMLView.swift", "fp=\\(fp)",
         "`fp` is four bytes of a SHA-256 digest of the page"),
        ("TabMail/Views/Inbox/InboxView.swift", "listSelectionBinding.set",
         "the old and new selected message ids"),
        ("TabMail/Views/Inbox/InboxView.swift", "toolbar.principal eval title=",
         "the inbox's title: a folder or account name"),
        ("TabMail/Views/Account/PlanPickerView.swift", "verify-purchase returned",
         "the backend's error reply to a purchase check: server text, no mail or chat"),
        ("TabMail/Providers/GmailProvider.swift", "saveDraft REQUEST:",
         "`draft.threadId` here is Gmail's own thread id: Gmail returns one for every message"),
        ("TabMail/Services/StuckMessageDiagnostics.swift", "(showing \\(rows.count)",
         "`title` is the sample's own label, a literal at each call"),
        ("TabMail/Services/StuckMessageDiagnostics.swift", "c.minD.prefix(10)",
         "a folder path and dates"),
        ("TabMail/Services/StuckMessageDiagnostics.swift", "c.path.prefix(30)",
         "a folder path"),
        ("TabMail/Services/Sync/SyncEngineFullSync.swift", "stale-check: local=",
         "up to five message ids from each side"),
    ]

    struct Finding: CustomStringConvertible {
        let file: String
        let line: Int
        let expression: String
        let why: String
        var description: String { "\(file):\(line): \\(\(expression)) \(why)" }
    }

    struct Call {
        let line: Int
        let text: String
        let interpolations: [String]
    }

    // MARK: - Lexer

    /// Every log call in `source`, with the text of the call and the string
    /// interpolations in its arguments. A call after `//` on its line is skipped.
    static func calls(in source: String) -> [Call] { lex(source).calls }

    /// The calls, and how many the lexer could not read to their closing `)`.
    static func lex(_ source: String) -> (calls: [Call], unparsed: Int) {
        var unparsed = 0
        let units = Array(source.utf16)
        let newline = UInt16(UInt8(ascii: "\n")), slash = UInt16(UInt8(ascii: "/"))
        var result: [Call] = []
        var line = 1, counted = 0
        for match in callPattern.matches(in: source, range: NSRange(location: 0, length: units.count)) {
            let callStart = match.range.location
            while counted < callStart { if units[counted] == newline { line += 1 }; counted += 1 }
            var lineStart = callStart
            while lineStart > 0, units[lineStart - 1] != newline { lineStart -= 1 }
            if lineStart + 1 < callStart, (lineStart..<(callStart - 1)).contains(where: { units[$0] == slash && units[$0 + 1] == slash }) {
                continue
            }
            guard let (end, interpolations) = scanArguments(units, from: callStart + match.range.length) else {
                unparsed += 1
                continue
            }
            result.append(Call(line: line, text: String(decoding: units[callStart..<end], as: UTF16.self),
                               interpolations: interpolations))
        }
        return (result, unparsed)
    }

    private enum Context {
        case code(depth: Int, interpolationStart: Int?)
        case string(multiline: Bool)
    }

    /// Walks a call's arguments from just after its `(` to the matching `)`,
    /// tracking string literals and `\( … )` interpolations inside them. Every
    /// character that matters here is ASCII, so UTF-16 units are enough.
    static func scanArguments(_ s: [UInt16], from start: Int) -> (end: Int, interpolations: [String])? {
        let quote = UInt16(UInt8(ascii: "\"")), backslash = UInt16(UInt8(ascii: "\\"))
        let open = UInt16(UInt8(ascii: "(")), close = UInt16(UInt8(ascii: ")")), newline = UInt16(UInt8(ascii: "\n"))
        var stack: [Context] = [.code(depth: 1, interpolationStart: nil)]
        var interpolations: [String] = []
        var i = start
        func at(_ k: Int) -> UInt16? { k < s.count ? s[k] : nil }
        while i < s.count, let top = stack.last {
            let c = s[i]
            switch top {
            case .code(let depth, let interpolationStart):
                if c == quote {
                    let multiline = at(i + 1) == quote && at(i + 2) == quote
                    stack.append(.string(multiline: multiline))
                    i += multiline ? 3 : 1
                    continue
                }
                if c == open { stack[stack.count - 1] = .code(depth: depth + 1, interpolationStart: interpolationStart) }
                if c == close {
                    if depth == 1 {
                        stack.removeLast()
                        if let interpolationStart {
                            interpolations.append(String(decoding: s[interpolationStart..<i], as: UTF16.self)
                                .trimmingCharacters(in: .whitespaces))
                        }
                        if stack.isEmpty { return (i + 1, interpolations) }
                    } else {
                        stack[stack.count - 1] = .code(depth: depth - 1, interpolationStart: interpolationStart)
                    }
                }
                i += 1
            case .string(let multiline):
                if c == backslash {
                    if at(i + 1) == open {
                        stack.append(.code(depth: 1, interpolationStart: i + 2))
                    }
                    i += 2
                    continue
                }
                if c == quote {
                    if !multiline { stack.removeLast(); i += 1; continue }
                    if at(i + 1) == quote && at(i + 2) == quote { stack.removeLast(); i += 3; continue }
                }
                if c == newline && !multiline { return nil }
                i += 1
            }
        }
        return nil
    }

    // MARK: - Rules

    /// Why `expression` would put text in a log line, or `nil` when it does not.
    static func violation(in expression: String, alsoText: Set<String> = []) -> String? {
        func words(_ text: String) -> [String] {
            text.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted)
                .filter { !$0.isEmpty }
        }
        func mentionsId(_ text: String) -> Bool {
            words(text).contains { idName.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }
        }
        if expression.contains(".prefix(") || expression.contains(".suffix(") {
            return mentionsId(expression) ? nil : "is a preview of text; log its length"
        }
        let rest = reduced.stringByReplacingMatches(
            in: expression, range: NSRange(location: 0, length: (expression as NSString).length), withTemplate: " ")
        if mentionsId(rest) { return nil }
        let components = words(rest)
        if let name = components.first(where: { textNames.contains($0) || alsoText.contains($0) }) {
            return "holds text (`\(name)`); log its length"
        }
        return nil
    }

    static func isAllowed(file: String, call: String) -> Bool {
        allowed.contains { $0.file == file && call.contains($0.call) }
    }

    static func inScope(_ relativePath: String) -> Bool {
        scopeFiles.contains(relativePath) || scopeFolders.contains { relativePath.hasPrefix($0) }
    }

    /// A bound value holds text when it is a preview, or when it starts with a
    /// text-named value that it does not reduce (`String(text.prefix(80))`,
    /// `[ftsQuery]`, `subject.trimmingCharacters(in: .whitespaces)`).
    static func holdsText(_ value: String, known: Set<String> = []) -> Bool {
        // A number made from text (`Int(desc.prefix(while: \.isNumber))`) is not text.
        if ["Int(", "Int64(", "Double("].contains(where: value.hasPrefix) { return false }
        guard let why = violation(in: value, alsoText: known) else { return false }
        if why.hasPrefix("is a preview") { return true }
        let lead = value.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted)
            .filter { !$0.isEmpty && !["try", "await", "String"].contains($0) }.first
        return lead.map { textNames.contains($0) || known.contains($0) } ?? false
    }

    /// Locals the file binds to a value that holds text, followed through any
    /// number of bindings (`let preview = html.prefix(9)`, then
    /// `let chunk = String(preview[…])`).
    static func textLocals(in source: String) -> Set<String> {
        let ns = source as NSString
        let bindings = binding.matches(in: source, range: NSRange(location: 0, length: ns.length)).map {
            (name: ns.substring(with: $0.range(at: 1)), value: ns.substring(with: $0.range(at: 2)))
        }
        var names: Set<String> = []
        while true {
            let before = names.count
            for (name, value) in bindings {
                // A count spread over several lines (`let opsCount = patchText…` then `.count`).
                if name.hasSuffix("Count") { continue }
                if !textNames.contains(name), holdsText(value, known: names) { names.insert(name) }
            }
            if names.count == before { return names }
        }
    }

    /// A JavaScript log call in a script a view injects: its start, up to its
    /// opening parenthesis. A helper's own `function dl(s)` is skipped.
    static let jsLogCall = try! NSRegularExpression(
        pattern: #"(?<![\w.$])(?<!function )(?:_log|dl|ll|gl|il|log)\(|consoleLog\.postMessage\("#)

    /// A DOM text read that is not reduced to its length
    /// (`(el.innerText || '').length` and `….trim().length` are lengths).
    static let jsTextRead = try! NSRegularExpression(
        pattern: #"\b(?:innerText|textContent|innerHTML|outerHTML)\b(?!(?:\s*\|\|\s*''\s*\))?(?:\.\w+\([^()]*\))*\.length\b)"#)

    /// A single-quoted JavaScript string.
    static let jsQuoted = try! NSRegularExpression(pattern: #"'(?:\\.|[^'\\\n])*'"#)

    /// A link or image URL read from the page.
    static let jsURLRead = try! NSRegularExpression(
        pattern: #"getAttribute\('(?:src|href|data-tmsrc|data-tmsrcset)'\)|\.currentSrc\b|(?<![\w$'])[A-Za-z_$][\w$]*\.(?:src|href)\b"#)

    /// The one way a script logs a link or image URL: its origin (the scheme
    /// alone for an opaque one), nothing for an empty URL.
    static let jsOriginOnly =
        "(function(r){if(!r)return '';try{var u=new URL(r,document.baseURI);return u.origin!=='null'?u.origin:u.protocol}catch(_){return ''}})"

    /// A `safeURL(…)` call: the image diagnostic's reviewed host-and-path form.
    static let jsSafeURLCall = try! NSRegularExpression(pattern: #"safeURL\((?:[^()]|\([^()]*\))*\)"#)

    /// `text` with every `safeURL(…)` call blanked.
    static func withoutSafeURL(_ text: String) -> String {
        jsSafeURLCall.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "''")
    }

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// `var name = value`, `let` and `const` too, to the end of the line.
    static let jsBinding = try! NSRegularExpression(pattern: #"\b(?:var|let|const)\s+([A-Za-z_$][\w$]*)\s*=\s*([^\n]+)"#)

    /// A name a statement uses as a value, not as a property, a call or a length.
    static let jsName = try! NSRegularExpression(pattern: #"(?<![\w.$])[A-Za-z_$][\w$]*(?![\w$])(?!\s*\()(?!\s*(?:\|\|\s*''\s*\)\s*)?\.length\b)"#)

    static func withoutQuoted(_ text: String) -> String {
        jsQuoted.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "''")
    }

    static func jsNames(in code: String) -> [String] {
        let ns = code as NSString
        return jsName.matches(in: code, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// The JavaScript log statements in `source`: each from its call to the
    /// parenthesis that closes it, quoted strings skipped, at most 800 characters.
    static func jsLogStatements(in source: String) -> [(offset: Int, line: Int, text: String)] {
        let ns = source as NSString
        let chars = Array(source.utf16)
        var statements: [(offset: Int, line: Int, text: String)] = []
        for match in jsLogCall.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            let open = match.range.location + match.range.length - 1
            var depth = 0, k = open, quote: UInt16? = nil
            let limit = min(chars.count, open + 800)
            while k < limit {
                let c = chars[k]
                if let q = quote {
                    if c == 0x5C { k += 1 } else if c == q { quote = nil }
                } else if c == 0x27 {
                    quote = c
                } else if c == 0x28 {
                    depth += 1
                } else if c == 0x29 {
                    depth -= 1
                    if depth == 0 { break }
                }
                k += 1
            }
            let text = ns.substring(with: NSRange(location: match.range.location, length: min(k + 1, chars.count) - match.range.location))
            let line = ns.substring(to: match.range.location).components(separatedBy: "\n").count
            statements.append((match.range.location, line, text))
        }
        return statements
    }

    /// The bindings of a source, in order: where each is, its name, its value
    /// with the quoted strings blanked.
    /// `list.push(value)`: the list then holds what was pushed. The value runs
    /// to the `);` that ends the push, across lines (an object literal pushed
    /// over several lines, as the blank-space audit does), at most 800 characters.
    static let jsPush = try! NSRegularExpression(pattern: #"\b([A-Za-z_$][\w$]*)\.push\(([\s\S]{1,800}?)\)\s*;"#)

    /// `function name(a, b)`: its parameters shadow any earlier binding of their names.
    static let jsParameters = try! NSRegularExpression(pattern: #"\bfunction\b[^(]*\(([^)]*)\)"#)

    /// Every binding in `source`, in order. A push into a list binds the list
    /// to what was pushed. A function parameter counts as a binding with no
    /// value, so a log helper's own `s` is not read as an earlier `var s`.
    static func jsBindings(in source: String) -> [(offset: Int, name: String, value: String, raw: String)] {
        let ns = source as NSString
        let all = NSRange(location: 0, length: ns.length)
        let variables = (jsBinding.matches(in: source, range: all) + jsPush.matches(in: source, range: all)).map {
            let raw = ns.substring(with: $0.range(at: 2))
            return ($0.range.location, ns.substring(with: $0.range(at: 1)), withoutQuoted(raw), raw)
        }
        let parameters = jsParameters.matches(in: source, range: all).flatMap { match in
            ns.substring(with: match.range(at: 1)).split(separator: ",").map {
                (match.range.location, $0.trimmingCharacters(in: .whitespaces), "", "")
            }
        }
        return (variables + parameters).sorted { $0.0 < $1.0 }
    }

    /// Whether `name`, as bound last before `offset`, holds page text: its value
    /// reads it unreduced, or reads a link or image URL other than through
    /// `jsOriginOnly`, or names a local that does (followed a few bindings back).
    /// The last binding above is the one in scope, near enough for a script's
    /// straight-line log code.
    static func jsHoldsText(
        _ name: String, before offset: Int, in bindings: [(offset: Int, name: String, value: String, raw: String)], depth: Int = 0
    ) -> Bool {
        guard depth < 4, let binding = bindings.last(where: { $0.name == name && $0.offset < offset }) else { return false }
        if matches(jsTextRead, binding.value) { return true }
        if matches(jsURLRead, binding.raw), !binding.raw.hasPrefix(jsOriginOnly) { return true }
        return jsNames(in: binding.value).contains { $0 != name && jsHoldsText($0, before: binding.offset, in: bindings, depth: depth + 1) }
    }

    /// Why a JavaScript log statement would put page text in a log line, or nil.
    static func jsViolation(
        in statement: String, at offset: Int = Int.max, bindings: [(offset: Int, name: String, value: String, raw: String)] = []
    ) -> String? {
        // The quoted labels (`' innerHTML='`) are the line's own words, not reads.
        let raw = withoutSafeURL(statement)
        let code = withoutQuoted(raw)
        if code.contains("JSON.stringify(") { return "logs a JSON copy of a value; log its length" }
        let ns = code as NSString
        if jsTextRead.firstMatch(in: code, range: NSRange(location: 0, length: ns.length)) != nil {
            return "logs page text; log its length"
        }
        if matches(jsURLRead, raw), !raw.contains(jsOriginOnly) {
            return "logs a link or image URL; log its origin"
        }
        if let name = jsNames(in: code).first(where: jsTextNames.contains) {
            return "logs `\(name)`, which holds page text; log its length"
        }
        if let name = jsNames(in: code).first(where: { jsHoldsText($0, before: offset, in: bindings) }) {
            return "logs `\(name)`, which holds page text; log its length"
        }
        return nil
    }

    static func scan(source: String, file: String) -> [Finding] {
        var findings: [Finding] = []
        let locals = textLocals(in: source)
        for call in calls(in: source) where !isAllowed(file: file, call: call.text) {
            for expression in call.interpolations {
                if let why = violation(in: expression, alsoText: locals) {
                    findings.append(Finding(file: file, line: call.line, expression: expression, why: why))
                }
            }
        }
        let bindings = jsBindings(in: source)
        for statement in jsLogStatements(in: source) {
            if let why = jsViolation(in: statement.text, at: statement.offset, bindings: bindings) {
                findings.append(Finding(file: file, line: statement.line, expression: statement.text, why: why))
            }
        }
        return findings
    }

    // MARK: - The fence

    @Test("No log call in the code that handles mail, chat or model text interpolates that text")
    func noLogCallCarriesText() throws {
        var files = try DiagnosticPrintGateTests.appTargetSources().filter { Self.inScope($0.relativePath) }
        let shared = DiagnosticPrintGateTests.repositoryRoot().appendingPathComponent(Self.sharedHTTPClient)
        files.append(.init(relativePath: Self.sharedHTTPClient, source: try String(contentsOf: shared, encoding: .utf8)))
        // Non-vacuous: the scope resolved and its log calls were read.
        #expect(files.count > 100, "only \(files.count) files in scope; the paths moved")
        let callCount = files.reduce(0) { $0 + Self.calls(in: $1.source).count }
        #expect(callCount > 500, "only \(callCount) log calls read; the lexer stopped matching")
        let jsCount = files.reduce(0) { $0 + Self.jsLogStatements(in: $1.source).count }
        #expect(jsCount > 50, "only \(jsCount) JavaScript log statements read; the pattern stopped matching")
        let unparsed = files.reduce(0) { $0 + Self.lex($1.source).unparsed }
        #expect(unparsed == 0, "\(unparsed) log calls the lexer could not read, so it checked none of their values")
        for file in Self.scopeFiles {
            #expect(files.contains { $0.relativePath == file }, "\(file) is gone; update the scope")
        }
        let findings = files.flatMap { Self.scan(source: $0.source, file: $0.relativePath) }
        #expect(findings.isEmpty, "log calls that carry text:\n\(findings.map(\.description).joined(separator: "\n"))")
    }

    @Test("Every allowed entry still matches a call, so none outlives its line")
    func allowedEntriesStillMatch() throws {
        let files = try DiagnosticPrintGateTests.appTargetSources()
        for entry in Self.allowed {
            let source = files.first { $0.relativePath == entry.file }?.source ?? ""
            #expect(Self.calls(in: source).contains { $0.text.contains(entry.call) },
                    "allowed entry no longer matches a call: \(entry.file) \(entry.call)")
        }
    }

    /// The chat pill taps log the pill's id and the lengths of what it shows,
    /// never its title, subject or name: one read per kind of pill.
    @Test("A chat pill tap logs its id and lengths only")
    func pillTapsLogIdsAndLengths() throws {
        let files = try DiagnosticPrintGateTests.appTargetSources()
        let source = try #require(files.first { $0.relativePath == "TabMail/Views/Agent/MarkdownChatText.swift" }).source
        let taps = Self.calls(in: source).filter { $0.text.lowercased().contains("pill tapped:") }
        #expect(taps.count >= 4, "only \(taps.count) pill tap log calls read; the wording moved")
        for tap in taps {
            for expression in tap.interpolations where expression != "numericId" {
                #expect(expression.hasSuffix(".count"), "a pill tap logs `\(expression)`, not a length: \(tap.text)")
            }
        }
    }

    /// The main Google calendar's id is the account's address.
    @Test("No log line of the app names a calendar by its id")
    func calendarsAreNotNamed() throws {
        let files = try DiagnosticPrintGateTests.appTargetSources()
        let logged = files.flatMap { file in Self.calls(in: file.source).flatMap(\.interpolations).map { (file.relativePath, $0) } }
        #expect(logged.contains { $0.1 == "calendar.primary == true" }, "control: the tools' calendar lines are read")
        let ids = /\b(cal|calendar|\w+Cal|\w+Calendar)(\.id|Id)\b(?!\.count)/
        let named = logged.filter { $0.1.contains(ids) }
        #expect(named.isEmpty, "\(named)")
        // A failed request's error can quote its address, which holds that id.
        let raw = logged.filter { path, value in
            value == "error" && (path.hasPrefix("TabMail/Services/AI/Tools/Calendar") || path.hasPrefix("TabMail/Providers/GoogleCalendar"))
        }
        #expect(raw.isEmpty, "\(raw)")
        #expect(!logged.contains { $0.1 == "tzid" }, "an event's zone name, which its sender may have written, is logged")
    }

    /// A failed send's error names the refused recipient, and a failed calendar change's can name the calendar by its id,
    /// so their log lines read `textFreeSummary`.
    @Test("Every log line of a failed send or calendar change uses the error's log form, never the error itself")
    func failedSendsLogTheSummary() throws {
        let files = try DiagnosticPrintGateTests.appTargetSources()
        for (path, wording, count) in [
            ("TabMail/Services/Account/AccountManagerOutbox.swift", "Send failed for", 6),
            ("TabMail/Providers/IMAPProvider.swift", "SMTP send failed", 1),
            ("TabMail/Services/Account/AccountManagerCalendarQueue.swift", "Bad request for", 1),
            ("TabMail/Services/Account/AccountManagerCalendarQueue.swift", "Failed \\(opType)", 1),
            ("TabMail/Services/Account/AccountManagerCalendarSettle.swift", "Could not read", 2),
        ] {
            let source = try #require(files.first { $0.relativePath == path }).source
            let lines = Self.calls(in: source).filter { $0.text.contains(wording) }
            #expect(lines.count == count, "\(path): \(lines.count) `\(wording)` log calls, not \(count)")
            for line in lines {
                #expect(line.interpolations.contains("error.textFreeSummary") && !line.interpolations.contains("error"),
                        "\(path) logs the error itself: \(line.text)")
            }
        }
    }

    /// The extension's system log is written in every build, so it gets the address shortened (`NSELog.step`).
    @Test("Every extension log line with an account address names it to the log writer")
    func extensionLinesNameTheirAddress() throws {
        let folder = DiagnosticPrintGateTests.repositoryRoot().appendingPathComponent("TabMailNotificationService")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        var withAddress = 0
        for name in names {
            let source = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            for line in source.components(separatedBy: "\n") where line.contains("NSELog.") {
                let lowered = line.lowercased()
                guard ["\\(accountemail", "\\(email", "\\(username", "\\(useremail"].contains(where: lowered.contains) else { continue }
                withAddress += 1
                #expect(line.contains("NSELog.step(") && line.contains(", account: accountEmail)"), "\(name): \(line)")
            }
        }
        #expect(withAddress == 3, "\(withAddress) extension log lines carry an account address, not 3")
    }

    // MARK: - Controls: the rules catch what they must and pass what they may

    @Test("The fence flags text, previews and text-bearing names", arguments: [
        #"BackgroundSyncLogger.logDebug("[X] subject=\(subject)")"#,
        #"BackgroundSyncLogger.logDebug("[X] q='\(query.prefix(60))'")"#,
        #"BackgroundSyncLogger.logDebug("[X] \(msg.subject.prefix(40))")"#,
        #"BackgroundSyncLogger.logDebug("[X] to=\(draft.to)")"#,
        #"BackgroundSyncLogger.logDebug("[X] reply: \(response.assistant ?? "nil")")"#,
        #"BackgroundSyncLogger.logDebug("[X] key=\(cacheKey.prefix(120))")"#,
        #"BackgroundSyncLogger.log("[X] (\(n)) \(text)")"#,
        #"logDebug("[X] \(String(data: data, encoding: .utf8)?.prefix(500) ?? "nil")")"#,
        #"print("[X] \(cal.summary ?? "?")")"#,
        "BackgroundSyncLogger.logDebug(\"\"\"\n  [X] \\(body)\n  \"\"\")",
        #"BackgroundSyncLogger.logDebug("[X] tail=\(jsonStr.suffix(500))")"#,
        #"BackgroundSyncLogger.logDebug("[X] related_cc=\(relatedCc.isEmpty ? "(empty)" : relatedCc)")"#,
        #"BackgroundSyncLogger.logDebug("[X] fromAddress=\(fromAddress)")"#,
        #"BackgroundSyncLogger.logDebug("[X] threadId=\(msg.threadId ?? "nil")")"#,
        #"BackgroundSyncLogger.logDebug("[X] probe(\(tid))")"#,
        #"BackgroundSyncLogger.logDebug("[X] \(subject.count > 0 ? subject : "none")")"#,
        "let opening = String(text.prefix(80))\nBackgroundSyncLogger.logDebug(\"[X] head=\\(opening)\")",
        "let line = reply.trimmingCharacters(in: .whitespaces)\nBackgroundSyncLogger.logDebug(\"[X] \\(line)\")",
        "let terms = [query]\nBackgroundSyncLogger.logDebug(\"[X] \\(terms)\")",
        "let opening = String(html.prefix(2400))\nlet piece = String(opening[a..<b])\nBackgroundSyncLogger.logDebug(\"[X] \\(piece)\")",
        "func b() {\n  let piece = String(opening[a..<b])\n  BackgroundSyncLogger.logDebug(\"[X] \\(piece)\")\n}\nfunc a() {\n  let opening = String(html.prefix(2400))\n}",
        #"BackgroundSyncLogger.logDebug("[X] \(replyText)")"#,
        "_log('[X] text: ' + JSON.stringify(dt));",
        "dl('[X] ' + el.tagName + ' \"' + (el.innerText || '').slice(0, 12) + '\"');",
        "dl('[X] ' + el.tagName\n    + ' \"' + (el.innerText || '').slice(0, 18) + '\"');",
        "window.webkit.messageHandlers.consoleLog.postMessage('[X] html=' + body.innerHTML.substring(0, 500));",
        "log('  culprit: ' + (culprit.outerHTML || '').substring(0, 300));",
        "dl((a ? 'x' : 'y') + ' \"' + (el.innerText || '').slice(0, 18) + '\"');",
        "var txt = (el.innerText || '').substring(0, 40);\nwindow.webkit.messageHandlers.consoleLog.postMessage('[X] text=\"' + txt + '\"');",
        "var head = (body.innerText || '').trim();\nvar part = head.slice(0, 9);\n_log('[X] ' + part);",
        "_log('[X] Line ' + di + ': ' + dt);",
        "_log('[X] candidate: ' + trimmed + ' | next: ' + nextLine);",
        "var src = (img.getAttribute('src') || '').substring(0, 120);\nwindow.webkit.messageHandlers.consoleLog.postMessage('[X] src=' + src);",
        "var href = (a.getAttribute('href') || '').substring(0, 80);\nll('[X] href=' + href);",
        "log('skip ' + (img.currentSrc || img.src || '').slice(-48));",
        "var src = img.getAttribute('src') || '';\nll('[X] src=' + src);",
        "var txt = (el.innerText || '').trim();\nbigEmpty.push({tag: el.tagName, txt: JSON.stringify(txt)});\nvar e = bigEmpty[0];\n_log('[X] EMPTY ' + e.tag + ' text=' + e.txt);",
        "var txt = (el.innerText || '').trim();\nbigEmpty.push({\n    tag: el.tagName,\n    txt: JSON.stringify(txt)\n});\nvar e = bigEmpty[0];\nwindow.webkit.messageHandlers.consoleLog.postMessage(\n    '[X] EMPTY <' + e.tag + '> text=' + e.txt\n);",
        "var src = (function(r){if(!r)return '';try{var u=new URL(r,document.baseURI);return u.origin!=='null'?u.href:u.protocol}catch(_){return ''}})(img.getAttribute('src') || '');\nll('[X] src=' + src);",
        "gl('[X] ' + JSON.stringify(t));",
        "il('[X] ' + el.innerText);",
        #"BackgroundSyncLogger.logDebug("[X] bodyTag='\(bodyTag)'")"#,
        #"BackgroundSyncLogger.logDebug("[X]   userName=\(userName), kbLen=\(kbText.text.count)")"#,
        #"BackgroundSyncLogger.logDebug("[X]   user_name=\(userName)")"#,
        #"BackgroundSyncLogger.logDebug("[X] Skipping: \(resp.properties["displayname"] ?? resp.href)")"#,
    ])
    func flagsText(line: String) {
        #expect(!Self.scan(source: line, file: "control.swift").isEmpty, "not flagged: \(line)")
    }

    @Test("The fence passes ids, lengths, counts and operations", arguments: [
        #"BackgroundSyncLogger.logDebug("[X] subjectLen=\(subject.count) to=\(draft.to.count)")"#,
        #"BackgroundSyncLogger.logDebug("[X] id=\(realId.prefix(30)) messageId=\(messageId)")"#,
        #"BackgroundSyncLogger.logDebug("[X] (len=\(response.assistant?.count ?? 0)) empty=\(text.isEmpty)")"#,
        #"BackgroundSyncLogger.logDebug("[X] request=\(composeRequest != nil) url=\(Bool(url))")"#,
        #"BackgroundSyncLogger.logDebug("[X] \(mode.rawValue) failed: \(error)")"#,
        #"BackgroundSyncLogger.logDebug("[X] \(fromDate.map { "\($0)" } ?? "nil") (\(n) items)")"#,
        "// BackgroundSyncLogger.logDebug(\"[X] \\(subject)\")",
        "let limit = Int(desc.prefix(while: \\.isNumber))\nBackgroundSyncLogger.logDebug(\"[X] \\(limit)\")",
        "let n = subject.count\nBackgroundSyncLogger.logDebug(\"[X] \\(n)\")",
        #"BackgroundSyncLogger.logDebug("[X] attachments=\(content.attachmentCount)")"#,
        #"BackgroundSyncLogger.logDebug("[X] adopt id=\(rid.prefix(40)) threadIdLen=\(tid.count) ctid=\(r.computedThreadId)")"#,
        #"BackgroundSyncLogger.logDebug("[X] raw=\((messagePayload["raw"] as? String)?.count ?? 0) n=\(contact.givenName.count + contact.familyName.count)")"#,
        #"BackgroundSyncLogger.logDebug("[X] subjectLen=\((newSubject?.count).map(String.init) ?? "nil")")"#,
        "_log('[X] len=' + (el.innerText || '').length + ' html=' + body.innerHTML.length);",
        "dl('[X] text=' + ((el.textContent || '').replace(/\\u00a0/g, ' ').trim().length > 0 ? 1 : 0));",
        "window.webkit.messageHandlers.consoleLog.postMessage('[X] (found) n=' + n);",
        "window.webkit.messageHandlers.consoleLog.postMessage('[X] innerHTML=' + c.innerHTML.length);",
        "var txt = (c.innerText || '').length;\n_log('[X] text=' + txt);",
        "var txt = (el.innerText || '').trim();\n_log('[X] len=' + txt.length);",
        "var txt = (el.innerText || '').trim();\nuse(txt);\nvar txt = (c.innerText || '').length;\n_log('[X] n=' + txt);",
        "function dl(s) { try { window.webkit.messageHandlers.consoleLog.postMessage('[X] ' + s); } catch(_) {} }",
        "var txt = (el.innerText || '').trim();\nbigEmpty.push({tag: el.tagName, txtLen: txt.length});\nvar e = bigEmpty[0];\n_log('[X] EMPTY ' + e.tag + ' textLen=' + e.txtLen);",
        "var s = im.getAttribute('data-tmsrc');\nfunction il(s){try{window.webkit.messageHandlers.consoleLog.postMessage('[X] '+s);}catch(_){}}",
        "_log('[X] Line ' + di + ': len=' + dt.length + ' total=' + lines.length);",
        "_log('[X] next len=' + (nextLine || '').length);",
        "var src = (function(r){if(!r)return '';try{var u=new URL(r,document.baseURI);return u.origin!=='null'?u.origin:u.protocol}catch(_){return ''}})(img.getAttribute('src') || '');\nll('[X] src=' + src);",
        "var raw = image.getAttribute('src');\nlog('[X] url=' + safeURL(raw));",
        "gl('[X] n=' + n);",
        "il('[X] w=' + el.offsetWidth);",
        "log('[X] url=' + safeURL(img.getAttribute('src')));",
    ])
    func passesShape(line: String) {
        #expect(Self.scan(source: line, file: "control.swift").isEmpty, "flagged: \(line)")
    }

    @Test("The lexer reads every interpolation of a call, nested strings included")
    func lexerReadsInterpolations() {
        let calls = Self.calls(in: #"x(); BackgroundSyncLogger.logDebug("a (\(b.count)) \(c ?? "(") d=\(e)") ; y()"#)
        #expect(calls.count == 1)
        #expect(calls.first?.interpolations == ["b.count", #"c ?? "(""#, "e"])
    }
}
