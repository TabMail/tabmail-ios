# TabMail iOS - Architectural Decisions

> **Check this file before proposing alternatives.** For cross-cutting decisions, see `../DECISIONS.md`.

---

## Foundational Principle: Never Drop User Intention

The following ADRs (001, 003, 018, 019) form a unified system built on one principle: **user intention must never be lost.** When a user performs an action — archive, delete, send, tag — that intention is persisted to the database before the UI acknowledges success. Remote execution is deferred and retried until complete or provably unnecessary.

**Key invariants across all queue-based systems:**

- **Persist → Acknowledge → Execute** — database write happens before UI dismissal/animation. If persist fails, the user sees an error and retains their data (compose stays open, action is not animated).
- **Remote state wins on conflict** — when sync reveals the server already reflects the desired state (message deleted by another client, tag set by TB addon), the queued operation is silently dropped. The server is the source of truth.
- **Treat all instances equally** — IMAP keyword changes from another TabMail instance (e.g., TB addon setting `tm_archive`) are treated as equivalent to local user actions. When consolidating, the most recent writer wins regardless of which device originated the action. The queue is not privileged over remote state.
- **Never silently discard user work** — failed operations remain visible for user action (retry/dismiss). Automatic cleanup only applies to provably-completed operations.

**Current amendment:** ordinary message-action provider failures have a bounded fifth runtime exit; the [normative rule](Companion/Rules/Active/never-drop-user-intention.md) defines the exact cap, exclusions and commit-before-effects requirement. The earlier enumeration below is historical.

**The historical enumeration:** a queued operation could leave the queue for exactly FOUR reasons (ADR-IOS-067 as amended by ADR-IOS-069, `3843940cb`): provider success; a provider-authoritative stale/no-op result, an *unknown* epoch staying retryable; annihilation by a newer exact inverse; invalidation by a proven UIDVALIDITY or stable-id reset (C3, `IOS-EPOCH-001` / `IOS-ACTION-002`); exit 4 does not widen clause 2. Its full wording, byte-for-byte: [`pre-compaction-index-lines-2026-11-09.md`](Companion/Decisions/V3/pre-compaction-index-lines-2026-11-09.md).

**Normative statement of this invariant: `Companion/Rules/Active/never-drop-user-intention.md`, including its current routing note.** This section, `CLAUDE.md` § *Core Philosophy: Never Drop User Intention*, `Companion/Decisions/foundational-principle.md` (the superseded pre-hardening `v1.6.38` wording, preserved in place) and `Companion/Decisions/Active/adr-ios-067.md` are pointers to it. Where any of them differs, that file wins.

---

## ADR catalog

**This file is a router, not an archive.** Every ADR body is preserved in full under
[`Companion/Decisions/`](Companion/Decisions/manifest.tsv); the manifest carries a `sha256` per ADR.
The decision title is also the keyword set for routing. Status notes call out partial amendments that a
directory name alone cannot express. Read the exact preserved wording in
[`Foundational principle`](Companion/Decisions/foundational-principle.md) whenever the task touches
queues, optimistic UI, retries, reconciliation, Undo, Outbox, drafts, or notifications.
`Superseded` and `Deferred` entries are evidence and constraints, not current implementation authority.

| ADR | Status | Decision / keywords | Detail |
|---|---|---|---|
| ADR-IOS-001 | Active | Optimistic UI with Hardened Sync | [read in full](Companion/Decisions/Active/adr-ios-001.md) |
| ADR-IOS-002 | Active | User Activity Prioritization | [read in full](Companion/Decisions/Active/adr-ios-002.md) |
| ADR-IOS-003 | Active | Pending Operation Queue for Crash Recovery | [read in full](Companion/Decisions/Active/adr-ios-003.md) |
| ADR-IOS-004 | Superseded | ~~First Compute Wins for Cross-Instance Action Tags~~ (SUPERSEDED by ADR-IOS-036) | [read in full](Companion/Decisions/Superseded/adr-ios-004.md) |
| ADR-IOS-005 | Active | Progressive Background Backfill; current note: the catch-up never re-arms the walk, it loads missing mail itself through the walk's insert tail (ADR-IOS-107 decision 8, 2026-11-12; superseded: no catch-up re-arm under a storage limit); 2026-11-19: scans always run; gates hold the walk only (#1063); 2026-11-20: the same gates also hold older-mail body downloads (BackfillBodyQueue), not opened bodies or scans (#1064); the job decides with its one Wi-Fi measurement, taken concurrently (scans never wait; walk and bodies hold until it lands), an unknown network holds | [read in full](Companion/Decisions/Active/adr-ios-005.md) |
| ADR-IOS-006 | Active; current notes (#2121, #1112, #1062, 2026-11-21, #1437, #1450: `auto_vacuum = INCREMENTAL`, `SpaceMeter`, `WalkCheck`, prune order by `staleWindowMode`) routed to [status notes](Companion/Decisions/V3/catalog-status-notes.md) | Storage-Budget Retention with Progressive Crawling | [read in full](Companion/Decisions/Active/adr-ios-006.md) |
| ADR-IOS-007 | Active | Hybrid FTS5 + Vector Search (Local) | [read in full](Companion/Decisions/Active/adr-ios-007.md) |
| ADR-IOS-008 | Active | AI Processing Must Replicate TB Addon Architecture | [read in full](Companion/Decisions/Active/adr-ios-008.md) |
| ADR-IOS-009 | Active | Two-Tier Delta + Full Sync; current note: a folder whose change bookmark covers it gets no window listing (ADR-IOS-111); 2026-11-23 (#1110): a foreground pass whose full sync was due by the 15-minute clock also starts the other-folder run when it ends (ADR-IOS-111) | [read in full](Companion/Decisions/Active/adr-ios-009.md) |
| ADR-IOS-010 | Active | Device Always-On Sync with AI Cache Probe | [read in full](Companion/Decisions/Active/adr-ios-010.md) |
| ADR-IOS-011 | Active | ActionTag Raw Values Are Plain Names | [read in full](Companion/Decisions/Active/adr-ios-011.md) |
| ADR-IOS-012 | Superseded | ~~Inbox Excluded from Stale Detection~~ (SUPERSEDED) | [read in full](Companion/Decisions/Superseded/adr-ios-012.md) |
| ADR-IOS-013 | Active | Direct Priority Path for Opened Emails | [read in full](Companion/Decisions/Active/adr-ios-013.md) |
| ADR-IOS-014 | Active | IMAP Connection Pool (supersedes serial lock) | [read in full](Companion/Decisions/Active/adr-ios-014.md) |
| ADR-IOS-015 | Active | Three-Tier Background Execution for AI Processing | [read in full](Companion/Decisions/Active/adr-ios-015.md) |
| ADR-IOS-016 | Superseded | ~~PersistenceGateway — Coalesced SwiftData Saves~~ (SUPERSEDED) | [read in full](Companion/Decisions/Superseded/adr-ios-016.md) |
| ADR-IOS-017 | Superseded | ~~Remove Folder→MessageHeader @Relationship~~ (SUPERSEDED) | [read in full](Companion/Decisions/Superseded/adr-ios-017.md) |
| ADR-IOS-018 | Active core; queue mechanics amended by 060 | Persistent Offline Action Queue | [read in full](Companion/Decisions/Active/adr-ios-018.md) |
| ADR-IOS-019 | Active | Outbox — Persistent Offline Send Queue | [read in full](Companion/Decisions/Active/adr-ios-019.md) |
| ADR-IOS-020 | Active | Swift 6 BGTask Handler Isolation Pattern | [read in full](Companion/Decisions/Active/adr-ios-020.md) |
| ADR-IOS-021 | Active | Backfill Power Optimization | [read in full](Companion/Decisions/Active/adr-ios-021.md) |
| ADR-IOS-022 | Active; note 2026-11-16: an email's chat is its thread's (ADR-IOS-114) | Agent Chat with Persistent History | [read in full](Companion/Decisions/Active/adr-ios-022.md) |
| ADR-IOS-023 | Active; note 2026-11-16: the pill on an email shows its thread's chat (ADR-IOS-114) | Mobile-Native Chat UX (Exception to TB Parity) | [read in full](Companion/Decisions/Active/adr-ios-023.md) |
| ADR-IOS-024 | Active confirmation contract; delivery amended by 053; 2026-12-23: `contacts_add`, `kb_add`, `kb_del` and turning web search on ask too, a reminder shows a chat line (`deliverNotice`) | Destructive Tool Confirmation with ToolDeclinedError | [read in full](Companion/Decisions/Active/adr-ios-024.md) |
| ADR-IOS-025 | Active | Backfill Crawl Progress Must Not Use Date-Based Anchors From Unrelated Queries | [read in full](Companion/Decisions/Active/adr-ios-025.md) |
| ADR-IOS-026 | Active; note 2026-12-30: due notices are planned after every reminder list rebuild and don't ask `ReachedOutStore`; a failed read gives no list (#2418, #2419) | Proactive Local Notifications (Replicating TB's Nudge System) | [read in full](Companion/Decisions/Active/adr-ios-026.md) |
| ADR-IOS-027 | Active | Ever-Rolling FIFO Queues — Leave Only on Confirmed Success or Confirmed Stale | [read in full](Companion/Decisions/Active/adr-ios-027.md) |
| ADR-IOS-026B | Superseded on v3 by the native-provider-id keying rule (D4); preserved for history | PendingOperation Uses Stable IDs (rfc822MessageId) | [read in full](Companion/Decisions/Superseded/adr-ios-026b.md) |
| ADR-IOS-028 | Active | Background Execution Budget — Lightweight Refresh, Heavy Processing | [read in full](Companion/Decisions/Active/adr-ios-028.md) |
| ADR-IOS-029 | Active; amendments (rule 5 timing; v113 `messageAICache_expiry`; `messageHeader_htmlCachedAt`; `messageHeader_inReplyTo`, #1563) routed to [status notes](Companion/Decisions/V3/catalog-status-notes.md); `messageHeader_bodyWaiting`, #1455, in the detail | Database Index Management — Purpose-Built Indexes, Drop What's Superseded; `ANALYZE` off migrations; deferred indexes | [read in full](Companion/Decisions/Active/adr-ios-029.md) |
| ADR-IOS-030 | Active compose FIFO; delivery amended by 053; request carries its signed sending account, a new email asked on an email's screen is that email's account, else the primary, never a calendar-only one (#1521); on the chat view branch carried as `ComposeOrigin.fromAccountId` (merge note 2026-11-28); the pill starts no dictation after an answer while its host's sheet or cover is up (`composeHostCovered`, #1747), and a live dictation ends when it comes up, every pill (#1752); a presenter's hold (a new email's chat cover, a draft's presenter) does not block the chat it presents, every other hold still refuses (`presenterHolds`, #1861) | Agent Compose Tool FIFO Queue | [read in full](Companion/Decisions/Active/adr-ios-030.md) |
| ADR-IOS-031 | Active | Background Tasks Touching GRDB MUST Use `.medium` Priority (Never `.low` / `.utility` / `.background`) | [read in full](Companion/Decisions/Active/adr-ios-031.md) |
| ADR-IOS-032 | Partially superseded by 034; Swift stack retained, session-document model replaced; search amendments 2026-10-21 to 10-24 (#240, #242, #265, #304) | Memory Search Reuses iOS Swift Hybrid FTS Stack (No Rust FFI) | [read in full](Companion/Decisions/Active/adr-ios-032.md) |
| ADR-IOS-034 | Active | Memory Index Moves to Per-Turn Granularity (Supersedes v2 Session-Document Model) | [read in full](Companion/Decisions/Active/adr-ios-034.md) |
| ADR-IOS-036 | Active | Action Tags Are Local-Only (Supersedes ADR-IOS-004); 2026-11-24 (#1404): the stale-tag sweep checks each candidate's inbox copy (`inboxCopySQL`, `INDEXED BY messageHeader_rfc822MessageId`, Gmail duplicate guard, fail closed) | [read in full](Companion/Decisions/Active/adr-ios-036.md) |
| ADR-IOS-037 | Active | NSE/Main-App AI Ownership Lease (Cross-Process Coordination); amended 2026-11-19: gate reads the whole AI setting (`AIConsentPolicy`) | [read in full](Companion/Decisions/Active/adr-ios-037.md) |
| ADR-IOS-038 | Active | Demo Mode — Custom JWT + Local Mock Provider + Pre-Baked AI Cache; amended 2026-10-21 to 10-31: guided tutorial (`isTutorialPractice`, `TutorialChatScript`), demo switch = one prompt-semaphore hold (`enterDemo`/`leaveDemo`); amended 2026-11-19: the AI setting is the device's (demo too), cleared at a sign-in with no mail account; amended 2026-11-25: one tutorial in the chat view, practice Send as it is sends nothing before Use Suggestion (`practiceSendIsNoOp`, `sendAsIsTapped`); amended 2026-12-25: a one-time page names an email's recipients among what the AI gets (`AIRecipientsView`, `recipientsTextAnsweredKey`, `PendingMailtoStore`) | [read in full](Companion/Decisions/Active/adr-ios-038.md) |
| ADR-IOS-039 | Active | Idempotent HTML Render Fit + Scroll-Phase Height Freeze | [read in full](Companion/Decisions/Active/adr-ios-039.md) |
| ADR-IOS-040 | Active; point 4 (intro-offer trial gating) deleted 2026-08-19 (#55); amended 2026-11-03: Zero gets the free-trial offer | Zero (BYOK) Plan in the IAP Plan Picker — Three-Tier, Display-Only Naming | [read in full](Companion/Decisions/Active/adr-ios-040.md) |
| ADR-IOS-041 | Active | GRDB Database Suspension — 0xdead10cc Defense | [read in full](Companion/Decisions/Active/adr-ios-041.md) |
| ADR-IOS-042 | Active | Stale-Detection Overlap Window Is Measured in the Fetch's Ordering Dimension (UID for IMAP, date for Gmail/Exchange); current note (#1062): the storage prune orders by the same dimension (ADR-IOS-006) | [read in full](Companion/Decisions/Active/adr-ios-042.md) |
| ADR-IOS-043 | Active; amendments (#419 Outlook extended properties, #1483 / #1492 / #1555 forwards: no In-Reply-To, `hasForwardPrefix`, own thread; #1668 forward sides, `idsAcrossForwards`) routed to [status notes](Companion/Decisions/V3/catalog-status-notes.md) | Outgoing Thread Binding — One Header Builder, Gmail Carries `threadId` | [read in full](Companion/Decisions/Active/adr-ios-043.md) |
| ADR-IOS-044 | Active | Inbox Usage-Throttle Banner — Driven by Cached `/whoami`, Tier-Branched CTA | [read in full](Companion/Decisions/Active/adr-ios-044.md) |
| ADR-IOS-045 | Active | Attachment QuickLook Is Presented Imperatively (Detached From the SwiftUI Tree) | [read in full](Companion/Decisions/Active/adr-ios-045.md) |
| ADR-IOS-046 | Active | Background Drain Loops Are Abandon-on-Suspend — Never Hold a Lease to "Look Cooperative" (amended 2026-11-24: body-asset pending-delete worker, one-time orphan sweep, foreground-only manifest access) | [read in full](Companion/Decisions/Active/adr-ios-046.md) |
| ADR-IOS-047 | Active | Two-Phase NSE Merge — Header+Snippet Visibility Is Decoupled From the Body-Blob Write | [read in full](Companion/Decisions/Active/adr-ios-047.md) |
| ADR-IOS-049 | Active instant-insert path; display compensation amended by 055; detail-view display turns (#992); a failed staging read keeps the published snapshot and an unknown staged action counts as none (#1147, #1159); a per-row refresh keeps the shown email across a reset (#1138), and so does the inbox list's snippet carry-over (#1824); the merge announces the AI fields it writes into an existing header (#1840); a re-read of the opened email (poll, `loadBody`, pull to refresh) shows it gone instead of a different email under its id (#1507) | Instant Inbox Insert — Render NSE-Staged Mail In-Memory, Before the Durable Merge Write | [read in full](Companion/Decisions/Active/adr-ios-049.md) |
| ADR-IOS-050 | Active; the display cache's state amended 2026-11-24 (#1433, ADR-IOS-119: `messageHeader.htmlCachedAt`, kept by SQLite triggers, no app-written flag); note 2026-12-05: the chat's chips and invite card live on the header, so a body cleanup leaves them (#1765, `chatExtrasJSON`) | `bodyComplete` Is the FTS-Indexed Truth — Display-Cache Eviction Never Touches It | [read in full](Companion/Decisions/Active/adr-ios-050.md) |
| ADR-IOS-051 | Active | Evidence-Triggered IMAP External-Deletion Reconcile (VANISHED + Count-Mismatch UID Walk); current note: "Gmail/Exchange immune" holds only while the delta cursor is valid (Gmail lapse → ADR-IOS-107 decision 8); Exchange has its own catch-up (2026-11-13); Phase 3 QRESYNC implemented (#751, 2026-11-15) | [read in full](Companion/Decisions/Active/adr-ios-051.md) |
| ADR-IOS-052 | Active | Presentation-Time ICS Sanitizer for Incoming Invites | [read in full](Companion/Decisions/Active/adr-ios-052.md) |
| ADR-IOS-053 | Active; Phase 2 (compose) amended 2026-11-21, 11-22, #1521 and the chat-view merge note, routed to [status notes](Companion/Decisions/V3/catalog-status-notes.md) | Owned, Level-Triggered Delivery for FSM Tool UI Requests (Supersedes the delivery mechanism of ADR-IOS-024 and ADR-IOS-030); `ComposeOrigin`, `takeCompose(for:)` | [read in full](Companion/Decisions/Active/adr-ios-053.md) |
| ADR-IOS-054 | Active | Programmatic Message Opens Use a Real `navigationDestination(item:)` Push — Never the Inbox `List(selection:)` Binding (spurious `onDisappear`; one-shot requests such as `replyStartId` end on navigation state, 2026-12-05; on screen = the navigation's slot, `ChatNavigationSlot`, never `onAppear`/`onDisappear`, 2026-12-06; what an open email opens goes on the email column's own `NavigationStack`, `pagesOverEmail`, or Back leaves the inbox dead, 2026-12-27) | [read in full](Companion/Decisions/Active/adr-ios-054.md) |
| ADR-IOS-055 | Active | Single Merged Read-Model for the Inbox List — One Pure Composer over Durable ∪ Pinned ∪ Staged | [read in full](Companion/Decisions/Active/adr-ios-055.md) |
| ADR-IOS-056 | Active | Active Body/AI Flushes Are Normal-Tier; the Drain Budget Is a Background-Envelope Watchdog Only | [read in full](Companion/Decisions/Active/adr-ios-056.md) |
| ADR-IOS-057 | Superseded queue mechanics; replaced by 060 | The Action Queue Is an Intent Register, Not an Event Log — Latest-Intent Coalescing per Message Id | [read in full](Companion/Decisions/Superseded/adr-ios-057.md) |

## Forward-ported decisions absent from the shipped source

These ADR bodies exist only on the mature pre-v3 line, so they are not in `v1.6.38:DECISIONS.md`; preserved byte-for-byte with provenance in [`Companion/Decisions/ported-manifest.tsv`](Companion/Decisions/ported-manifest.tsv) and excluded from the reconstruction census.

| ADR | Status | Decision / keywords | Detail |
|---|---|---|---|
| ADR-IOS-058 | Active retained invariants; partially superseded by 060 | The Intention Journal — Dumb Append, Derived Overlay, Fold at Drain (Supersedes the ADR-IOS-057 Register) | [read in full](Companion/Decisions/Active/adr-ios-058.md) |
| ADR-IOS-059 | Superseded | A Folder Role Is Never Identity — Undo Resolves by a Recorded Tuple and Drops on Any Mismatch | [read in full](Companion/Decisions/Superseded/adr-ios-059.md) |
| ADR-IOS-060 | Active | Durable Message Actions Are One Dumb Global FIFO | [read in full](Companion/Decisions/Active/adr-ios-060.md) |
| ADR-IOS-061 | Active | UIDVALIDITY Reset Closure — Detect Everywhere, Refuse at the Provider, Purge-and-Resync the Folder | [read in full](Companion/Decisions/Active/adr-ios-061.md) |
| ADR-IOS-063 | Deferred follow-up; recorded but not implemented | Account-Removal Orphan-Frontier Hardening — DEFERRED Out of F2b L4 (Fix-Pack FIX 5) | [read in full](Companion/Decisions/Deferred/adr-ios-063.md) |
| ADR-IOS-064 | Active withdrawal record | The F2b L-series is withdrawn — inert code is removed, applied migrations are not | [read in full](Companion/Decisions/Active/adr-ios-064.md) |
| ADR-IOS-065 | Superseded on v3 (#1086) | Undo-Send close decision — restore the shipped prompt without rotating the epoch; v3 saves the draft to Drafts when Undo Send is confirmed; Close decides through `ComposeDraftGuards.closeDecision(CloseState)` (unsaved content compares against an empty baseline) | [read in full](Companion/Decisions/Active/adr-ios-065.md) |
| ADR-IOS-066 | Active | Content is addressed by the message it belongs to, never by the slot it occupies (amended 2026-11-24: staged asset writes, lease expiry reclaims staging) | [read in full](Companion/Decisions/Active/adr-ios-066.md) |
| ADR-IOS-067 | Active | A queued intention leaves the queue for exactly three reasons, and a failure is never one of them | [read in full](Companion/Decisions/Active/adr-ios-067.md) |

## Numbering and non-ADR material

- Unused/reserved numeric slots: 033, 035, and 048. Slot 048 was intentionally skipped after a reverted prototype; its history is preserved in the 049 detail.
- `v1.6.38:DECISIONS.md` defines `ADR-IOS-026` twice. The second definition (`PendingOperation Uses Stable IDs (rfc822MessageId)`) routes as **ADR-IOS-026B**, preserving the reference renumbering and the v3 working-tree heading.
- [`New-decision template`](Companion/Decisions/Templates/new-decision-template.md) is preserved source material and is excluded from the ADR census.

---

## Post-`v1.6.38` records — routed detail, no byte-identical `v1.6.38` twin

Authored after `v1.6.38`, so they have no byte-identical twin: their bodies live outside the census surface `Companion/Decisions/{Active,Superseded,Deferred}/`, with provenance and `sha256` in [`Companion/Decisions/V3/manifest.tsv`](Companion/Decisions/V3/manifest.tsv). Earlier wording of these lines, byte-for-byte: the four `pre-compaction-index-lines` files in `Companion/Decisions/V3/` and [`…-2026-11-09.md`](Companion/Decisions/V3/pre-compaction-index-lines-2026-11-09.md).

- **[ADR-IOS-026B — the v3 supersession record](Companion/Decisions/V3/Superseded/adr-ios-026b-v3-superseded-by-068.md)** — *PendingOperation Uses Stable IDs (rfc822MessageId)*, SUPERSEDED 2026-08-02 by ADR-IOS-068 in its durable-mutation-authority layer only (068's exempt list is normative); colliding number `ADR-IOS-026`.
- **[Compaction drift list](Companion/Decisions/V3/retained-inline-no-byte-identical-routed-twin.md)** — retired preamble: check the routed twin before editing a post-`v1.6.38` amendment.

# v3 records (ADR-IOS-068 … 076)

> **Numbering note.** The jump from ADR-IOS-057 to ADR-IOS-068 is deliberate: **ADR-IOS-058…067 were
> authored on a line that never shipped to a user device.** They are not missing and must not be
> re-created. **ADR-IOS-070 is their disposition record** — read it before concluding any of those
> numbers is available. `v2final` (`e28dd4edb`) holds their bodies (`git show v2final:Companion/Decisions/…`).

**The routing list of ADR-IOS-068 to ADR-IOS-128 is [`v3-records-index.md`](Companion/Decisions/V3/v3-records-index.md)**, moved there whole; `rg` it with this file. Topics: native-provider-id actions, address-space resets, 058-067 disposition, `UID MOVE`, attachments and filenames, body processing, Gmail `internalDate`, dictation, PDF text, Device Sync, `web_read`, drafts, recipients, FTS5 search, Discard, Graph throttling, one sync pass per account, calendar splits, recurrence and series edits, change reading, protocol 2.0.0 chat, `htmlCachedAt`, `auto_vacuum`, IMAP push credentials, the hidden-value filter, Use Dev Servers, https for CalDAV and web pages, an AI edit of an open draft, the question before a PDF is read, series changes refused from one date on. New records go below.

- **[ADR-IOS-129](Companion/Decisions/V3/Active/adr-ios-129.md)** — Active. The assistant has its own Google sign-in (`GoogleOAuthClient.assistant`, `signInAssistant`, `assistant:<account>` in `ProviderCredentialStore`) and connection (`GoogleAssistantConnection`, Model Context Protocol): same account checked by Google's number, never mixed with the account's own, a refusal never marks the account, never revoked at Google; Google's own question (`input_required`) is asked in the card (`askGoogle`). Chat archive/delete: `AssistantMailChange`.
- **[ADR-IOS-130](Companion/Decisions/V3/Active/adr-ios-130.md)** — Active. While Send is possible, the compose card names the recipients the AI added that the user's own words did not ask for (`AddedRecipients.find`, `ChatOwnWords`, `AddedRecipientsRow`: "Added to Cc: records@example.net"); a new email or forward with one To recipient shows its whole address instead (`shownInFull`); nothing stored, no query; the table `added-recipients-cases.json` is shared with the Thunderbird add-on.
- **[ADR-IOS-133](Companion/Decisions/V3/Active/adr-ios-133.md)** — Active. A calendar change the assistant makes is sent once, right after the tap, or never: no queueing without a connection or for a full mailbox (`PendingCalendarOperation.neverWaitsKey`, `AccountManager.calendarOpsToSend`, `makeCalendarChanges`); three ends (made, nothing changed, not known), and not known is settled by reading (`readCalendarChange`), never by sending again; only a half-written change (`hasBegun`) and an older version's rows are still sent later.
- **[ADR-IOS-131](Companion/Decisions/V3/Active/adr-ios-131.md)** — Active. The assistant's Google calendar goes through Google's server for assistants (`GoogleAssistantCalendarProvider`, `GoogleAssistantConnection`), never the normal Calendar API: a question of Google's (`GoogleAsks`, `OpenQuestion`) ends the first request and is answered once (`answering`, `decline`); the calendar list is kept in memory; a new event is found by title, time, creator and the server's own clock (`createdEventId`); one sentence of Google's means gone (`eventNotFound`).
- **[ADR-IOS-132](Companion/Decisions/V3/Active/adr-ios-132.md)** — Active. The assistant reaches a Google account only through its own connection (`assistantUsesOwnServer`, `connectGoogleCalendar`, `assistantCalendars`): tools get calendars only from `CalendarProviderDispatch` with the `ToolInvocation`; the queue chooses by row (`calendar(ofChangeTo:)`, `neverWaits`); for a new or changed event Google's question follows the app's card (`ConfirmedCalendarChange`, `CalendarSend`, `CalendarOpOutcome.asks`), for a delete of the user's own meeting it is the only card (`isOwnMeeting`, `AssistantAsksFirst`, `unaskedKey`), its answer is never stored; a missing sign-in is asked for in the chat (`AssistantSignInRequest`) or under Settings (`AssistantSignInSection`); `resetNote`, `unclear`; both calendar lists and an opened date read the rule of a repeating event (`resolveMasterRecurrence`, `seriesOfOpened`, `withoutQuestions`); an event's title stands only in `event_text` (`eventAnswer`).
- **[ADR-IOS-134](Companion/Decisions/V3/Active/adr-ios-134.md)** — Active. One phone sends Google's servers for assistants at most 4,000 calls in seven of Google's days, per account, calendar and mail apart (`GoogleAssistantCalls`): counted in `GoogleAssistantConnection.send`, checked in `start`, `GoogleAssistantError.usedUp`; what is under way is finished with at most 100 calls more (`finishing`, `reserve`, `calendar(ofChangeTo:neverWaits:send:)`); kept as one number a day in `UserDefaults`, deleted with the account; `CalendarToolHelpers.eventNotRead` says why an event couldn't be read.
