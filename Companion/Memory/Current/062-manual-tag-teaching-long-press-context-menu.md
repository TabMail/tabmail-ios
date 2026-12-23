<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Current rule (2026-12-23), over the first and third points of the block below:** the menu offers Reply, None,
> Archive and Delete, and no screen removes a tag (None is a stored value, not an empty one). `applyManualTag` writes
> the row and the AI cache in one transaction; tags are local-only (ADR-IOS-036).

- **A tag the user sets stays as set: one rule, no marker.** An empty tag means "not tagged yet", and an automatic answer only ever fills an empty tag, never replaces one. It holds at every automatic writer: the AI queue's action job, the opened email's two direct writes, the notification merge (row, and `upsertAICacheFromStaging`'s cache entry) and the Delete an email found empty gets. The check is made inside the write, on the current row, because the user can tag during the model call. A new automatic writer follows the same rule.
  - The merge tags only an Inbox row (a move clears the tag, and tags are Inbox-only) and queues its `setTag` operation only when it wrote the tag: a queued one shields the email's flags from sync.
  - Undo puts back the tag the row had; a row that had none is filled from the AI cache, which may have learned a notification's answer since.
  - Not covered: an email without a Message-ID has no cache entry, so a tag lost with its row is answered anew. An email another client moves out of the Inbox and back, and that a notification brings in as a new row, shows the notification's tag there (the cache keeps the user's); reading the cache for every new notification email was judged not worth it. When a body arrives after all for an email confirmed empty, `persistDisplayableBody` clears a Delete, the user's own included: the two look the same (`actionTagSetAt` cannot tell them apart, a move clears the tag and leaves the stamp).
  - Tests: `UserTagStaysTests`, `NSEGradualMergeTests.notificationTagFillsOnlyAnEmptyTag` and `archivedBetweenThePassesGetsNoTag`, `NSEAICacheUpdatedAtEncodingTests.stagedActionKeepsTheEntrysOwn`, `UndoProviderIdentitySafetyTests.undoFillsOnlyAnEmptyTagFromTheCache`.
<!-- COMPANION-CURRENT-NOTE-END -->

### Manual Tag Teaching (Long-Press Context Menu)
- Long-press on message rows (both normal and triage view) shows "Tag as Reply/Archive/Delete" + "Remove Tag" context menu
- `InboxView.tagContextMenu(for:)` builds the menu; `InboxViewModel.applyManualTag()` dispatches to `AccountManager.applyManualTag()`
- `AccountManager.applyManualTag()` handles the full flow: optimistic UI → IMAP/Gmail write → AI cache update → fire-and-forget auto-prompt update
- **Auto-prompt refinement**: `AIService.autoUpdateUserPromptOnTag()` sends email metadata + summary + original action + user's correction to backend (`system_prompt_action_refine`), gets an ADD/DEL patch, applies it via `ActionPatchApplier` to `PromptStore.rawAction`
- `ActionPatchApplier` — port of TB's `patchApplier.js`: parses multi-operation patches, finds section headers, handles duplicate detection, case-insensitive DEL matching
- Self-sent emails are blocked from manual tagging (matches TB's `isInternalSender` check)
- Updated user_action.md auto-syncs to TB via Device Sync (PromptStore setter triggers `DeviceSyncService.debouncedBroadcast`)
