# IOS-SEARCH-007

- Register classification: `accepted`
- New post-freeze record (2026-12-26, #2262) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #2262).** Not seen in the field; no email is lost.

## Subsystem and search terms

Search by meaning; search embedding; `BackfillEmbeddingQueue`; `ActiveEmbeddingQueue`;
`SearchIndex.storeEmbeddings`; `messages_vec`; `fts.db`; damaged or corrupt search index; `SQLITE_CORRUPT`;
`embeddingComplete`; "Delete All Email Index Data"; ADR-IOS-027.

## The behaviour

An email is marked as having its search data only once that is stored, so a write the index refuses ends the
queue until the next refill. The usual refusals (no space, the app suspended, a locked file) concern the whole
index and go away by themselves. A damaged page under one email's old data doesn't: the refill starts with the
newest waiting emails, meets that email again, and the queue ends at the same batch each time. The older emails
behind it get no search data, so search by meaning doesn't find them. Search by words still does, wherever the
index can still be read, and a new email still gets its search data.

## Recoverability

Nothing rebuilds a damaged index by itself. Settings > "Delete All Email Index Data" does: it deletes the search
index's files and the emails on the phone, which are then loaded and indexed again. It has a price: Agent Chat
history goes for good, and queued actions that haven't reached the server are discarded. "Smart Reindex" doesn't
rebuild it; it keeps the index's files.
