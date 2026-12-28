# 177. Compose loads an original that isn't on the phone (ios#2334)

A reply or forward quotes the original's stored text (`Draft.resolveReplyQuote`). Without a stored text the email went
out without the original, and nothing said so.

- **The load** is the one an opened email uses, `AccountManager.fetchBodyWithRetry` (moved there from
  `MessageDetailViewModel`, unchanged): one read when the account answers without the text, up to three tries while it
  can't be connected. Compose adds no trigger and no limit of its own, and opens and takes words at once.
- **After the load the original is resolved again** by the same guarded statement, never used from the load's own result:
  another email may stand at that row by then. It then counts as missing, and its files aren't carried. A load that ended
  well has stored a body row, also for an email without text, so "no row" is the one sign that the original is missing.
- **The text goes below the user's words** as compose's quote, a value of its own. The words, the cursor and the saved
  draft aren't written.
- **A forward's files** are known only with the text, so `ComposeAttachmentCarryGate` counts the original
  (`ComposeLoadingAttachment.original`) first, and counts the files in before it counts the original out: Send is never
  free in between. A reply doesn't wait. Whoever counts something out of the gate then calls
  `publishAttachmentPreparationFailuresIfSettled`: a file that failed meanwhile is reported by the last one out, or never.
- **"Remove it" acts on what the question named**, not on what still loads at the tap: when the text has landed behind the
  question and its files haven't, the text goes too, never only the files. A file that had already landed stays, as a
  chip the user can remove.
- **Close** counts a loading original as unsaved work only in a new forward. A saved draft never holds that text, so a
  reopened one that nobody changed closes without a question. Otherwise Discard would delete a draft not uploaded yet.
- **"The original email couldn't be included."** (`ComposeView.originalIsMissing`) is part of the screen only, never of
  the email or the draft. It shows when the load has ended without the text, when the user leaves the original out, and at
  once when the email can't be identified as compose opens: its row is gone or replaced, or several copies can't be told
  apart (IOS-DRAFT-009 decides that; compose doesn't guess), or the phone's database can't be read at that moment.
- **Not covered:** a saved forward opened again gets the text, but not files that were missing when it was saved: the
  draft doesn't record that they were missing. Nor does it record "Remove it": opened again, it loads the original.
  After a failed load compose doesn't try again by itself; opening the email does.

Tests: `ComposeLoadsMissingOriginalTests` (the real compose, a stand-in server whose answers are held back),
`OpenedEmailRetryTests` (how often an opened email asks), `ComposeLoadingAttachmentsTests` (the question's words).
