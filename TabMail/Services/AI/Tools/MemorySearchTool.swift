/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `memory_search` tool matching TB addon's `memory_search.js`.
/// v3: per-turn granularity. Each hit is a single chatHistory turn, ranked
/// independently by BM25 + vec. A session with three matching turns produces
/// three hits.
///
/// Backend: `MemoryIndex` hybrid FTS5 + sqlite-vec pipeline.
/// Registered in `ToolRegistry` at app startup.
struct MemorySearchTool: AgentTool, Sendable {
    let name = "memory_search"
    private let ctx: ToolContext

    init(context: ToolContext? = nil) {
        self.ctx = context ?? ToolContext()
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    /// Each hit's text goes to the round's recorder (`ToolInvocation.privacyRound`): its snippet as an excerpt of the
    /// turn, or with no snippet the turn cut at `memorySnippetMaxLength` UTF-16 units. A turn longer than the
    /// per-source size is withheld with the note. With no recorder the call throws and writes no turn text.
    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        guard let round = invocation.privacyRound else { throw PrivacyFilterError.noRecorder }
        let sources = round.engine.config.toolSources
        // No query (missing, empty or not a string) lists the most recent turns,
        // newest first, as TB's memory_search does.
        let query: String
        if case .string(let given) = arguments["query"] {
            // Trimmed once here, so the cache key and the search read the same query.
            query = given.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            query = ""
        }

        let pageIndex: Int
        if let p = arguments["page_index"]?.wholeNumber {
            pageIndex = max(1, p)
        } else if case .string(let s) = arguments["page_index"], let p = Int(s) {
            pageIndex = max(1, p)
        } else {
            pageIndex = 1
        }

        // Parse optional date filters (same helper as email_search uses).
        let fromDate = ToolFormatters.parseDate(arguments["from_date"])
        let toDate = ToolFormatters.parseDate(arguments["to_date"])
        let fromRaw: String? = {
            if case .string(let s) = arguments["from_date"] { return s }
            return nil
        }()
        let toRaw: String? = {
            if case .string(let s) = arguments["to_date"] { return s }
            return nil
        }()

        // TB parity: one fetch of the best matches, served in pages.
        let pageSize = SearchConfig.memorySearchPageSize
        let fetchLimit = SearchConfig.memorySearchMaxResults

        // Demo isolation (ADR-IOS-038): the mode is read once, and both the cache
        // and the index use that reading, so this search never serves or stores
        // the other mode's turns, even if demo mode starts or ends while it runs.
        let demoActive = DemoModeStore.isDemoActive
        // Per-user-turn cache keyed on normalized args (matches TB memory_search.js:27-30).
        // The query is searched restored; the ids its model form holds are searched too, as the add-on's tool does: a turn
        // keeps a hidden value as its id, or plain where the user typed it. Only a restored call forwards that form.
        let ids: [String]
        if case .string(let modelForm)? = invocation.forwardedArguments?["query"] {
            ids = MemoryStoredText.modelFormIds(modelForm, patterns: round.engine.restore.check.patterns)
        } else {
            ids = []
        }
        let cacheKey = MemorySearchCache.makeKey(query: query, ids: ids, fromDate: fromRaw, toDate: toRaw, demoActive: demoActive)
        BackgroundSyncLogger.logDebug("[MemorySearchTool] ENTER q len=\(query.count) page=\(pageIndex) fromRaw len=\(fromRaw?.count ?? 0) toRaw len=\(toRaw?.count ?? 0) fromDate=\(fromDate.map { "\($0)" } ?? "nil") toDate=\(toDate.map { "\($0)" } ?? "nil") fetchLimit=\(fetchLimit)")
        var hits: [MemoryHit]
        // Read before the lookup: a reset after this (a new turn) refuses this search's hits.
        let cacheGeneration = await MemorySearchCache.shared.generation
        if let cached = await MemorySearchCache.shared.get(cacheKey) {
            hits = cached
            BackgroundSyncLogger.logDebug("[MemorySearchTool] CACHE HIT key len=\(cacheKey.count) hits=\(hits.count)")
        } else {
            let fromMs = fromDate.map { Int64($0.timeIntervalSince1970 * 1000) }
            // Date-only "YYYY-MM-DD" → end-of-day inclusive. Without this,
            // `to_date=2026-04-30` would clip the range at midnight April 30
            // (= end of April 29) and silently drop everything actually on
            // April 30. Mirrors EmailSearchTool's handling.
            let toMs: Int64? = toDate.map { date in
                let ms = Int64(date.timeIntervalSince1970 * 1000)
                if let raw = toRaw, raw.count <= 10 {
                    return ms + 86_400_000 - 1
                }
                return ms
            }
            hits = await MemoryIndex.shared.search(
                query: query,
                ids: ids,
                fromMs: fromMs,
                toMs: toMs,
                limit: fetchLimit,
                demoActive: demoActive
            )
            BackgroundSyncLogger.logDebug("[MemorySearchTool] CACHE MISS — MemoryIndex.search returned \(hits.count) hits")
            await MemorySearchCache.shared.set(cacheKey, hits, generation: cacheGeneration)
        }

        if hits.isEmpty {
            BackgroundSyncLogger.logDebug("[MemorySearchTool] EMPTY result q len=\(query.count) fromRaw len=\(fromRaw?.count ?? 0) toRaw len=\(toRaw?.count ?? 0) fromDate=\(fromDate.map { "\($0)" } ?? "nil") toDate=\(toDate.map { "\($0)" } ?? "nil")")
            return #"{"results": "No relevant memories found for this query.", "page": 1, "totalPages": 1, "pageCount": 0, "totalItems": 0}"#
        }

        // Paginate.
        let totalPages = max(1, (hits.count + pageSize - 1) / pageSize)
        let safePage = min(max(pageIndex - 1, 0), totalPages - 1)
        let start = safePage * pageSize
        let end = min(start + pageSize, hits.count)
        let slice = Array(hits[start..<end])

        // Format per-turn results. Role tag (USER / AGENT) + timestamp + snippet.
        //
        // IMPORTANT: explicit `String` annotations on both the outer binding AND the
        // closure return type. GRDB's `SQL` conforms to ExpressibleByStringInterpolation,
        // and Swift's inference for `"\(...)"` interpolation can resolve to `SQL` instead
        // of `String` in any file where GRDB is reachable through imports. Without these
        // annotations the closure ends up typed `(Int, MemoryHit) -> SQL`, `formatted`
        // becomes `SQL`, and `ToolJSON.bridgeValue`'s `String` case fails to match —
        // falling through to `"\(value)" as NSString`, which stringifies the SQL value
        // as `"SQL(elements: [GRDB.SQL.Element.expression(...)])"` in the tool output.
        // Caught by `logmain.log` on 2026-04-22. Sibling fix in `MemoryReadTool.swift`.
        let stored = await MemoryStoredText.values(for: slice)
        let formatted: String = slice.enumerated().map { idx, hit -> String in
            let globalIdx = start + idx + 1
            let dateStr = ToolFormatters.formatDateMs(Double(hit.dateMs))
            let roleTag: String = hit.role == "user" ? "USER" : "AGENT"
            // The marked snippet goes to the round's recorder, aligned with its row, with the row's entries; the filter
            // deletes the marks. A row with entries and no snippet goes as an excerpt of its start (a cut carries no
            // entries), as the add-on sends the helper's cut.
            let values = stored[hit.chatHistoryId] ?? .empty
            let marks = SearchConfig.snippetExcerptMarks
            let snippetText: String
            if hit.content.utf16.count > sources.excerptSourceMaximumUnits {
                snippetText = sources.notes.excerptWithheld
            } else if !hit.snippet.isEmpty {
                snippetText = round.recorder.excerpt(hit.snippet, sources: [hit.content], marks: marks,
                                                     withheld: sources.notes.excerptWithheld, values: values)
            } else if values.isEmpty {
                snippetText = round.recorder.cut(hit.content, limit: SearchConfig.memorySnippetMaxLength, keepingEnd: false)
            } else {
                snippetText = round.recorder.excerpt(Self.start(of: hit.content, marks: marks), sources: [hit.content], marks: marks,
                                                     withheld: sources.notes.excerptWithheld, values: values)
            }
            return "\(globalIdx). [timestamp: \(hit.dateMs)] \(dateStr) (\(roleTag))\n\(snippetText)"
        }.joined(separator: "\n\n")

        let hint = "Use memory_read with a timestamp value to retrieve the full conversation context (±N turns from that timestamp)."
        BackgroundSyncLogger.logDebug("[MemorySearchTool] Returning page \(safePage + 1) of \(totalPages) (totalItems=\(hits.count))")

        var resultDict: [String: Any] = [
            "results": formatted,
            "page": safePage + 1,
            "totalPages": totalPages,
            "totalItems": hits.count,
            "hint": hint,
        ]

        if safePage + 1 < totalPages {
            resultDict["comment"] = "There are more pages of results. To get the next page, call this tool again with page_index: \(safePage + 2)"
        }

        return ToolJSON.string(from: resultDict)
    }

    /// `content`'s first `memorySnippetMaxLength` UTF-16 units, never splitting a character's scalars, with the ellipsis
    /// mark when it is cut: an excerpt the filter aligns with its row, moving its edge out of a token.
    static func start(of content: String, marks: PrivacyRequestFilter.ExcerptMarks) -> String {
        guard content.utf16.count > SearchConfig.memorySnippetMaxLength else { return content }
        var units = 0
        var end = content.unicodeScalars.startIndex
        for index in content.unicodeScalars.indices {
            let width = content.unicodeScalars[index].utf16.count
            guard units + width <= SearchConfig.memorySnippetMaxLength else { break }
            units += width
            end = content.unicodeScalars.index(after: index)
        }
        return String(content.unicodeScalars[..<end]) + String(marks.ellipsis)
    }
}
