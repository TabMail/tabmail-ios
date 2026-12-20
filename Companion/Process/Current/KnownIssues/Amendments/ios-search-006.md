# IOS-SEARCH-006

- Register classification: `accepted`
- New post-freeze record (2026-12-20, #1067) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-20, #1067).** When a folder vanishes from the server's complete
folder list (deleted, renamed by another client, a Gmail label removed), the sync pass deletes its
folder row and then purges its mail after the pass's own reads (`SyncEngine.purgeVanishedFolders`).
A few rows can stay behind, out of every folder view but still found by search:

1. a row a protection of the server-confirmed removal path keeps: a queued action that names the
   folder, a just-completed action, an in-flight send (`deleteConfirmedGhostHeadersReportingProtected`);
2. the rows left when the purge's read or one of its chunked writes fails, or the pass is cancelled
   between deleting the folder row and the purge;
3. rows of folders that vanished before #1067, which no pass revisits.

## Why accepted

Fail closed: the purge never deletes a row a user action still names, and a failure deletes
nothing more. No pass revisits them, because the folder row is gone and finding rows with no folder
row would be a scan of every message. Each needs a rare coincidence (an action or a failure at the
moment a folder vanishes). Nothing is mutated on the server, and no wrong message can be addressed:
if the same path is created again, `applyFolderList`'s `recreatedHoldsRows` term keeps the new folder
unstamped and quarantined, and the reaction purges and re-downloads it.

## Subsystem and search terms

`applyFolderList`; `FolderListApplied`; `VanishedFolder`; `purgeVanishedFolders`;
`deleteConfirmedGhostHeadersReportingProtected`; vanished folder; deleted folder; renamed folder;
removed Gmail label; orphaned headers; search leftovers

## Related

ios#1067; `VanishedFolderPurgeTests`; `UidValidityTurnoverDeletionGuardTests` (the re-create guard);
`IOS-EPOCH-003`
