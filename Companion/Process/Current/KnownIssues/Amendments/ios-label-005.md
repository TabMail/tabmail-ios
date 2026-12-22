# IOS-LABEL-005

- Register classification: `accepted`
- New post-freeze record (2026-12-21) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-21, #891).** A Gmail label added on the server, while the app's change
history was expired, to an email the phone holds with no label is not shown until that email changes again
on the server.

## Subsystem and search terms

Gmail; user labels; label chip; history expired; expired bookmark; `.refused(.expired)`;
`SyncEngine.applyChangeRefusal`; `SyncEngine.labelledRowsSQL`; re-read list; `FolderChangeState.recheck`;
`replaceUserLabels`; ADR-IOS-111 amendment 2026-12-21; #891

## The behaviour

When Gmail refuses the account's history bookmark (expired), the changes in the gap reach no history read.
The full sync's listing and the catch-up bring new mail, read and flag state and folder membership, but
neither replaces the user labels of an email the phone already holds. Since #891 the refusal puts every
stored email that carries a user label on its folder's re-read list, so a label removed or changed in the
gap is corrected within a few passes.

An email the phone holds with **no** label is not on that list. If a label was added to it on the server
during the gap, its chip does not appear. If the label is a followed folder, the email does appear in that
folder's list (the catch-up's membership check); only the chip on its other rows is missing.

## Why accepted, not fixed

Finding such an email means re-reading every stored email of the account after an expiry, one request
each: a heavy scan and many requests for a rare case. Nothing is lost and nothing wrong is written to the
server.

## Recoverability

Self-healing per email: its next change on the server (read, flagged, labelled, moved) is a history record,
and the re-read of that record brings the whole label set. Removing the account's local data and syncing
again also shows it.
