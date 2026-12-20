# IOS-UI-007

- Register classification: `accepted`
- New post-freeze record (2026-12-20, #1283) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-20, #1283): a rare, harmless display glitch, not fixed.** When every
account's synced folders hold no messages, the Fast Sync aggregate box and Settings' Sync Status show the
caption "Starting sync..." beside the green complete check (and Fast Sync's "Sync Complete").

## Mechanism

Since #1283 an account with no messages reads complete once every folder's walk is done
(`BackfillProgress.isFullyComplete` = `headersDone && pendingBodyCount == 0`). The captions in
`FastSyncView` and `SettingsView` choose their text from the summed counts, not from completion: with no UID
walk in progress and a summed `totalEmails` of 0 they fall to the "Starting sync..." branch. Before #1283 the
same caption showed with no check, forever.

## Why accepted

Rare (every account empty at once) and harmless: the check and the completion state are right, only the
caption text is stale; the next stored email changes it. If it is ever fixed, change the caption branch for
`totalEmails == 0`; never route it to the indexing branch, which divides by `totalEmails`.

## Subsystem and search terms

`FastSyncView`; `SettingsView`; Sync Status; "Starting sync..."; `BackfillProgress.isFullyComplete`;
empty account; no messages; `totalEmails == 0`; Fast Sync aggregate; #1283
