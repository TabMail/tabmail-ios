<!-- KNOWN-ISSUES-AMENDMENT-BEGIN -->
> **AMENDMENT (2026-09-05) — the closed decision STANDS, and its stated precondition is now met.**
> The body below is preserved unedited (it is regenerated from the hash-pinned archive and
> byte-compared); this block only adds what changed. Record:
> [`Amendments/ios-graph-005.md`](Amendments/ios-graph-005.md) (`IOS-GRAPH-005`, GitHub `#114`).
>
> **Nothing in the decision is reopened.** `deleteConfirmedGoneHeader` is UNCHANGED, `isConfirmedGoneError`
> is UNCHANGED and was not widened to its string-matching branch, and the header delete was not made
> more eager — the three things this row explicitly forbids. The closure reasoning (everything deleted
> is re-derivable server state; no user-authored content; C3 not reached; the four-exit lattice does
> not govern this limb) is untouched.
>
> **The precondition is met.** This row says: *"If this is fixed later, fix `IOS-GRAPH-002` first — a
> re-key removes the precondition for path (1) entirely."* `IOS-GRAPH-002` is fixed (`cfe6720be`) and
> as of 2026-09-05 its re-key also follows the row out of the destination folder and re-addresses the
> queued operations that named the moved message. **The reachable paths narrow accordingly:**
>
> - **Path (1) — a retry of the move op after its wire call already landed** — now requires the
>   process to die between Graph's `2xx` and the retirement commit. That window is owner-accepted
>   (2026-09-04) and stated in the source beside `MessageHeaderRekey.readdressQueuedOperations`; note
>   that on relaunch `reconcilePendingOperations` DROPS the interrupted `.move` rather than retrying
>   it, which is itself tracked as [#116](https://github.com/TabMail/tabmail-ios/issues/116). So the
>   path survives only as the crash window, not as an ordinary drain outcome.
> - **Path (2) — a message whose Graph id churned because something ELSE moved it** (Outlook desktop,
>   OWA, a server-side rule) — is UNCHANGED and unreachable by any local fix, because no local wire
>   response ever carried that address. It remains the honest residual, with this row's own narrowing
>   still the right one: a `404` proves "no message at this address", which on a folder-scoped-id
>   provider is weaker than "this message is gone".
> - **The third path** — move S→D then D→S with both dropped, then a gesture from S — depended on
>   both moves being dropped, which the re-key and the queue handoff prevent for the ordinary case.
>
> **The post-move second-gesture path no longer produces a 404 for a follower queued before
> retirement**, which was the largest producer of this arm's input. The date-windowed recovery gap
> this row shares with `IOS-GRAPH-002` is unchanged in mechanism; it is simply reached far less often.
<!-- KNOWN-ISSUES-AMENDMENT-END -->
<!-- KNOWN-ISSUES-AMENDMENT-BEGIN -->
> **Amendment (2026-11-12, ADR-IOS-111 Outlook amendment): the recovery mechanism changed.** The
> recovery paragraph below names `exchangeDeltaSync`'s `messagesAdded` → `fetchMessageDetails` for the
> Inbox-scoped delta; that arm is deleted. Outlook's change reader now reads a Graph message delta for
> every synced folder, so the folder the message is actually in reports it under its current id and the
> reader inserts it at any age once that folder is tracking (a non-Inbox folder fetches its headers in a
> `$batch` through `fetchMessageDetails`). The date-window gap named below therefore no longer applies to
> a folder whose own bookmark is tracking; it still applies to a folder in its first round (its baseline
> inserts only within the held range) and to one that is not synced. The text below is kept as written.
<!-- KNOWN-ISSUES-AMENDMENT-END -->
<!-- KNOWN-ISSUES-AMENDMENT-BEGIN -->
> **Amendment (2026-12-21, #536): path (2) is closed for folders outside the synced set too.** Since
> #1543 (2026-11-25) every Outlook folder outside the syncable set gets its own Graph change read in the
> other-folder runs (`SyncEngine.readOtherFolders`, every 15 minutes), so the "not synced" case in the
> amendment above no longer exists: once that folder tracks, a message another client moved in is
> fetched and inserted under its current id at any age (`ExchangeProvider.needsHeader` is true for
> `.tracking`; the held range bounds only a baseline). A move that lands during the folder's first
> round is found by Outlook's first older-mail listing, which starts once the folder tracks
> (`catchUpTrackingGateOpen`). Pinned by
> `OtherFolderRunTests.movedInOlderThanTheHeldRangeComesIn` (a message dated far below the folder's
> held range, moved into a tracked custom folder outside the syncable set, arrives with the next run).
<!-- KNOWN-ISSUES-AMENDMENT-END -->
# IOS-GRAPH-003

> Routed from `KNOWN_ISSUES.md` line 648 during the 2026-08-09 hierarchy split. The exact pre-split source is hash-pinned in [`known-issues-pre-hierarchy-2026-08-09.txt`](../../History/KnownIssues/known-issues-pre-hierarchy-2026-08-09.txt) (`SHA-256 dfa31256dfc43d25d741408ed6e33e2e58ae9984d7cc825a2d59c6c1ae1b6535`).

- Register classification: `closed-decision`
- Original row SHA-256: `41598e97e70d47cbbc9cab1c44073bb3d9237827f66282d64c95c2c5c1d96ae7`

## Status

✅ **CLOSED AS A DECISION (2026-08-05)** — everything the 404 arm deletes is re-derivable SERVER state (header, body, FTS row, Graph categories) with no user-authored content touched, and the ordinary per-folder sync re-inserts it under its current Graph id; the cell below states all five closure elements and names the state where recovery does not fire (`selectStaleHeaders`' `.date` window for old mail). **Its full statement is preserved verbatim below, including its refutation of the relayed second-gesture claim. Original disposition, retained as history:** 🔓 **OPEN** — REGISTRABLE; recoverable; pre-existing; ⚠️ **this row also REFUTES the relayed claim that the header deletion rides the second-gesture path**

## Subsystem and search terms

Action queue; `AccountManagerQueue.isConfirmedGoneError`; `deleteConfirmedGoneHeader`; `MessageIdentity.headerId`; primary-key mismatch; `optimisticMoveToFolder`; `MessageContentStore.releaseUnowned`; `messageUserLabel` cascade; Exchange/Graph; externally moved message; `IOS-QUEUE-007` timeout retry

## Full detail

**A 404 also deletes the local header — but only where the op's `folderPath` matches the folder segment already baked into the row's primary key, which the post-move path does NOT satisfy.** `isConfirmedGoneError` matches `ProviderError.messageNotFound` and `HTTPError.networkError(statusCode: 404 | 410)` structurally; `deleteConfirmedGoneHeader` then fetches `MessageHeader` **by primary key** and, if the row exists, deletes it and calls `MessageContentStore.releaseUnowned(… stores: [.searchIndex, .body] …)`, with the `messageUserLabel` and `messageReference` FK cascades taking the children. **The two paths where the key DOES match, enumerated rather than asserted:** (1) **a retry of the move op itself after its wire call already landed** — `IOS-QUEUE-007`'s abandoned-`withTimeout` task, a crash between the Graph `200` and the op's deletion, or the `"CRITICAL: Failed to delete completed PendingOperation"` arm; the retry carries the op's SOURCE `folderPath`, which is exactly the segment in the PK, so the header, its body and its FTS row are destroyed; (2) **a message whose Graph id churned because something ELSE moved it** — Outlook desktop, OWA, or a server-side rule — where the local row is still at its original address and the user's first gesture 404s. A third, longer path exists on our own churn: move S→D, then D→S (each dropped), then a gesture from S, at which point the op's `folderPath` and the PK segment coincide again.

**Why REGISTRABLE.** Nothing is destroyed on the server, no wire operation is issued, and no message is mis-addressed — C3 is not reached. Everything deleted is **re-derivable server state**: the header, the `MessageBody` (re-fetched by the ordinary body pipeline), the FTS row (re-indexed), and `messageUserLabel`, which for Exchange is a Graph **category** and is re-ingested by `SyncEngineFullSync` / `SyncEngineDeltaSync` / `SyncEngineBackfillDeep` from `info.userLabelIds` on insert. No user-authored content is touched — drafts, Outbox sends and attachments are outside this arm entirely. **The four-exit lattice does not govern this limb at all**: a header is cached server state, not a queued intention, so limb B is judged against the mantra and the Data Integrity rules, not against exits 1–4. Only the op deletion in `IOS-GRAPH-002` is a never-drop question.

**Recovery, with the mechanism, its caller, and its POSITION named (`MIS-024` instance 5).** *Mechanism:* the ordinary per-folder sync of the folder the message is actually in re-inserts it under its current Graph id — `SyncEngine.syncFolderMessages` → `runSyncMessages`, plus `exchangeDeltaSync`'s `messagesAdded` → `fetchMessageDetails` for the Inbox-scoped delta. *Caller:* `SyncScheduler`'s periodic pass, foreground refresh, pull-to-refresh, and the post-drain `foldersToSync` loop — note the 404 arm itself does **not** insert into `foldersToSync`, so no targeted sync is scheduled by the failure. *Position:* **strictly AFTER the delete.** It is a repair, not a guard; it does not prevent the loss, it only ends it. **The state where it does not fire is the same date window `IOS-GRAPH-002` names**: `selectStaleHeaders`' `.date` arm and Graph's `receivedDateTime` ordering mean a message older than the destination folder's newest-N window is not re-fetched, so a deleted header for old mail can stay absent until a crawl or a full re-sync reaches its date range. **If this is fixed later, fix `IOS-GRAPH-002` first** — a re-key removes the precondition for path (1) entirely. For path (2) the honest narrowing is that a `404` proves *"no message at this address"*, which on a folder-scoped-id provider is weaker than *"this message is gone"*; gating the header delete on the same evidence class the op retirement uses keeps the two consistent. **Do not close this by deleting the header more eagerly, and do not widen `isConfirmedGoneError` to the string-matching branch** — its own doc says why: *"IMAP error descriptions can be noisy and we never want a false positive to permanently delete user data."*
