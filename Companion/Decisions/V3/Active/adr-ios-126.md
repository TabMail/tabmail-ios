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
   and it uploads then. The row is found by draft id, whatever account it names. An upload already running is not
   stopped; decision 7 gives its copy an owner.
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
7. **The copy of a running upload has an owner (2026-12-25, #1291).** Send, Undo and Send again at once left a
   copy of the sent email in Drafts: the second Send's save changed the row while Undo's upload ran, so the server's
   answer was refused and nobody knew the copy's address. Now `DraftStore.applyPushCompletion` does one of two things:
   - The row is still there with newer words: it takes the copy's address and stays `"dirty"`. The attempt is recognised
     by the Message-ID it made, which the row still carries. The next upload replaces that copy; the end of a send, or
     Discard, removes it. While the email waits in the Outbox, or failed, the copy stays. The copy's entry in the
     Drafts list gets the newer words, written as a save writes them: a sync may have listed the copy with the older
     ones, and no listing refreshes them.
   - No row carries that Message-ID and the account is still there: the user sent the draft or threw it away, also when
     the same email has been answered again under the same id since, or changed From. The copy's removal is queued, at
     the address the answer named, in the way the draft's known copy goes. The account's row tells a sent or discarded
     draft from a removed account without a marker: removing an account or resetting the app takes it in the same
     write, and then the copy stays, as it does when the read fails. A draft is taken off because its server copy has gone only while it is `"pushed"`,
     never during an upload.
   - Not covered, as before: a copy whose answer never arrives (`IOS-DRAFT-015`) or names no address (`IOS-DRAFT-011`).
8. **What leaving the app saves waits the same way (2026-12-26, #2290).** `ComposeLeaveSave` holds the upload before it
   reads the row, saves, and queues the upload: it goes out on Save or the last close, or at the next launch when iOS
   ended the app. So no other device shows a half-written email. A save whose upload could not be queued is queued by
   the next leave. The row stays under the account it was saved under, whatever From says: moving it (decision 6)
   removes the first server's copy, which waits for Save or Send.
   Compose taken away before the user decided (#2326) saves the same way and then counts as closed: the upload goes out
   once the words are in, and once more when a late file joins them. Compose holds one mark in `DraftSessionRegistry`
   and keeps it under an attachment's preview, so nothing is uploaded there. A mark never given back delays the upload
   to the app's next start.
   When Discard takes such a save back, the server must not get the earlier words again: another device may have written
   newer ones since. So `DraftStore.putBackAsync` puts back the row's `"pushed"` (or `"unconfirmed"`) and its time in
   the same write as the words, and the queued upload then ends without a request. Only a row the server already had in
   full, and that still records the same copy and Message-ID there; any other goes up again as `"dirty"`.

9. **A slow upload holds up only the account's other drafts, and arrives (2026-12-27, #2317).** The queue gives every
   action 15 seconds. A draft with a big file on a slow line needs longer, so its upload was cut off and started over in
   every round: Gmail's never arrived, Outlook left a copy without the file each time, and IMAP had removed the old copy
   before the new one was in. The account's later actions waited as well.
   - Gmail and Outlook (`EmailProvider.draftUploadOutlivesQueueWait`): the 15 seconds limit only how long the queue waits.
     The upload runs on beside it (`DraftUploadBesideQueue`), with a send's limits: 180 seconds without movement, none as a
     whole. Its action stays queued without a counted failure, and the account's other actions go on in the same round.
   - One upload at a time for each account, since Outlook takes four requests at once per mailbox. Another draft of the
     account waits, and so do newer words of the same one, which then follow into the same copy.
   - An upload that arrives starts the next round itself. One that fails starts none: the next ordinary round tries
     again, so a line that keeps breaking isn't sent the file without end. An address that Outlook gives for a big
     file is valid for a limited time that uploading doesn't extend; a file that needs longer starts over.
   - IMAP keeps its 15 seconds. It stores the new copy first; the write that records it queues the old copy's removal, at
     the number recorded for it, never by a search (ADR-IOS-068). A renumbered mailbox, or an answer that names the old
     number, removes nothing. Nothing new is stored: the running upload is known in memory only, and its action on disk
     starts it again after the app ended.

**Consequences:**
- IMAP: a draft too big to go up within 15 seconds still doesn't arrive, but the server keeps the copy it had.
- IMAP: between the new copy's arrival and the old one's removal, a sync can show both.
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
