## ADR-IOS-096: Discard Drops Only This Session's Unsaved Edits

**Status:** Active (2026-10-24). tabmail-ios#254; owner decision 2026-10-22. Builds on ADR-IOS-083
(draft deletion) and ADR-IOS-074 (compose dispositions are mutually exclusive).

**Context:** the Discard button of the "Save Draft?" prompt deleted the whole draft. Opening a draft
that is on the server, typing a word and tapping Discard queued the server copy's delete, so the
draft vanished from every device. The user meant to drop the word, not the draft.

**Decision:**
1. Discard has a scope (`ComposeDraftGuards.DiscardScope`). The "Save Draft?" Discard is
   `.unsavedEdits`; the confirmed Delete of a loaded draft cleared to nothing
   (`deleteClearedDraftAndDismiss`) is `.wholeDraft`.
2. `ComposeDraftGuards.discardDisposition` decides: a draft with a `serverDraftId` is kept as last
   saved under `.unsavedEdits` (`.keepDraft`, nothing written or queued) and its server copy's
   delete is queued under `.wholeDraft`; a draft that never reached the server is deleted under
   either scope, as before.
3. Keeping needs no write: compose writes the draft row only on Save, Send and agent autosave, so
   closing without a write leaves exactly the last saved copy, on the device and on the server.
   *Since 2026-12-26 with one exception, decision 6.*
4. The guards before the decision stay for every scope: a draft that did not finish loading, a
   failed metadata read and an instance-epoch mismatch still refuse the discard.
5. The discard runs in `ComposeDraftDiscard.run`, outside the view, which only shows its outcome
   (ignored, refused with a message, or dismiss). `ComposeDraftDiscardTests` drive it against a real
   database and the fake IMAP server.
6. **A save the user did not ask for is taken back (2026-12-26, #2290).** Leaving the app saves an unfinished email
   (`ComposeLeaveSave`), which the user may still discard. For a draft that is on the server, Discard first writes back
   the words, people and files the row had before leaving first saved it (`takeBack`, read before that save, since the
   save replaces the files). If that write fails, Discard is refused and the saved words stay. A draft that never
   reached the server is deleted, as in decision 2, also when it had been saved before. A row saved since by an AI edit
   is a newer version and stays, also one made after leaving took the words, while leaving still reads the draft; the
   draft Save or Send wrote before it could not be queued is not one, and is taken back too. What went back is not
   uploaded when the server already had it (ADR-IOS-126 decision 8). From the moment Discard starts, leaving the app
   saves nothing, or it would bring the discarded words back; a refused Discard ends that. An email changed back to how
   it was opened is taken back the same way, without a question, when the user leaves again or closes.
   A compose that is taken away saves the same way (#2326, ADR-IOS-074 decision 12); a Discard already running wins.

**Consequences:** deleting a server draft from compose takes the explicit cleared-draft Delete (or
the mailbox's delete); Discard never destroys server content. Edits an agent autosave already wrote
in this session are saved edits and stay; they upload when the compose closes (ADR-IOS-126).
