<!-- KNOWN-ISSUES-AMENDMENT-BEGIN -->
> **Amendment (2026-12-26): Archive in the inbox list on an email the app is just storing can be refused
> (seen only with a held step, 0 of 100 in normal use).** The list looks the email up in the database
> and then among the pushed emails that are not stored yet (`InboxViewModel.lookupMessage`). When the
> email is stored between the two looks and the next merge has already replaced that list, neither has
> it: nothing is moved, and the row comes back, so the user sees it and can archive it again. Accepted.
>
> **Amendment (2026-12-25): a new second copy outside the Inbox can come later than 30 seconds (read in
> the code, not measured).** For 30 seconds after an action no listing stores an email with that
> Message-ID (`recentlyCompleted`). The listing stores the folder's counters all the same, so on a server
> with CONDSTORE the next full syncs can skip a folder other than the Inbox, up to the deep one
> (`shouldSkipFolderFetch`, `fullSyncDeepEveryN`). The copy then comes by itself. Accepted.
>
> **Amendment (2026-12-21, #939): read and flag on a stuck row.** The Status cell says read, flag and
> tag "revert VISIBLY" on a refused row. Read and flag no longer do: a read or flag on a row an IMAP
> move has put in its new folder before its address is proven is shown as set and held in memory
> (`AccountManager.heldFlagChanges`, tied to the email's Message-ID) for the address the move
> proves. On a stuck row no move will retire, the change stays shown as set and is never sent. The
> held change is checked against the email's Message-ID wherever it would be sent, so it never
> reaches another email at that id. Tags still revert visibly.
>
> **⚠️ CORRECTION (2026-08-12) — ONE CLAUSE OF THE STATUS CELL BELOW IS FACTUALLY WRONG, AND IT WAS
> WRONG BEFORE THIS AMENDMENT.** The body is preserved unedited (it is regenerated from the
> hash-pinned archive and byte-compared); this block records the correction instead.
>
> **The wrong clause.** The Status cell's MOVE-family paragraph ends: *"this is a transient phantom
> DISMISSAL, not a phantom persisted success — **the row is back the next time the list is
> rebuilt.**"* The final clause is false, and it **contradicts its own first half**, which correctly
> says the MOVE family *"leaves the row hidden for the life of `InboxView`'s `dismissedMessages`
> `@State`"*.
>
> **Why it is false.** `InboxView` computes `visibleGroups = displayGroups − dismissedMessages`. A
> list *rebuild* recomputes `displayGroups` but does **not** clear `dismissedMessages`, which is
> `@State` and therefore survives every rebuild. The row returns only when that `@State` is
> **destroyed** — i.e. on view teardown and recreation, which in practice means the user leaving the
> list and coming back. **Corrected reading: "the row is back only when that `@State` is destroyed —
> on view teardown, not on a rebuild."**
>
> **Why this mattered enough to record rather than quietly fix.** This false reassurance is the most
> plausible reason the visibility defect survived review for as long as it did: a reader who reaches
> "the row is back the next time the list is rebuilt" concludes the phantom dismissal self-heals
> within a frame, and stops looking. It is a `MIS-019` shape — an absolute stated without its
> negative case — and the cost was not the sentence but the attention it diverted. A wrong
> reassurance in a register is worse than no statement at all, because it terminates enquiry.
>
> **What the 2026-08-12 fix (`bbd4fef2b`, "Keep a row visible when its move destination is a
> displayed folder") does and does NOT change here.**
> - The first clause **remains accurate and unchanged**: the guard keys on the move's *destination
>   folder*, not on admission, so an admission-refused move whose destination is **not** a displayed
>   folder still dismisses the row permanently for the life of the `@State`. That is exactly the
>   state this record describes, and it is untouched.
> - **Narrow addition, not a contradiction:** when the refused move's destination **is** a displayed
>   folder, the guard now declines to dismiss at all, so the phantom dismissal no longer fires for
>   that sub-case.
> - **None of the flip-back conditions (α)–(δ) is triggered** by that change. It adds no exit, weakens
>   no gate, creates no `PendingOperation`, and does not widen the shape beyond one row after one user
>   gesture.
>
> **Corroboration from the same investigation, offered because it exercised this record's own
> branch.** A device capture showed a move completing with *"0 with a server-named destination
> address"* — this record's condition (a) — **without** condition (b), because the destination did not
> answer for the source UID (`onlyLocal` and `onlyRemote` named different UIDs). The UID-remap healer
> then resolved it, which is precisely what this record predicts for that branch. The closure is
> undisturbed.
>
> **AMENDMENT (2026-11-11, tabmail-ios #441) — the MOVE family's phantom dismissal now has a
> channel back to the View.** The Status cell's *"the refusal happens later inside
> `AccountManager.move`, which has no channel back to the View"* is no longer true.
> `AccountManager.move` now posts `.messageMovesRefused` (object: `[String]` header ids) on the
> MainActor before it returns, naming every requested member it did not move and that nothing
> still outstanding will move: requested ids minus durably admitted ids, minus ids coalesced into
> a deferred successor, minus ids it registered as a deferred successor. `InboxView`'s
> `MoveRefusalReceiver` (pure seam `MoveRefusalReceiver.apply`) removes those ids from
> `dismissedMessages` and `swipeFadingMessages`, the same way `HeaderRekeyReceiver` settles them
> for a completed move. So an admission-refused archive/delete/move, including the epoch-moved
> refusal this record describes, shows its row again as soon as the queued write settles; it is
> no longer hidden for the life of the `@State`. The orphaned Undo entry for a refused move is
> unchanged by this amendment. Nothing about admission, the two-sided gate, or flip-back
> conditions (α)–(δ) changes: the report only READS the admission outcome. Pins:
> `InboxRefusedMoveVisibilityTests` (visible set + `IntentionLedger` REPORTED-REFUSED, with an
> admitted-move positive control) and the report assertion in `IdResetDispositionMatrixTests`.
> Two further facts, same date: (1) each reported id is also reported under the id a
> provider-proven re-key has since handed it to (`MessageHeaderRekey.currentHeaderId(afterHandoffFrom:)`),
> because `HeaderRekeyReceiver` moves the View's hide to the new id while `move` re-resolves by the
> exact id the gesture named; (2) a deferred successor dropped later
> (`dropDeferredMoveSuccessors`, or a group `materializeDeferredMoveSuccessors` cannot address)
> posts the same report. The design is announce-based rather than a "queued set" returned to
> the gesture because gestures queue after they return and deferred successors are decided
> later. The role-folder path (`moveToRoleFolderPerAccount`) is not reported: only
> `performCoordinatedRoleMove` reaches it, and that path never touches the View's hide sets.
>
> **AMENDMENT (2026-11-13, tabmail-ios #485) — a refused Undo on these rows is no longer silent.**
> An Undo naming a row this record refuses now shows the "Couldn't undo" alert ("Nothing was moved
> back."), like every other refused move Undo. The refusal itself is unchanged, and
> `IOS-EPOCH-001` D6(a) (no dialog, no toast) still holds for new gestures.
>
> **AMENDMENT (2026-12-23, tabmail-ios #521) — an Undo that waited behind its move and then could not
> run is told too.** It was shown as taking when tapped; when the move finished with no proven address,
> `materializeDeferredMoveSuccessors` dropped it and the email went back to where the move put it with
> no word. It now shows "Couldn't undo" with "1 email was not moved back." (`UndoService.reportLostUndo`).
> An Undo refused when it is queued counts too (`waitingUndoRefusedAtAdmissionIsTold`).
> No notice for a plain waiting move, for an Undo the user has since replaced by another move, or when
> the first move moved nothing (`dropDeferredMoveSuccessors`, `MoveFinishResult.movedNothing`): the email
> is then back in the folder the Undo wanted. Pins: `UndoProviderIdentitySafetyTests.lostWaitingUndoIsTold`,
> `IMAPRetiredMovePutBackTests.undoBehindADroppedMoveEndsInTheSource`.
>
> **AMENDMENT (2026-11-25, tabmail-ios #814) — an admitted move that a reset drops is reported
> too.** The 2026-11-11 report covered only a move refused before admission. A move admitted under
> the old epoch and then dropped by the reset with no provider-confirmed result (exit 4: the step-5
> sweep, checkpoint A or checkpoint B) now posts the same `.messageMovesRefused` report after its delete commits, so
> its row shows again instead of hiding whatever email the resync re-seats at that id. Detail:
> ADR-IOS-069 item 5. The report assertion in `IdResetDispositionMatrixTests` now expects the
> report in every reset phase for archive and delete, and none for the executed positive control.
>
> **AMENDMENT (2026-11-25, tabmail-ios #537) — on IMAP the remnant of a move that copied something is
> no longer minted.** When an IMAP move member retires on the wire with no proven destination UID and
> the provider reports that the move copied something (`MoveOutcome.copiedNothing` false),
> `MessageHeaderRekey.finishMove`'s G4 arm now DELETES the optimistic row in the retiring transaction
> (ADR-IOS-111, amendment 2026-11-25): its AI fields go to `MessageAICache` under the destination
> folder (and to a copy a sync already stored there), its body and its chat-pill mapping (retired to a
> stand-in) go with it, both folders' bookmarks drop as before, and the dropped row's rfc822 key is
> withdrawn from the 30-second recently-completed store before the destination syncs. The destination's
> listing, or the owed catch-up listing for a copy below the window, then inserts the message at its real
> UID with its epoch, so it is actionable again. Sub-states (i)-(iii) no longer arise for such a move.
> What does NOT change: (1) the remnant is still kept, exactly as described above, for a move that copied
> nothing (mailbox absent, permanent refusal), for every retirement with no provider result
> (`deleteRetiringOperation`), for a chained move (the row moved on), for a proven destination under an
> epoch the folder does not share, and on every account-scoped provider; for those rows this record's
> exits (1)-(4) and flip-back conditions (α)-(δ) stand. (2) Admission, the two-sided merge gate and both
> anchor tests are untouched; the drop never derives an address from RFC 822 equality (the AI fill copies
> display content only and mutates nothing on the server, so D4 is not engaged). (3) No queued operation
> can name the deleted row: admission refuses its nil epoch before any insert, ops queued before the move
> address the source, a deferred successor is materialized only for a provider-proven re-key, and
> `readdressQueuedOperations` is account-scoped only. Residuals: the copy is missing from its folder
> until that listing (#963), and a copy given the same UID it had in the source stays hidden until the
> 30-second store expires (#964). Pins: `FinishTheMoveLocallyTests.aMoveWithNoCopyUidLeavesNoRemnantRow`,
> `aRefusedMoveKeepsTheLocalRow`, and the `QueueCoreInvariantTests` drop and control tests.
>
> **2026-12-20 amendment (owner ruling, ios#1931): a stuck SOURCE-side row is replaced, locally.** Flip-back
> condition (delta) fired: a move retired with no provider result left its row in the destination under its source
> key, and the source's orphan reclaim refused it on every listing ("keep the row"), so that message never showed
> in its folder again. Now, at that refusal site (`SyncEngineFullSync`, before the reclaim), a row whose key the
> listing holds, sitting in another folder with no pending destructive operation and no proven ownership, is
> replaced in the same write: its `MessageBody` row is deleted, its chat pills are retired
> (`ChatIdTranslator.retireStoredMappings`), the row is deleted (its FTS entry is overwritten by the fresh row, which owns the same id), and the
> listing's fresh row is inserted. Local data only; the server is untouched. The fresh row is the listing's own, so
> no address ownership is derived from RFC 822 equality, and the destination-side two-sided refusal and its anchor
> tests are unchanged. New retirements no longer leave such rows: they put the row back
> (`AccountOperationExecutor.retireMoveWithoutResult`; a refused move in `commitFullRetirement`). Known remainder
> (recoverable, fail closed): a row stuck by an earlier build that neither the source's window listing nor its
> UID walk or catch-up ever lists again stays where it is until the folder's numbering turns over or the email
> index data is deleted (a gesture on it is refused: the row carries no epoch). Below the window, the UID walk
> and catch-up insert replace it the same way (`SyncEngine.insertBackfillBatchGuardable`: one read per chunk of the
> chunk's keys held in another folder), so the chunk no longer rolls back on it; a message whose address a
> pending archive, delete or move names is skipped first, as before. Pins: `IMAPRetiredMovePutBackTests`,
> `RetiredMovePutBackFuzzTests`, `BackfillInsertFailureTests`, `IMAPCatchUpTests`.
>
> **2026-12-20 amendment (ios#1983): on Gmail and Outlook a stuck row is taken back, losing nothing.** These
> providers record no epoch, so a move retired without a provider result is not put back, and its row stays in the
> destination under the source key. Its id still names the message in the source (a Gmail id never changes; an
> Outlook id changes only when a move goes through, and this one did not), so the source's older-mail walk and
> catch-up (`SyncEngine.insertBackfillBatchGuardable`) take the row back in place when
> `providerAddressOwnershipProven` holds (date window mode). They use `SyncEngine.reclaimRow`, the helper the
> listing and the change apply share:
> - the row keeps its body, AI fields and chat pills, and takes the server's fields and labels;
> - its search entry is refreshed, and the folder it left is recounted.
> - Registered: on Gmail a message moved from Archive or Sent into a user label stays listed in the source too, so a
>   relisting of the source takes its row back there, and the label's folder lacks it until that folder is listed
>   again. Nothing is lost; the next listing of the label puts it right.
>
> **ios#2019:** a Gmail or Outlook move given up at the retry limit no longer waits for those walks: its ids go on the
> re-read lists of both its folders, and the next pass puts the row where the server holds the email
> ([ios-action-003](Amendments/ios-action-003.md)). Pins: `RefusedMoveReReadTests`.
>
> IMAP keeps the replace above. A stuck row that a still-queued archive, delete or move of the user's names is left
> where the user put it. That queue is read account-wide inside the same chunk write, and the message is not loaded
> until the queued action settles. Pins: `StuckRowDateProvidersTests`, `OrphanReclaimPinTests`.
> **ios#1993:** the folder's own listing (`SyncEngine.runSyncMessages`) follows the same rule on every provider, for
> the take-back and for the replace: before, it read only its own folder's queue and undid a newer move queued from
> another folder. Pins: `StuckRowDateProvidersTests`, `IMAPRetiredMovePutBackTests`.
>
> **ios#1967, closed; known remainder (from reading the code, no test):** a move retired because its source folder was
> renumbered (UIDVALIDITY changed) leaves its row in the destination under the old number. A new message at that
> number in the source replaces it (`stuckRowAfterRenumberingGivesWayToTheNewMessage`). If no new message ever gets
> that number, the row stays only when the destination's own listing doesn't remove it either: the number is outside
> the range that listing covers, or another message there has it. Actions on the row are refused, and the email is
> safe on the server. The exits are those named above: the destination's numbering turns over, or the email index
> data is deleted.
<!-- KNOWN-ISSUES-AMENDMENT-END -->
# IOS-MOVE-002

> Routed from `KNOWN_ISSUES.md` line 1092 during the 2026-08-09 hierarchy split. The exact pre-split source is hash-pinned in [`known-issues-pre-hierarchy-2026-08-09.txt`](../../History/KnownIssues/known-issues-pre-hierarchy-2026-08-09.txt) (`SHA-256 dfa31256dfc43d25d741408ed6e33e2e58ae9984d7cc825a2d59c6c1ae1b6535`).

- Register classification: `closed-decision`
- Original row SHA-256: `3e30c8988b8fef42db959846e40444e075230b01497ceebdd9da92b9f8e73e94`

## Status

✅ **CLOSED AS A DECISION (2026-08-05, round-11 adjudication of the round-10 F3 finding)** — the two-sided refusal is CORRECT and stays; what was 🔓 OPEN was the absence of an exit, and an exit exists — heavyweight, but a real single user gesture that always fires — so this is an accepted fail-closed residual, not a live deferral. **MECHANISM (unchanged; the round-10 text is retained verbatim at the end of this cell).** `AccountManagerActions.optimisticMoveToFolder` moves `folderId`/`folderPath` to the destination, NILs `observedUidValidity`, and leaves the primary key and the `messageId` column at their SOURCE values. When the wire returns no admissible `COPYUID` for that member, `MessageHeaderRekey.finishMove`'s G4 arm leaves the row there; and when the destination's own UID space also answers for that numeric UID on every pass, `SyncEngineFullSync.canonicalizeLocalRows` refuses forever, because `providerAddressOwnershipProven` needs `row.id == canonicalId` or `row.observedUidValidity == sourceBoundEpoch` and the remnant has neither and can never acquire either. **WHAT THE USER ACTUALLY OBSERVES — three sub-states, and only ONE of them hides anything.** (i) *The destination assigned the moved copy the SAME numeric UID.* The remnant IS that message and renders with its own subject, sender, date and body — the caller's `guard recon.sourceAddressProven else { … continue }` arm rewrites no field — so nothing is hidden and nothing is duplicated. The whole damage is that the row is permanently gesture-inert. (ii) *A DIFFERENT message owns that UID and the identity discriminator is blind* (either side carries no RFC 822 Message-ID, or the two identities are equal). That message is never materialised locally and never enters FTS. It is intact on the server. (iii) *A DIFFERENT message owns that UID and both identities are present and differ.* `admitIncomingAsNewRow` ADMITS it — anchor-tested by `serverMessageAbsentLocallyBecomesPresentDespiteForeignRemnantAtItsUid` — so nothing is hidden, and the residual is a permanent DUPLICATE row for the moved message, one copy of which is gesture-inert. **WHAT BREAKS, EXACTLY.** Only the `message.observedUidValidity == liveEpoch` term inside `AccountManagerActions.admittedOrdinaryActionTargets`. That refuses, FOR THAT ROW ONLY: archive, delete, move-to-folder, `markRead`, `markUnread`, `markFlagged`, `applyLabel`/`removeLabel`, and any undo naming it (`exactPayload` demands whole-command admission). `AccountManager.newGestureRefusedForUnknownEpoch` does NOT fire — it reads the FOLDER's `lastKnownUidValidity`, which is known in the ordinary case this row is about — so every OTHER row in that folder stays fully actionable. One row; never a folder, account or launch brick. **NO DURABLE OPERATION STARVES — this is what keeps it out of the wedge corollary.** Admission refuses BEFORE the `PendingOperation` insert (`optimisticMoveToFolder` returns on a nil admission result, above the insert), so no op is ever created; and the op that MINTED the remnant retired legitimately on the wire, because `IMAPProvider.move`'s non-`COPYUID` arm authorises per member from the `liveSourceUIDs` probe and every member reaches an exit. Nothing is queued and nothing is dropped. **SILENT OR VISIBLE? SILENT, by the owner decision this register already carries** (`IOS-EPOCH-001`, §9 D6(a) — no dialog, no toast). Per surface: read/flag/tag revert VISIBLY when `executeIntentCycle` releases the overlay and the DB republishes; `InboxViewModel.removeUserLabel` and `UserLabelMenuModel` reconcile the label back on refusal. The MOVE family alone leaves the row hidden for the life of `InboxView`'s `dismissedMessages` `@State` and offers an Undo toast for an action that never happened, because `InboxViewModel.archive`/`delete` return `true` (they recorded the undo entry and the overlay mutation) and the refusal happens later inside `AccountManager.move`, which has no channel back to the View. Nothing durable is written and nothing is queued, so this is a transient phantom DISMISSAL, not a phantom persisted success — the row is back the next time the list is rebuilt. **RECOVERY CENSUS — by the PROPERTY *"clears or re-stamps `observedUidValidity` for this row, or removes the row"*, not by guessed symbols.** The five production statements that write a PROVEN epoch onto a `MessageHeader` are enumerated in-tree on `SearchView.resolveLocalResultHeaderId`, and ALL FIVE are blocked from this state: `MessageHeaderRekey.finishMove` needs the `COPYUID` that by hypothesis never arrived; `SyncEngineFullSync.runSyncMessages`' proven-merge arm needs the very proof being refused; and its INSERT arm, `SyncEngine.fetchOlderMessages`, `SyncEngineBackfillDeep.insertBackfillBatchGuardable` and `SyncEngineSelfHeal`'s `missingUIDs` are ALL keyed on *"(folderId, messageId) already has a row"*, which the remnant answers. (`SyncEngineSelfHeal` is the fourth such door and was NOT named in the round-10 text; it is the same shape.) `NSEDataBridge.insertNewHeaderFromStaging` writes `isInInbox: true` INBOX rows only. `selectStaleHeaders` cannot reach the remnant (its UID is in `remoteIds` on all three arms); the UID-remap healer cannot (it iterates `stale` and matches against `newRemoteIds`, which excludes any id that already has a local row); and `SyncEngineEpochVerify.verifyAndBootstrapPrePopulatedFolderEpoch` returns at step 1 because the folder's `lastKnownUidValidity` is NOT nil. **THE EXITS THAT DO FIRE, with their cost:** (1) *a proven UIDVALIDITY turnover on that folder* — `AccountManager.uidValidityResetPurgeTxn` runs `MessageHeader.filter(Column("folderId") == folderId).deleteAll(db)` and the folder resyncs clean. AUTOMATIC, but the user cannot force it and a healthy mailbox may never turn over. (2) *the server expunging whatever owns that UID* — the remnant then leaves `remoteIds`, becomes stale and is deleted. Reachable from ANOTHER client (Thunderbird, webmail), but NOT from TabMail in sub-state (i), because deleting it here is the exact gesture being refused. (3) *Settings → "Delete All Email Index Data"* — `SettingsView.localIndexWipeStatements` opens with `DELETE FROM messageHeader`, so the remnant is destroyed and the next sync inserts the correct rows with their epochs. ONE user gesture, ALWAYS fires, unconditional. Cost: a full re-download of every account's mail, plus the PERMANENT loss of Agent Chat history (`chatTurn`, `chatHistory`, `memory.db` — user-authored, on no server; that consent cost is `IOS-SETTINGS-001`). (4) *removing and re-adding the account* — always fires, same shape, scoped to one account. **RECOVERABILITY, STATED WITH ITS NON-RECOVERING CASE (`MIS-IOS-008`).** No sync pass, no retry and no ORDINARY gesture on that row ever converges it. The state where recovery does NOT fire is precisely *"the folder's epoch never turns over AND nothing external removes the message at that UID"* — which is the ordinary steady state of a healthy mailbox, so exits (1) and (2) must NOT be leaned on. What makes this CLOSED rather than blocking is exit (3): always available, one gesture, at a cost the owner has already priced. **BASIS FOR CLOSING RATHER THAN DEFERRING.** THE MANTRA's blocking set is exactly C3 wrong-message mutation or misattribution, a dropped user intention including the wedge corollary, a brick, and secret exposure — and this is in NONE of them: the refusal exists to PREVENT C3, no intention is ever persisted so nothing starves, and the inertness is scoped to one row. The register already carries the identical ruling one layer up: `IOS-EPOCH-001` is CLOSED AS A DECISION and its own named non-recovering case (an RFC-less population in an already-populated folder, `IOS-AI-003`) is a permanently gesture-inert IMAP row left open ON PURPOSE. **HOW NARROW THE TRIGGER IS, BY CONJUNCTION, FROM CODE ONLY.** (a) The wire must return no admissible `COPYUID` for that member: `IMAPProvider.copyProvenDestinations` yields NOTHING for a nil response code, a zero destination UIDVALIDITY, or source/destination lists that are not BOTH strictly ascending, and `IMAPProvider.move`'s own else-arm names the causes as *"no UIDPLUS, a withheld response code, or a COPY that copied nothing"*. (b) The destination folder must answer for the SOURCE UID on the sync pass — either because it assigned the copy that same number, or because it already held a message there. (c) For the message-HIDING sub-state (ii) only, the RFC discriminator must additionally be blind. ⚠️ Nothing here licenses a claim about how many real servers satisfy (a); the code asserts only that the path exists and that it fails closed. **THE NEGATIVE CASE THAT FLIPS THIS BACK TO BLOCKING (`MIS-019`), stated so it is mechanically checkable.** Any ONE of: (α) `SettingsView.localIndexWipeStatements` stops deleting `messageHeader` unconditionally, or the wipe gains a predicate that could spare a nil-epoch row — exit (3) is the ONLY always-firing recovery and this closure rests entirely on it; (β) admission stops refusing a nil `observedUidValidity`, or `roleMoveRejectDispositions` reclassifies its nil arm as `.terminalStale` — the first re-opens C3, the second converts a refusal into a real dropped intention; (γ) any path begins creating a `PendingOperation` for a row admission refused, which puts a starving op behind a permanent refusal and lands squarely in the wedge corollary; (δ) the shape becomes reachable for a MULTI-message or MULTI-folder population at once, or is shown to arise WITHOUT a user move (a sync-only door) — *"one row, one folder, after one gesture the user made"* is the bound doing the work here. **THE DURABLE FIX REMAINS UPSTREAM and is THE ADDRESS PROBLEM's own answer:** finish the move locally by re-keying the row to the destination UID and epoch at drain time from the `COPYUID` already in hand, so no remnant is ever minted. That is exactly what `MessageHeaderRekey.finishMove` does for servers that answer; closing the NON-answering case needs a different ADDRESS SOURCE, never a weaker proof. Candidate exits (a) re-key-then-admit and (b) the structural `observedUidValidity == nil && id != canonicalId` predicate were examined and REFUSED, and the refusal is NOT to be re-litigated — (a) can only justify itself by RFC 822 equality, which ADR-IOS-068 / D4 bans as provider-address authority, and (b) is refuted by the two anchor tests named below, whose assertion text states that admitting there hands the row to the pre-sync inbox reclaim, which DELETES the user's moved row.

**Original disposition, retained as history:** 🔓 **OPEN (2026-08-05, round-10 F3)** — an optimistic move whose `COPYUID` did not name the member leaves a REMNANT: `AccountManagerActions.optimisticMoveToFolder` moves `folderId`/`folderPath` to the destination, NILs `observedUidValidity`, and leaves the primary key and the `messageId` column at their SOURCE values, and `MessageHeaderRekey.finishMove`'s G4 arm leaves it there. When the destination folder's own UID space then hands the same numeric UID to a DIFFERENT message, `SyncEngineFullSync.canonicalizeLocalRows` refuses — correctly, since `providerAddressOwnershipProven` cannot prove the remnant owns that address (no canonical PK, nil epoch) — and returns `sourceAddressProven == false`, so the caller `continue`s BEFORE the insert. The incoming message is therefore never materialised, and no healer reaches the state: `selectStaleHeaders` cannot (the UID IS in `remoteIds`), `SyncEngineBackfillDeep.missingUIDs` is keyed on `(folderId, messageId)` so the remnant answers for the UID, and the UID-remap healer's `newRemoteIds` excludes any id that already has a local row. **The refusal is right and is NOT to be weakened; what is missing is an EXIT from the refused state.** ⚠️ **REGISTERED RATHER THAN FIXED, and the reason is that both candidate exits land in the non-recoverable set — so choosing one on an implementer's authority is the wrong move.** (a) *Re-key the remnant from the destination address currently observed, then admit the merge* requires believing the remnant IS the incoming message; the only available evidence for that is RFC 822 equality, and "RFC equality ⇒ provider-address ownership" is exactly what **ADR-IOS-068 / D4** bans, because two legitimately distinct copies share a Message-ID — it re-opens C3 wrong-message mutation. (b) *Admit the incoming as a second row on a STRUCTURAL predicate* (`observedUidValidity == nil && id != canonicalId`, i.e. "this row's `messageId` is a SOURCE-space UID and so carries zero evidence about this address") is refuted by two existing anchor tests, `identitylessRemnantKeepsTheRefusal` and `identitylessIncomingEnvelopeKeepsTheRefusal` in `TabMailTests/Sync/RFC822IdentityMergeGuardTests.swift`, which pin `rows.count == 1` on exactly that shape and state the cost in their own assertion text: on the inbox it hands the row to the pre-sync reclaim, whose gate cannot exclude a nil stored identity, **which deletes the user's moved row outright**. So (a) costs a wrong-message mutation and (b) costs a dropped user message; the refusal costs visibility of one message in one folder until the next epoch turnover or a manual re-sync. **RECOVERABILITY, stated with its non-recovering case:** the remnant and the shadowed message both persist on the server and both return on any UIDVALIDITY turnover, folder re-add, or "Delete All Email Index Data"; what does NOT self-heal is the shadowed message's local visibility while the remnant survives — no ordinary user gesture clears it, which is why this is 🔓 OPEN and not CLOSED AS A DECISION. **The durable fix is upstream and is THE ADDRESS PROBLEM's own answer: finish the move locally by re-keying the row to the destination UID and epoch at drain time from the `COPYUID` already in hand, so no remnant is ever minted.** Do not attempt (a) or (b) without the owner ruling on the C3 trade

## Subsystem and search terms

sync; merge; `SyncEngineFullSync.canonicalizeLocalRows`; `providerAddressOwnershipProven`; `admitIncomingAsNewRow`; `sourceAddressProven`; remnant; optimistic move; `MessageHeaderRekey.finishMove` G4; `COPYUID`; ADR-IOS-068; D4; THE ADDRESS PROBLEM; `identitylessRemnantKeepsTheRefusal`; `identitylessIncomingEnvelopeKeepsTheRefusal`; `serverMessageAbsentLocallyBecomesPresentDespiteForeignRemnantAtItsUid`; recoverability; non-recovering case; MIS-IOS-008; silent no-op; gesture-inert; `admittedOrdinaryActionTargets`; `newGestureRefusedForUnknownEpoch`; `SyncEngineSelfHeal`; `SyncEngineEpochVerify`; `uidValidityResetPurgeTxn`; `SettingsView.localIndexWipeStatements`; Delete All Email Index Data; `IOS-EPOCH-001`; `IOS-SETTINGS-001`; wedge corollary; THE MANTRA

## Full detail

Do not weaken the two-sided gate. Any future fix must give the refused state an exit WITHOUT deriving address ownership from RFC equality, and must keep both anchor tests green. **CLOSED 2026-08-05 as a decision — the exit is `SettingsView.localIndexWipeStatements`, and this row's closure rests on it; see the four flip-back conditions (α)–(δ) in the Status cell before changing that wipe, admission's nil-epoch arm, or `roleMoveRejectDispositions`.**
