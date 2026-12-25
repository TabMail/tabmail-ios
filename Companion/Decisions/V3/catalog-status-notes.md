# ADR catalog status notes: the long rows

**Status:** Current routing table · **Moved:** 2026-12-10 `companion-compact` pass · **Source:** `tabmail-ios/DECISIONS.md` at `693d7e0ce`, lines 43, 67, 79 and 88

`DECISIONS.md` § *ADR catalog* routes here. These four catalog rows had grown amendment notes in their status and title cells; each row below was moved out of the index whole, byte for byte, and the index keeps a short row with its keywords. They are fenced so their links, which are relative to `tabmail-ios/`, are not resolved from this folder: read each path from `tabmail-ios/`. A later amendment to one of these ADRs is written in its detail file and noted in its index row, not here.

## ADR-IOS-006

Source line 43, 1298 B, sha256 `7348e3884d44b6c519cdd1712f1313a7d6e3da633f7f8242ca238ddad1c84e0a` (the line with its newline).

<!-- BEGIN VERBATIM LINE 43 -->

```text
| ADR-IOS-006 | Active | Storage-Budget Retention with Progressive Crawling; current note (2026-12-24, #2121, #1112): the prune takes the oldest batch over every folder and account (`pruneOldestFirst`, a batch's middle date), in each folder's own sync order as before, and every folder keeps 50 to 99 rows, never fewer than 50; current note (2026-11-25, #1450): both databases on `auto_vacuum = INCREMENTAL` (ADR-IOS-121; an existing install after the one-time upgrade the user starts), the background job gives empty pages back in short steps after its prune, measure unchanged; current note (2026-11-24, #1437): the limit counts the reported space with both databases counted by their data (database and WAL files at the run's start out, pages less empty pages now in; `SpaceMeter`, one folder walk per run), prune 90% overnight / 95% foreground down to 80%, walk stops at 80% (`WalkCheck`; `isOverBudget` deleted); current note (2026-11-21): under a storage limit the catch-up loads nothing at or below the prune cutoff, the only record of what was pruned; mail a released version's date prune or an unstamped deleted row left above it may download once more (superseded in place: "loads no pruned mail back" (ADR-IOS-107 decision 8) and "clean UID floor" below); current note (#1062): the prune deletes in each folder's sync order (`staleWindowMode`): IMAP lowest UID first (clean UID floor; Archive keeps most recently archived mail), Gmail/Exchange oldest date first; no migration | [read in full](Companion/Decisions/Active/adr-ios-006.md) |
```

<!-- END VERBATIM LINE 43 -->

## ADR-IOS-029

Source line 67, 1310 B, sha256 `2d1ec9b8c9ea0d5a7e8250665d686f4e2349fdd32280b33748acd27f63f069ae` (the line with its newline).

<!-- BEGIN VERBATIM LINE 67 -->

```text
| ADR-IOS-029 | Active; rule 5 TIMING amended 2026-08-05, requirement unchanged; `messageAICache_expiry` (v113) added 2026-11-24 (#1374); `messageHeader_htmlCachedAt` replaces `messageBody_staleEvict` in the deferred set, built with its column's fill, 2026-11-24 (#1433, ADR-IOS-119); the three In-Reply-To lookups (thread lookup, thread view's related-email search, parent-side reply discovery) name `messageHeader_inReplyTo` (`INDEXED BY`), since ANALYZE over a mailbox with no In-Reply-To stored (Outlook-only) planned whole-table or whole-Sent-folder reads, 2026-11-27 (#1563) | Database Index Management — Purpose-Built Indexes, Drop What's Superseded; `ANALYZE` off migrations (`runRefreshPlannerStatisticsIfStale`); the INCREMENTAL switch's `VACUUM` carries the marker (`switchEmailDatabaseToIncremental`, ADR-IOS-121, #1450); `messageBody_staleEvict` (#1354, deferred, evict gated on it; out of the set since #1433, which gates the evict on `messageHeader_htmlCachedAt`); `messageHeader_backfillProgress` (#1401, deferred, backfill progress counts read index entries only); `messageHeader_completeByDate` (#1397, deferred, partial on complete headers; the search self-check's candidate read walks it newest first and stops at its window) | [read in full](Companion/Decisions/Active/adr-ios-029.md) |
```

<!-- END VERBATIM LINE 67 -->

## ADR-IOS-043

Source line 79, 982 B, sha256 `eb4552363985e3af3ba04f3534566160a3ce2c82bda0ba8dfba7de6b08d04f42` (the line with its newline).

<!-- BEGIN VERBATIM LINE 79 -->

```text
| ADR-IOS-043 | Active | Outgoing Thread Binding — One Header Builder, Gmail Carries `threadId`; Outlook threading as Graph extended properties, not internetMessageHeaders (amendment 2026-11-07, #419); a forward carries no In-Reply-To, isForward builder flag, original id last in References (amendment 2026-11-25, #1483); another app's forward copy with In-Reply-To and a Fwd:/Fw: subject marks its original forwarded, not replied, ReplyParentResolver SentCopy, hasForwardPrefix, reply/forward prefix lists (amendment 2026-11-25, #1492); a forward starts its own thread on the device on every provider, wire unchanged, sentAsForward / hasForwardPrefix, the chain probe takes the nearest stored email (one LIMIT 1 seek per id: own copy, In-Reply-To, References last to first), ThreadDetection excludeAcrossForwards, staged rows adopt no thread for a forward, forward split, IOS-THREAD-002 (amendment 2026-11-26, #1555) | [read in full](Companion/Decisions/Active/adr-ios-043.md) |
```

<!-- END VERBATIM LINE 79 -->

## ADR-IOS-053

Source line 88, 1051 B, sha256 `2d26665698ca9cfd0c3e140f4356dfb5b8b1a225f8cc4e9c94ae71ec24e8a179` (the line with its newline).

<!-- BEGIN VERBATIM LINE 88 -->

```text
| ADR-IOS-053 | Active; Phase 2 (compose) amended twice 2026-11-21, once 2026-11-22; `ToolInvocation` also carries the open email's account (#1521); on the chat view branch `ComposeOrigin.fromAccountId` carries it, the email screen binding the account of the email its chat is about (merge note 2026-11-28) | Owned, Level-Triggered Delivery for FSM Tool UI Requests (Supersedes the delivery mechanism of ADR-IOS-024 and ADR-IOS-030); compose cards: `ComposeOrigin` on the invocation, `takeCompose(for:)` by the asking screen's pill while that screen is on screen and uncovered, `pendingCompose` gone; a card asked from a screen the user left waits for that screen (or Stop), opens once, never on another screen; removing its account ends it plainly (committed-removal fence `isRuntimeRemoved` at enqueue and take); one presenter `ComposeRequest.composeView(account:openedOn:onOutcome:)`, the reply tool stamps the narrowed draft and `isFieldsOwnReply`; a sheet Re-send owns no field words | [read in full](Companion/Decisions/Active/adr-ios-053.md) |
```

<!-- END VERBATIM LINE 88 -->
