# TabMail iOS - Claude Code Rules

> Follow the root `../CLAUDE.md` Companion Routing: read the always-loaded set once (root and this project's
> `CLAUDE.md` and `PROJECT_STRUCTURE.md`), then `rg -ni` the search-only surfaces (`PROJECT_MEMORY.md`, `DECISIONS.md`,
> `Companion/` here and at root) for the task's terms and read every hit in full. Update the routed document when you
> learn something durable.

`KNOWN_ISSUES.md` is a generated dashboard, not the register: search `Companion/Process/Current/KnownIssues/` and never
hand-edit it ([rule](Companion/Process/Current/known-issues-dashboard-routing-rule.md)). The old mistakes log is archived
in `Companion/Archive/`; a mistake worth preventing becomes a hook, a test or a one-line rule.

---

## Development Rules

- SwiftUI + GRDB (`AppDatabase.swift` owns migrations and the `DatabasePool`); all code in Swift.
- **XcodeGen:** `project.yml` is the source of truth; the project file and shared schemes are gitignored. Run
  **`./Scripts/xcodegen.sh`** (never a bare `xcodegen generate`) after a clone or any `project.yml` change: it exports
  `DEVELOPMENT_TEAM` from the gitignored signing config, without which every target (the NSE `TabMailNotificationService`
  above all) gets an invalid profile and smart push silently dies.
- OAuth client IDs and API keys come from the gitignored config via `project.yml` configFiles -> `Info.plist`.
- IMAP/SMTP only through the pinned SwiftMail fork. Modularize past ~500 lines; reuse before reimplementing.
- **The sole build-warning exception** is the exact benign `Metadata extraction skipped. No AppIntents.framework dependency found.` diagnostic from `ExtractAppIntentsMetadata` (Xcode 27 words it `Metadata extraction skipped, no AppIntents.framework dependency found`; both wordings and no other). It is still counted and reported on every build gate and is NEVER widened to another diagnostic, wording, target's metadata warnings, or a target that links AppIntents.framework.

Full text: [development-rules-current.md](Companion/Rules/Active/development-rules-current.md).

---

## Core Philosophy: Never Drop User Intention

**The single most important principle in the codebase; actions, sends and tags are all built on it.** A user's archive,
send or tag change survives crashes, disconnections, app kills and reboots, through two queues: **PendingOperation**
(actions, ADR-IOS-018) and **OutboxMessage** (sends, ADR-IOS-019). Both follow one contract:

1. **Persist before acknowledge.** The action is written to GRDB before the UI shows success; if that fails, the UI
   shows an error and does not dismiss. The row IS the intention.
2. **Optimistic UI, deferred execution.** Local state updates at once; the network work drains asynchronously.
3. **Survive everything.** Queue entries persist and drain on the next launch, foreground or reconnect.
4. **Remote state wins on conflict**, but the user's next action beats stale server state.
5. **Remote TabMail actions are user actions:** the most recent action wins, local or remote.
6. **Never silently discard.** Failed sends stay visible in Outbox; durable actions retry transient failures without a
   cap. A queued op leaves the queue only by: (1) provider success; (2) a provider-authoritative stale/no-op result
   (**clause 2:** "we could not determine the answer", a thrown read, an unresolvable identity or an *unknown* epoch is
   retryable, never authoritative); (3) annihilation by a newer true inverse of an op never attempted; (4) a **proven**
   UIDVALIDITY or stable-id reset in its own address space (**exit 4**, a positive fact that never widens clause 2); and
   the bounded, visible message-action quarantine the normative rule defines.

**Normative text: [`never-drop-user-intention.md`](Companion/Rules/Active/never-drop-user-intention.md); where this
summary differs, that file wins.** When in doubt: persist the intention, retry later, show the user what happened.
ADRs: IOS-001, -003, -018, -019, -067, -069.

---

## THE MANTRA — read this before designing any fix

> *"Implement the core first, iron out the edges later. Simplicity and robustness trumps complications for minor rare
> edge cases. Edge cases still must be recoverable at one point via syncing etc — if so, fail closed and let it be."*

**The test is recoverability:**
1. If this edge fails closed, does the system reach a correct state later, by a sync pass, a retry, or one ordinary user
   gesture?
2. **Yes: fail closed, register it in `KNOWN_ISSUES.md`, move on.** No new column, receipt, protocol change or migration.
3. **No: it is a defect.** The non-recoverable set is exactly: C3 wrong-message mutation or misattribution; a dropped
   user intention (including an op that starves forever); a brick (launch crash, migration failure, DB corruption);
   secret exposure.

**For MAIL, TabMail never permanently deletes:** `.delete` is a move to Trash and every expunge is UID-scoped. The
`COPYUID`-gated source expunge after a proven `COPY` is the guard where being wrong cannot be undone: never widen its
evidence. **Drafts and calendar events DO have irreversible wire operations** (draft replace/delete, CalDAV, Gmail and
Outlook event deletes and series edits), so a fail-closed argument that leans on "nothing is ever destroyed" is invalid
there. The census and its greps: [`seven-irreversible-wire-operations-inline-text.md`](Companion/Rules/Active/seven-irreversible-wire-operations-inline-text.md).

**Check "rare" before invoking this.** An edge that is actually the common path is not an edge: frequency first, then the
mantra.

---

## THE ADDRESS PROBLEM — solved; keep the invariant (action queue, moves, undo, IMAP identity)

A `PendingOperation` addresses its members in the **source** folder; on IMAP an address is `(folder, UID, UIDVALIDITY)`,
so **a move changes the address**. Anything recorded against the source after a move lands is either never admitted
again (a dropped intention) or names whatever now holds that UID (C3). So a read-then-move records the read strictly
before the move. The drain re-keys to the destination from the `COPYUID` in hand; undo is an ordinary reverse move; no
`SEARCH` selects a mutation target (ADR-IOS-068). Before designing a receipt, alias table or outcome enum, ask whether
the wire already gave you the answer. [Status and lesson](Companion/Rules/Active/address-problem-solved-status-and-lesson.md).

---

## Data Integrity Rules — ABSOLUTE

1. **NEVER mark unfetched content as fetched.** A failed or empty fetch leaves the record "not fetched"; never write
   placeholder values. The only exception is a verified permanent server error (content confirmed gone).
2. **Retry mechanisms never mask failures:** skip and stall logic avoids loops but never discards or completes content.
3. **If headers exist, bodies should eventually be fetchable.** A FETCH with no data for a known UID is a bug to
   investigate, not to paper over.
4. **NEVER use a DATE window or cursor for IMAP sync (ADR-IOS-042).** A UID is archive-time, not message-date, so a date
   window once deleted months of Archive mail. Any sync decision on what to fetch, keep or delete, or where the cursor
   sits, windows by UID through `SyncEngine.selectStaleHeaders` (`provider.staleWindowMode`). Display ordering by date is
   exempt.
5. **A registered migration is immutable once ANY database has run it, your own simulator included.** Never append to or
   rename an applied migration; each later change gets a new `vNN`. Check `grdb_migrations` on a real simulator database:
   [`migration-immutability-failure-modes.md`](Companion/Rules/Active/migration-immutability-failure-modes.md).

Full text: [data-integrity.md](Companion/Rules/Active/data-integrity.md).

---

## Routed Operational Rules

Search the keywords in every row and read each matched rule in full.

| Keywords | Mandatory rule |
|---|---|
| audit, review, plan, vet, agent, delegation, supervision, stall, exact diff, shipped release, secret | [Current audit/review/supervision rules](Companion/Process/Current/audit-review-and-agent-supervision-rules.md) and [review workflow](Companion/Process/Current/audit-workflow.md) |
| resilience, main thread, connection loss, idempotency, `Mutex`, isolation | [Resilience](Companion/Rules/Active/resilience.md) |
| sync, new sync mechanism, backfill, catch-up, folder reads, work queue, priority tier, `headerFetch`, `bodyFetch`, account turn, chunk, slice | [Every sync mechanism rides the existing pipe](Companion/Rules/Active/sync-work-rides-the-existing-pipe.md) |
| Outbox, SMTP, send, `sentAt`, retry, discard, double-send | [Outbox reliability](Companion/Rules/Active/outbox-reliability.md) |
| AI, summary, action, reply, chat history, saved reasoning (`thinking`), Thunderbird parity, LLM queue | [AI processing](Companion/Rules/Active/ai-processing.md) |
| SwiftUI, `@Observable`, array mutation, `ForEach`, pagination | [SwiftUI mutation safety](Companion/Rules/Active/swiftui-mutation-safety.md) |
| swipe, tap, animation, interaction freeze, deferred updates, snippets | [User interaction freeze](Companion/Rules/Active/user-interaction-freeze.md) |
| keyboard, text input, tap outside, scroll dismissal | [Keyboard dismissal](Companion/Rules/Active/keyboard-dismiss.md) |

Several agents may work on the code base at once, so a build can fail in places unrelated to your edit.
