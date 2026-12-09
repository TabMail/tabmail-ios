# IOS-IMAP-017

- Register classification: `accepted`
- New post-freeze record (2026-12-08) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-08, #414, #417).** A gesture on an email a screen showed before its
IMAP folder's UIDVALIDITY reset never reaches the different email the resync puts at the same id
(ADR-IOS-115). Every screen binds the folder-reset stamp of the view the user acted on: the list's
stamp from before the full read that returned the row, read with the row in the same render and
carried into every deferred gesture, the Move and label sheets' taken from the row they opened on,
the email view's and the chat's from when they opened. The cases below fail closed: the gesture does nothing,
and one ordinary gesture after the screen reads the folder again works.

## Subsystem and search terms

IMAP; iCloud; UIDVALIDITY reset; `FolderResetGeneration`; `gestureStamp`; `InboxViewModel.displayStamp`;
`MessageDetailViewModel.openStamp`; `shownRowWasReset`; `UserLabelMenuModel.resetStamp`; InboxView
`sheetStamp`; `.messageMovesRefused`; `restoreRefusedMoves`; refused gesture; re-seated id; held-open
email view; chat; Move sheet; label sheet; ADR-IOS-115; ADR-IOS-049; IOS-EPOCH-001 D6(a);
`GestureProducerStampFenceTests`.

## The behaviour

1. **An email view or chat held open across a reset refuses every gesture on its rows until it is
   reopened.** The reset renumbers the whole folder, so every row the view holds from that folder
   may now name a different email; the view checks its open stamp in memory when the gesture is made
   and records nothing. Rows from other folders act normally, but an action over several emails (a
   whole chat, one undo) is refused whole when any of them is in the reset folder. Nothing changes on screen: no flip, no relabelled card, and the view does not close
   (IOS-EPOCH-001 D6(a): no dialog, no toast). Reopening the email reads it again and acts normally.
   One exception on screen: when the email view re-reads the opened email (its first load or body poll
   after a body fetch, or pull to refresh) and finds a different email stored under its id, the view
   shows the email as gone, and Retry keeps it gone unless that email has no Message-ID, which opens
   with its mark-read refused (ADR-IOS-049, #1507).
2. **A list row loaded by an incremental read** (older mail on scroll, an Undo re-insert, a staged
   arrival, an AI refresh) after a reset, but before the list's next full read, refuses the same way
   until that read. Incremental reads never raise the list's stamp, and each gesture carries the
   stamp the list rendered with its row, so a row they add is refused until then. An AI refresh whose
   read a reset overlaps is not applied; it reads again. A staged arrival skips an id the list already
   shows and the reset purges staged rows, so only a staged payload delivered after both could show
   an email from before the list's stamp; no such ordering is known to occur.
3. **A Move or label sheet held open across a reset** refuses its move or label until it is opened
   again from the list: it keeps the stamp of the row it opened on, never the list's later one. The
   move's row returns; the label's checkmark is reconciled from the database.
4. **A read, flag or tag in the email view or chat whose queued write runs after a reset it was
   recorded before** (only past the reset's bounded write-queue barrier) is refused at admission,
   and the email view keeps showing the flip until it is reopened: the write queue's change signal
   does reach it, but its re-read of the row keeps the held row because a different email is now
   stored under the id (ADR-IOS-049, #1138). A refused move in the same window puts the card back
   (`.messageMovesRefused`). The list refreshes a refused read, flag or tag from the database when
   the write was attempted; one that cancelled out, or whose row was purged before it ran, posts
   nothing, and the list's full read after the resync shows the true state.
5. **A card put back by a refused move whose email another move did move.** Two moves of one card
   before either ran keep the card's row from before the first; if the first ran before the reset
   and only the second is refused, or a refusal from another screen names the same id, the card
   shows its old folder while the email is in the new one, until the chat next reads its thread.
6. **A card whose move was admitted before the reset but dropped by it.** The reset drops a queued
   move it can no longer address (its own exit); the card was already relabelled and its pre-move
   row released when the move was admitted, so it shows the destination while the list shows the
   email again, until the chat next reads its thread.
7. **A label sheet open across a reset** shows the re-seated email's labels as checkmarks after a
   refused label, or when opened on a stale row, until it closes: its database reconcile reads the
   id, which now names the other email. Nothing is written.
8. **An email view still waiting for its body across a reset** can show the re-seated email's body
   under the shown email's header. Body adoption (`adoptReadyBody`) fills an empty body slot with
   whatever body is stored under the id, and checks no witness (tabmail-ios #1845, parked). Display
   only and rare: it needs a reset while the email is open with its body missing, plus a body fetch
   for the other email in that window. The mark-read is already refused by the open stamp, and
   reopening the email recovers.

## Why accepted

Each case only refuses, never mutates the wrong email (C3 stays closed), and a reopen or the list's
next full read recovers it; cases 5 to 8 are display only, and the chat's next thread read, the
sheet's closing or reopening the email corrects them. A
refusal signal for read, flag and tag (case 4) would add a notification
and a handler in each view model for a window the reset's barrier already narrows.
