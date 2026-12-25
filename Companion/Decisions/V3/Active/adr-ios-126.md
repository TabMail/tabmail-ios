## ADR-IOS-126: An AI Edit of an Open Draft Reaches the Server on Save or Close

**Status:** Active (2026-12-23). Builds on ADR-IOS-018 (action queue) and ADR-IOS-096 (Discard).

**Context:** The agent's autosave writes the edited draft to the phone and queued its upload, which went out at once.
The server's Drafts, and with it every other device, showed text the user was still looking at and had not kept. The
save on the phone has to stay immediate, so that the edit survives an app that ends.

**Decision:**
1. The autosave still saves the row and queues the upload (`.saveDraft`) at once. While the draft is open, the queue
   leaves that upload waiting: `DynamicIslandChat.autoSaveDraft` calls `DraftSessionRegistry.holdUploadWhileOpen` before
   it saves, and `AccountOperationExecutor.preflight` answers `.notReady`. The entry keeps its place, is charged no
   retry and starts no further queue run. The same for every account type.
2. Save in compose ends the wait (`releaseUpload`), and so does the last close of that draft (`unregister`), which also
   starts the queue. An AI edit that lands after the close is not held.
3. The wait is in memory only. The queued upload is on disk, so an app that ends while the draft is open uploads the edit
   at the next launch.
4. A draft with an Outbox row (`AccountManager.draftHeldByOutbox`, read from the database, so it also holds after a
   relaunch) uploads only once that row is gone. Uploaded while its email goes out, its copy could stay in Drafts. A
   completed send deletes the draft, so its upload ends without a request; Undo Send and Move to Drafts return the draft,
   and it uploads then. The row is found by draft id, whatever account it names.
5. Deleting the phone's draft (`DraftStore.applyDelete`: a completed send, Discard, Delete on a chat's
   "Not sent" bubble, a delete in the Drafts list) deletes
   its own entry in the Drafts list and that entry's text in the same write. Search is a database of its own:
   its copy goes right after that write, since a sync clears search only for entries it removes itself. The Drafts list
   deletes the entry the user picked itself, so it clears that entry's search copy itself. Without an upload no server copy replaces the
   entry, and no sync is sure to remove it: a partial IMAP listing judges no entry without a UID. The key is built from the
   row just read, so a newer draft under the same id keeps its entry. An uploaded copy's entry goes the same way, with the write that
   queues the copy's removal (`admitDraftDelete`, ADR-IOS-091).
6. **A saved draft follows its From (2026-12-24, ios#2134).** A save under another account than the row's moves the
   draft there in the save's own write (`DraftStore.admitSave`, `moveBetweenDrafts`): the row takes the new account and
   loses its server address; its entry leaves the first account's Drafts and enters the new account's, with its upload
   queued; the removal of the first server's copy is queued at its proved address, never by a search. An address that
   can't be proved (a renumbered IMAP folder) removes nothing. Before, the row kept its first account, so Send refused it
   and a reopen lost the pick.
   - The first account's waiting upload ends without a request: `pushDraftToServer` compares the upload's account with
     the row's. One already running makes a copy no row holds; its last write queues that copy's removal.
   - Send's save moves the draft too. Send then names no server copy to the Outbox
     (`ComposeDraftGuards.serverCopyReplacedBySend`): the sending account would be asked to delete another account's
     address, which on IMAP can be another draft there. It holds the moved draft's upload first, as decision 1 does, so
     none starts before the email is in the Outbox.
   - Close counts a pick in From as a change (`ComposeDraftGuards.Baseline.fromAccountId`).

**Consequences:**
- Other devices show an AI edit after Save or close, not during the edit.
- A send that failed for good keeps its draft off the server until the user retries it, moves it to Drafts or discards it;
  the email is visible in the Outbox meanwhile.
- A new draft the AI edited that was never saved or closed has no server copy, so Discard deletes it, as it does any draft
  that never reached the server. A draft already on the server keeps the AI edit on Discard (ADR-IOS-096) and uploads it.
- An upload the queue has already started when an AI edit is saved may still carry that edit.
- A close SwiftUI does not report leaves the upload waiting until the next launch.
- A save that would move a draft to an account without a Drafts folder rolls back whole: the draft stays in the first
  account's Drafts and on its server, Save says so and the editor stays open. Only Send's save may move it there
  (`admitSave(forSend:)`), since the draft goes to the Outbox next.
- Until a queued removal has run, a sync of the first account can show the old copy again, as after Discard.
