# IOS-UI-012

- Register classification: `accepted`
- New post-freeze record (2026-12-29) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-29, found with #2395).** An account's new inbox folder that is stored,
together with an email, in the few milliseconds in which the open inbox reads its emails again is taken up at
once, but that email then leaves the list until the next reload.

## Subsystem and search terms

email missing from the inbox; new account; new folder; changed folder role; `InboxViewModel`;
`updateFolders`; `reloadMessages`; `fetchFullRange`; `startFolderObservation`; #2395

## The behaviour

A reload reads the emails of the folders it knew when it began. If the folder observation hands the list a
new folder during that read, the list shows the new folder's emails, and the reload then puts its older answer
in their place. The next reload shows them again: new mail announced by a push or IDLE, the 5-minute check, or a
return to the app or to the list.

## Why accepted, not fixed

The read took 3 to 4 ms with 50 emails shown and 21 to 26 ms with 500 (simulator, medians), whether the
mailbox held 2,000 or 100,000 emails. A new account's inbox folder is stored before its emails, so there is
normally no email to lose at that moment. Nothing is lost in the database.
