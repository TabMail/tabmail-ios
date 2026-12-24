/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

// MARK: - ChatTurn Model (Sessions — resumable)

/// A single turn in a resumable chat session.
/// Contains raw `[Email](N)` references that require ChatIdTranslator mappings.
/// Evicted aggressively by session eviction logic.
struct ChatTurn: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "chatTurn"

    let id: String          // unique turn ID (timestamp-random, like TB's generateTurnId)
    let timestamp: Double   // epoch milliseconds (_ts in TB)
    let role: String        // "user" or "assistant"
    let content: String     // for user: "chat_converse" (template name); for assistant: actual response text
    let userMessage: String? // for user turns: the raw user text
    let type: String        // "normal", "greeting", "welcome_back", "session_break"
    let chars: Int          // character count for budget enforcement
    let renderedContent: String? // v7: pre-processed text with resolved pills (for history rendering)
    let sessionId: String?       // v11: groups turns into sessions for pill swipe navigation (nil for legacy)
    let remindersSnapshot: String? // v20: JSON array of reminders shown when session started (first turn only)
    let emailContextJSON: String?  // v22: JSON with email context for message-detail sessions (first turn only)
    /// v29: the reasoning the LLM wrote with the answer, in its stored form (its tokens' entries in `privacyValues`);
    /// always sent back whole with the answer. One stored before that holds real values and goes as new text.
    let thinkingContent: String?
    /// The turn's hidden-value entries: the entries for the hidden-value tokens its stored AI texts hold, a JSON
    /// `[{kind, id, value}]` (`PrivacyValues`, v121). An answer always stores them, `[]` when it holds none
    /// (`storedValues`); nil on an assistant turn means it was stored before entries were kept (`isSentToModel`).
    /// Always nil on a user turn. A `var` with a default so the memberwise init keeps it optional.
    var privacyValues: String? = nil

    /// An answer's entries as its turn stores them: `[]` when there are none, never nil. Every writer of an assistant
    /// turn uses this; one that stored nil would drop its answer from every later request.
    static func storedValues(_ values: PrivacyValues) -> String { values.json ?? "[]" }

    /// Whether a request may carry this turn: a user's words always; an answer only when it was stored with its
    /// entries. An older answer stays in the chat and in search, and is left out of the chat's resent history and the
    /// knowledge base refine.
    var isSentToModel: Bool { role != "assistant" || privacyValues != nil }

    /// Generate a unique turn ID matching TB's `generateTurnId()`.
    static func generateId() -> String {
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let random = String((0..<6).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
        return "\(ts)-\(random)"
    }

    /// This turn under another session id: the chat followed its email to a new
    /// stable id while the reply that wrote this turn was running
    /// (`ChatPillState.Session.appendTurn`).
    func inSession(_ sessionId: String) -> ChatTurn {
        ChatTurn(
            id: id, timestamp: timestamp, role: role, content: content,
            userMessage: userMessage, type: type, chars: chars,
            renderedContent: renderedContent, sessionId: sessionId,
            remindersSnapshot: remindersSnapshot, emailContextJSON: emailContextJSON,
            thinkingContent: thinkingContent, privacyValues: privacyValues)
    }
}

// MARK: - ChatHistoryTurn Model (Memory — searchable, never resumable)

/// Dereferenced copy of a chat turn, stored in parallel to ChatTurn.
/// Content always has resolved subjects (no `[Email](N)` patterns).
/// Searched by MemorySearchTool, displayed in ChatHistoryView.
/// Evicted only by the global turn cap ("Memory" setting).
struct ChatHistoryTurn: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "chatHistory"

    let id: String          // same ID as corresponding ChatTurn
    let timestamp: Double
    let role: String
    let content: String     // always dereferenced — subjects baked in
    let userMessage: String?
    let sessionId: String?
    let chars: Int
    let type: String        // v52: "normal" | "greeting" | "welcome_back" | "session_break" — enables memory search filter parity with KBRefinementService
    /// The turn's hidden-value entries (`ChatTurn.privacyValues`).
    var privacyValues: String? = nil
}

// MARK: - ChatStore

/// Persistent chat turn storage, matching TB's persistentChatStore.js.
/// Device-local only — NOT synced via Device Sync (per design: chat history stays per-device).
actor ChatStore {
    static let shared = ChatStore()

    /// `appendTurn` refused a demo turn: its demo has ended (#231).
    struct DemoTurnRefused: Error {}

    /// Budget constants (matching TB). PORT — internal (not private), as in
    /// v2final's `ChatStore`, so the active-compose-guard tests derive the budget
    /// thresholds FROM these constants instead of hardcoding the numbers.
    static let maxExchanges = 50
    static let charsPerExchange = 500

    // MARK: - Load

    /// Load all history turns ordered by timestamp (for ChatHistoryView).
    func loadAllHistoryTurns() throws -> [ChatHistoryTurn] {
        try AppDatabase.dbPool.read { db in
            try ChatHistoryTurn.order(Column("timestamp").asc).fetchAll(db)
        }
    }

    /// Load every turn for a session in timestamp-ascending order. Uses the
    /// `chatHistory_sessionId` index. Kept as a debug / raw-access helper —
    /// v3 memory self-heal operates per-turn via `loadHistoryTurns(ids:)`.
    func loadHistoryTurns(forSessionId sid: String) throws -> [ChatHistoryTurn] {
        try AppDatabase.dbPool.read { db in
            try ChatHistoryTurn
                .filter(Column("sessionId") == sid)
                .order(Column("timestamp").asc)
                .fetchAll(db)
        }
    }

    /// All chatHistory turn IDs eligible for memory indexing (self-heal Stage A
    /// A−B direction). Returns the set of `chatHistory.id` rows that:
    /// - are older than `cutoffMs` (protects in-progress sessions),
    /// - have `type = 'normal'` (filter out greetings / welcome_back / session_break),
    /// - have `role IN ('user', 'assistant')`,
    /// - are not demo turns (`demo:` sessions).
    ///
    /// Includes inbox, `thread:%` (and leftover `msg:%`), and `compose:%` sessions. Demo history is left
    /// out: it is discarded when its demo ends, so there is nothing to repair,
    /// and a demo turn loaded here could be indexed after its demo's cleanup
    /// and come back in the next demo's memory (#231).
    /// Bounded by the chatHistory turn cap (default 5000).
    ///
    /// See ADR-IOS-034.
    func historyTurnIdsForSelfHeal(olderThan cutoffMs: Int64) throws -> Set<String> {
        let realOnly = MemoryIndex.demoScopeSQL(demoActive: false, alias: "chatHistory")
        return try AppDatabase.dbPool.read { db in
            let ids = try String.fetchAll(db, sql: """
                SELECT id FROM chatHistory
                WHERE timestamp < ?
                  AND type = 'normal'
                  AND role IN ('user', 'assistant')
                  AND \(realOnly)
                """, arguments: [Double(cutoffMs)])
            // Scope breakdown for diagnosis: a second read of the same range, grouped,
            // that only feeds the debug line below, so it runs only while debug
            // logging is on (CLAUDE.md rule 12).
            guard DebugModeManager.isLoggingEnabled() else { return Set(ids) }
            let scopeRows = try Row.fetchAll(db, sql: """
                SELECT CASE
                    WHEN sessionId LIKE 'thread:%' THEN 'thread'
                    WHEN sessionId LIKE 'msg:%' THEN 'msg'
                    WHEN sessionId LIKE 'compose:%' THEN 'compose'
                    WHEN sessionId IS NULL THEN 'null'
                    ELSE 'inbox'
                END AS scope, COUNT(*) AS n
                FROM chatHistory
                WHERE timestamp < ? AND type = 'normal' AND role IN ('user', 'assistant')
                  AND \(realOnly)
                GROUP BY scope
                """, arguments: [Double(cutoffMs)])
            let scopeBreakdown = scopeRows.map { (($0["scope"] as String?) ?? "?", ($0["n"] as Int?) ?? 0) }
            BackgroundSyncLogger.logDebug("[ChatStore] historyTurnIdsForSelfHeal(olderThan=\(cutoffMs)) eligible=\(ids.count) scopeBreakdown=\(scopeBreakdown)")
            return Set(ids)
        }
    }

    /// All chatHistory turn IDs, regardless of age / type / role. Used by Stage A's
    /// orphan-prune direction (B−A): a memory.db row whose chatHistoryId is not in
    /// this set is an orphan. This set must include ALL chatHistory rows, not just
    /// the self-heal-eligible subset — otherwise we'd prune memory.db rows for
    /// still-active sessions.
    /// See ADR-IOS-034.
    func allHistoryTurnIds() throws -> Set<String> {
        try AppDatabase.dbPool.read { db in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM chatHistory")
            return Set(ids)
        }
    }

    /// Bulk load chatHistory turns by ID. Used by Stage A to materialize the
    /// A−B set-diff result before calling `MemoryIndex.indexTurns`.
    func loadHistoryTurns(ids: [String]) throws -> [ChatHistoryTurn] {
        guard !ids.isEmpty else { return [] }
        return try AppDatabase.dbPool.read { db in
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return try ChatHistoryTurn.fetchAll(
                db,
                sql: "SELECT * FROM chatHistory WHERE id IN (\(placeholders))",
                arguments: StatementArguments(ids)
            )
        }
    }

    // MARK: - Append + Budget

    /// Append a turn and enforce budget. Returns evicted turns (for ID translator cleanup).
    /// Also writes a dereferenced copy to chatHistory (parallel memory store).
    ///
    /// After the GRDB write commits, forwards the new history turn to
    /// `MemoryIndex.indexTurn` + enqueues embedding. If the memory.db write
    /// fails or the process is killed between the two, Stage A self-heal
    /// catches up on next launch (A−B direction). See ADR-IOS-034.
    ///
    /// `admission` is the demo run the turn was started in, captured with its
    /// session id (`DemoModeStore.chatAdmission`). Both writes check it inside
    /// their own transaction, so a demo turn whose demo has ended is refused
    /// (`DemoTurnRefused`) rather than written after that demo's cleanup (#231).
    @discardableResult
    func appendTurn(_ turn: ChatTurn, admission: DemoModeStore.Admission?) async throws -> [ChatTurn] {
        // PORT — v2final `ChatStore.appendTurn`. Both budget branches below delete the
        // globally-OLDEST turns during a normal append. Exempt the compose sessions the
        // user currently has OPEN so an append in ANOTHER session can't evict an active
        // reopened compose's turns.
        //
        // 🚨 THIS IS THE CHEAP FIRST FILTER, NOT THE AUTHORITY. It is read BEFORE
        // `dbPool.write` opens, so a compose that calls `register(draftId)` after this
        // line is invisible to it — the stale-snapshot shape `DraftSessionRegistry`'s
        // header forbids. `enforceTurnBudgets` re-asks the registry LIVE inside the
        // transaction, takes the union, AND re-checks the registration generation
        // inside its own SAVEPOINT so a compose registering after that live read still
        // rolls the sweep's deletions back. The savepoint scope matters: `turn.insert`
        // below is the user's own new turn and is deliberately OUTSIDE it, so a
        // rolled-back sweep never drops the intention this call exists to persist.
        // See `enforceTurnBudgets`' doc comment.
        let activeComposeSessions = DraftSessionRegistry.shared.activeComposeSessionIds()
        let (evictedTurns, historyTurn) = try await AppDatabase.dbPool.write { db -> ([ChatTurn], ChatHistoryTurn) in
            // Demo exit revokes the run before it deletes the demo's chat rows.
            guard DemoModeStore.admits(sessionId: turn.sessionId, admission: admission) else {
                throw DemoTurnRefused()
            }
            try turn.insert(db)

            // Parallel write to chatHistory — always dereferenced content.
            // renderedContent has resolved subjects; content has raw [Email](N).
            let historyTurn = ChatHistoryTurn(
                id: turn.id,
                timestamp: turn.timestamp,
                role: turn.role,
                content: turn.renderedContent ?? turn.content,
                userMessage: turn.role == "user" ? (turn.renderedContent ?? turn.userMessage) : nil,
                sessionId: turn.sessionId,
                chars: turn.chars,
                type: turn.type,
                privacyValues: turn.privacyValues
            )
            try historyTurn.save(db) // save = INSERT OR REPLACE (updates if session gets more turns)

            let evictedTurns = try Self.enforceTurnBudgets(db: db, activeComposeSessions: activeComposeSessions)

            if !evictedTurns.isEmpty {
                if DebugModeManager.isLoggingEnabled() {
                    print("[ChatStore] Evicted \(evictedTurns.count) turns (budget enforcement)")
                }
            }
            return (evictedTurns, historyTurn)
        }

        // After commit, forward to memory.db (per-turn index + embedding enqueue).
        // Non-blocking on the caller's turn write — indexTurn is cheap FTS insert;
        // embedding is queued, never synchronous.
        if let text = MemoryIndex.memoryText(for: historyTurn) {
            await MemoryIndex.shared.indexTurn(
                chatHistoryId: historyTurn.id,
                sessionId: historyTurn.sessionId,
                role: historyTurn.role,
                dateMs: Int64(historyTurn.timestamp),
                text: text,
                admission: admission
            )
            await BackfillMemoryEmbeddingQueue.shared.enqueue(chatHistoryId: historyTurn.id)
        }

        return evictedTurns
    }

    /// PORT — v2final `ChatStore.enforceTurnBudgets(db:activeComposeSessions:)`.
    /// The two `chatTurn` budget sweeps (count FIFO + char), factored out of
    /// `appendTurn` so the active-compose exemption is unit-testable against a real
    /// db without the actor / global-pool / post-commit memory-index machinery.
    ///
    /// Both sweeps EXEMPT `activeComposeSessions`: a compose the user has OPEN must
    /// not lose its turns to a budget triggered by an append in ANOTHER session —
    /// those are authored user bytes, on screen right now. A nil `sessionId`
    /// (legacy) is never in the active set → stays evictable. The exemption is a
    /// bounded, visible DEFERRAL, never a discard: `DraftSessionRegistry` is
    /// in-memory only and starts EMPTY at every launch, so a missed `unregister`
    /// over-retains for at most the remainder of the process and the next
    /// maintenance pass reclaims it. Both caps therefore stay SOFT rather than
    /// disabled — every INACTIVE turn is still fully evictable.
    ///
    /// 🚨 **THE `activeComposeSessions` PARAMETER IS A SNAPSHOT, SO THIS FUNCTION
    /// RE-ASKS THE REGISTRY LIVE.** ⚠️ CORRECTED 2026-08-05: the paragraph above
    /// said "a compose the user has OPEN must not lose its turns" as though the
    /// parameter delivered that. It did not. `appendTurn` samples the registry
    /// BEFORE opening `dbPool.write`, so a compose that called `register` between
    /// that sample and the commit was absent from the set and its authored turns
    /// were deleted by the very next append in another session — the stale-snapshot
    /// shape `DraftSessionRegistry`'s doc header forbids and that `DraftStore`
    /// carried until `eda55f4ca` the same day. The exemption set used below is
    /// therefore the UNION of the caller's snapshot and a LIVE read taken inside the
    /// caller's write transaction.
    ///
    /// COST (Rule A6) — the live read is taken ONCE at the top of this function, not
    /// per row. This helper runs on the ORDINARY append path, and both loops below
    /// walk every `chatTurn` row (`ChatTurn.order(…).fetchAll`, bounded by the count
    /// cap `maxExchanges * 2` plus the excess that triggered the sweep). One
    /// uncontended `Mutex` read per append is the cost; a per-row read would be ~100×
    /// that for no gain, because every deletion decision below is taken after this
    /// line and inside the same transaction.
    ///
    /// 🚨 **A LIVE PER-SWEEP READ IS STILL NOT ENOUGH ON ITS OWN** — the same gap
    /// `DraftStore.deleteOrphanedComposeSessions` closed in `20cd7b688`, which was left open here for one
    /// round (`MIS-006`: fixed the instance, not the class). A compose that calls
    /// `register` AFTER the read below but before the caller commits was absent from
    /// `exemptSessions`, so its authored turns were already deleted inside the open
    /// transaction and no re-ask can see it. So this function also records
    /// `registrationGeneration()` beside that read and re-checks it as the LAST
    /// statement of the sweep, rolling the deletions back when it moved.
    ///
    /// ⚠️ **THE ROLLBACK IS A SAVEPOINT, NOT THE WHOLE TRANSACTION — and that is the
    /// one deliberate difference from `DraftStore.deleteOrphanedComposeSessions`.** That
    /// transaction contains nothing but eviction, so rolling all of it back is free.
    /// THIS function runs inside `appendTurn`'s transaction, which also carries the
    /// user's BRAND-NEW turn and its `chatHistory` twin. Rolling those back to save
    /// an open compose's old turns would drop the intention the user just expressed —
    /// the exact mirror image of the bug being fixed. `db.inSavepoint` scopes the
    /// undo to the sweep: the deletions vanish, the insert commits. The caps are
    /// already documented as SOFT, so skipping one sweep is in policy; the next
    /// append re-runs it against a registry that now includes the new compose.
    ///
    /// RESIDUAL, stated precisely rather than claimed closed: the guard narrows the
    /// exposure to a `register` landing between the final generation read and the
    /// savepoint's release. It is not closable without holding a lock across a DB
    /// write, which is forbidden here — the same irreducible remainder `DraftStore`
    /// records as `IOS-DRAFT-012`.
    ///
    /// TERMINATION — each loop iterates a materialized array fetched BEFORE the
    /// loop. The measured variant is the number of unvisited elements of that array
    /// (strictly decreasing by exactly 1 per iteration, lower bound 0); the exempt
    /// arm `continue`s, which consumes the variant like every other arm, so an
    /// exempted session can never stall the sweep. `deleted`/`totalChars` are early
    /// exits, not the variant.
    ///
    /// Returns the deleted turns (for the caller's ID-translator cleanup). Runs
    /// inside the caller's write transaction (`db`).
    static func enforceTurnBudgets(db: Database, activeComposeSessions: Set<String>) throws -> [ChatTurn] {
        var evictedTurns: [ChatTurn] = []

        // Snapshot ∪ LIVE — see the header. `activeComposeSessions` was sampled before
        // the caller opened its write transaction; this read happens INSIDE it, which
        // is what makes it the authority. `activeComposeSessionIds()` is the registry's
        // OWN derivation of the `compose:<id>` / `demo:compose:<id>` forms, so deriving
        // them here would fork the key format. Hoisted out of both loops on purpose
        // (Rule A6): once per sweep, never per row.
        let exemptSessions = activeComposeSessions
            .union(DraftSessionRegistry.shared.activeComposeSessionIds())
        // Read AFTER the exemption set, matching `DraftStore.deleteOrphanedComposeSessions`'s ordering. A
        // `register` landing between the two readings is in the exemption set AND
        // trips the guard — one redundant rollback, never a missed one.
        let registrationsAtStart = DraftSessionRegistry.shared.registrationGeneration()

        do {
            try db.inSavepoint {
                // Turn-COUNT budget. Scan oldest-first, SKIP active-compose turns, delete
                // `excess` ELIGIBLE turns (a bare `.limit(excess)` could pick active ones).
                // If too few inactive turns exist the cap stays SOFT — active history wins.
                let totalTurns = try ChatTurn.fetchCount(db)
                let maxMessages = Self.maxExchanges * 2
                if totalTurns > maxMessages {
                    let excess = totalTurns - maxMessages
                    let oldestAll = try ChatTurn.order(Column("timestamp").asc).fetchAll(db)
                    var deleted = 0
                    for old in oldestAll {
                        if deleted >= excess { break }
                        if let sid = old.sessionId, exemptSessions.contains(sid) { continue }
                        try old.delete(db)
                        evictedTurns.append(old)
                        deleted += 1
                    }
                }

                // CHAR budget — evict oldest (skipping active-compose) until under budget.
                var totalChars = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(chars), 0) FROM chatTurn") ?? 0
                let maxChars = Self.maxExchanges * Self.charsPerExchange
                if totalChars > maxChars {
                    let oldestTurns = try ChatTurn.order(Column("timestamp").asc).fetchAll(db)
                    for oldest in oldestTurns {
                        guard totalChars > maxChars else { break }
                        if let sid = oldest.sessionId, exemptSessions.contains(sid) { continue }
                        totalChars -= oldest.chars
                        try oldest.delete(db)
                        evictedTurns.append(oldest)
                    }
                }

                // THE LAST STATEMENT INSIDE THE SAVEPOINT, deliberately. Every deletion
                // above has already been decided against `exemptSessions`; this asks the
                // one question those per-row checks cannot — did ANY compose open while
                // this sweep was running? Only `register` moves the counter, so a compose
                // that is merely open and untouched never trips it and the sweep is not
                // starved.
                guard DraftSessionRegistry.shared.registrationGeneration() == registrationsAtStart else {
                    throw ComposeRegisteredDuringEviction()
                }
                return .commit
            }
        } catch is ComposeRegisteredDuringEviction {
            // The savepoint rolled back, so nothing was deleted and the caller must not
            // be told otherwise (it cascades these ids to the id translator). The
            // caller's own INSERT sits OUTSIDE this savepoint and is untouched.
            evictedTurns = []
            if DebugModeManager.isLoggingEnabled() {
                print("[ChatStore] Turn-budget sweep rolled back — a compose registered while it was in flight; the next append retries")
            }
        }

        return evictedTurns
    }

    // MARK: - Clear

    /// Delete all chat sessions and history.
    func clearAll() async throws {
        _ = try await AppDatabase.dbPool.write { db in
            try ChatTurn.deleteAll(db)
            try ChatHistoryTurn.deleteAll(db)
        }
        // Also wipe memory.db — otherwise `memory_search` keeps surfacing
        // "cleared" conversations. See ADR-IOS-034.
        await MemoryIndex.shared.deleteAll()
        BackgroundSyncLogger.logDebug("[ChatStore] Cleared all chat history")
    }

    // MARK: - Delete Specific Turns

    /// Delete session turns by their IDs (for re-send/fork in DynamicIslandChat).
    /// Also deletes from chatHistory to avoid orphaned entries.
    /// Memory.db rows are evicted per-turn by `chatHistoryId`.
    func deleteTurns(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        _ = try await AppDatabase.dbPool.write { db in
            try ChatTurn.filter(ids.contains(Column("id"))).deleteAll(db)
            try ChatHistoryTurn.filter(ids.contains(Column("id"))).deleteAll(db)
        }
        await MemoryIndex.shared.deleteTurns(chatHistoryIds: ids)
        BackgroundSyncLogger.logDebug("[ChatStore] Deleted \(ids.count) session+history turns")
    }

    /// Delete history turns by their IDs (for swipe-to-delete in ChatHistoryView).
    /// Memory.db rows are evicted per-turn by `chatHistoryId`.
    func deleteHistoryTurns(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        _ = try await AppDatabase.dbPool.write { db in
            try ChatHistoryTurn.filter(ids.contains(Column("id"))).deleteAll(db)
        }
        await MemoryIndex.shared.deleteTurns(chatHistoryIds: ids)
        BackgroundSyncLogger.logDebug("[ChatStore] Deleted \(ids.count) history turns")
    }

    // MARK: - Convert to API Messages

    /// Convert persisted turns into CompletionsMessages for the API.
    /// System message is NOT included — caller prepends it.
    func turnsToMessages(_ turns: [ChatTurn]) -> [CompletionsMessage] {
        turns.compactMap { turn in
            switch turn.role {
            case "user":
                guard let userMessage = turn.userMessage else { return nil }
                return CompletionsMessage(
                    role: "user",
                    content: "chat_converse",
                    vars: [
                        "user_message": .string(userMessage),
                        "time_stamp": .string(AIService.formatTimestampForAgent(
                            Date(timeIntervalSince1970: turn.timestamp / 1000)
                        )),
                    ]
                )
            case "assistant":
                // Skip session_break and other structural turns
                if turn.type == "session_break" { return nil }
                guard turn.isSentToModel else { return nil }
                let values = PrivacyValues(json: turn.privacyValues)
                var vars: [String: JSONValue] = [:]
                if let thinking = turn.thinkingContent {
                    vars["thinking"] = .encoded(PrivacyEncodedText(text: thinking, values: values))
                }
                // The stored answer and its reasoning, resent with their tokens carried.
                return CompletionsMessage(
                    role: "assistant",
                    content: turn.content,
                    vars: vars,
                    contentValues: values
                )
            default:
                return nil
            }
        }
    }

    // MARK: - Turn Count

    func turnCount() throws -> Int {
        try AppDatabase.dbPool.read { db in
            try ChatTurn.fetchCount(db)
        }
    }

    // MARK: - Session Loading

    /// A loaded session with its turns and metadata.
    struct ChatSession: Sendable, Identifiable {
        let id: String  // sessionId
        let turns: [ChatTurn]
        let lastActivity: Date  // max(timestamp) of turns in this session
        let remindersSnapshot: [Reminder]?  // v20: reminders shown when session started
        let emailContext: EmailContextSnapshot?  // v22: email being discussed in message-detail sessions
    }

    /// SQL predicate scoping the inbox-session list per mode. Demo chat
    /// sessions always carry the `demo:` sessionId prefix (see
    /// `DemoModeStore.scopedSessionId`): in demo mode ONLY demo sessions are
    /// listed (minus demo thread/compose contexts, which have their own load
    /// paths); in normal mode demo sessions are excluded entirely. A `msg:`
    /// session is a per-email chat `v107` found no email for (ADR-IOS-114); it
    /// stays out of the list as it always has.
    /// Static + pure so tests can run it against an in-memory DB.
    nonisolated static func inboxSessionScopeSQL(demoActive: Bool) -> String {
        demoActive
            ? "sessionId LIKE 'demo:%' AND sessionId NOT LIKE 'demo:thread:%' AND sessionId NOT LIKE 'demo:msg:%' AND sessionId NOT LIKE 'demo:compose:%'"
            : "sessionId NOT LIKE 'demo:%' AND sessionId NOT LIKE 'thread:%' AND sessionId NOT LIKE 'msg:%' AND sessionId NOT LIKE 'compose:%'"
    }

    /// Load the last K distinct **inbox** sessions, ordered newest-last (rightmost in swipe UI).
    /// Excludes thread sessions (sessionId LIKE 'thread:%', and leftover 'msg:%') and compose sessions
    /// (sessionId LIKE 'compose:%') — those are loaded separately via loadContextSession().
    /// `demoActive` scopes the list to demo-only / demo-free (see inboxSessionScopeSQL).
    func loadSessions(limit: Int, demoActive: Bool) throws -> [ChatSession] {
        try AppDatabase.dbPool.read { db in
            // Get distinct sessionIds ordered by max timestamp DESC, limited to K
            // Filter out msg-detail and compose sessions (they have their own load paths)
            let sessionRows = try Row.fetchAll(db, sql: """
                SELECT sessionId, MAX(timestamp) as maxTs
                FROM chatTurn
                WHERE sessionId IS NOT NULL
                  AND \(Self.inboxSessionScopeSQL(demoActive: demoActive))
                GROUP BY sessionId
                ORDER BY maxTs DESC
                LIMIT ?
            """, arguments: [limit])

            // Load turns for each session
            var sessions: [ChatSession] = []
            for row in sessionRows {
                let sid: String = row["sessionId"]
                let maxTs: Double = row["maxTs"]
                let turns = try ChatTurn
                    .filter(Column("sessionId") == sid)
                    .order(Column("timestamp").asc)
                    .fetchAll(db)
                // Decode reminder snapshot from first turn (if present)
                let reminders: [Reminder]? = turns.first?.remindersSnapshot.flatMap {
                    Self.decodeRemindersSnapshot($0)
                }
                // Decode email context from first turn (if present)
                let emailCtx: EmailContextSnapshot? = turns.first?.emailContextJSON.flatMap {
                    Self.decodeEmailContext($0)
                }
                sessions.append(ChatSession(
                    id: sid,
                    turns: turns,
                    lastActivity: Date(timeIntervalSince1970: maxTs / 1000),
                    remindersSnapshot: reminders,
                    emailContext: emailCtx
                ))
            }

            // Reverse so newest is LAST (rightmost in TabView)
            return sessions.reversed()
        }
    }

    // MARK: - Context Session Loading

    /// Load a single session by exact sessionId (for message-detail or compose contexts).
    /// Returns nil if no turns exist for this sessionId.
    func loadContextSession(sessionId: String) throws -> ChatSession? {
        try AppDatabase.dbPool.read { db in
            let turns = try ChatTurn
                .filter(Column("sessionId") == sessionId)
                .order(Column("timestamp").asc)
                .fetchAll(db)
            guard !turns.isEmpty else { return nil }
            let maxTs = turns.last?.timestamp ?? 0
            let reminders: [Reminder]? = turns.first?.remindersSnapshot.flatMap {
                Self.decodeRemindersSnapshot($0)
            }
            let emailCtx: EmailContextSnapshot? = turns.first?.emailContextJSON.flatMap {
                Self.decodeEmailContext($0)
            }
            return ChatSession(
                id: sessionId,
                turns: turns,
                lastActivity: Date(timeIntervalSince1970: maxTs / 1000),
                remindersSnapshot: reminders,
                emailContext: emailCtx
            )
        }
    }

    /// Dereference numeric IDs in a session's turns: replace raw `[Email](N)` in `content`
    /// with the resolved `renderedContent`. This ensures that once a session leaves the active
    /// state (expires, gets archived), its turns are searchable by subject/name and don't
    /// depend on ChatIdTranslator mappings that may be freed later.
    ///
    /// Only updates assistant turns where renderedContent differs from content.
    /// User turns already have `renderedContent` = raw text (without enriched prefix).
    func dereferenceSessionTurns(sessionId: String) throws {
        try AppDatabase.dbPool.write { db in
            let turns = try ChatTurn
                .filter(Column("sessionId") == sessionId)
                .fetchAll(db)
            var updated = 0
            for turn in turns {
                guard let rendered = turn.renderedContent, rendered != turn.content else { continue }
                // Replace content with dereferenced version
                try db.execute(
                    sql: "UPDATE chatTurn SET content = ? WHERE id = ?",
                    arguments: [rendered, turn.id]
                )
                updated += 1
            }
            if updated > 0 {
                if DebugModeManager.isLoggingEnabled() {
                    print("[ChatStore] Dereferenced \(updated) turns in session \(sessionId.prefix(30))")
                }
            }
        }
    }

    /// Delete all turns for a session (used on send to clean up compose sessions).
    func deleteSessionTurns(sessionId: String) throws {
        _ = try AppDatabase.dbPool.write { db in
            try ChatTurn.filter(Column("sessionId") == sessionId).deleteAll(db)
        }
        BackgroundSyncLogger.logDebug("[ChatStore] Deleted turns for session \(sessionId)")
    }

    // MARK: - StableId Helpers

    /// PORT — v2final `ChatStore.extractAccountAndStableId(from:)`, which REPLACED
    /// that branch's `extractStableId(from:)` (v3's twin, removed here — it had no
    /// other callers). Parse a msg-detail sessionId "msg:{accountId}:{stableId}"
    /// (optionally "demo:"-prefixed) into its components. Splits on the FIRST ':'
    /// after "msg:" so a stableId that itself contains colons round-trips. The
    /// session account is authoritative for identity scoping. Rejects empty account
    /// or empty stable components; non-message sessions (compose:/inbox/malformed)
    /// return nil.
    static func extractAccountAndStableId(from sessionId: String) -> (accountId: String, stableId: String)? {
        var sid = sessionId
        if sid.hasPrefix("demo:") { sid = String(sid.dropFirst(5)) }
        guard sid.hasPrefix("msg:") else { return nil }
        let after = String(sid.dropFirst(4)) // drop "msg:"
        guard let ci = after.firstIndex(of: ":") else { return nil }
        let accountId = String(after[..<ci])
        let stableId = String(after[after.index(after: ci)...])
        guard !accountId.isEmpty, !stableId.isEmpty else { return nil }
        return (accountId, stableId)
    }

    /// The chat session id of the email with this stable id in this account,
    /// "msg:{accountId}:{stableId}" (`extractAccountAndStableId` reads it back).
    /// A demo chat stores it with the "demo:" prefix (`DemoModeStore.scopedSessionId`).
    static func messageSessionId(accountId: String, stableId: String) -> String {
        "msg:\(accountId):\(stableId)"
    }

    /// Both forms a message chat's session id is stored under: the user's own
    /// and a demo's.
    static func storedForms(ofSessionId sessionId: String) -> [String] {
        [sessionId, "demo:\(sessionId)"]
    }

    /// The saved chat of each re-keyed email follows it, in the re-key's own
    /// transaction: its turns and history move to the session id of the email's
    /// new stable id, and the email its turns name becomes the new row. A chat is
    /// never left on an id no email has, and a crash cannot split the move from
    /// the chat. Every statement is bounded by `chatTurn_sessionId` or
    /// `chatHistory_sessionId`: per re-keyed email, one statement per stored
    /// form, three when its stable id changed (at most six seeks).
    /// memory.db's copy of the session id moves after the commit
    /// (`MemoryIndex.followSessions`).
    ///
    /// A re-key no producer posts (the date-window RFC repair of a row with a
    /// real id, a move's collision arm) is not followed here. For those a
    /// reopened chat found under the email's stable id names the email it was
    /// opened on in its next turn's context; its old links and its session stay
    /// as they are (`DynamicIslandChatButton`, #969). A row a move dropped
    /// with no proven destination is not re-keyed at all: its pill is retired
    /// (`ChatIdTranslator.retireMappings`), and a re-point of a retired pill
    /// is refused (`ChatIdTranslator.remapRealId`).
    static func followRekeyedEmails(_ records: [HeaderRekeyRecord], db: Database) throws {
        for record in records {
            guard let ids = record.stableIds else { continue }
            let old = messageSessionId(accountId: ids.accountId, stableId: ids.old)
            let new = messageSessionId(accountId: ids.accountId, stableId: ids.new)
            for (oldForm, newForm) in zip(storedForms(ofSessionId: old), storedForms(ofSessionId: new)) {
                if ids.changed {
                    try db.execute(
                        sql: "UPDATE chatTurn SET sessionId = ? WHERE sessionId = ?",
                        arguments: [newForm, oldForm])
                    try db.execute(
                        sql: "UPDATE chatHistory SET sessionId = ? WHERE sessionId = ?",
                        arguments: [newForm, oldForm])
                }
                // The email a session's first turn names (`EmailContextSnapshot`),
                // which a resumed session and the eviction check read first.
                try db.execute(
                    sql: """
                        UPDATE chatTurn SET emailContextJSON = json_set(emailContextJSON, '$.messageHeaderId', ?)
                        WHERE sessionId = ? AND json_extract(emailContextJSON, '$.messageHeaderId') = ?
                        """,
                    arguments: [record.newHeaderId, newForm, record.oldHeaderId])
            }
        }
    }

    // MARK: - Inbox Session Eviction

    /// Evict inbox chat sessions beyond the limit (oldest first).
    /// Uses the user-configurable "Sessions" setting.
    @discardableResult
    func evictInboxSessions(limit: Int) throws -> Int {
        try Self.evictInboxSessionsImpl(dbPool: AppDatabase.dbPool, limit: limit)
    }

    nonisolated func evictInboxSessionsSync(dbPool: PrioritizedDatabase, limit: Int) throws -> Int {
        try Self.evictInboxSessionsImpl(dbPool: dbPool, limit: limit)
    }

    private static func evictInboxSessionsImpl(dbPool: PrioritizedDatabase, limit: Int) throws -> Int {
        try dbPool.write { db in
            // Demo sessions are excluded (demoActive: false scope): they are
            // wiped wholesale on demo exit and must not crowd out (or be
            // counted against) the user's inbox-session limit.
            let sessionRows = try Row.fetchAll(db, sql: """
                SELECT sessionId, MAX(timestamp) as maxTs
                FROM chatTurn
                WHERE sessionId IS NOT NULL
                  AND \(inboxSessionScopeSQL(demoActive: false))
                GROUP BY sessionId
                ORDER BY maxTs DESC
            """)

            var evicted = 0
            for (index, row) in sessionRows.enumerated() {
                if index < limit { continue }
                let sid: String = row["sessionId"]
                _ = try ChatTurn.filter(Column("sessionId") == sid).deleteAll(db)
                evicted += 1
            }
            if evicted > 0 {
                if DebugModeManager.isLoggingEnabled() {
                    print("[ChatStore] Evicted \(evicted) inbox sessions (limit=\(limit))")
                }
            }
            return evicted
        }
    }

    /// PORT — v2final `ChatStore.findByStableId(_:accountId:db:)`. Resolve a
    /// MessageHeader by the session's stable-identity `anchor`, SCOPED to
    /// `accountId`. Used as the fallback when the GRDB PK is stale after an IMAP
    /// folder move.
    ///
    /// ⚑ THE KEY IS UNCHANGED AND STILL RFC-822-BASED — `rfc822MessageId`, exactly
    /// as before. This adds a SCOPE (`accountId`), not a keying scheme: chat binding
    /// is CONTENT identity ("same content ⇒ same key"), never the provider-id keying
    /// the durable action queue uses. Without the scope the lookup searched
    /// `rfc822MessageId` GLOBALLY, so a session in account A could bind to account
    /// B's copy of the same message.
    ///
    /// Only a CANONICAL RFC anchor is resolvable here (rfc822 is the move-durable
    /// identity); a token/bare anchor is NOT globally matched — a bare "123" must
    /// never bind a row whose stored rfc822 is the malformed literal "123". The PK
    /// strategy at each caller already covers the token/bare row.
    /// `MessageIdentity.comparableRfc822Identity` is this branch's name for the
    /// reference's `MessageIdentity.durableActionRFC822MessageId` (see that symbol's
    /// doc comment: renamed because v3 reversed the RFC-keyed action queue, ported
    /// verbatim in semantics, and it is the identity-COMPARISON form — the one this
    /// call needs — not the key-MINTING form).
    ///
    /// Deterministic inbox-preferred pick among same-account, same-RFC copies
    /// (siblings = one logical message), so a resolve never flip-flops between an
    /// Inbox row and its Archive twin.
    ///
    /// 🚨 `INDEXED BY messageHeader_rfc822MessageId` IS NOT DECORATION, AND THE
    /// HINT — NOT THE `accountId` SCOPE — IS WHAT THIS DEFENDS (R13-U11). Adding
    /// the scope was correct and stays; what it did to the PLAN was not. With no
    /// stat row for a full index — the ordinary state of a fresh install, see
    /// `MessageContentStore.ownersSQL` for why an `ANALYZE`d-but-empty table is
    /// still that regime — SQLite preferred `messageHeader_accountId_messageId
    /// (accountId=?)` and WALKED THE ACCOUNT instead of seeking the RFC id.
    /// Measured on the v83 schema, 100k rows, 90k in the account, SQLite 3.51.0
    /// (Mac; a device is 2–4× slower), median of 7:
    ///
    /// ```
    ///                     empty stats   ANALYZEd
    ///   no hint             13.161 ms    0.048 ms   ← accountId=? walk, then seek
    ///   INDEXED BY rfc822    0.013 ms    0.043 ms
    /// ```
    ///
    /// ~1000× in the regime that matters and no cost in the other, because the
    /// hint names the index the planner picks anyway once it has statistics.
    /// It was reachable there: `evictMessageDetailSessionsImpl` looped every
    /// `msg:%` session INSIDE `dbPool.write` and fell through to this function
    /// when the PK lookup failed, and in `SyncEngine.runWALMaintenance` chat
    /// eviction runs BEFORE the one-shot whole-DB `ANALYZE`. Since `v107`
    /// (ADR-IOS-114) eviction checks a thread by `ChatThreadKey.memberSQL`;
    /// this function now serves `resolveMessageHeaderId`.
    ///
    /// ⚠️ Fail-safe: a migration that renames or drops the index makes this
    /// statement THROW rather than silently walk. The callers treat a throw as
    /// "unresolved", which is the same disposition as "no row", never a wrong
    /// binding.
    static func findByStableId(_ anchor: String, accountId: String, db: Database) throws -> MessageHeader? {
        guard let canonical = MessageIdentity.comparableRfc822Identity(anchor) else { return nil }
        return try MessageHeader.fetchOne(db, sql: findByStableIdSQL, arguments: [canonical, accountId])
    }

    /// The statement `findByStableId` runs, named so the plan invariant is
    /// asserted against production's own SQL (`MessageContentStore.ownersSQL`
    /// precedent) rather than a copy that could drift.
    static let findByStableIdSQL = """
        SELECT * FROM messageHeader INDEXED BY messageHeader_rfc822MessageId
        WHERE rfc822MessageId = ? AND accountId = ?
        ORDER BY isInInbox DESC, id ASC
        LIMIT 1
        """

    // MARK: - Memory Turn Cap Eviction

    /// Enforce the global max-turns cap for chat history (memory). Deletes the oldest
    /// history turns until the total count is at or below the limit.
    /// This is the user-configurable "Memory" setting — controls how many turns
    /// MemorySearchTool can recall. Default 5000, configurable in settings.
    /// Only affects chatHistory table — chatTurn (sessions) has its own eviction.
    ///
    /// Returns the IDs of evicted turns so the caller can cascade to memory.db.
    /// Stage A's B−A orphan prune would catch any stragglers on next sync startup,
    /// but an immediate cascade avoids the lag window where `memory_search` could
    /// surface content the user configured away. See ADR-IOS-034.
    @discardableResult
    func evictHistoryBeyondCap(maxTurns: Int) throws -> [String] {
        try Self.evictHistoryBeyondCapImpl(dbPool: AppDatabase.dbPool, maxTurns: maxTurns)
    }

    /// Nonisolated eviction for background maintenance thread.
    nonisolated func evictHistoryBeyondCapSync(dbPool: PrioritizedDatabase, maxTurns: Int) throws -> [String] {
        try Self.evictHistoryBeyondCapImpl(dbPool: dbPool, maxTurns: maxTurns)
    }

    private static func evictHistoryBeyondCapImpl(dbPool: PrioritizedDatabase, maxTurns: Int) throws -> [String] {
        // PORT — v2final `ChatStore.evictHistoryBeyondCapImpl`. Never cap-evict history
        // turns of a compose session the user currently has OPEN. The cap stays a SOFT
        // target: only the oldest INACTIVE turns are selected, so active compose history
        // survives even if it keeps total > cap.
        //
        // 🚨 CHEAP FIRST FILTER ONLY. ⚠️ CORRECTED 2026-08-05: "never cap-evict history
        // turns of a compose the user currently has OPEN" was not what this code did.
        // This read happens BEFORE `dbPool.write` opens, so a compose that called
        // `register` in between was absent from the exemption and its history rows were
        // selected and DELETED — the stale-snapshot shape `DraftSessionRegistry`'s doc
        // header forbids, and the shape `DraftStore.deleteOrphanedComposeSessions` carried until
        // `eda55f4ca` the same day. The exemption actually used is the union with a
        // LIVE read taken inside the write block, below.
        //
        // 🚨 **AND A LIVE RE-ASK IS STILL NOT ENOUGH ON ITS OWN.** A compose that
        // registers AFTER the live read below but before the commit is absent from the
        // `NOT IN` list, so its history rows are already selected and deleted inside
        // the open transaction. Same class `DraftStore.deleteOrphanedComposeSessions` closed in
        // `20cd7b688` and left open here for one round (`MIS-006`). This function
        // therefore also records `registrationGeneration()` before opening the write
        // and re-checks it as the LAST statement inside it, throwing to roll the whole
        // transaction back. That is safe here — unlike `enforceTurnBudgets`, this
        // transaction contains NOTHING but the eviction, so nothing of the user's is
        // discarded with it.
        let snapshotComposeSessions = DraftSessionRegistry.shared.activeComposeSessionIds()
        let registrationsAtStart = DraftSessionRegistry.shared.registrationGeneration()
        do {
        return try dbPool.write { db in
            let totalCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chatHistory") ?? 0
            guard totalCount > maxTurns else { return [] }
            let excess = totalCount - maxTurns
            // Snapshot ∪ LIVE, INSIDE the transaction and AT the deletion decision —
            // that is what makes it the authority. This site builds its exemption into
            // the SELECT's `NOT IN` list, so "live" means deriving that list here
            // rather than before the write opened.
            //
            // ONCE per sweep (Rule A6), and deliberately AFTER the `guard` above: the
            // set feeds one SQL statement, so there is no per-row question to ask, and
            // the common under-cap no-op path now takes no registry read at all.
            //
            // RESIDUAL, stated precisely rather than claimed closed: the window narrows
            // from [pre-transaction sample .. commit] to [this line .. commit] — the id
            // SELECT and the DELETE. A `register` landing inside that remnant still
            // misses. `chatTurn` (the resumable session rows the open compose actually
            // renders) is a different table and is untouched here, so the loss in that
            // remnant is memory-search recall, not the text on screen.
            let activeComposeSessions = snapshotComposeSessions
                .union(DraftSessionRegistry.shared.activeComposeSessionIds())
            // Capture the IDs BEFORE deletion so we can cascade to memory.db. Select
            // the oldest EVICTABLE ids: exclude active compose sessions. NULL-safe —
            // `sessionId IS NULL OR sessionId NOT IN (...)` keeps null/non-compose rows
            // eligible (a bare `NOT IN` yields NULL for a null sessionId, which would
            // wrongly immortalize it). Empty active set → the plain query (avoids the
            // invalid `NOT IN ()`).
            let evictedIds: [String]
            if activeComposeSessions.isEmpty {
                evictedIds = try String.fetchAll(db, sql: """
                    SELECT id FROM chatHistory ORDER BY timestamp ASC LIMIT ?
                """, arguments: [excess])
            } else {
                let activeArr = Array(activeComposeSessions)
                let ph = Array(repeating: "?", count: activeArr.count).joined(separator: ",")
                var args: [DatabaseValueConvertible] = activeArr
                args.append(excess)
                evictedIds = try String.fetchAll(db, sql: """
                    SELECT id FROM chatHistory
                    WHERE (sessionId IS NULL OR sessionId NOT IN (\(ph)))
                    ORDER BY timestamp ASC LIMIT ?
                """, arguments: StatementArguments(args))
            }
            guard !evictedIds.isEmpty else { return [] }
            let placeholders = Array(repeating: "?", count: evictedIds.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM chatHistory WHERE id IN (\(placeholders))",
                arguments: StatementArguments(evictedIds)
            )
            if DebugModeManager.isLoggingEnabled() {
                print("[ChatStore] Evicted \(evictedIds.count) history turns (cap=\(maxTurns), was=\(totalCount))")
            }
            // THE LAST STATEMENT INSIDE THE TRANSACTION — see the header. Only
            // `register` moves the counter, so an already-open, untouched compose
            // never trips it and the cap sweep is not starved.
            guard DraftSessionRegistry.shared.registrationGeneration() == registrationsAtStart else {
                throw ComposeRegisteredDuringEviction()
            }
            return evictedIds
        }
        } catch is ComposeRegisteredDuringEviction {
            // Rolled back — nothing was deleted, so the caller must cascade nothing to
            // memory.db. The next maintenance pass retries against a registry that now
            // includes the new compose.
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatStore] History cap eviction rolled back — a compose registered while the sweep was in flight; retrying on the next pass")
            }
            return []
        }
    }

    // MARK: - Thread Session Eviction

    /// Evict old thread chat sessions beyond the limit (ADR-IOS-114).
    /// A thread with any email still in the Inbox is exempt (kept indefinitely)
    /// and does not count toward the limit. A leftover `msg:` chat, one `v107`
    /// found no email for, has no Inbox email and is cleared like any other.
    @discardableResult
    func evictMessageDetailSessions(limit: Int) throws -> Int {
        try Self.evictMessageDetailSessionsImpl(dbPool: AppDatabase.dbPool, limit: limit)
    }

    /// Nonisolated eviction for background maintenance thread.
    nonisolated func evictMessageDetailSessionsSync(dbPool: PrioritizedDatabase, limit: Int) throws -> Int {
        try Self.evictMessageDetailSessionsImpl(dbPool: dbPool, limit: limit)
    }

    private static func evictMessageDetailSessionsImpl(dbPool: PrioritizedDatabase, limit: Int) throws -> Int {
        try dbPool.write { db in
            let sessionRows = try Row.fetchAll(db, sql: """
                SELECT sessionId, MAX(timestamp) as maxTs
                FROM chatTurn
                WHERE sessionId LIKE 'thread:%' OR sessionId LIKE 'msg:%'
                GROUP BY sessionId
                ORDER BY maxTs DESC
            """)

            var kept = 0
            var evicted = 0
            for row in sessionRows {
                let sid: String = row["sessionId"]
                if try isThreadInInbox(sessionId: sid, db: db) { continue }
                kept += 1
                if kept > limit {
                    // Delete session turns. History (chatHistory) is a separate table
                    // with dereferenced content — it's preserved by the turn cap setting.
                    _ = try ChatTurn.filter(Column("sessionId") == sid).deleteAll(db)
                    evicted += 1
                }
            }
            if evicted > 0 {
                if DebugModeManager.isLoggingEnabled() {
                    print("[ChatStore] Evicted \(evicted) thread chat sessions (limit=\(limit))")
                }
            }
            return evicted
        }
    }

    /// Whether any email of a thread session's thread is in the Inbox: a row of the
    /// key's account and thread with `isInInbox` (`ChatThreadKey.memberSQL`).
    static func isThreadInInbox(sessionId: String, db: Database) throws -> Bool {
        guard let (accountId, threadId) = ChatThreadKey.parse(sessionId) else { return false }
        return try Bool.fetchOne(db, sql: isThreadInInboxSQL, arguments: [accountId, threadId, threadId]) ?? false
    }

    /// The statement `isThreadInInbox` runs, named so its plan is tested.
    static let isThreadInInboxSQL = "SELECT EXISTS(SELECT 1 FROM messageHeader WHERE \(ChatThreadKey.memberSQL) AND isInInbox = 1)"

    // MARK: - Compose Session Eviction

    /// Evict compose chat sessions older than TTL days.
    /// Compose sessions are NOT resumable — each new compose creates a fresh session.
    /// Old compose turns are kept for MemorySearchTool until TTL expires, then deleted.
    /// Compose edits don't contain [Email](N) references, so no dereferencing needed.
    @discardableResult
    func evictComposeSessions(ttlDays: Int) throws -> Int {
        try Self.evictComposeSessionsImpl(dbPool: AppDatabase.dbPool, ttlDays: ttlDays)
    }

    /// Nonisolated eviction for background maintenance thread.
    nonisolated func evictComposeSessionsSync(dbPool: PrioritizedDatabase, ttlDays: Int) throws -> Int {
        try Self.evictComposeSessionsImpl(dbPool: dbPool, ttlDays: ttlDays)
    }

    private static func evictComposeSessionsImpl(dbPool: PrioritizedDatabase, ttlDays: Int) throws -> Int {
        let cutoffMs = (Date().timeIntervalSince1970 - Double(ttlDays) * 86400) * 1000
        // PORT — v2final `ChatStore.evictComposeSessionsImpl`. Never TTL-sweep a compose
        // session the user currently has OPEN. A REOPENED compose whose turns are all
        // older than the TTL would otherwise lose its live chat history while on screen
        // (no race required).
        //
        // 🚨 CHEAP FIRST FILTER ONLY — and the race the parenthetical above did not
        // cover was real. ⚠️ CORRECTED 2026-08-05: this read happens BEFORE
        // `dbPool.write` opens, so a compose REOPENED after this line but before the
        // commit was absent from the exemption and the sweep deleted its authored turns
        // while it was on screen. That is the stale-snapshot shape
        // `DraftSessionRegistry`'s doc header forbids, and the direct analogue of
        // `DraftStore.deleteOrphanedComposeSessions`'s loop, fixed in `eda55f4ca` the same
        // day. The loop below re-asks the registry LIVE at each deletion decision.
        //
        // 🚨 **AND THE PER-ROW LIVE RE-ASK IS STILL NOT ENOUGH ON ITS OWN.** A compose
        // that registers AFTER its own session row was examined cannot be seen by any
        // per-row check — its turns are by then deleted inside the open transaction.
        // Same class `DraftStore.deleteOrphanedComposeSessions` closed in `20cd7b688` and left open here
        // for one round (`MIS-006`). This function therefore also records
        // `registrationGeneration()` before opening the write and re-checks it as the
        // LAST statement inside it, throwing to roll the whole transaction back. Safe
        // here — unlike `enforceTurnBudgets`, this transaction contains nothing but
        // the eviction.
        let activeComposeSessions = DraftSessionRegistry.shared.activeComposeSessionIds()
        let registrationsAtStart = DraftSessionRegistry.shared.registrationGeneration()
        do {
        return try dbPool.write { db in
            let sessionRows = try Row.fetchAll(db, sql: """
                SELECT sessionId, MAX(timestamp) as maxTs
                FROM chatTurn
                WHERE sessionId LIKE 'compose:%'
                GROUP BY sessionId
                HAVING maxTs < ?
            """, arguments: [cutoffMs])

            var evicted = 0
            for row in sessionRows {
                let sid: String = row["sessionId"]
                // Snapshot first (cheap), then the LIVE registry as the authority —
                // this is the point at which THIS session's deletion is decided, so
                // this is where the question has to be asked. Mirrors
                // `DraftStore.deleteOrphanedComposeSessions`'s loop exactly.
                //
                // Per-row is affordable here and is NOT the `enforceTurnBudgets` case
                // (Rule A6): `sessionRows` is the DISTINCT expired `compose:%` sessions
                // in `chatTurn`, and `chatTurn` is itself capped at
                // `maxExchanges * 2` rows by `enforceTurnBudgets`, so this loop is tens
                // of iterations on a background maintenance pass, not thousands on the
                // append path. `activeComposeSessionIds()` is O(open composes) — 0–2.
                //
                // RESIDUAL, stated precisely rather than claimed closed: the window
                // narrows from [pre-transaction sample .. commit] to [this session's
                // own check .. commit]. A `register` landing after this session has
                // already been examined still misses, because the rows are by then
                // deleted inside the open transaction.
                if activeComposeSessions.contains(sid)
                    || DraftSessionRegistry.shared.activeComposeSessionIds().contains(sid) { continue }
                _ = try ChatTurn.filter(Column("sessionId") == sid).deleteAll(db)
                evicted += 1
            }
            if evicted > 0 {
                if DebugModeManager.isLoggingEnabled() {
                    print("[ChatStore] Evicted \(evicted) compose sessions (ttl=\(ttlDays) days)")
                }
            }
            // THE LAST STATEMENT INSIDE THE TRANSACTION — see the header. Only
            // `register` moves the counter, so an already-open, untouched compose
            // never trips it and the TTL sweep is not starved.
            guard DraftSessionRegistry.shared.registrationGeneration() == registrationsAtStart else {
                throw ComposeRegisteredDuringEviction()
            }
            return evicted
        }
        } catch is ComposeRegisteredDuringEviction {
            // Rolled back — nothing was deleted. The next maintenance pass retries
            // against a registry that now includes the new compose.
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatStore] Compose-session TTL sweep rolled back — a compose registered while it was in flight; retrying on the next pass")
            }
            return 0
        }
    }

    // MARK: - Message Header ID Resolution

    /// Resolve a possibly-stale messageHeaderId to the current GRDB PK.
    /// Strategy 1: PK lookup. Strategy 2: account-scoped stable-identity re-resolve.
    func resolveMessageHeaderId(originalId: String, sessionId: String) throws -> String? {
        try AppDatabase.dbPool.read { db in
            try Self.resolveMessageHeaderId(originalId: originalId, sessionId: sessionId, db: db)
        }
    }

    /// PORT — v2final `ChatStore.resolveMessageHeaderId(originalId:sessionId:db:)`, the
    /// testable core of the wrapper above (the actor method reads the global pool).
    /// Strategy 1: PK lookup, unchanged. Strategy 2: the session's stable-identity
    /// anchor, re-resolved ACCOUNT-SCOPED (see `findByStableId`) so a stale PK in
    /// account A can never resolve onto account B's copy of the same RFC id.
    static func resolveMessageHeaderId(originalId: String, sessionId: String, db: Database) throws -> String? {
        if try MessageHeader.fetchOne(db, key: originalId) != nil {
            return originalId
        }
        if let (acct, anchor) = extractAccountAndStableId(from: sessionId),
           let header = try findByStableId(anchor, accountId: acct, db: db) {
            return header.id
        }
        return nil
    }

    // MARK: - Reminder Snapshot Encoding

    /// Codable struct for persisting reminder snapshots (subset of Reminder fields).
    private struct ReminderSnapshot: Codable {
        let content: String
        let dueDate: String?
        let dueTime: String?
        let source: String
        let hash: String
        let subject: String?
        let from: String?
        /// The reminder's entries (`PrivacyValues.json`), so the session page shows the snapshot decoded. Nil in a
        /// snapshot written before entries were kept.
        let values: String?
    }

    /// Encode reminders to JSON string for storage in chatTurn.remindersSnapshot.
    static func encodeRemindersSnapshot(_ reminders: [Reminder]) -> String? {
        let snapshots = reminders.map {
            ReminderSnapshot(
                content: $0.content, dueDate: $0.dueDate, dueTime: $0.dueTime,
                source: $0.source, hash: $0.hash, subject: $0.subject, from: $0.from, values: $0.values.json
            )
        }
        guard let data = try? JSONEncoder().encode(snapshots) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Decode reminders from JSON string stored in chatTurn.remindersSnapshot.
    static func decodeRemindersSnapshot(_ json: String) -> [Reminder]? {
        guard let data = json.data(using: .utf8),
              let snapshots = try? JSONDecoder().decode([ReminderSnapshot].self, from: data) else { return nil }
        return snapshots.map {
            Reminder(
                type: "reminder",
                content: $0.content, dueDate: $0.dueDate, dueTime: $0.dueTime,
                source: $0.source, hash: $0.hash, enabled: true,
                action: nil, messageId: nil, uniqueId: nil,
                subject: $0.subject, from: $0.from,
                instruction: nil, scheduleDays: nil, scheduleDate: nil, scheduleTime: nil, timezone: nil, rawLine: nil,
                values: PrivacyValues(json: $0.values)
            )
        }
    }

    // MARK: - Email Context Snapshot Encoding

    /// Encode email context to JSON string for storage in chatTurn.emailContextJSON.
    static func encodeEmailContext(_ snapshot: EmailContextSnapshot) -> String? {
        guard let data = try? JSONEncoder().encode(snapshot) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Decode email context from JSON string stored in chatTurn.emailContextJSON.
    static func decodeEmailContext(_ json: String) -> EmailContextSnapshot? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(EmailContextSnapshot.self, from: data)
    }
}

/// Snapshot of email context for message-detail chat sessions.
/// Persisted in chatTurn.emailContextJSON so past sessions show which email was discussed.
struct EmailContextSnapshot: Codable, Sendable, Equatable {
    let messageHeaderId: String  // MessageHeader.id (for re-registering in ChatIdTranslator)
    let subject: String
    let from: String
}
