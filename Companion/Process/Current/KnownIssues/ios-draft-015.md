# IOS-DRAFT-015

> Routed from `KNOWN_ISSUES.md` line 1041 during the 2026-08-09 hierarchy split. The exact pre-split source is hash-pinned in [`known-issues-pre-hierarchy-2026-08-09.txt`](../../History/KnownIssues/known-issues-pre-hierarchy-2026-08-09.txt) (`SHA-256 dfa31256dfc43d25d741408ed6e33e2e58ae9984d7cc825a2d59c6c1ae1b6535`).

- Register classification: `closed-decision`
- Original row SHA-256: `ada9ba9b0ffde211d8fd48fb4bb1a462f54c6911f988c372e9edd0f53a05b6fc`

## Status

✅ **CLOSED AS A DECISION (2026-08-05)** — the residual is ONE stray server draft per lost-response attempt, an ordinary Drafts-folder message deletable by the ordinary path; the cell below states all five closure elements and names the candidate non-recovering case (a stray inheriting the refusal that created it) together with why it does not arise. **Its full statement is preserved verbatim below. Original disposition, retained as history:** 🔓 **OPEN by decision (2026-08-05)** — the accepted residual of restoring shipped retry semantics to the draft push; **recoverable by one ordinary gesture**, so per THE MANTRA it is registered rather than mechanised; descendant of `IOS-DRAFT-011`, same accounting

## Subsystem and search terms

Drafts; `DraftStore.pushDraftToServer`; `DraftStore.restorePushableAfterProviderThrow`; provider throw; two-generals; `previousIdentity`; stray server draft; `.saveDraft` retry; never-drop clause 2

## Full detail

**What the fix changed, and why.** `DraftStore.pushDraftToServer`'s catch arm used to call `applyTerminalPushFailure` — stamping `serverPushStatus = "unconfirmed"` — and **return** `.terminalUnconfirmed`. A normal return is what `AccountManagerQueue.executeSingleOp`'s success path reads as completion, so it ran `PendingOperation.deleteOne` and **retired the user's Save intention after one provider throw** — an ordinary mobile network failure. Nothing re-enqueues on `serverPushStatus` (`IOS-DRAFT-011` says so outright), so only a later authored edit could mint a fresh producer. A thrown provider call is none of the four exits: it is an *unknown*, and `CLAUDE.md` clause 2 names a thrown read as retryable, never authoritative. Shipped `07a4bb703` awaited the throwing call directly, so the error reached the queue's retry arm and the op survived — the candidate was a **regression from shipped**. The fix restores the row to `"dirty"` (keeping the exact-ownership guard unchanged, so a losing racer still no-ops) and **rethrows**. Both halves are load-bearing: keeping the op queued while leaving the row `"unconfirmed"` would make every retry fall out of the entry guard with `.notApplied` forever — the **wedge corollary**, which is in the non-recoverable set.

**THE ACCEPTED RESIDUAL.** The two-generals case: an attempt that **actually committed on the server** before its response was lost. The retry still carries the pre-attempt `previousIdentity` (the push never reached `applyPushCompletion`, so `Draft.serverDraftId` was never advanced), so the old-copy delete addresses the identity from *before* the lost attempt and the copy that lost attempt created is not deleted. **One stray server draft per lost-response attempt.**

**Why it is accepted rather than mechanised.** This is the same accounting `IOS-DRAFT-011` already accepts for `.unaddressable`, for the same reason: the strays are **ordinary messages in the Drafts folder**, synced with real server UIDs by `SyncEngine`, so the ordinary message-delete path addresses them by their own synced UID and needs no `APPENDUID` and no new identity. The recovery gesture is the user deleting a stray by hand — one ordinary gesture — and the failure mode that would break that (a stray inheriting the refusal that created it) does not arise, because a lost *response* says nothing about the server's ability to report UIDs on a later FETCH/SELECT. Suppressing the residual would need a durable pre-attempt receipt or an RFC-keyed redrive — `v2final` recovery machinery this tree deliberately does not have, and which THE MANTRA forbids building for a rare recoverable edge. The standing ranking is stated three times over in this register — `IOS-IMAP-001`, `IOS-IMAP-006` ("duplicated mail is recoverable … preferred to both a dropped intention and a wedge") and Outbox Reliability Rule 4 ("Duplicate email >> lost email") — and a stray draft is the draft-side instance of exactly that ranking.

**Bound.** Unlike `IOS-DRAFT-011`'s K, this residual is bounded by the number of attempts whose response was lost *after the server committed*, not by the number of saves: a throw before the server acted leaves no stray at all, and a throw after it leaves at most one per such attempt. Durable actions retry without a cap, so the bound is the network's, not the queue's — but each retry that reaches the server and returns replaces rather than adds, because `applyPushCompletion` then advances `serverDraftId` and the next `priorIdentity` names the copy that exists.

**Pinned by** `NeverDropExitClosureTests.aThrownDraftAppendKeepsItsSaveProducerAndTheNextDrainLandsIt` (a `FakeIMAPServer` that refuses the first `APPEND`: the durable producer survives the throw AND the SECOND drain actually issues an `APPEND` and lands the draft — the wedge half, asserted on the wire rather than on `serverPushStatus`) and `DraftGenerationSafetyTests.providerThrowRethrowsAndLeavesTheDraftPushable` (the throw is rethrown, the prior linkage survives, and a straight retry with no authored edit completes). The latter **replaces a blessing test** (MIS-014): `providerThrowThenAuthoredEdit` asserted `first == .terminalUnconfirmed` and `serverPushStatus == "unconfirmed"`, i.e. it asserted the never-drop violation was correct, so its premise was the defect and it was rewritten rather than repaired.
<!-- KNOWN-ISSUES-AMENDMENT-BEGIN -->

## New Outlook draft cleanup (#237, 2026-10-26)

Creating an Outlook draft now adds its attachments after creating the message. If attachment
listing or upload fails, `ExchangeProvider.saveDraft` attempts to delete only that new message and
rethrows the original failure. A failed cleanup can leave one partial server copy per failed
cleanup attempt. The local draft retains every authored byte and its Save remains retryable;
sync exposes the stray as an ordinary Drafts message that one delete gesture removes. This is the
same recoverable residual class above, now also reachable through a failed cleanup rather than
only a lost creation response. `ExchangeNewDraftAttachmentTests` pins failure propagation,
successful cleanup and retry, and preservation of the original error when cleanup fails.

## A slow upload is no longer cut off (#2317, 2026-12-27)

The most common way into this residual was a big file on a slow line: the queue's 15 seconds ended the upload in every
round, and with it Outlook's cleanup, so each round left one copy without the file. Gmail and Outlook uploads now run to
their end beside the queue (ADR-IOS-126 decision 9). What is left is a line that breaks, or iOS ending the app, during
the upload. IMAP stores the new copy before the old one is removed, so an APPEND whose answer is lost leaves the old
copy and the new one, and the next one that arrives replaces the old one only.

**While an Outlook upload runs, Drafts can show two entries**: the user's own and the server's copy that has no file
yet. The app can't tell a sync that the copy is its own: a draft is uploaded without a Message-ID of the app's
(memory 067), so Graph makes one up, and the draft gets its Graph id only when the upload ends. The user's own entry opens as always. The unfinished one says "This draft didn't
finish loading. Please try again in a moment." (`ExchangeProvider.fetchDraftCopy`, `copiesBeingFilled`; a send with files
fills its copy the same way), because opened without its file it became a second draft of the same copy, whose next save
deleted the file on the server. Deleting that entry removes only the server's copy; the draft is uploaded again (deleted in the upload's first 15
seconds, the removal waits behind the upload and, if that ends first, removes the finished draft, as before). When the
upload ends, one entry is left. Accepted, since each needs a sync and a tap in the same moment, or leaves what was there
before: a copy opened while the answer that names it is still on its way isn't refused; between the end of the upload and
the row getting its number the copy opens as a second draft, but whole, so no file is lost; after the app was ended, a
leftover copy opens as an ordinary draft. `SlowDraftUploadTests` pins this.

**From changed to another account while the first account's upload runs**: the new account's save waits for the rest of
the upload, whose end starts a round at once, or for the next round if the upload fails. Until then the save's tries are
counted, but a draft's action has no limit, so none is lost; each such try also ends that round for the new account's
other actions. The same refusal existed before for an upload that outlived its 15 seconds; it can only last longer now.
<!-- KNOWN-ISSUES-AMENDMENT-END -->
