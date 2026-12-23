/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Contacts

/// Detail info for an email pill popover (matches TB's tooltip on click).
struct EmailPillDetail: Identifiable {
    let id: Int // numericId
    let realId: String
    let subject: String
    let from: String
    let to: String
    let date: Date?
    let snippet: String?
}

/// Detail info for a contact pill popover (matches TB's contact tooltip).
struct ContactPillDetail: Identifiable {
    let id: Int // numericId
    let realId: String
    let name: String
    let emails: [String] // up to 4, matching TB
}

/// Attendee info for event pill popover.
struct EventPillAttendee: Identifiable {
    let email: String
    let name: String?
    let status: String // accepted, declined, tentative, needsAction
    var id: String { email }
}

/// Detail info for an event pill popover.
struct EventPillDetail: Identifiable {
    let id: Int // numericId
    let realId: String
    let title: String
    let startDate: Date?
    let endDate: Date?
    let isAllDay: Bool
    let location: String?
    /// The event's free-text notes/description (Google `description`, CalDAV
    /// `DESCRIPTION`, Exchange `body`). Carries Zoom/Meet links and agendas.
    /// Nil when the event has no notes.
    let notes: String?
    let attendees: [EventPillAttendee]
    let isRecurring: Bool
    /// The event's `RRULE:...` string when known. Used to render a human-friendly
    /// recurrence description (e.g. "Repeats weekly") in the popover. Nil when
    /// the event is non-recurring, or recurring but the master's rule wasn't
    /// available to the caller — in that case `isRecurring` still drives a
    /// generic "Recurring" badge.
    let recurrenceRule: String?
    let availability: String // "free" or "busy"
    let htmlLink: String?
    let calendarName: String?
    /// IANA identifier the event is stored in (e.g., "Asia/Seoul"). Nil when
    /// the event has no explicit timezone and floats in the user's local zone.
    let eventTimeZone: String?
}

/// Calendar provenance for a cached event — stores which account and calendar
/// an event belongs to so edit/delete tools can route to the correct provider.
struct EventCalendarInfo: Sendable {
    let accountId: String
    let calendarId: String
    let calendarName: String?
}

/// Detail info for a template pill popover (tap on `[📝 Name](tabmail://template/N)`).
/// Snapshot read live from `PromptStore` at tap time.
struct TemplatePillDetail: Identifiable, Sendable {
    let id: Int           // numericId
    let realId: String    // template UUID
    let name: String
    let instructionCount: Int
    let examplePreview: String?  // nil if exampleReply is empty
}

/// Compound event ID helper. Combines accountId and raw event ID into a single
/// string for collision-safe storage in idMap (persisted to GRDB).
/// Format: "accountId:rawEventId". CalDAV IDs contain `/` but not `:`, so `:` is safe.
enum CompoundEventId {
    static func make(accountId: String, eventId: String) -> String { "\(accountId):\(eventId)" }
    static func split(_ compoundId: String) -> (accountId: String, eventId: String)? {
        guard let idx = compoundId.firstIndex(of: ":") else { return nil }
        return (String(compoundId[..<idx]), String(compoundId[compoundId.index(after: idx)...]))
    }
}

/// Bidirectional translator between real MessageHeader.id strings
/// and simple numeric IDs for LLM interaction.
/// Matches TB addon's `idTranslator.js` architecture (ADR-IOS-008).
///
/// Features (matching TB):
/// - ID recycling via `freeIds` pool (freed IDs are reused before incrementing nextId)
/// - Reference counting per numeric ID (tracks which turns reference which IDs)
/// - Eviction cleanup (when turns are evicted, their referenced IDs are freed if refCount drops to 0)
/// - Isolated contexts for background sessions (separate instances, no cross-contamination)
/// - Merge from isolated sessions (remap conflicting IDs when merging back to main)
/// - Real ID remapping (when a message's real ID changes, e.g. folder move)
///
/// ID mappings are persisted to GRDB (`chatIdMapping` table, v12 migration) so pill
/// references in old chat sessions remain resolvable across app restarts.
actor ChatIdTranslator {
    static let shared = ChatIdTranslator()

    /// Config
    enum Config {
        static let emailPillMaxSubjectLength = 30
        /// Max number of ID mappings before triggering orphan sweep.
        /// Bounded to prevent unbounded memory growth during long sessions
        /// with many searches. Orphan IDs (refCount == 0) are evicted FIFO
        /// when this cap is reached.
        static let maxMappings = 500
        /// The highest number a saved turn may name and still raise `nextId` at the
        /// first load (#1886). Real numbers come from this counter, which starts at 1
        /// and recycles freed numbers, so they stay far below it; a larger number in a
        /// saved turn's text (a model reply can repeat any digits an email carries)
        /// would leave the counter no room to allocate.
        static let maxNamedNumericId = Int(Int32.max)
        /// Handed out for every new link while the stored mappings cannot be read. Real
        /// numbers start at 1, so this one names nothing: its link opens nothing and the
        /// tools answer "not found".
        static let unresolvableNumericId = 0
    }

    // Core bidirectional maps
    private var idMap: [Int: String] = [:]
    private var reverseMap: [String: Int] = [:]
    private var nextId = 1

    // ID recycling pool (matches TB's freeIds — freed IDs go here for reuse)
    private var freeIds: [Int] = []

    // Reference counting: numericId → number of turns that reference it (matches TB's refCounts)
    private var refCounts: [Int: Int] = [:]

    // Subject cache: avoids repeated synchronous GRDB reads on the main thread.
    // Populated on first resolve, invalidated on clearAll().
    private var subjectCache: [Int: String] = [:]

    // Event title cache: populated from tool output in processToolOutputForLLM.
    // Google Calendar events aren't in EventKit, so titles are extracted from tool output.
    private var eventTitleCache: [Int: String] = [:]

    // Template name cache: populated when template tools register numeric IDs.
    private var templateNameCache: [Int: String] = [:]

    // Event detail cache: keyed by compound ID "accountId:rawEventId", populated by calendar tools.
    // Used for event pill popovers — full structured data instead of parsing text output.
    private var eventDetailCache: [String: EventDetailCacheEntry] = [:]

    // Event calendar cache: keyed by compound ID "accountId:rawEventId".
    // Stores which account and calendar an event belongs to — used by edit/delete tools
    // to route to the correct provider without the LLM knowing about calendars.
    // Ephemeral, per-session (NOT persisted to GRDB).
    private var eventCalendarCache: [String: EventCalendarInfo] = [:]

    /// Internal cache entry for event details (keyed by realId, converted to EventPillDetail on resolve).
    /// Populated by calendar tools at action time and used to render the pill
    /// popover until the event has propagated to the provider's API. After that
    /// point, on cache miss we re-fetch live via `EventCalendarInfo` provenance.
    private struct EventDetailCacheEntry {
        let title: String
        let startDate: Date?
        let endDate: Date?
        let isAllDay: Bool
        let location: String?
        let notes: String?
        let attendees: [EventPillAttendee]
        let isRecurring: Bool
        let recurrenceRule: String?
        let availability: String
        let htmlLink: String?
        let eventTimeZone: String?
    }

    // processResponseForDisplay cache: same input text → same output.
    // Prevents duplicate DB-heavy processing when SwiftUI re-renders MarkdownChatText.
    private var displayCache: [String: String] = [:]

    private var lastAccessed = Date()

    // Lazy-load persisted ID mappings on first use (GRDB v12 chatIdMapping table).
    private var hasLoadedFromDB = false

    /// Load persisted ID mappings from GRDB. Called lazily on first `toNumericId` access.
    /// Synchronous GRDB read — safe inside actor isolation.
    ///
    /// The saved chat turns are read in the same transaction and their references
    /// counted (TB counts them at startup, `buildRefCounts`), so after a relaunch a
    /// number a saved turn names is not freed as an orphan, and `nextId`
    /// starts above the highest number any saved turn names, even one whose stored
    /// row is gone, so it is never handed to another email (#1886). Once per
    /// process, at the translator's first use (`chatTurn` is capped by
    /// `ChatStore.enforceTurnBudgets`); nothing on app launch. Unlike `buildRefCounts`
    /// the load frees nothing and deletes no row: a stored number no saved turn names
    /// stays until the sweep at `Config.maxMappings` frees it, as before.
    ///
    /// Returns whether the stored mappings are loaded. A failed read leaves the translator
    /// unloaded, so the next use reads again; until then no number is allocated and no row
    /// written, because the numbers already in use are not known (#1894).
    @discardableResult
    private func ensureLoadedFromDB() -> Bool {
        guard !hasLoadedFromDB else { return true }
        do {
            let (rows, savedTurns) = try AppDatabase.dbPool.read { db in
                (try Row.fetchAll(db, sql: "SELECT numericId, realId FROM chatIdMapping"),
                 try ChatTurn.fetchAll(db))
            }
            for row in rows {
                let numericId: Int = row["numericId"]
                let realId: String = row["realId"]
                idMap[numericId] = realId
                reverseMap[realId] = numericId
                nextId = max(nextId, numericId + 1)
            }
            hasLoadedFromDB = true
            refCounts = Self.countRefs(in: savedTurns)
            if let highestNamed = refCounts.keys.filter({ $0 <= Config.maxNamedNumericId }).max() {
                nextId = max(nextId, highestNamed + 1)
            }
            if !idMap.isEmpty || !refCounts.isEmpty {
                BackgroundSyncLogger.logDebug("[ChatIdTranslator] Loaded \(idMap.count) persisted ID mappings, \(refCounts.count) named by \(savedTurns.count) saved turns, nextId=\(nextId)")
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to load persisted ID mappings: \(error)")
        }
        return hasLoadedFromDB
    }

    /// The first load, run before a chat turn is saved. The save can evict older turns, whose
    /// references `cleanupEvictedIds` then subtracts: a load that read the turns after the
    /// save never counted them, and the subtraction would free a number a saved turn still
    /// names (#1900). It is the once-per-process load, only earlier in the same send.
    func loadBeforeSavingTurn() {
        ensureLoadedFromDB()
    }

    /// Persist a single ID mapping to GRDB.
    private func persistMapping(numericId: Int, realId: String) {
        do {
            try AppDatabase.dbPool.write { db in
                try db.execute(
                    sql: "INSERT OR REPLACE INTO chatIdMapping (numericId, realId) VALUES (?, ?)",
                    arguments: [numericId, realId]
                )
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to persist mapping \(numericId) → \(realId): \(error)")
        }
    }

    /// Delete ID mappings from GRDB.
    private func deletePersistedMappings(_ numericIds: [Int]) {
        guard !numericIds.isEmpty else { return }
        do {
            try AppDatabase.dbPool.write { db in
                let placeholders = numericIds.map { _ in "?" }.joined(separator: ",")
                try db.execute(
                    sql: "DELETE FROM chatIdMapping WHERE numericId IN (\(placeholders))",
                    arguments: StatementArguments(numericIds)
                )
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to delete \(numericIds.count) persisted mappings: \(error)")
        }
    }

    /// Delete each stored mapping only while it still names the id memory had for it.
    /// A move that dropped a row without proof rewrites its stored pill to a stand-in
    /// (`retireStoredMappings`) before the outside-stores lane updates memory, so in that
    /// window memory still holds the live address. Deleting by number alone would erase
    /// the stand-in, and after a relaunch `ensureLoadedFromDB` could hand that number to
    /// another message; matching the address keeps the stand-in and its slot.
    private func deletePersistedMappingsStillNaming(_ mappings: [Int: String]) {
        guard !mappings.isEmpty else { return }
        do {
            try AppDatabase.dbPool.write { db in
                for (numericId, realId) in mappings {
                    try db.execute(
                        sql: "DELETE FROM chatIdMapping WHERE numericId = ? AND realId = ?",
                        arguments: [numericId, realId]
                    )
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to delete \(mappings.count) persisted mappings: \(error)")
        }
    }

    // MARK: - Core Translation

    /// Assign or reuse a numeric ID for a real MessageHeader.id.
    /// Prefers recycled IDs from freeIds pool (matches TB's freeIds.pop()).
    /// Triggers orphan sweep when map exceeds `Config.maxMappings`.
    ///
    /// Matches TB's `toNumericId()`: if `realId` is already a pure numeric string,
    /// returns it as-is (identity, no mapping created). This is a defensive guard —
    /// tool output should never contain pre-translated numeric IDs for ID fields.
    func toNumericId(_ realId: String) -> Int {
        let isLoaded = ensureLoadedFromDB()

        // TB parity: if realId is already numeric, return as-is (no mapping created).
        // This should never happen — tools should always output real IDs.
        if let asInt = Int(realId), realId == String(asInt) {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] WARNING: toNumericId called with numeric value '\(realId)' — returning as-is (bug upstream?)")
            return asInt
        }

        if let existing = reverseMap[realId] {
            lastAccessed = Date()
            return existing
        }

        guard isLoaded else {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Stored mappings unread: no number for a new link")
            return Config.unresolvableNumericId
        }

        // Sweep unreferenced orphans if map is at capacity
        if idMap.count >= Config.maxMappings {
            sweepOrphans()
        }

        // Allocate: prefer recycled ID from freeIds pool
        let numericId: Int
        if let recycled = freeIds.popLast() {
            numericId = recycled
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Reused free ID \(numericId) for: \(realId)")
        } else {
            numericId = nextId
            nextId += 1
        }

        idMap[numericId] = realId
        reverseMap[realId] = numericId
        persistMapping(numericId: numericId, realId: realId)
        lastAccessed = Date()
        return numericId
    }

    /// Look up real MessageHeader.id from numeric ID.
    func toRealId(_ numericId: Int) -> String? {
        ensureLoadedFromDB()
        lastAccessed = Date()
        return idMap[numericId]
    }

    // MARK: - Bounded Eviction

    /// Evict unreferenced (orphan) IDs when the map exceeds `Config.maxMappings`.
    /// Orphan IDs have refCount == 0 — they were registered by tool output
    /// but never referenced in the LLM's display response. Evicts lowest
    /// numeric IDs first (FIFO — lower IDs were allocated earlier).
    /// Also clears associated caches for evicted IDs.
    private func sweepOrphans() {
        // Collect unreferenced IDs, sorted ascending (FIFO: oldest allocated first)
        let orphans = idMap.keys.filter { (refCounts[$0] ?? 0) == 0 }.sorted()
        guard !orphans.isEmpty else {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] sweepOrphans: no orphans to evict (all \(idMap.count) IDs are referenced)")
            return
        }

        var evicted = 0
        var evictedRealIds: [String] = []
        for numericId in orphans {
            if let realId = idMap.removeValue(forKey: numericId) {
                reverseMap.removeValue(forKey: realId)
                freeIds.append(numericId)
                subjectCache.removeValue(forKey: numericId)
                eventTitleCache.removeValue(forKey: numericId)
                eventDetailCache.removeValue(forKey: realId)
                eventCalendarCache.removeValue(forKey: realId)
                evictedRealIds.append(realId)
                evicted += 1
            }
        }
        // Invalidate display cache since evicted IDs would produce stale results
        if evicted > 0 {
            displayCache.removeAll()
            deletePersistedMappings(orphans)
            deletePersistedEventCalendars(evictedRealIds)
        }
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] sweepOrphans: evicted \(evicted) orphan IDs, map now \(idMap.count), freeIds pool \(freeIds.count)")
    }

    // MARK: - Reference Counting (matches TB's registerTurnRefs / unregisterTurnRefs / collectTurnRefs)

    /// The entity link pattern `collectRefs` scans for. Built once: building it on every
    /// call cost about 7 ms per 25,000 characters, which the first load's scan of the saved
    /// turns pays (#1886). Matching reads it only (the `MarkdownChatText` patterns' form).
    nonisolated(unsafe) private static let entityRefPattern = /\[(Email|Contact|Event|Template)\]\((\d+(?::\d+)?)\)/
    /// The display form of the same link, `[📧 Subject](tabmail://email/N)`
    /// (`processResponseForDisplay`). An expired session's saved turns hold it in
    /// `content` (`ChatStore.dereferenceSessionTurns`), and their chips still
    /// resolve N, so it names N as much as `[Email](N)` does (#1886).
    nonisolated(unsafe) private static let displayRefPattern = /\]\(tabmail:\/\/(email|contact|event|template)\/(\d+)\)/

    /// Extract all numeric IDs referenced in text content.
    /// Pure function — scans for `[Email](N)`, `[Contact](N)`, and `[Event](N)` patterns,
    /// and their display form `](tabmail://email/N)` (`displayRefPattern`).
    /// Also handles compound IDs like `[Event](cal:evt)` — extracts all numeric parts.
    /// Matches TB's `collectTurnRefs()`.
    static func collectRefs(from text: String) -> Set<Int> {
        var refs = Set<Int>()
        for match in text.matches(of: entityRefPattern) {
            let idPart = String(match.2)
            if idPart.contains(":") {
                // Compound ID — extract all numeric parts
                for part in idPart.split(separator: ":") {
                    if let id = Int(part) { refs.insert(id) }
                }
            } else if let id = Int(idPart) {
                refs.insert(id)
            }
        }
        for match in text.matches(of: displayRefPattern) {
            if let id = Int(match.2) { refs.insert(id) }
        }
        return refs
    }

    /// Collect refs from a ChatTurn's relevant text fields.
    /// User turns: scans userMessage. Assistant turns: scans content and
    /// renderedContent. The display text keeps every raw link (converted to a
    /// chip, or left raw) and adds the chips it made from shorthands, so a turn
    /// gives the same set before and after `ChatStore.dereferenceSessionTurns`
    /// copies it into content: registration and eviction always agree (#1886).
    static func collectRefsFromTurn(_ turn: ChatTurn) -> [Int] {
        var allRefs = Set<Int>()
        if let userMessage = turn.userMessage {
            allRefs.formUnion(collectRefs(from: userMessage))
        }
        if turn.role == "assistant" && turn.type != "session_break" {
            allRefs.formUnion(collectRefs(from: turn.content))
            if let rendered = turn.renderedContent {
                allRefs.formUnion(collectRefs(from: rendered))
            }
        }
        return Array(allRefs)
    }

    /// Register refs for a newly created turn. Increments refCounts.
    /// Matches TB's `registerTurnRefs()`. Nothing to count while unloaded: the load counts
    /// the saved turns itself.
    func registerTurnRefs(_ refs: [Int]) {
        guard hasLoadedFromDB, !refs.isEmpty else { return }
        for id in refs {
            refCounts[id, default: 0] += 1
        }
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] Registered \(refs.count) refs: \(refs)")
    }

    /// Unregister refs for a removed/evicted turn. Decrements refCounts,
    /// frees IDs that drop to 0 (removed from idMap, added to freeIds pool).
    /// Matches TB's `unregisterTurnRefs()`.
    func unregisterTurnRefs(_ refs: [Int]) {
        guard !refs.isEmpty else { return }
        var freedIds: [Int] = []
        for id in refs {
            let current = refCounts[id, default: 0]
            if current <= 1 {
                refCounts.removeValue(forKey: id)
                if let realId = idMap.removeValue(forKey: id) {
                    reverseMap.removeValue(forKey: realId)
                    freeIds.append(id)
                    freedIds.append(id)
                }
            } else {
                refCounts[id] = current - 1
            }
        }
        if !freedIds.isEmpty {
            deletePersistedMappings(freedIds)
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] unregisterTurnRefs: freed \(freedIds.count) IDs, freeIds pool now \(freeIds.count)")
        }
    }

    /// Batch unregister refs for evicted turns. Matches TB's `cleanupEvictedIds()`. Nothing
    /// to subtract while unloaded: the load will not see the evicted turns.
    func cleanupEvictedIds(evictedTurns: [ChatTurn]) {
        guard hasLoadedFromDB else { return }
        var totalFreed = 0
        var freedIds: [Int] = []
        for turn in evictedTurns {
            let refs = Self.collectRefsFromTurn(turn)
            for id in refs {
                let current = refCounts[id, default: 0]
                if current <= 1 {
                    refCounts.removeValue(forKey: id)
                    if let realId = idMap.removeValue(forKey: id) {
                        reverseMap.removeValue(forKey: realId)
                        freeIds.append(id)
                        freedIds.append(id)
                        totalFreed += 1
                    }
                } else {
                    refCounts[id] = current - 1
                }
            }
        }
        if totalFreed > 0 {
            deletePersistedMappings(freedIds)
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] cleanupEvictedIds: freed \(totalFreed) IDs from \(evictedTurns.count) evicted turns, freeIds pool now \(freeIds.count)")
        }
    }

    /// How many of `turns` name each numeric ID (`collectRefsFromTurn`).
    static func countRefs(in turns: [ChatTurn]) -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for turn in turns {
            for id in collectRefsFromTurn(turn) {
                counts[id, default: 0] += 1
            }
        }
        return counts
    }

    /// Rebuild refCounts from all persisted turns. Sweeps orphan IDs.
    /// Called on startup/history load. Matches TB's `buildRefCounts()`.
    ///
    /// **Ordering note**: The `allTurns` array may not include turns inserted after it was loaded
    /// (e.g., a session_break inserted between loadTurns() and this call). This is safe because
    /// session_break turns have zero refs, and this actor serializes method calls so
    /// registerTurnRefs cannot interleave. Any IDs registered by concurrent registerTurnRefs
    /// calls are preserved because they queue behind this method in the actor mailbox.
    func buildRefCounts(allTurns: [ChatTurn]) {
        ensureLoadedFromDB()
        let newRefCounts = Self.countRefs(in: allTurns)

        // Sweep orphan IDs (in idMap but not referenced by any turn)
        var orphanCount = 0
        var orphanIds: [Int] = []
        for numericId in Array(idMap.keys) {
            if newRefCounts[numericId] == nil {
                if let realId = idMap.removeValue(forKey: numericId) {
                    reverseMap.removeValue(forKey: realId)
                    freeIds.append(numericId)
                    orphanIds.append(numericId)
                    orphanCount += 1
                }
            }
        }

        refCounts = newRefCounts
        if !orphanIds.isEmpty {
            deletePersistedMappings(orphanIds)
        }
        if !idMap.isEmpty || orphanCount > 0 {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] buildRefCounts: \(newRefCounts.count) IDs referenced, \(orphanCount) orphans freed, freeIds pool: \(freeIds.count)")
        }
    }

    // MARK: - Isolated Contexts (matches TB's createIsolatedContext)

    /// Create a new isolated translator for background sessions.
    /// Each headless session (proactive check-in, reply generation, etc.)
    /// should use its own translator to avoid cross-session contamination.
    /// Matches TB's `createIsolatedContext()`.
    static func createIsolated() -> ChatIdTranslator {
        ChatIdTranslator()
    }

    /// Get a copy of the current idMap (for merging).
    func getIdMap() -> [Int: String] {
        idMap
    }

    /// Merge mappings from an isolated translator into this one.
    /// Handles conflicts: if a headless numericId is already used for a different realId,
    /// assigns a new numericId and rewrites references in the message.
    /// Returns the message with numeric IDs remapped to this translator's namespace.
    /// Matches TB's `mergeIdMapFromHeadless()`.
    func mergeFromIsolated(_ isolatedMap: [Int: String], message: String) -> String {
        guard !isolatedMap.isEmpty else { return message }

        var remapTable: [Int: Int] = [:]

        for (headlessNumericId, realId) in isolatedMap {
            if let existingNumericId = reverseMap[realId] {
                // realId already mapped — reuse existing numeric ID
                remapTable[headlessNumericId] = existingNumericId
            } else if idMap[headlessNumericId] == nil {
                // No conflict — add directly with same numeric ID
                idMap[headlessNumericId] = realId
                reverseMap[realId] = headlessNumericId
                if headlessNumericId >= nextId {
                    nextId = headlessNumericId + 1
                }
                persistMapping(numericId: headlessNumericId, realId: realId)
                remapTable[headlessNumericId] = headlessNumericId
            } else {
                // Conflict: headlessNumericId already maps to a different realId
                let newNumericId: Int
                if let recycled = freeIds.popLast() {
                    newNumericId = recycled
                } else {
                    newNumericId = nextId
                    nextId += 1
                }
                idMap[newNumericId] = realId
                reverseMap[realId] = newNumericId
                persistMapping(numericId: newNumericId, realId: realId)
                remapTable[headlessNumericId] = newNumericId
            }
        }

        lastAccessed = Date()

        // Rewrite entity references in the message using the remap table
        let pattern = /\[(Email|Contact|Event|Template)\]\((\d+(?::\d+)?)\)/
        var result = message
        for match in Array(result.matches(of: pattern)).reversed() {
            let type = String(match.1)
            let idPart = String(match.2)

            if idPart.contains(":") {
                // Compound ID (e.g., calendar:event or addressbook:contact)
                let parts = idPart.split(separator: ":")
                let newParts = parts.map { p -> String in
                    if let oldNum = Int(p), let newNum = remapTable[oldNum] {
                        return String(newNum)
                    }
                    return String(p)
                }
                result.replaceSubrange(match.range, with: "[\(type)](\(newParts.joined(separator: ":")))")
            } else if let oldNum = Int(idPart), let newNum = remapTable[oldNum] {
                result.replaceSubrange(match.range, with: "[\(type)](\(newNum))")
            }
        }

        if DebugModeManager.isLoggingEnabled() {
            let remappedCount = remapTable.filter { $0.key != $0.value }.count
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] mergeFromIsolated: merged \(isolatedMap.count) entries, \(remappedCount) remapped, map now has \(idMap.count) entries")
        }
        return result
    }

    // MARK: - Remap

    /// Remap any numeric IDs pointing to oldRealId to point to newRealId.
    /// Used when a message's real ID changes (e.g., folder move changes the key).
    /// Matches TB's `remapUniqueId()`.
    func remapRealId(from oldRealId: String, to newRealId: String) -> Int {
        // A move can finish before any chat surface has asked the actor to resolve
        // a pill during this process. In that cold state the authoritative mapping
        // exists only in GRDB; consulting the empty in-memory reverseMap would turn
        // the remap into a false no-op and strand every persisted historical pill
        // at the old message address.
        ensureLoadedFromDB()
        guard let numericId = reverseMap.removeValue(forKey: oldRealId) else { return 0 }
        // The durable remap moves the pill only if the stored mapping still
        // names `oldRealId`. A move that dropped its row without proof of where
        // the message landed retires that mapping in its own write
        // (`retiredRealId`); an unconditional upsert here, between that write
        // and `retireMappings`, would bring the pill back bound to another
        // message. When the stored row says otherwise, memory adopts it.
        //
        // When another pill already names `newRealId` (`realId` is unique), the
        // pill is not merged into it: it is retired exactly like a pill of an
        // unproven move (greyed, a tap opens nothing), compare-and-swapped on
        // the old id like the move itself.
        let stored: (moved: Bool, realId: String?)
        do {
            stored = try AppDatabase.dbPool.write { db in
                let occupied = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM chatIdMapping WHERE realId = ? AND numericId != ?)
                    """, arguments: [newRealId, numericId]) ?? false
                if occupied {
                    let retired = Self.retiredRealId(numericId: numericId, realId: oldRealId)
                    try db.execute(
                        sql: "UPDATE chatIdMapping SET realId = ? WHERE numericId = ? AND realId = ?",
                        arguments: [retired, numericId, oldRealId])
                    return (false, try String.fetchOne(
                        db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [numericId]))
                }
                try db.execute(
                    sql: "UPDATE chatIdMapping SET realId = ? WHERE numericId = ? AND realId = ?",
                    arguments: [newRealId, numericId, oldRealId])
                if db.changesCount > 0 { return (true, newRealId) }
                return (false, try String.fetchOne(
                    db, sql: "SELECT realId FROM chatIdMapping WHERE numericId = ?", arguments: [numericId]))
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Remap of id=\(numericId) failed, kept: \(error)")
            reverseMap[oldRealId] = numericId
            return 0
        }
        guard stored.moved else {
            guard let realId = stored.realId else {
                // Nothing is stored for the number: the mapping lives only in
                // memory (its save failed and was logged). Keep it exactly as it
                // is; never create a stored row from a remap.
                reverseMap[oldRealId] = numericId
                return 0
            }
            idMap[numericId] = realId
            reverseMap[realId] = numericId
            subjectCache.removeValue(forKey: numericId)
            displayCache.removeAll()
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Remap of id=\(numericId) refused: its stored mapping no longer names the old row")
            if realId.hasPrefix(Self.retiredRealIdPrefix) { Self.postPillsRetired() }
            return 0
        }
        idMap[numericId] = newRealId
        reverseMap[newRealId] = numericId
        lastAccessed = Date()
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] Remapped id=\(numericId): \(oldRealId) → \(newRealId)")
        return 1
    }

    // MARK: - Folder purge (T4.V11)

    /// Purge every chat-pill identity mapping whose `realId` belongs to ONE folder,
    /// as part of the UIDVALIDITY purge-and-resync reaction
    /// (`AccountManager.runUidValidityResetReaction`). PORTED from `v2final`'s
    /// `ChatIdTranslator.purgeMappingsForFolder` (commit `4d34ee864`).
    ///
    /// WHY IT EXISTS: this store is keyed by `MessageHeader.id` — an ADDRESS
    /// (`accountId:folderPath:UID`), not an identity. Once the server renumbers the
    /// folder, a new message can occupy an old, still-mapped headerId, and a pill in
    /// an OLD chat turn would then resolve to it — one message's subject, snippet and
    /// body served under another message's reference (C3).
    ///
    /// MATCHING is the composite `"accountId:folderPath:"` PREFIX plus the
    /// no-deeper-colon guard (`MessageIdentity.headerIdBelongsToFolder`): an IMAP
    /// server whose hierarchy delimiter is ':' makes a bare prefix ALSO match a
    /// NESTED SIBLING's ids (`"acc:Work:"` matching `"acc:Work:Sub:123"`), and
    /// sweeping a foreign folder's mappings is strictly worse than leaving one
    /// behind. MODEL-NEUTRAL by construction: it reads only the stored key strings,
    /// never `MessageHeader` or any other row — so it is correct for a mapping whose
    /// header is ALREADY deleted, which is exactly the state the reaction's purge
    /// transaction leaves behind. Event (`CompoundEventId`), contact and template ids
    /// never take the `accountId:folderPath:` shape, so no type discriminator is
    /// needed.
    ///
    /// ⚑ THE PERSISTED HALF IS PART OF THIS PURGE, NOT A SEPARATE STEP. The reaction's
    /// step-3 transaction deletes `chatIdMapping` rows by the exact
    /// `messageHeader.folderId` relation, which cannot see a mapping whose header row
    /// is already gone; `deletePersistedMappingsStillNaming` below closes that gap because
    /// `ensureLoadedFromDB` makes `idMap` a superset of every persisted row. Dropping
    /// only the in-memory maps would leave impostor mappings on disk to be reloaded
    /// at the next launch.
    ///
    /// Idempotent: re-running after the GRDB rows are already gone just clears caches.
    func purgeMappingsForFolder(accountId: String, folderPath: String) {
        ensureLoadedFromDB()
        let matches = idMap.filter {
            MessageIdentity.headerIdBelongsToFolder($0.value, accountId: accountId, folderPath: folderPath)
        }
        guard !matches.isEmpty else { return }
        // Measured variant: `matches` is a fixed snapshot taken before any mutation;
        // each iteration consumes one of its entries and the remaining count strictly
        // decreases, bounded below by 0. Nothing inside the loop can add to it.
        for (numericId, realId) in matches {
            idMap.removeValue(forKey: numericId)
            reverseMap.removeValue(forKey: realId)
            refCounts.removeValue(forKey: numericId)
            subjectCache.removeValue(forKey: numericId)
            eventTitleCache.removeValue(forKey: numericId)
            templateNameCache.removeValue(forKey: numericId)
            eventDetailCache.removeValue(forKey: realId)
            eventCalendarCache.removeValue(forKey: realId)
        }
        // ⚑ DEVIATION FROM THE REFERENCE, deliberate. `v2final` writes
        // `displayCache.removeValue(forKey: realId)` inside the loop above, which is a
        // GUARANTEED NO-OP: `displayCache` is keyed by the INPUT TEXT of
        // `processResponseForDisplay`, never by a realId. Ported verbatim it would read
        // as invalidating rendered pill text while leaving every stale entry in place,
        // so a re-render of an old turn would still show the purged message's subject.
        // v3's own sibling eviction (`sweepOrphans`) already solves this the only way
        // the key shape allows — drop the whole cache — so this reuses that idiom.
        // Cheap: entries are re-derived on the next render.
        displayCache.removeAll()
        deletePersistedMappingsStillNaming(matches)
        Self.postPillsRetired()
        if DebugModeManager.isLoggingEnabled() {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Purged \(matches.count) mapping(s) for folder \(accountId.prefix(8)):\(folderPath)")
        }
    }

    /// The stored stand-in for a pill whose row a move dropped without proof of
    /// where the message landed. It keeps the pill's numeric slot (so a reload
    /// never hands the number to another message) and names no row (so the
    /// pill resolves to nothing, and a remap from the old row id is a no-op).
    /// The marker carries the numeric slot as well as the old id: an address
    /// can be reused (a source reset hands it to a new message whose pill is
    /// later retired too), and `chatIdMapping.realId` is unique, so a marker
    /// derived from the address alone would collide on the second retirement.
    nonisolated static func retiredRealId(numericId: Int, realId: String) -> String {
        "\(retiredRealIdPrefix)\(numericId):\(realId)"
    }

    /// The one stored rewrite that retires every pill naming `realId`, used by
    /// both writers (`MessageHeaderRekey.finishMove` inside its own write and
    /// `retireMappings`), so they cannot drift apart. Each pill gets the
    /// marker `retiredRealId(numericId:realId:)` of its own slot.
    nonisolated static func retireStoredMappings(_ db: Database, realId: String) throws {
        try db.execute(
            sql: "UPDATE chatIdMapping SET realId = ? || numericId || ':' || realId WHERE realId = ?",
            arguments: [retiredRealIdPrefix, realId])
    }

    nonisolated static let retiredRealIdPrefix = "retired-unproven-move:"

    /// Tells every mounted chat pill to re-check its availability: a pill
    /// already on screen when its mapping is retired turns grey in place.
    nonisolated static func postPillsRetired() {
        Task { @MainActor in
            NotificationCenter.default.post(name: .chatPillsRetired, object: nil)
        }
    }

    /// True when the pill names no email: its mapping was retired by an unproven move, or
    /// is gone (its folder was reset or removed). The chat renders such a pill as
    /// unavailable (the same look as a history pill) and a tap opens nothing.
    func isRetiredPill(_ numericId: Int) -> Bool {
        ensureLoadedFromDB()
        guard let realId = idMap[numericId] else { return true }
        return realId.hasPrefix(Self.retiredRealIdPrefix)
    }

    /// The in-memory half of retiring the pills of rows a move dropped without
    /// proof (`MessageHeaderRekey.finishMove` rewrites the stored rows to
    /// `retiredRealId` in its own write). The stored rewrite is repeated here,
    /// so a mapping created for the old id in between is retired too, and so
    /// is one a pill follow bound to the dropped row after that write: the
    /// drain runs this on the outside-stores lane
    /// (`MailPointerMoves.retireOutsideStoresInOrder`), after every follow
    /// handed over before it. No Message-ID-based path can later bind such a
    /// pill to a message that may not be the moved one.
    func retireMappings(realIds: [String]) {
        ensureLoadedFromDB()
        do {
            try AppDatabase.dbPool.write { db in
                for realId in realIds {
                    try Self.retireStoredMappings(db, realId: realId)
                }
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Retiring \(realIds.count) stored pill mapping(s) failed: \(error)")
        }
        var retired = 0
        for realId in realIds {
            guard let numericId = reverseMap.removeValue(forKey: realId) else { continue }
            let tombstone = Self.retiredRealId(numericId: numericId, realId: realId)
            idMap[numericId] = tombstone
            reverseMap[tombstone] = numericId
            subjectCache.removeValue(forKey: numericId)
            retired += 1
        }
        guard retired > 0 else { return }
        displayCache.removeAll()
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] Retired \(retired) pill mapping(s) of unproven moves")
        Self.postPillsRetired()
    }

    // MARK: - Email Subject Resolution

    /// Fetch email subject from GRDB for a numeric ID.
    /// Returns cached result if available (avoids blocking DB reads on re-render).
    func resolveEmailSubject(_ numericId: Int) -> String? {
        if let cached = subjectCache[numericId] { return cached }
        guard let realId = idMap[numericId] else { return nil }
        let subject = try? AppDatabase.dbPool.read { db in
            try MessageHeader.filter(Column("id") == realId).fetchOne(db)?.subject
        }
        if let subject { subjectCache[numericId] = subject }
        return subject
    }

    /// Fetch full email detail from GRDB for a numeric ID (used for pill popover).
    /// Returns nil if ID not found or message not in DB.
    func resolveEmailDetail(_ numericId: Int) -> EmailPillDetail? {
        ensureLoadedFromDB()
        guard let realId = idMap[numericId] else { return nil }
        guard let msg = try? AppDatabase.dbPool.read({ db in
            try MessageHeader.filter(Column("id") == realId).fetchOne(db)
        }) else { return nil }
        return EmailPillDetail(
            id: numericId,
            realId: realId,
            subject: msg.subject,
            from: msg.from,
            to: msg.to,
            date: msg.date,
            snippet: msg.snippet
        )
    }

    // MARK: - Tool Output Translation (TB → LLM)

    /// Translate real IDs in tool output to numeric IDs before sending to the LLM.
    /// Matches TB's `processStringTBtoLLM()` in `idTranslator.js`.
    ///
    /// All tool outputs use plain text `field: value` format (normalized to match TB).
    /// `unique_id:` is not in the pattern — email tools already output numeric IDs.
    /// Also extracts and caches event titles for pill display.
    ///
    /// **TB parity note**: TB's processStringTBtoLLM passes ALL matched values through
    /// `toNumericId()` without caller-level numeric skipping. The numeric guard lives
    /// inside `toNumericId()` itself (identity pass-through for numeric inputs).
    func processToolOutputForLLM(_ output: String) -> String {
        // `new_series_event_id` is emitted by `calendar_event_edit` after a
        // `this_and_following` split — the freshly-created series's id, which
        // the LLM needs to address occurrences past the split point. Treated
        // identically to `event_id` for translation.
        // Every field name here holds a structure prefix of the privacy filter config (`structurePrefixes`; `event_id`
        // covers `new_series_event_id`), so no translated ID is read as a one-time code.
        // A value never crosses a privacy-filter piece handle: the value stops at the handle's opening delimiter
        // (`toolRound.handleOpen` in the privacy filter config, U+E000; a test pins the two together), and a match that
        // ends at a handle is left as it is (below). Without it, an output on one line whose text holds `contact_id: `
        // (an email subject) would match to its end and replace every later handle. The value stops at the delimiter,
        // rather than failing there, so the scan never retries from each field name or space before a handle: a
        // subject of that shape would make that take time that grows with the square of its length. So an ID that shares a
        // line with a later handle is not translated; no tool that records pieces writes such a line.
        // A field starts its line, or follows the tab the grouped calendar list puts before it. The same words inside a
        // line are an email's or an event's own text (a subject `Update contact_id: please`), and an output on one line
        // would lose everything after them (#1881).
        let pattern = /(^|\n|\t)(event_id|new_series_event_id|calendar_id|contact_id|addressbook_id):\s+([^\n\u{E000}]+?)(?=\n|\u{E000}|$)/
        let matches = Array(output.matches(of: pattern))
        guard !matches.isEmpty else { return output }

        // Extract event titles from the raw output before ID translation.
        // Maps realId → title for caching after numeric translation.
        let eventTitles = extractEventTitles(from: output)

        var translatedEventIds: [String: Int] = [:] // realId → numericId
        var result = output
        for match in matches.reversed() {
            if output[match.range.upperBound...].unicodeScalars.first == "\u{E000}" { continue }
            let fieldName = String(match.2)
            let realId = String(match.3).trimmingCharacters(in: .whitespaces)
            guard !realId.isEmpty else { continue }
            // TB parity: pass ALL values through toNumericId() — numeric guard is inside toNumericId itself.
            let numericId = toNumericId(realId)
            // Both `event_id` and `new_series_event_id` lines refer to a
            // calendar event whose title we want cached against its numericId
            // so the chat pill renders the event name instead of the generic
            // "Event" fallback. Without including `new_series_event_id` here,
            // the post-split new series's numericId never gets a title and
            // the pill shows "[📅 Event](...)".
            if fieldName == "event_id" || fieldName == "new_series_event_id" {
                translatedEventIds[realId] = numericId
            }
            BackgroundSyncLogger.logDebug("[AIChatDebug] processToolOutputForLLM: \(fieldName) '\(realId.prefix(30))...' → \(numericId)")
            result.replaceSubrange(match.range, with: "\(match.1)\(fieldName): \(numericId)")
        }

        // Populate event title cache with extracted titles
        for (realId, numericId) in translatedEventIds {
            if let title = eventTitles[realId], !title.isEmpty {
                eventTitleCache[numericId] = title
                BackgroundSyncLogger.logDebug("[AIChatDebug] Cached event title id=\(numericId) (len=\(title.count))")
            }
        }

        return result
    }

    /// Extract event titles from tool output text (before ID translation).
    /// Handles three output formats:
    /// 1. Detailed: `event_id: <id>\ntitle: <title>`
    /// 2. Create/edit result: `event_id: <id>\nevent_title: <title>`
    /// 3. Grouped summary: `<timeRange>: <title><markers>\tevent_id: <id>`
    private func extractEventTitles(from output: String) -> [String: String] {
        var titles: [String: String] = [:]
        let lines = output.components(separatedBy: "\n")
        var lastEventId: String?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Grouped format: "14:00 - 15:00: Title (↻) [free]\tevent_id: abc123"
            if trimmed.contains("\tevent_id: ") {
                let tabParts = trimmed.split(separator: "\t", maxSplits: 1)
                if tabParts.count == 2 {
                    let beforeTab = String(tabParts[0])
                    let afterTab = String(tabParts[1])
                    if afterTab.hasPrefix("event_id: ") {
                        let realId = String(afterTab.dropFirst("event_id: ".count)).trimmingCharacters(in: .whitespaces)
                        // Extract title: everything after the formatter's `: `
                        // separator that closes the time prefix ("All day: ",
                        // "05:00 (5 a.m.) - 06:00 (6 a.m.): ", "<naive ISO>: ").
                        // No clock grammar is duplicated here: a prefix regex
                        // silently rejected every timed row once the formatter
                        // gained AM/PM cues, and the pill fell back to "Event".
                        // Time prefixes never contain ": " themselves (their
                        // colons are followed by digits), so the FIRST ": " is
                        // always the separator, even for a title containing ": ".
                        if let sep = beforeTab.range(of: ": ") {
                            var title = String(beforeTab[sep.upperBound...])
                            // Strip the recurrence marker — both the bare `(↻)`
                            // and the richer `(↻ {...})` form (the rule in the
                            // tools' fields, #552; `(↻ RRULE:…)` from v1.5.21)
                            // so the LLM can reason about which_ones. The chip
                            // title shown to the USER should never carry the
                            // rule's text.
                            title = title
                                .replacing(/\s*\(↻[^)]*\)/, with: "")
                                .replacingOccurrences(of: " [free]", with: "")
                                .trimmingCharacters(in: .whitespaces)
                            if !title.isEmpty && !realId.isEmpty {
                                titles[realId] = title
                            }
                        }
                    }
                }
                lastEventId = nil
                continue
            }

            // "event_id: abc123" on its own line
            if trimmed.hasPrefix("event_id: ") {
                lastEventId = String(trimmed.dropFirst("event_id: ".count)).trimmingCharacters(in: .whitespaces)
                continue
            }

            // "new_series_event_id: abc123" (post-split). Same shape as
            // event_id for title attribution — any following `event_title:` is
            // the new series's title, not the master's. Without this branch
            // the new-series pill resolves to "Event" (the default) because
            // its numeric id never gets a cached title.
            if trimmed.hasPrefix("new_series_event_id: ") {
                lastEventId = String(trimmed.dropFirst("new_series_event_id: ".count)).trimmingCharacters(in: .whitespaces)
                continue
            }

            // "title: Some Title" or "event_title: Some Title" (associated with previous event_id)
            if let eventId = lastEventId {
                if trimmed.hasPrefix("title: ") {
                    let title = String(trimmed.dropFirst("title: ".count)).trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty { titles[eventId] = title }
                } else if trimmed.hasPrefix("event_title: ") {
                    let title = String(trimmed.dropFirst("event_title: ".count)).trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty { titles[eventId] = title }
                }
            }
        }

        return titles
    }

    // MARK: - LLM Response Processing

    /// Process LLM response for display: replaces entity references with tappable pills.
    /// - `[Email](N)` → `[📧 Subject](tabmail://email/N)`
    /// - `[Event](N)` → `[📅 Title](tabmail://event/N)`
    /// - `[Contact](N)` → `[👤 Name](tabmail://contact/N)`
    /// Matches TB's `processLLMResponseLLMtoTB` in `idTranslator.js`.
    func processResponseForDisplay(_ text: String) -> String {
        // Return cached result if same input (avoids redundant DB reads on re-render)
        if let cached = displayCache[text] { return cached }
        ensureLoadedFromDB()

        BackgroundSyncLogger.logDebug("[AIChatDebug] processResponseForDisplay: idMap has \(idMap.count) entries, nextId=\(nextId)")

        var result = text

        // Unified pattern: [Email|Contact|Event](numericId)
        // Also handle backtick-wrapped variants
        let entityPattern = /`?\[(Email|Contact|Event|Template)\]\((\d+)\)`?/
        let matches = Array(result.matches(of: entityPattern))
        BackgroundSyncLogger.logDebug("[AIChatDebug] Entity pattern: \(matches.count) matches")

        // Process in reverse order to preserve indices
        for match in matches.reversed() {
            let entityType = String(match.1)
            guard let numericId = Int(match.2) else { continue }
            guard idMap[numericId] != nil else {
                BackgroundSyncLogger.logDebug("[AIChatDebug]   skip \(entityType) id=\(numericId) — NOT in idMap")
                continue
            }

            let replacement: String
            switch entityType {
            case "Email":
                let subject = resolveEmailSubject(numericId)
                let truncated = truncateSubject(subject ?? "Email")
                replacement = "[📧 \(truncated)](tabmail://email/\(numericId))"
            case "Event":
                // Event IDs map to EKEvent identifiers — resolve title from EventKit
                let title = resolveEventTitle(numericId)
                let truncated = truncateSubject(title ?? "Event")
                replacement = "[📅 \(truncated)](tabmail://event/\(numericId))"
            case "Contact":
                // Contact IDs map to CNContact identifiers — resolve name from Contacts
                let name = resolveContactName(numericId)
                let truncated = truncateSubject(name ?? "Contact")
                replacement = "[👤 \(truncated)](tabmail://contact/\(numericId))"
            case "Template":
                let name = resolveTemplateName(numericId)
                let truncated = truncateSubject(name ?? "Template")
                replacement = "[📝 \(truncated)](tabmail://template/\(numericId))"
            default:
                continue
            }
            BackgroundSyncLogger.logDebug("[AIChatDebug]   replacing \(entityType) id=\(numericId) (link len=\(replacement.count))")
            result.replaceSubrange(match.range, with: replacement)
        }

        // Also handle shorthand patterns: (email N), unique_id N
        // Matching TB's exception patterns in idTranslator.js.
        // Only replace when the numeric ID is actually in our ID map (prevents false pills).
        let shorthandPatterns: [Regex<(Substring, Substring)>] = [
            /\(email (\d+)\)/,
            /unique_id:?\s*(\d+)/,
        ]

        for pattern in shorthandPatterns {
            let shorthandMatches = Array(result.matches(of: pattern))
            if !shorthandMatches.isEmpty {
                BackgroundSyncLogger.logDebug("[AIChatDebug] Shorthand pattern matched \(shorthandMatches.count) times")
            }
            for match in shorthandMatches.reversed() {
                guard let numericId = Int(match.1), idMap[numericId] != nil else { continue }
                let subject = resolveEmailSubject(numericId)
                let truncated = truncateSubject(subject ?? "Email")
                let replacement = "[📧 \(truncated)](tabmail://email/\(numericId))"
                BackgroundSyncLogger.logDebug("[AIChatDebug]   shorthand replacing id=\(numericId) (link len=\(replacement.count))")
                result.replaceSubrange(match.range, with: replacement)
            }
        }

        displayCache[text] = result
        return result
    }

    // MARK: - Event/Contact Resolution

    /// Resolve calendar event title from cache (populated during processToolOutputForLLM).
    /// Google Calendar events aren't in EventKit, so titles are extracted from tool output.
    private func resolveEventTitle(_ numericId: Int) -> String? {
        return eventTitleCache[numericId]
    }

    /// Resolve contact display name from Contacts framework for a numeric ID.
    private func resolveContactName(_ numericId: Int) -> String? {
        guard let realId = idMap[numericId] else { return nil }
        guard let contact = try? CNContactStoreHelper.fetchContact(identifier: realId) else { return nil }
        return CNContactStoreHelper.displayName(contact)
    }

    /// Cache a template name for pill rendering.
    func cacheTemplateName(numericId: Int, name: String) {
        templateNameCache[numericId] = name
    }

    /// Resolve template name from PromptStore for a numeric ID.
    private func resolveTemplateName(_ numericId: Int) -> String? {
        guard idMap[numericId] != nil else { return nil }
        // PromptStore is @MainActor — since ChatIdTranslator is an actor, we access
        // the templates array via MainActor.assumeIsolated only if we're already on main.
        // For pill rendering (called during processResponseForDisplay which runs on the actor),
        // we use the cached template name if available, or fall back to generic label.
        return templateNameCache[numericId]
    }

    /// Fetch full template detail for a numeric ID (used for pill popover).
    /// Reads live from `PromptStore` (MainActor hop) — not cached, so renames are
    /// reflected immediately. Returns nil if the realId isn't in `idMap` or the
    /// template isn't in `PromptStore` (or is soft-deleted).
    func resolveTemplateDetail(_ numericId: Int) async -> TemplatePillDetail? {
        ensureLoadedFromDB()
        guard let realId = idMap[numericId] else { return nil }
        let template: ReplyTemplate? = await MainActor.run {
            PromptStore.shared.templates.first { $0.id == realId && !$0.deleted }
        }
        guard let t = template else { return nil }
        let preview: String? = {
            let trimmed = t.exampleReply.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.count <= 120 { return trimmed }
            return String(trimmed.prefix(120)) + "…"
        }()
        return TemplatePillDetail(
            id: numericId,
            realId: realId,
            name: t.name,
            instructionCount: t.instructions.count,
            examplePreview: preview
        )
    }

    /// Cache structured event detail for pill popover display.
    /// Called by calendar tools with full GCalEvent data before returning output.
    /// `realId` is the bare event ID from the provider (NOT compound).
    /// `accountId`/`calendarId`/`calendarName` provide calendar provenance.
    /// `eventTimeZone` is the IANA id stored on the event itself (Google's
    /// `start.timeZone`); pass nil for events that float in the user's local zone.
    /// Compound key is built internally from `accountId + realId`.
    ///
    /// Persistence model — symmetric with email/contact/template pills:
    ///   - In-memory snapshot of the detail (this session only) so popovers are
    ///     instant and a freshly-queued create renders before the server has it.
    ///   - GRDB persists ONLY the calendar provenance (`chatEventCalendar`, v55)
    ///     so a later `resolveEventDetail` from a past session can re-fetch the
    ///     authoritative event from the provider. We never persist title/dates/
    ///     attendees — those would go stale silently when other clients edit.
    func cacheEventDetail(
        realId: String,
        accountId: String?,
        calendarId: String?,
        calendarName: String?,
        title: String,
        startDate: Date?,
        endDate: Date?,
        isAllDay: Bool,
        location: String?,
        notes: String?,
        attendees: [EventPillAttendee],
        isRecurring: Bool,
        recurrenceRule: String?,
        availability: String,
        htmlLink: String?,
        eventTimeZone: String? = nil
    ) {
        let compoundKey = if let accountId, !accountId.isEmpty {
            CompoundEventId.make(accountId: accountId, eventId: realId)
        } else {
            realId // Fallback for legacy callers without accountId
        }
        eventDetailCache[compoundKey] = EventDetailCacheEntry(
            title: title,
            startDate: startDate,
            endDate: endDate,
            isAllDay: isAllDay,
            location: location,
            notes: notes,
            attendees: attendees,
            isRecurring: isRecurring,
            recurrenceRule: recurrenceRule,
            availability: availability,
            htmlLink: htmlLink,
            eventTimeZone: eventTimeZone
        )
        if let accountId, !accountId.isEmpty, let calendarId, !calendarId.isEmpty {
            let info = EventCalendarInfo(accountId: accountId, calendarId: calendarId, calendarName: calendarName)
            eventCalendarCache[compoundKey] = info
            persistEventCalendar(compoundKey: compoundKey, info: info)
        }
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] cacheEventDetail: key='\(compoundKey.prefix(50))' titleLen=\(title.count) (detail=\(eventDetailCache.count), cal=\(eventCalendarCache.count))")
    }

    /// After a calendar create succeeds on the server, repoint the numericId
    /// that was assigned to the optimistic pre-generated event id over to the
    /// REAL id the provider returned. Without this, the LLM's `event_id`
    /// (still mapped to the pre-id) causes the next edit/delete to send the
    /// server an id it doesn't recognize (Graph: HTTP 400
    /// `ErrorInvalidIdMalformed`; CalDAV: 404; Google ignores client-supplied
    /// ids except as idempotency keys, so the pre-id often happens to match).
    /// Updates idMap, reverseMap, AND the two event caches keyed by compound id.
    func remapEventRealId(from oldRealId: String, to newRealId: String, accountId: String?) {
        ensureLoadedFromDB()
        let oldKey = if let accountId, !accountId.isEmpty {
            CompoundEventId.make(accountId: accountId, eventId: oldRealId)
        } else { oldRealId }
        let newKey = if let accountId, !accountId.isEmpty {
            CompoundEventId.make(accountId: accountId, eventId: newRealId)
        } else { newRealId }
        if oldKey == newKey { return }
        // `remapRealId` (the existing message-side helper) handles idMap +
        // reverseMap + the `chatIdMapping` row, moved only while the stored
        // row still names the old id (compare-and-swap; never created).
        _ = remapRealId(from: oldKey, to: newKey)
        displayCache.removeAll()
        // Move detail/calendar caches under the new key — these are event-only,
        // not handled by remapRealId.
        if let entry = eventDetailCache.removeValue(forKey: oldKey) {
            eventDetailCache[newKey] = entry
        }
        if let info = eventCalendarCache.removeValue(forKey: oldKey) {
            eventCalendarCache[newKey] = info
            deletePersistedEventCalendars([oldKey])
            persistEventCalendar(compoundKey: newKey, info: info)
        }
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] remapEventRealId: '\(oldKey.prefix(40))' → '\(newKey.prefix(40))'")
    }

    /// Evict cached event detail (e.g., after deletion).
    /// `realId` is the compound ID from `toRealId()` (e.g., "accountId:rawEventId").
    func evictEventDetail(realId: String) {
        eventDetailCache.removeValue(forKey: realId)
        eventCalendarCache.removeValue(forKey: realId)
        deletePersistedEventCalendars([realId])
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] evictEventDetail: realId='\(realId.prefix(40))' (detail=\(eventDetailCache.count), cal=\(eventCalendarCache.count))")
    }

    /// Fetch full event detail for a numeric ID (used for pill popover).
    /// Mirrors `resolveContactDetail`/`resolveEmailDetail`/`resolveTemplateDetail`:
    ///   1. Look up the realId via persisted `idMap`.
    ///   2. Try the in-memory snapshot first (only populated this session — used
    ///      for events that haven't drained to the server yet).
    ///   3. On miss, look up calendar provenance (in-memory or persisted v55) and
    ///      fetch the live event from the provider. No stale snapshots.
    /// Returns nil if the ID isn't known, the calendar is unrouteable, or the
    /// provider call fails.
    func resolveEventDetail(_ numericId: Int) async -> EventPillDetail? {
        ensureLoadedFromDB()
        guard let compoundId = idMap[numericId] else {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] resolveEventDetail: numericId=\(numericId) NOT in idMap (idMap has \(idMap.count) entries)")
            return nil
        }
        if let cached = eventDetailCache[compoundId] {
            return makeEventPillDetail(numericId: numericId, compoundId: compoundId, entry: cached)
        }
        // In-memory miss: re-fetch live from the provider so the popover always
        // reflects current event state — the same pattern as the other pills.
        guard let info = resolveEventCalendarInfoLocked(compoundId: compoundId) else {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] resolveEventDetail: no calendar provenance for compoundId='\(compoundId.prefix(50))'")
            return nil
        }
        guard let parts = CompoundEventId.split(compoundId) else { return nil }
        guard let provider = await AccountManager.shared.calendarProviders[info.accountId] else {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] resolveEventDetail: provider unavailable for accountId='\(info.accountId.prefix(20))'")
            return nil
        }
        do {
            let event = try await provider.getEvent(calendarId: info.calendarId, eventId: parts.eventId)
            let attendees = (event.attendees ?? []).compactMap { att -> EventPillAttendee? in
                guard let email = att.email, !email.isEmpty else { return nil }
                return EventPillAttendee(email: email, name: att.displayName, status: att.responseStatus ?? "needsAction")
            }
            let rrule = (event.recurrence ?? []).first(where: { $0.uppercased().hasPrefix("RRULE:") })
            let entry = EventDetailCacheEntry(
                title: (event.summary ?? "").isEmpty ? "(No title)" : event.summary!,
                startDate: event.startDate,
                endDate: event.endDate,
                isAllDay: event.isAllDay,
                location: event.location,
                notes: CalendarToolHelpers.eventPillNotes(from: event),
                attendees: attendees,
                isRecurring: !(event.recurrence ?? []).isEmpty,
                recurrenceRule: rrule,
                availability: event.transparency == "transparent" ? "free" : "busy",
                htmlLink: event.htmlLink,
                eventTimeZone: event.start?.timeZone ?? event.end?.timeZone
            )
            // Cache in-memory only — no GRDB write — so a subsequent edit from
            // another client invalidates after the next app launch.
            eventDetailCache[compoundId] = entry
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] resolveEventDetail: live-fetched compoundId='\(compoundId.prefix(50))' from provider")
            return makeEventPillDetail(numericId: numericId, compoundId: compoundId, entry: entry)
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] resolveEventDetail: provider.getEvent failed for compoundId='\(compoundId.prefix(50))': \(error)")
            return nil
        }
    }

    private func makeEventPillDetail(numericId: Int, compoundId: String, entry: EventDetailCacheEntry) -> EventPillDetail {
        let calendarName = eventCalendarCache[compoundId]?.calendarName
        return EventPillDetail(
            id: numericId,
            realId: compoundId,
            title: entry.title,
            startDate: entry.startDate,
            endDate: entry.endDate,
            isAllDay: entry.isAllDay,
            location: entry.location,
            notes: entry.notes,
            attendees: entry.attendees,
            isRecurring: entry.isRecurring,
            recurrenceRule: entry.recurrenceRule,
            availability: entry.availability,
            htmlLink: entry.htmlLink,
            calendarName: calendarName,
            eventTimeZone: entry.eventTimeZone
        )
    }

    /// Resolve calendar provenance for a numeric event ID.
    /// Returns (accountId, calendarId, calendarName) — used by edit/delete tools
    /// to route to the correct provider without the LLM passing calendar info.
    /// On in-memory miss, falls back to the persisted v55 row.
    func resolveEventCalendarInfo(_ numericId: Int) -> EventCalendarInfo? {
        ensureLoadedFromDB()
        guard let compoundId = idMap[numericId] else { return nil }
        return resolveEventCalendarInfoLocked(compoundId: compoundId)
    }

    /// Internal lookup keyed by compoundId — assumes `ensureLoadedFromDB()`
    /// has already run. Hits in-memory first, then GRDB, hydrating on success.
    private func resolveEventCalendarInfoLocked(compoundId: String) -> EventCalendarInfo? {
        if let cached = eventCalendarCache[compoundId] { return cached }
        if let loaded = loadEventCalendarFromDB(compoundKey: compoundId) {
            eventCalendarCache[compoundId] = loaded
            return loaded
        }
        return nil
    }

    // MARK: - GRDB Persistence (v55 chatEventCalendar)

    private func persistEventCalendar(compoundKey: String, info: EventCalendarInfo) {
        do {
            try AppDatabase.dbPool.write { db in
                try db.execute(sql: """
                    INSERT OR REPLACE INTO chatEventCalendar
                    (compoundId, accountId, calendarId, calendarName)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [compoundKey, info.accountId, info.calendarId, info.calendarName]
                )
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to persist event calendar \(compoundKey.prefix(40)): \(error)")
        }
    }

    private func loadEventCalendarFromDB(compoundKey: String) -> EventCalendarInfo? {
        do {
            return try AppDatabase.dbPool.read { db -> EventCalendarInfo? in
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT accountId, calendarId, calendarName
                    FROM chatEventCalendar WHERE compoundId = ?
                    """, arguments: [compoundKey]) else { return nil }
                let accountId: String = row["accountId"]
                let calendarId: String = row["calendarId"]
                let calendarName: String? = row["calendarName"]
                return EventCalendarInfo(accountId: accountId, calendarId: calendarId, calendarName: calendarName)
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to load event calendar \(compoundKey.prefix(40)) from GRDB: \(error)")
            return nil
        }
    }

    private func deletePersistedEventCalendars(_ compoundKeys: [String]) {
        guard !compoundKeys.isEmpty else { return }
        do {
            try AppDatabase.dbPool.write { db in
                let placeholders = compoundKeys.map { _ in "?" }.joined(separator: ",")
                try db.execute(
                    sql: "DELETE FROM chatEventCalendar WHERE compoundId IN (\(placeholders))",
                    arguments: StatementArguments(compoundKeys)
                )
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to delete \(compoundKeys.count) persisted event calendars: \(error)")
        }
    }

    /// Fetch full contact detail from Contacts framework for a numeric ID (used for pill popover).
    /// Returns nil if ID not found or contact not accessible.
    func resolveContactDetail(_ numericId: Int) -> ContactPillDetail? {
        ensureLoadedFromDB()
        guard let realId = idMap[numericId] else { return nil }
        guard let contact = try? CNContactStoreHelper.fetchContact(identifier: realId) else { return nil }
        let emails = contact.emailAddresses.prefix(4).map { $0.value as String }
        return ContactPillDetail(
            id: numericId,
            realId: realId,
            name: CNContactStoreHelper.displayName(contact),
            emails: Array(emails)
        )
    }

    // MARK: - Helpers

    private func truncateSubject(_ subject: String) -> String {
        if subject.count <= Config.emailPillMaxSubjectLength {
            return subject
        }
        return String(subject.prefix(Config.emailPillMaxSubjectLength - 1)) + "…"
    }

    // MARK: - Clear

    #if DEBUG
    /// Test seam: forget the in-memory maps (not the stored ones), as a fresh
    /// process would, so the next call reloads from GRDB.
    func reloadFromDBForTesting() {
        idMap.removeAll()
        reverseMap.removeAll()
        nextId = 1
        freeIds.removeAll()
        refCounts.removeAll()
        subjectCache.removeAll()
        displayCache.removeAll()
        hasLoadedFromDB = false
    }
    #endif

    /// Clear all mappings (called when chat history is cleared).
    func clearAll() {
        idMap.removeAll()
        reverseMap.removeAll()
        nextId = 1
        freeIds.removeAll()
        refCounts.removeAll()
        subjectCache.removeAll()
        eventTitleCache.removeAll()
        templateNameCache.removeAll()
        eventDetailCache.removeAll()
        eventCalendarCache.removeAll()
        displayCache.removeAll()
        // Clear persisted mappings + event detail cache from GRDB
        do {
            try AppDatabase.dbPool.write { db in
                try db.execute(sql: "DELETE FROM chatIdMapping")
                try db.execute(sql: "DELETE FROM chatEventCalendar")
            }
        } catch {
            BackgroundSyncLogger.logDebug("[ChatIdTranslator] Failed to clear persisted ID mappings: \(error)")
        }
        BackgroundSyncLogger.logDebug("[ChatIdTranslator] Cleared all ID mappings")
    }

    // MARK: - Debug Stats (matches TB's getTranslationStats)

    func getStats() -> (mappings: Int, nextId: Int, freeIds: Int, refCounted: Int) {
        (idMap.count, nextId, freeIds.count, refCounts.count)
    }
}
