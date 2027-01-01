<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Where the body below reads:

>   - `InboxReadTool` (`Services/AI/Tools/InboxReadTool.swift`) — queries GRDB inbox, assigns numeric IDs via ChatIdTranslator, formats matching TB's `formatMailList`. Page size 10.

it now reads:

  - `InboxReadTool` (`Services/AI/Tools/InboxReadTool.swift`) — queries GRDB inbox, assigns numeric IDs via ChatIdTranslator, formats matching TB's `formatMailList`. Page size 50 (`Config.pageSize`, TB parity; this line said 10 before 2026-11-24). `readListing` counts and pages the inbox from `messageHeader_isInInbox_date` in normal mode (the demo boundary as excluded demo rowids), with the replaced count + LIMIT/OFFSET read kept as the oracle in `InboxReadListingDifferentialTests` (#1391).

Added after the line beginning "- **Factory reset**: `DELETE FROM chatTurn` included in SettingsView nuke":

- **Per-thread chat (2026-11-16)**: an email's chat is stored and read per thread, not per email; see [Topic 152](152-an-emails-tabmail-chat-is-its-threads.md) and ADR-IOS-114 decision 14.

**Amendment 2026-12-22, chat links (`ChatIdTranslator`, #941, #1894, #1900, #969, #1881).** A link in a chat opens its own email or does nothing.
- **Load:** a failed read of `chatIdMapping` leaves the translator unloaded. A new link then gets number 0 (`Config.unresolvableNumericId`), which opens nothing, and no row is written; the next use reads again. Never number from 1 while the stored numbers are unknown.
- **Load before a turn is saved** (`loadBeforeSavingTurn`): saving can evict the oldest turns, which the open chat still shows and sends; a load after it would drop the numbers only they name.
- **A folder gone from the server** (`SyncEngine.removeVanishedFolders`): its links go first, then its folder row, in two writes; `purgeVanishedFolders` drops the links made meanwhile. Never delete the folder row first: a stop between the two would leave links that a new folder at the same path, which numbers its mail afresh, points at another email.
- **Greyed out:** `isRetiredPill` is true for a number with no mapping too, not only for a retired one.
- **Tool output:** an ID field counts only at the start of a line or after a tab; the same words inside a line are an email's own text.
- **Resuming an email's chat** never moves its old links onto an email found only by Message-ID.
- **One list (2026-12-31, #2445):** the separate lists for background runs (`createIsolated`, `mergeFromIsolated`) had no caller and are gone. Scheduled tasks on iOS would bring them back in the form the add-on has then (`createIsolatedContext`).

**Amendment 2026-12-31, a number means one email while the app runs (#2445).** The pool of freed numbers, the reference counts and the sweep at 500 numbers are gone; what the text below says of eviction and sweep no longer holds.
- **Why:** they freed by the saved turns alone. The open chat keeps sending turns the budget pushed out, and one request lists many emails before any of them is in a saved turn, so a freed number came to name a second email in the same request.
- **When a number goes:** at the app's first load only, when nothing holds a number yet. `ensureLoadedFromDB` leaves out what no saved turn names, starts `nextId` above every number read, and deletes those rows after the read, address-matched (`deletePersistedMappingsStillNaming`) so a stand-in a move wrote meanwhile keeps its number. A failed delete is made up at the next start.
- **A link whose target is stored as an id** names its number too: `encodedRefs` reads it from the turn's own entries. It keeps the row only and never moves `nextId`.
- **The highest stored number always stays,** named or not. Saved reasoning (`thinkingContent`) goes back to the assistant with every later request and can name a number no answer names, in free text no pattern finds. Without that row, a start that gives no number would let the next one count again from lower down.
- **A folder reset or a folder that is gone** takes its numbers' rows with it. When the highest number is one of them, its row stays as the stand-in of a retired link (`retiredRealId`), written before the others are deleted, so it opens nothing and the next start still counts on from it (`purgeMappingsForFolder`). A folder reset calls it before its purge transaction, which deletes the rows too, and once more after it.
- **Clear All** keeps the counter: an open chat still holds the old numbers.
- **Only `ChatIdTranslator.shared` drops** (`dropsUnnamedNumbers: true`), at its one load. A list a test makes drops nothing, so it cannot delete the rows of a suite running beside it.

Added to "**MarkdownChatText**":

- **An address on its own (2026-12-31, #2437)** is made exact before Markdown reads the text; see [Topic 125](125-html-links-in-converted-text.md).

Added to "**KB Refinement**":

- **The turns stay apart (2026-12-23)**: the backend and the model tell the turns apart by the `[USER]:` / `[AGENT]:` in front of each. Inside a turn's text such a mark is sent with round brackets (`chatTurn`, on the finished text); the stored and the shown chat keep theirs. TB has the same rule (`CHAT_MARK` in `knowledgebase.js`), and both apps' tests share one table of spellings.
<!-- COMPANION-CURRENT-NOTE-END -->

### Agent Chat (ADR-IOS-022, ADR-IOS-023)
- **Mobile-native UX (ADR-IOS-023)**: iOS departs from TB's "infinite chat" UI while keeping backend architecture identical:
  - **No welcome-back/greeting bubbles** — reminders shown as top-of-chat cards instead
  - **Session history with swipe navigation** — past K sessions (configurable, default 10) shown as horizontally swipeable pages in TabView(.page). Rightmost = current/newest. Resuming an old session swaps the conversation history sent to the API.
  - **Multi-turn within session** — `sessionTurns` sent as `history` to API. When resuming an old session, that session's persisted turns become the history.
  - **Nudges become reminder cards** — urgent reminders get accent highlighting, tap to expand, dismiss to snooze
- **ChatStore** (`Services/AI/ChatStore.swift`) — `actor` with GRDB-backed `chatTurn` table. Matches TB's `persistentChatStore.js`.
  - `ChatTurn` model: id, timestamp (epoch ms), role, content, userMessage, type, chars, renderedContent, sessionId
  - Budget enforcement: 50 exchanges max (100 turns), 25K chars max, FIFO eviction in atomic write transaction
  - Turns still persisted for Settings > Chat History view, just not loaded back into live chat
- **AIChat** (`Services/AI/AIChat.swift`) — `AIService` extension for agent chat via completions API
  - Builds: system message (`system_prompt_agent`) + user message (`chat_converse`). History is current session's turns (multi-turn).
  - KB + reminders refreshed per turn (matches TB parity)
  - Sends via `sendWithTools()` — server-side tools auto-execute in backend. Client-side tools registered in ToolRegistry.
  - `chatUserName()` queries GRDB directly for primary account display name (no MainActor dependency)
- **DynamicIslandChatButton** — chat pill UI. On expand: loads reminder cards (InboxView only), registers email context ID. Persists turns on send/receive. `enrichedText` built inside Task block (after awaiting ID registration) to prevent race.
- **ChatHistoryView** (`Views/Settings/ChatHistoryView.swift`) — searchable history in Settings > AI > History > Chat History. Pairs user+assistant turns into exchanges. Debounced GRDB search, expand/collapse on tap, debug stats in toolbar menu.
- **ChatIdTranslator** (`Services/AI/ChatIdTranslator.swift`) — in-memory actor mapping numeric IDs ↔ real MessageHeader.id. Matches TB's `idTranslator.js`. `processResponseForDisplay()` resolves `[Email](N)` patterns to tappable pills with subject text. Cleared when chat history is cleared.
- **Client-Side Tools** (registered in `ToolRegistry` at app startup via `TabMailApp.init()`):
  - `InboxReadTool` (`Services/AI/Tools/InboxReadTool.swift`) — queries GRDB inbox, assigns numeric IDs via ChatIdTranslator, formats matching TB's `formatMailList`. Page size 10.
  - `MemorySearchTool` (`Services/AI/Tools/MemorySearchTool.swift`) — per-turn hybrid FTS5 + sqlite-vec search via `MemoryIndex` (memory.db sidecar). Role-tagged output (USER/AGENT). Page size 5. See ADR-IOS-034.
  - `MemoryReadTool` (`Services/AI/Tools/MemoryReadTool.swift`) — returns session-bounded context window (±N turns from matched timestamp, clamped to matched turn's session). TB parity.
  - Tool definitions live in the backend repo (`src/tools/ios/inbox_read-v1.0.0.json`, `memory_search-v1.0.0.json`)
- **MarkdownChatText** (`Views/Agent/MarkdownChatText.swift`) — SwiftUI view rendering markdown + email pills + reminder cards. Uses `AttributedString(markdown:)` with `inlineOnlyPreservingWhitespace`. Pre-processes `[Email](N)` → `[📧 Subject](tabmail://email/N)` for tappable links. Handles URL taps via NotificationCenter (`.emailPillTapped`).
- **Backend templates** (in the backend repo, `src/prompts/ios/`):
  - `system_prompt_agent-v1.0.0.md` — full iOS agent system prompt (identical to TB v1.2.0 for tool sections, with iOS-specific intro and mobile response formatting)
  - `chat_converse_user_message-v1.0.0.md` → aliased to `chat_converse` in registry (security reminder + `[timestamp] user_message`)
  - `chat_converse_history-v1.0.0.md` — prior session history wrapper (background memory only)
  - `chat_converse_reminders-v1.0.0.md` — reminders injection (currently unused, iOS sends empty string)
- **KB Refinement** (`Services/AI/KBRefinementService.swift`) — `actor` matching TB's `knowledgebase.js`:
  - Triggered on chat session expiry (idle > 30s) with session turns via fire-and-forget Task
  - Sends `system_prompt_kb_refine` + current KB + chat history to backend orchestrator
  - Backend returns `refined_kb` (multi-step: chat summarize → reminder extract → KB refine → trim)
  - Persists refined KB to `PromptStore.shared.rawKB` (triggers Device Sync broadcast + reminder re-parse)
  - Guards: privacy opt-out check, minimum 3 exchanges, serialized execution (drops concurrent calls)
  - Compose mode sessions excluded (no KB value from draft edits)
  - `CompletionsResponse.refined_kb` field decodes the backend orchestrator's response
- **GRDB migration**: v6 (`v6_createChatTurn`) adds `chatTurn` table with timestamp index; v7 adds `renderedContent` column; v11 adds `sessionId` column + index; v12 creates `chatIdMapping` table (numericId PK, realId UNIQUE) for persisting ChatIdTranslator mappings across app restarts
- **ChatIdTranslator persistence**: ID mappings (numeric ↔ real) persisted to GRDB `chatIdMapping` table. Lazy-loaded on first `toNumericId()` call. New mappings written on creation, deleted on eviction/sweep/clear. Ensures `[Email](N)` pill references in old chat sessions remain resolvable
- **Event pill detail must carry notes AND attendees at every cache site**: the `[📅 Title](tabmail://event/N)` popover (`EventPillPopover` in `MarkdownChatText.swift`) renders title/time/recurrence/availability/location/**notes**/attendees/tz/calendar. `EventPillDetail.notes` ← `GCalEvent.description` (Zoom/Meet links live here). Every `cacheEventDetail` call site MUST pass real `notes` + `attendees` — NEVER hardcode `attendees: []` when the data is available. Sites: `CalendarEventCreateTool` (from tool args via `CalendarToolHelpers.eventPillAttendees(fromArguments:)` + `description` arg), both `CalendarEventReadTool` direct-lookup paths and `cacheEventDetailsForPills` (from the `GCalEvent` via `eventPillAttendees(from:)` + `event.description`). `resolveEventDetail`'s live re-fetch also reads `event.description`. Hardcoding empty attendees in the create/read cache is a bug: the in-memory cache HIT short-circuits the live re-fetch, so the pill shows empty until the entry is evicted. (Fixed 2026-05-27; regression tests in `ToolCachingTests` + `CalendarToolHelpersTests`.) Free/busy-reader events intentionally keep `notes: nil` / `attendees: []` (server strips them).
- **Factory reset**: `DELETE FROM chatTurn` included in SettingsView nuke
