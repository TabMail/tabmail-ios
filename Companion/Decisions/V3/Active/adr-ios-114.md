## ADR-IOS-114: The Summary and the Precomputed Reply Arrive as JSON with a Text Message; AI Results Live as Long as Their Email

**Status:** Active (2026-11-05). Decided 2026-11-05 (chat view, iOS 2.0). Backend side:
the backend's protocol 2.0.0 JSON shape. iOS issue #387. A deliberate exception to
ADR-IOS-008 (Thunderbird parity) for the AI cache lifetime and the response format, until a
Thunderbird release moves to protocol 2.0.

**Context:** the chat view shows each email of a thread as a short text message in its sender's voice,
and the AI reply as the text message the user would send. Both need a second, short rendering of the
same AI result, kept as long as the email itself is shown.

**Decision:**
1. **Protocol 2.0.0.** `TABMAIL_PROTOCOL_VERSION` is a PROJECT-level build setting (one value for the
   app and the Notification Service Extension), now `2.0.0`. The app sends it as `X-Client-Version`
   (`BackendClient.clientVersion`). The extension now sends it too (`BackendNSEClient.protocolVersion`,
   its own Info.plist `TabMailProtocolVersion`): before this it sent no version at all.
   **Amended 2026-12-21 (backend #192):** the protocol version is 2.0.1 now. The backend's
   `calendar_event_edit-v2.0.1.json` (the 1.11.2 text, its `until` also naming the exact UTC date-time
   `CalendarRecurrenceFormat.untilDay` shows near a clock change, to be passed back unchanged) is the only
   prompt or tool file above 2.0.0, so the raise offers iOS nothing else; JSON answers continue from 2.0.0 on.
2. **JSON only.** At 2.0.0 the backend returns the summary as `{todos, summary, reminder{due_date,
   due_time, content}, text_message}` and the precomputed reply as `{subject, body, text_message}`.
   `AIResponseParser.parseSummaryResponse` / `parseReplyResponse` read that object and nothing else;
   the labelled-text parsers (`extractSection`, `AIService.parseComposeResponse`) are deleted. A reply
   that is not the object is no result (nil blurb / nil reply), not asked for again in this process since ios#2265 (memory 168). The stored
   shapes are unchanged (todos `• a • b`, one-line blurb, HH:MM reminder time, reminder only with content).
3. **Storage.** `MessageHeader` and `MessageAICache` gain `summaryTextMessage` and `replyTextMessage`
   (`v105_addAITextMessages`, nullable, no backfill; numbered after main's newest,
   `v103_addFolderChangeCursor`, whose numbers stay; decided 2026-11-07: main has priority, and
   these migrations have run on no released build). The next migration is v107. Each text message belongs to its result: every
   writer that sets a summary or a reply sets its text message with it (nil included), the survivor
   merge and the pre-sync restore carry it with its result, and `MessageAICache.writeThrough` replaces
   the text message whenever it replaces the result (since 2026-12-25, #923, also the summary's todos and
   reminder: a summary is stored whole, by the extension's upsert too). The extension stages `summaryTextMessage` in
   `nse_processed_message` (`NSEStagingDB.ensureSummaryTextMessageColumn`, staging list v8), and the
   merge copies it to the header and the cache.
4. **No text message, by source.** A Device Sync peer (Thunderbird) result carries none, so adopting a
   peer summary or reply clears the text message. A user edit of the reply in compose
   (`ComposeView.writeCachedReplyToDB`) clears `replyTextMessage`: it described the AI's body. The
   "no content" local summary has none. A result computed before 2.0 has none. Requesting the missing
   ones is the chat view's job (decision 8).
5. **Lifetime (decided 2026-11-05).** An AI result lives as long as its email is on the device, with no size or age
   limit. The time-based purge and its inbox-only touch (`refreshAICacheTTLAndPurge`,
   `SyncConfig.aiCacheTTLDays`, the unused `replyTTLSeconds`) are deleted.
   `SyncEngine.runPurgeOrphanedAICache`, run by storage maintenance (`SyncEngine.runWALMaintenance`:
   the foreground poll and the background processing task), deletes an entry only when no header in ANY
   folder has its Message-ID and it has been untouched for `SyncConfig.aiCacheOrphanGraceDays` (30; 7 until 2026-12-08); a kept entry is
   re-stamped so it is not re-checked for another grace period. The grace keeps the cache's original
   job, restoring AI to a header that leaves and comes back (stale detection, a UIDVALIDITY reset).
   Decided 2026-11-05: the 7-day orphan grace. The extension's cache upserts now record the
   Message-ID, so the purge can match them to their email.
6. **Decoding as sent, and older entries' identity (2026-11-05).** The summary JSON is
   decoded exactly as received: rewriting characters first (`normalizeUnicode`, kept from the labelled
   text) turned curly or fullwidth quotes inside a JSON string into bare ASCII quotes and broke the
   object. A reply body is any non-blank string, "None" included: only the text message's "NONE"
   placeholder of the summary is not a body rule. Entries an older build wrote have no Message-ID; the
   purge then reads it from the entry's key (`SyncEngine.aiCacheEntryHasEmail`: the text after the
   key's last colon, kept only when a header of the key's own account has it, in any folder), so an
   email that moved before the upgrade keeps its results. A Message-ID that itself contains a colon
   reads wrong there and counts as an orphan, recoverable by asking again. Writers do not fill the
   missing value: the extension's one cache upsert (`NSEDataBridge.upsertAICacheFromStaging`, for an existing and a
   new header) records the Message-ID it has, as every new entry does.
   `v106_repairAICacheMessageIds` (`AppDatabase.repairAICacheMessageIds`) stays: it fills the Message-ID from the header in the folder the key names. The purge no
   longer depends on it.
   **Amended by the rebuild (2026-11-09):** the purge no longer reads a missing
   Message-ID from the key. `v106_repairAICacheMessageIds` stays as written and is the only repair: an
   entry it could not fill (its email had moved before the upgrade) is purged after the grace and
   its results are made again when needed (bounded, self-healing). Writers now fill a missing
   Message-ID (NULL or empty) from the one they write with, and never replace a stored one:
   `MessageAICache.writeThrough` and the extension's upsert (`NSEDataBridge.upsertAICacheFromStaging`,
   also when its AI fields are unchanged). So such an entry is kept again from its next write while
   its email is on the device (`AICacheMessageIdFillTests`). And an entry is kept only while
   a header OF ITS OWN ACCOUNT (the key's first part) carries its Message-ID, so another account's
   copy of the email keeps nothing and a removed account's entries go after the grace; this
   replaces writer-side account checks in `writeThrough` and the extension merge, which are
   not built. A second purge trigger at the end of the AI queue's drain was removed (2026-11-05).
   The purge reads the clock once (2026-11-05; its `now`
   argument), the base of its cutoff and the re-stamp of a kept entry, so a kept entry always leaves
   the selection and the pass ends, even if the clock is set back while it runs. Later the same
   day: the extension merge stamps a cache entry's `updatedAt` as a date
   (`NSEDataBridge.upsertAICacheFromStaging`), like every other writer. A number sorted before every stored
   date, so such an entry missed the grace. The two "no content" summary writers
   (`AccountManager.processMessage`'s shortcut and `BodyFetchProcessor`'s confirmed-empty write)
   clear the text message with the summary they replace.
   **Amended 2026-12-08 (#1832): results follow the email across folders.** An entry is keyed by
   the folder its result was made in, and a row made in another folder (an archive on another
   client arrives as a removal and a new row in the archive folder; a UIDVALIDITY reset; a data
   reset) found nothing under its own key, so the email lost its results while the purge kept
   them. `MessageAICache.restoreIfCached` now falls back, on a miss under the row's own key, to the
   newest entry of the row's ACCOUNT with the same Message-ID (`MessageAICache.accountEntriesSQL`,
   through `messageAICache_rfc822MessageId`) and copies it under the row's key. A shown chat runs
   the same restore for a member without a summary before asking the model
   (`ActiveAIQueue.restoreSummariesFromCache`), and posts `.messageDataDidChange` for each row it
   changed, as the other AI writers do, so the open chat shows the restored summary without a
   reopen (#1838; `ArchiveAISummaryTests`). Scoped to the account because a summary and an
   action are made with the account's own inputs. A row outside the Inbox takes no action from
   another folder's entry (actions are inbox-scoped). One RFC Message-ID is one content
   (IOS-AI-001). A fallback copy was chosen over a folder-free key, which needs a migration.
   **Amended 2026-12-08: the orphan grace is 30 days (was 7).** The grace runs from the entry's
   last write, and an entry whose email is still on the device is re-stamped only once it is past
   the grace, so after a server move's Inbox removal it lasts 0 to 30 more days (0 to 7 before; a
   full 30 since the movement touch below)
   for the copy to arrive in a folder the app reads later; a lost entry costs one new summary;
   entries are small (a demo entry's AI text is about 270 bytes, under 0.5 KB with its key). The
   unsent chat words share the grace by design (ADR-IOS-117 decision 5), so theirs is 30 days too.
   **Amended 2026-12-08: any movement of an email restarts its entry's grace (#1833).** Migration
   `v120_touchAICacheOnHeaderMove` adds two triggers on `messageHeader`: when a row is deleted, or
   its account, folder, Message-ID or Inbox state is written, the entry under the row's old key
   gets `updatedAt` = now (GRDB's date text). The grace then counts 30 days from the last
   movement, on every removal and move path at once. A superset by design: a whole-record write
   that moves nothing also touches, which only keeps an entry longer. No loop: the touch writes
   only `messageAICache`, which has no trigger, and `recursive_triggers` is off. The grace still
   ends: only a header row names an entry's key, so an entry whose email is gone is written by
   nothing and the purge deletes it 30 days after the last movement.
7. **Compose's recompute writes through the identity guard (2026-11-05).**
   `ComposeView.recomputedReply` stores its reply and text message with
   `AccountManager.aiGuardedHeaderWrite`, using an `AIWriteTarget` captured from the email compose is
   replying to. A UIDVALIDITY reset can put a different email at the same address while the model
   answers; the write is then dropped, and the suggestion is still shown in compose. The queue's
   pre-dispatch Device Sync check (`ActiveAIQueue.executeJob`) asks through `AIService.peerProbe`, the
   seam the opened-email path already uses, so a whole queue job can be run against a fake peer
   (`ActiveAIQueue.executeWholeJobForTesting`).
8. **Chat summaries (amendment, decided 2026-11-05).** The chat view
   needs a summary with a text message for every email of a thread, from any folder, the user's own
   included. Two requests ask for them, both behind `ChatViewConfig.isActive` (the user's toggle and AI
   on, decision 9), read once at the start of the operation:
   - **Opening a thread** (`MessageDetailViewModel.loadThreadMessagesAsync`, once per open):
     `ActiveAIQueue.enqueueChatSummaries` with the opened message and every member
     `ThreadDetection.findRelatedMessages` returns. A member with its body gets a job now; one without
     goes to `ActiveBodyQueue`, and gets its job from a later request that reads it from the
     database with its body. Nothing is kept for it in memory.
     *Amended 2026-11-15:* the queue no longer holds a member that waits for its body. It was held
     in `ActiveAIQueue.chatAwaitingBody` and released by `BodyFetchProcessor.flushBatch`
     (`chatBodyArrived`), which only the AI-enabled body queue called; five other body writers and
     the background backfill never released it, and every queue cancel emptied it. The map, the
     release and the writer's call are deleted.
   - **The background walk** (`chatWalkCandidates`, run at the end of `repopulateFromDatabase`):
     the threads of the newest `SyncConfig.maxRecentEmails` Inbox rows, every member with its body.
     *Amended 2026-11-15:* drafts are left out before each thread's window is
     taken, so no chat job is asked for a draft (its unsent text would leave the device for
     nothing shown) and the window holds real emails. Each thread is looked up once: an Inbox row
     that an earlier lookup reached through the thread's reference links, started from a row with
     the same `threadId`, is skipped (`ThreadDetection.related`, `linkedIds`). The links are
     direction-agnostic, so such a row's lookup would return the same thread; a row reached only
     through a native thread id, or under another one, is looked up itself, so no email is lost.
     Before, every Inbox row of a thread repeated the whole lookup (k rows of an N-email thread
     cost about k x N reads), on every `syncStartup`, push wake and background refresh.
     *Amended 2026-11-15:* unsent draft text never reaches the backend, with no exception. The
     queue decides it from the email's OWN folder role, read with the row
     (`ActiveAIQueue.chatSummaryAllowed`), never from what a screen loaded: `enqueueChatSummaries`
     (the open, a joining email, a row on screen) gives a Drafts-folder email no job and no body
     request, and the scope check before every model call (`inScope`, in `executeJob` and
     `readJobOutcome`) refuses a chat summary of one however it was queued (the walk, a landed
     body, a twin's hand-back, any later caller). An email whose folder row is missing is refused
     too (fail closed; the next sync writes the folder and a later ask asks again).
   **A thread is the whole thread (amendment 2026-11-06):** `findRelatedMessages`
   returns every email connected to the opened one, with no length or depth limit, because the chat
   shows the whole thread, all the way back (decided 2026-11-06: "Typical email threads are not that long").
   Its old cap (`SyncConfig.threadQueryLimit`, 100 emails, plus five expansion rounds) dated from the
   first release with no recorded reason and is deleted. The expansion still ends: each round adds
   only emails not seen yet. The bound is on the AI work instead (decided 2026-11-06: "add a safety
   bound that you load up to something like 10 emails from the current visible oldest message"):
   the open chat asks only for the emails on screen and those near them (decision 9,
   `ChatSummaryWindow`).
   **Amended 2026-11-09 (supersedes the 2026-11-06 window):** the chat asks, on open, for the
   thread's newest `ChatViewConfig.summaryWindow` emails, newest first, and later for each older
   email as it comes on screen; the walk takes each thread's newest `summaryWindow`. See decision 9, "What
   the chat asks for".
   A chat request is an ordinary summary job (same model, queue, executor and write) with
   `AIJob.forChat`: it is window-exempt, any folder passes its scope checks (`readJobOutcome`,
   `executeJob`), and it is done only when the summary has its text message. `forChat` is context,
   not identity, like `windowExempt`; on dedupe the flags only widen (`admitOrUpgrade`). The chained
   action job does not inherit it, so it keeps the Inbox scope.
   **The user's own email** (amendment 2026-11-05): a summary of an email the user
   wrote, as the chat decides it (from one of the user's addresses, or in a Sent folder;
   `ActiveAIQueue.isSentByUser`), sends `is_sent_by_user: true` (`PromptVariables.summaryVariables`),
   so the backend writes its text message in the user's voice; any other email's request
   omits the field, as Thunderbird's always do. Every queue summary job carries it; the new-mail
   pipeline (`AIService.process`) is Inbox mail and keeps Thunderbird's request.
   *Amended 2026-11-07:* the last sentence was wrong. Inbox mail can be the
   user's own (a copy to themselves, or mail from another of their accounts), and the chat reuses
   whichever writer's text message is stored first. So the rule is one function,
   `PromptVariables.isSentByUser` (it replaced `ActiveAIQueue.isSentByUser`), and every summary
   writer calls it: the queue, opening an email (`AccountManager.processMessage` through
   `AIService.process`), and the notification extension (with the mirrored account addresses,
   `NSEState.getAllAccountEmails`; a pushed email is never in a Sent folder).
   **The no-forever-retry rule:** "done" is ONE predicate, `ActiveAIQueue.summaryDone`, used by every
   completion check and by both requests. A chat job whose done-condition could never become true
   would retry forever (the backoff has no cap on attempts), so: the parser keeps any non-empty text
   message, a literal "None" included (`AIResponseParser.nonEmpty`; the 2.0 backend never sends an
   empty one, `readStructuredSummary`), and the local no-content summary
   (`MessageHeader.noContentSummary`), which has no text message, counts as done.
   *Amended 2026-11-15:* a chat summary whose model call completed and wrote a summary but no
   text message (an image-only email, an invite, a backend without the 2.0 contract) is terminal
   for that job in this process. The executor puts the job in its own in-memory set,
   `ActiveAIQueue.textlessChatJobs`, and `jobCompleted` retires it (`.answeredWithoutTextMessage`,
   `abandonWithoutCompletion`). The open, the walk and the drain all skip a job in
   that set, and so do the shown chat's database observation and its re-checks (decision 9)
   (`enqueueChatJobs`, was `enqueueChatSummaryJobs`; `retiredForProcess`). `rearmUnattributableJobs`, which runs
   at every sync start (launch, foreground return, every push wake, background refresh) and on
   suspension recovery, does not clear it: a sync cannot change the model's answer. The set starts
   empty in a new process, and AI re-enable (`ActiveAIQueue.aiReenabled`) empties it; nothing else
   clears it. So the bound is one model call per email per process; AI re-enable asks again. Its
   bubble shows the subject alone until then (`ActiveAIQueue.givenUp`, ios#2265). Deleting the text-message requirement would leave older
   summaries without one for good, and dropping the retry would end it for a failed call too, so
   the bound is the fix (tests: `ChatSummaryExecutionTests.textlessChatSummaryIsNotAskedAgainBySyncStarts`,
   a launch and a push wake through `repopulateFromDatabase`, and
   `textlessChatSummaryIsAskedOncePerProcess`, every chat ask and AI re-enable).
   **TB parity:** a further exception to ADR-IOS-008: Thunderbird summarizes Inbox mail only.
   **Recoverable edges, decided 2026-11-05:** members awaiting their body are held in memory
   only (a relaunch forgets them; the next open or walk asks again); a member whose body arrives
   through the background backfill (not the AI-enabled body queue) is picked up by the next walk or
   open, not at once.
   *Amended 2026-11-15:* no member is held while it awaits its body; every body writer is the
   same, and the next request reads what is missing from the database. While a chat is shown, that
   request comes at once: the chat observes its rows in the database and asks when a body lands, and
   asks again after every rebuild of the queue (decision 9, "summaries follow the database while a
   chat is shown"). A relaunch or a cancel is recovered by that re-check or by the next open.
   *Amended 2026-11-09:* a chat offer is never lost to its ordinary twin. That edge was listed
   above, but it was not recoverable while the chat stayed open: a twin finished by a Device Sync
   peer's summary has no text message, so the bubble kept "Summarizing" until a later reopen. Now a
   pending twin is upgraded, a twin within the `recentlyCompleted` TTL no longer blocks the offer,
   and an in-flight twin keeps the offer (`ActiveAIQueue.chatOffersOnInFlightTwin`) until
   `jobCompleted` admits it.
   *Amended 2026-12-04 (#1727, owner's phone smoke):* the chat asks for the AI Suggestion of a
   thread's newest email the same way. A suggestion stored before the text message existed
   (`v105_addAITextMessages` has no backfill), or adopted from a Device Sync peer, has none, so the
   chat showed no AI Suggestion for it. A reply job now carries `forChat` too: it is done only with
   its text message (`ActiveAIQueue.replyDone`, the one reply-done check, asked through `jobDone`),
   and the walk (`chatWalkCandidates`, from the same rows it already reads: each thread's newest
   email) and an opened chat (`enqueueChatSummaries(_:newestId:)`, the newest the chat names) ask
   for it when it lacks one (`chatReplyWanted`), in any folder but Drafts, as for summaries (so a
   newest email outside the Inbox with no suggestion at all now gets one asked, Trash and Spam
   included when the chat was opened from there, as for summaries). The
   same guards: a no-reply sender is done for the chat, and an email confirmed to have no content (the
   local no-content summary: no body text to reply to) is done for every reply job, the chat's, the
   queue's and an opened email's, so no job retries it and no drain queues it again (#1735, 2026-12-21
   amendment: until then only the chat counted it done), and nothing shows the AI still writing for it: the inbox
   and Triage rows, the email screen and the chat ask the same check (#2022); a sentinel or peer reply stands, and the chat
   shows none for them; the filtered sentinel is done, the user's own email is never asked
   (`EmailFilter.isSelfSent` by address, and by folder an email in a Sent folder, an alias's
   included, as the chat's `isOwn` counts it: the walk leaves out the Sent folders it reads with the
   Drafts folders, and an open passes `ChatThread.newestForReply`, the newest only when it is not
   `isOwn`), and a reply the
   model answers without a text message joins `textlessChatJobs`
   (one model call per email per process; AI re-enable asks again). A chat reply job asks the
   model, never the peer (`processReply(askPeer: false)`), and after the executor's peer check it
   starts from the row as that check left it, so its reply replaces a peer reply the check wrote
   (`storeSuggestion` stores only over the value it read). The new reply replaces the old one
   through the guarded writer, so a user edit stored without a text version is replaced too, as an
   old model reply is: no field records a suggestion's source, and none is added. The ordinary
   (Thunderbird-parity) reply job is unchanged: any stored suggestion finishes it. The chat reply job
   is a further exception to ADR-IOS-008, like the chat summary: Thunderbird precomputes no reply
   outside the Inbox and always asks the peer first. The walk's newest email of a thread is the
   newest row of its lookup, not the chat's one-copy-per-email choice, so a thread with two copies
   of its newest email can cost one extra model call; the chat's own newest is asked at the open.

9. **The chat screen (amendment 2026-11-05).** With the chat view on
   (`ChatViewConfig.isActive` = the user's Settings toggle `chatViewEnabled` (default on, kept while
   AI is off) AND AI on (not opted out, a plan or trial active)), every thread open goes through
   `MessageOpenView`, which decides chat or today's email view ONCE per open (`opensInChat`, also off
   in the demo's AI-off mode and during the tutorial): the inbox, push and notification opens
   (`MessageDetailResolvedContent`), search results and the Reminders link.
   *Amended 2026-11-15:* `MessageOpenView.route` also sends a Drafts-folder
   message to the draft editor (`DraftComposePresenter`), from every one of those paths, so a draft
   found by search opens for editing, not as an empty chat. The check had sat only in
   `MessageDetailResolvedContent`, so search and the Reminders link skipped it; that copy is
   deleted. A search result whose header no longer carries the Message-ID it found goes to the chat
   or the detail, which refuse a replaced message. The chat screen and the Reply to sheet dismiss
   the keyboard on a tap outside it (`dismissKeyboardOnTap`, the keyboard dismiss rule).
   *Amended 2027-01-02 (#2491):* the draft editor is a page of that navigation there, not a cover, so it brings no
   `NavigationStack` of its own: neither a new email's chat nor compose (`inOwnStack`, from
   `DraftComposePresenter.presentedAsCover`). Compose still had one, and SwiftUI took the page off again within half a second:
   a draft found by search that opens in compose couldn't be opened. Compose hides the navigation's bar and UIKit then refuses
   both back swipes, so Close is the way out, and it asks as in a cover.
   *Amended 2026-11-22:* "AI on" also needs the AI choice. The chat view is on only after the AI
   choice is made with AI on: `ChatViewConfig.isAIOn` reads `AIService.isAIOff`, the one device AI
   setting (ADR-IOS-038, amendment 2026-11-19), through `AIConsentPolicy.isDisabled(choiceMade:optedOut:)`,
   and the views that observe the setting (`MessageRowView`, `ChatViewToggleRow`) pass their observed
   values to the same rule. With no choice yet the app shows today's email view, as for an
   opted-out user, and sends no AI request. During a tutorial run, which view opens follows the run
   (`ChatViewConfig.followingTutorial`, decision 13); the first sentence's "and during the tutorial"
   no longer holds. Tests: `ChatSummaryQueueTests.chatViewWaitsForTheAIChoice`, `ChatViewToggleRowTests`
   (`switchFollowsAI`, its `noChoice` case; `rowFollowsTheOptOut`).
   `ChatThreadView` reuses `MessageDetailViewModel` (thread load, mark-read; the body too until the
   2026-12-05 #1764 amendment of decision 15, which stops a chat's load before it; at first also
   archive, delete and move from today's pill menus, which the reply field drops, decision 10); `ChatThread` is the pure model: drafts left out, one copy per `stableId` (the opened copy,
   else one with a text message), oldest first by (date, id), own = from one of the account addresses
   or in a Sent folder, reply people = the newest email's `buildReplyAllRecipients` minus the user,
   a group when more than one other person; time stamps after `ChatViewLayout.timeStampGap`; the
   Unread line above the first email unread at open (recorded before marking read). Each bubble opens
   the email card (today's `MessageDetailView` in a sheet). `ChatThreadContext` reads the Drafts/Sent
   folders, the label union (`UserLabel.union`, shared with `ThreadGroup.displayInfo`), top-level
   attachment names and an addable invite (`ChatInvite`; the card stands for its calendar file).
   *Amended 2026-11-16:* a bubble shows at most `ChatViewLayout.attachmentChipCount` (2) attachment
   chips, then one "+N" chip for the rest, as the header shows its names (`ChatThread.headerTitle`).
   "+N" opens the email's card, which lists every attachment. Tests: `ChatBubbleActionTests`.
   *Amended 2026-12-04 (ios#1733, owner smoke: "tapping the attachment should open the attachment
   not the detail view"):* each named chip opens THAT attachment by the attachment list's own tap
   (`AttachmentListView` drawn as chips, `AttachmentListView.ChipStyle`: the calendar import, the
   cached or downloaded file in QuickLook, the same name refusal), not the card. The context hands
   the chips the `AttachmentInfo` list it already reads; no new query. An attached email's chip opens
   the card, as "+N" does: the chat reads no body HTML, QuickLook has no renderer for an email, and
   the card's rendered-email sheet already works. Tests: `chipOpensItsOwnAttachment`,
   `controlsOpenTheirOwnEmail`. Since ios#1822 (2026-12-08), an attached email listed out of a parsed
   file (an `|eml-nested|` section, such as one inside a signed Outlook email's `smime.p7m`) has no
   rendered sheet, so its chip opens it as a file, as a row does (`AttachmentListView.opensRenderedEmail`).
   *Amended 2026-12-31 (ios#2433):* a web address in a bubble's text shows as its whole site and "/…",
   underlined (`ChatBubbleLinks`), a mail link as its recipient; a link's own words keep the site behind
   them. The site is shown in lower case and reads left to right in any language. Where other words touch
   it, it stands in parentheses. The text is what the AI or the user wrote, so its address is only looked
   up: a tap reads the email's stored text, once, by its id, and opens the address when exactly it stands
   there, under the email view's own rules (`RenderLinkPolicy`; `mailto:` in our compose). Otherwise the
   tap opens the email, as beside the link. Nothing opens once the user left the chat or tapped something
   else during the read. An address with a character outside ASCII, or with another scheme, stays plain
   text, whole; no preview is fetched. The AI Suggestion, a field message and a Sending bubble show the
   short name with nothing to tap. The stored text is unchanged. Rejected: reading the email while the
   bubble shows (a read per bubble), and opening the text's own address (the email may not hold it).
   Tests: `ChatBubbleLinksTests`, `ChatBubbleLinkOpenTests`.
   *Amended 2026-12-05 (ios#1742, owner: "the opened up card should be the sole message, and then any
   swipes left or right should just close it"):* the card is that email alone, not the thread's list.
   It is today's `MessageDetailView` in chat-card mode (`asChatCard`, passed only by the chat's
   sheet): the same rendering of the one email (no second renderer), with the thread's other emails
   not shown (`shownLaterMessages`/`shownEarlierMessages` empty) and no row swipe actions (Archive,
   Delete, Read/Unread, Move). A sideways swipe either way closes it (`ChatCardSwipeToClose`, the
   chat's own `ChatHorizontalPan`; closes past `ChatViewLayout.cardSwipeCloseDistance` or faster than
   `swipeFlickVelocity`, `ChatCardSwipe.closes`); a swipe down still closes the sheet. Its swipe holds
   decision 12's interaction freeze under its own id (`ChatCardSwipe.holdId`) and lets go at once when
   the card goes away mid-swipe. The bottom bar
   (reply/forward, the chat pill, archive/delete/move) stays and acts on that email. The inbox detail
   is unchanged: the thread's emails around the opened one, each with its swipe actions. The view
   model still loads the thread as before; the card only does not show it. Tests:
   `ChatCardSingleMessageTests`, `chatOpensTheSingleEmailCard`, `ChatSwipeUITests`
   (`testSidewaysSwipeOnTheCardClosesIt`, `testShortSlowDragOnTheCardKeepsIt`).
   *Amended 2026-12-05 (ios#1748, owner smoke: "Leave some space on the top to make it feel like it's
   a card from up here and from the bottom"):* the card's sheet has one detent,
   `.fraction(ChatViewLayout.cardHeightFraction)` (0.85), not the full-height default: on iOS 26 a
   sheet below `.large` floats, so the chat shows above the card and the sheet is inset at the bottom.
   One detent, so it cannot be dragged up to full height; the email scrolls inside it. A tap on the
   dimmed chat above it closes it, as a swipe down does. Test:
   `ChatSwipeUITests.testCardLeavesAGapAboveIt` (the gap, the bottom bar reachable, and the height
   kept after a drag up on the grabber).
   *Amended 2026-12-06 (ios#1787, owner: "all you gotta do is just make the card larger and cover
   enough of the screen size. Doesn't have to be exact."):* the fraction is 0.97, so the card's top
   covers the chat's subject line and the chat's header (avatars, names) shows above it. Chosen by
   arithmetic, not measured per device: a floating sheet is drawn at scale `(W - 16) / W` with its
   bottom about `8 + scale * bottomInset` above the window's bottom, and `.fraction` is a share of the
   full sheet's height (778 pt on the iPhone 17 Pro simulator), so the top sits about 109 pt down on
   the 17 Pro (navigation bar ends at 106, subject text at about 116) and about 94 pt on a 390 x 844
   phone (navigation bar ends at 91). Rejected the same day as over-sophisticated: a height computed
   from where the card is drawn, read back from the sheet (the readings model, and its variants with
   a snapshot detent, a settle wait or a presentation-finished gate). Never merged.
   *Amended again 2026-12-06 (ios#1787, owner on the phone build with the 0.97 card: "when scrolled
   down, it turns into sender and date, but i wanted subject?"):* the collapsed one-line bar shown
   once the email's subject scrolls away (`ChatCardCollapsedHeader`, the ios#1778 amendment below)
   shows the email's subject, not the sender and time. The 0.97 card height stays (a full-height
   `.large` card was tried and dropped the same day: the owner kept 0.97). Test:
   `ChatCardCollapsingHeaderTests` (the bar is the subject alone). Owner, same build: "The black
   strip on the top is what I'm annoyed by ... Dimming behind the card looks fine": in the chat's card
   the page behind the email's card (`MessageDetailView.pageBackground`) is the card's own colour, not
   the darker detail page, so the card fills its sheet up to the grabber with no band above it. The
   sheet, its 0.97 height and its dimming over the chat are unchanged. Checked by simulator
   screenshots, dark and light; no test pins a colour.
   *Amended 2026-12-06 (ios#1778; its 0.85 detent and sender-and-time bar are superseded by the ios#1787
   amendments above; owner nitpick after the ba386201 phone smoke; owner picked the
   collapsing header from the HTML mocks):* the card shows no subject bar at its top. In chat-card
   mode `MessageDetailView` adds no principal subject item and hides its navigation bar
   (`toolbarVisibility(.hidden)`): the chat already names the conversation. At rest the card shows
   the email's full header (sender, To, tag, subject); once the email's subject scrolls up out of
   the list (`FocusedCardSubjectBottomKey`, the focused card's subject bottom read in window space,
   compared with the list's visible top `cardListTop`, the list's window minY: the list's frame
   already starts below any bar, so its top safe area is not added again, ios#1793), a one-line sender and time bar (`ChatCardCollapsedHeader`) pins at the card's top and the body
   scrolls under it. The grabber, the swipe down and sideways close and the bottom bar are kept;
   the detail with the chat view off keeps its subject bar and never collapses.
   The card keeps its one 0.85 fraction detent. Lesson (the first build collapsed the header only when the subject reached the
   window's top, under the sheet's top edge): a `List` row does not see a coordinate space named
   on the `List`, so `frame(in: .named(...))` inside a row silently falls back to window
   coordinates; read both sides in `.global` instead. (ios#1785, 2026-12-06: the detail's current-card
   pick, `CardVisibilityKey`, had the same defect; the cards' frames and the list's visible band,
   `MessageDetailView.ListBand`, which replaced `cardListTop`, are now both read in window space.) Tests: `ChatCardCollapsingHeaderTests`
   (the card presented in a real sheet at the chat's card detent: no bar, the subject once at rest, a
   5 pt finger-step sweep pinning that the collapse starts when the subject's bottom crosses the
   list's visible top and not before, the collapsed line after a scroll naming the sender and not
   the subject; the chat-off control never collapsing).
   *Amended 2026-12-06 (ios#1797, owner request): the card has no pull to refresh.* `MessageDetailView`
   attaches `.refreshable` only outside the chat's card (`RefreshOutsideChatCard`, keyed on
   `isChatCard`), so a pull down at the email's top goes to the sheet and closes the card; the inbox
   detail keeps its refresh. The body-error line in both hosts is "Unable to load message." with a
   Retry button (`refetchBody`, the call the pull made), so a quarantined body keeps its manual retry
   in the card. Tests: `ChatCardSingleMessageTests` (the inbox detail's list has a refresh control,
   the card's has none) and `ChatSwipeUITests.testPullingTheCardDownAtItsTopClosesIt`.
   *Amended 2026-12-05 (ios#1765): the chips and the invite card live on the header.* They were read
   from the cached body (`messageBody.attachmentsJSON`, `icsText`), so every cleanup of the body (the
   stale-body evict, the storage prune, the attachment budget's drop, "Delete All Email Attachments",
   ADR-IOS-050) took them off the bubble while its text message stayed. Now what the bubble shows is
   kept on the header row next to the text message: `messageHeader.chatExtrasJSON`
   (`v119_addMessageHeaderChatExtras`, ADD COLUMN, no index, no backfill), compact JSON
   (`ChatExtras`: `a` the first `attachmentChipCount` chips, each its name, type, section, size and
   encoding so its tap downloads the right file; `m` the "+N" count; `i` the invite's title, its
   times, the first `ChatViewLayout.inviteNameCount` people and how many more). Never the raw calendar
   file or HTML. A timed invite keeps its start and end as instants; an all-day invite keeps its first
   and end day as calendar dates (`yyyy-MM-dd`, `ChatInvite.startDay`/`endDay`), which the card reads
   at the device zone's midnight, so it shows the same days in every time zone (an instant read at one
   zone's midnight shows the day before further west). The people line ends "and N more" for the
   names past the cap (`ChatInvite.morePeople`, `peopleLine`).
   - *The value describes the STORED body.* A writer writes it only when its own body write lands: a
     replace, or an insert that changed a row (`db.changesCount > 0` after the insert-or-ignore). An
     insert that a kept body ignores writes nothing, so the kept body's value stays; the extension
     never overwrites the app's value, and writes nothing when it drops its body for unresolved inline
     images.
   - *Writers:* the body writers only, in the body's own write: the body fetch
     (`BodyFetchProcessor.process`, also on a confirmed-empty body) and the notification extension's
     merge (`persistRenderedBodyFromStaging`); one UPDATE by primary key, skipped when the row already
     holds the value. Compose, outbox and drafts write nothing, except the Sent row of a send with
     attachments (the 2026-12-22 amendment below). The evictors are unchanged: they delete
     only `messageBody`, and the column lives as long as the header.
   - *Carries:* every site that carries a body across a header's drop and re-insert under another id
     carries the value with it through ONE helper, `BodyCarry` (beside `MessageHeaderRekey`): a
     primary-key read of the body and the value before the drop, a body insert and a primary-key
     update of the value after the re-insert. Its sites: `MessageHeaderRekey.apply`, the change
     apply's placeholder replacement (`insertChangeRecord`), the listing's placeholder replacement and
     its pre-sync inbox reclaim (`runSyncMessages`), and the duplicate merge, which gives the survivor
     the value of the body it keeps (`canonicalizeLocalRows`). The value travels even when a cleanup
     already took the body.
   - *Amended 2026-12-22 (ios#2049): a sent file stays on the bubble.* The Sent row a send writes
     stores the chips of the user's own files in its insert's transaction (`OutboxMessage.attachmentChips`,
     the list the Sending bubble shows; the one value that does not describe a stored body), a copy a
     sync stored before the send's own write takes them when it holds no value yet, and a
     placeholder whose body is left behind because the server's copy lists attachments still gives the
     copy its value (`BodyCarry.keepingBody`). Before, the file left the chat at the send and came back
     only when a later pass fetched the copy's body. These chips name no part of the server's copy
     (`ChatExtras.isFromOwnFiles`), so they show with nothing to tap, as on the Sending bubble, until
     the body fetch writes its own value over them. The body fetch posts nothing, so while such chips
     show, the open chat follows those emails' bodies (`ChatThreadView.followSentFiles`, on
     `ChatSummaryState`'s observation) and reads its context again as one lands. No migration and no
     new query.
   - *Outside the record:* the column is not in the `MessageHeader` record, as `htmlCachedAt` is not
     (ADR-IOS-119), so a whole-record `save`/`update` of a copy read before the body arrived never
     writes it back to NULL. No header trigger reads it (each is column-scoped).
   - *NULL and `{}`:* NULL means not computed: every body cached before v119. For those members only,
     `ChatThreadContext.load` runs the earlier read of the cached body's attachment list and calendar
     file (by primary key, never the HTML), and writes nothing: no self-heal, no backfill job, no
     marker. Such a member's chips go with its body as before, and come back on its next body fetch.
     A stored value that does not decode (written by another build, or damaged) is read the same way,
     with a debug-gated log. `{}` means computed with nothing to show: the chat never reads the body
     for it.
   - *Observer:* the inbox notification observer skips a write of this column alone
     (`InboxNotificationObserver.ignoredUpdateColumns`, as for `htmlCachedAt`): it never changes inbox
     membership.
   - *Add to Calendar:* the card keeps no calendar file. Its tap reads `icsText` from the cached body,
     or, when a cleanup took it, fetches the body again through the email view's own fetch
     (`AccountManager.fetchBody`) and reads it then (`ChatInvite.calendarText`); a failed fetch shows
     "Couldn't load the invitation". The tap's task belongs to the card: leaving the chat cancels it,
     and a cancelled task opens nothing.
   Tests: `ChatExtrasTests` (each cleanup, both writers, the confirmed-empty write, the stored-body
   rule for a replace, an ignored insert and the extension, NULL and `{}`, the re-key and the
   duplicate merge, a stale-record write, Add to Calendar, all-day days across zones, "and N more"),
   and each carry beside its fixture (`ChangeApplyTests`, `PlaceholderCopyRekeyTests`,
   `RFC822IdentityMergeGuardTests`).
   The inbox row shows the text message when the chat view is on (`MessageSnapshot.preview`).
   A bubble with no text message yet reads "Summarizing", and shows the subject alone once none is coming any
   more (ios#2265); an email with nothing to summarize is
   done without one (`MessageHeader.noContentSummary`, which `summaryDone` counts as done), so its
   bubble shows that line instead (`ChatThread.Item.textMessage`), never a spinner that cannot end.
   The chat shows the whole thread, all the way back (decided 2026-11-06): it comes from
   `ThreadDetection.findRelatedMessages`, shared with today's thread list, which has no length or
   depth limit (decision 8).
   *Amended 2026-11-15:* opening the chat reads every row its thread loaded, not only the copy it
   shows. `ThreadDetection.related` also returns the `copies` that `excludeCopies` leaves out:
   another folder's or account's copy of a shown email, the opened one's included (a Sent copy and
   the list's echo in the Inbox, or one email delivered to two accounts). The view model keeps them
   from the same load (`MessageDetailViewModel.threadCopies`) and `ChatThreadView.noteCopies` marks
   each read by its own id, as the shown copy is. The dedupe is display only; a Message-ID never
   selects a row to change (ADR-IOS-068 D4), so a copy the thread did not load (Trash, Spam) is not
   touched. Tests: `ChatCopiesTests.openReadsEveryCopy`, `ThreadDetectionTests.copiesAreTheRowsLeftOut`.
   *Amended 2026-12-06 (ios#1772):* a chat read before it shows (`ChatThreadOpened`, the inbox's
   open since ios#1757) has its copies before the view exists, so no change of `threadCopies`
   follows and the copies stayed unread. The view notes the copies it starts with too
   (`.onChange(of: threadCopies ids, initial: true)`). Test: `ChatCopiesTests.openReadsEveryCopy`
   with `readFirst`.
   *Amended 2026-11-21 (#1000, #1001):* the opened email is never also one of the rows, and the
   rows are the thread of the email opened now. Both hold through the `message` setter, for every
   writer of it: when the opened id changes, the new id leaves `threadCopies` and `threadMessages`
   at once and the earlier/later split is recomputed against it
   (`MessageDetailViewModel.dropOpenedFromThreadRows`), and
   when one opened email is replaced by another the setter queues the serialized thread reload
   (`reloadThread`, FIFO behind the writer's display turn, preview-freeze buffered), which rebuilds
   the rows from the new opened email. So the email screen never shows the opened email twice,
   `chatRows` never lists a row twice, and the email opened before (another Gmail label's copy,
   which shares its provider id) is a row or a copy again after that reload whenever the thread
   load still finds it, so a whole-chat action takes it. Tests: `MessageDetailOpenedRowTests`.
   **What the chat asks for, and where it opens (decided 2026-11-09).** In the decision's words: "Just walk back
   from the recent thing until you walk through the whole thread with some cap. We already have a
   cap somewhere; it's probably good enough. If we scroll further up, we could see more summarizing
   as we scroll up." This supersedes the 2026-11-06 window below and the earlier wording
   of it. The rule:
   - On open, once the thread is loaded, the chat asks once for its newest
     `ChatViewConfig.summaryWindow` (10) emails, newest first, wherever it lands
     (`ChatThreadView.askForNewest`). *Superseded 2026-11-15* by the first value of the observation
     below; `askForNewest` is deleted.
   - An older email asks for its own summary when its row comes on screen (`askAsShown`, per-row
     `onScrollVisibilityChange`). Nothing else asks: no record of what is on screen, no settle wait,
     no hand-scroll flag. *Amended 2026-11-15:* the observation and the re-check after a queue
     rebuild ask too, and the chat keeps the ids of the rows that came on screen (`shownIds`) to know
     which rows to check. There is still no settle wait and no hand-scroll flag.
     *Amended 2026-11-16:* a row comes on screen by one rule for every height
     (`ChatRowVisibility`, per-row `onGeometryChange` against the scroll view's bounds): its visible
     part is at least `ChatViewLayout.shownShareOfRow` (half) of the row, or at least
     `ChatViewLayout.shownShareOfViewport` (half) of the chat's visible height.
     `onScrollVisibilityChange` needed half of the row, which a row taller than twice the screen
     never shows, so such a row never asked. Tests: `ChatThreadViewLifecycleTests.visibilityRule`,
     `tallRowAsksOnceScrolledInto`, `shortRowAsksAtHalf`.
   - **Summaries follow the database while a chat is shown (2026-11-15).** From its landing, while
     it is on screen, the chat observes its emails' body, summary and text message in the database
     (`ChatSummaryState`: one GRDB `ValueObservation` per shown chat, run by
     `ChatThreadView.followSummaries` in a `.task` keyed on the member ids, the landing and whether
     the chat is on screen). *Amended 2026-12-06 (ios#1782):* the watch is no
     `.task`. `followSummaries` runs on a task of its own, held by the view's `SummaryGate` (renamed `ScreenGate` by ios#1790, which also runs the chat's outbox replies and context read there) while the
     chat is on screen (started and stopped where `isOnScreen` is read: the appearance, the
     disappear, `onChange(of: isOnScreen)`; replaced by `adoptReopened`; ended by the gate's
     `isolated deinit` when the view goes), so nothing SwiftUI cancels ends it: the iPhone's spurious disappear
     (ADR-IOS-054) cancels a view's `.task`s, as memory 074 recorded on device. It follows the member
     ids (from the observable view model) and the landing (observable on the gate) through
     `Observations`, and restarts the database observation (`observeSummaries`) each time they
     change. SwiftUI drops a `.task(id:)` or `onChange` value that changes more than once in a frame,
     as the emails and the landing do when the thread read lands the chat; the dropped change left
     the watch on its value before the landing for good, and the chat never asked. Remaining limits:
     a change of the navigation slot reaches the gate through `onChange(of: isOnScreen)`, so a slot
     that goes off and back on within one frame can leave the watch stopped until the next change.
     The watch reads the chat's state through its bindings and the gate weakly, so it holds nothing
     that holds the gate: a chat torn down while its slot still shows it ends its watch.
     Tests (`ChatThreadViewSummaryWatchTests`): `aChatWhoseEmailsAndLandingChangeInOneFrameAsksForItsSummaries`,
     `theWatchFollowsAJoiningEmailAndEndsWithTheChat`, `aCoveredChatAsksOnceUncovered`,
     `aReopenedChatWatchesTheReadItTook`. A hosted split view sends no spurious disappear and runs no
     SwiftUI cancel of a `.task` on it, so the iPhone row-tap open is an owner smoke line. The scope is the newest `summaryWindow` emails plus every email that
     came on screen during this presentation (`shownIds`), newest first.
     - The first value, at the open and each time the chat is shown again after another screen
       covered it, asks for every email in scope.
     - Each later value asks for the emails in scope whose state changed. A body that lands by any
       writer (either body queue, backfill, the notification merge, a sync) gets its summary asked
       for at the front.
     - After every rebuild of the AI queue from the database (the end of `repopulateFromDatabase`
       with the chat view on: each sync start, AI re-enable, the AI redrives), the queue posts
       `.aiQueueRebuilt` and the shown chat asks for its whole scope again. It comes after the
       foreground return's cancel, so the ask it restores is not wiped by that cancel.
     - The view's sets say only which rows are checked. Whether a row still needs work is read from
       the database at every ask (`enqueueChatSummaries`, `summaryDone`); nothing is kept for a row
       that waits. A done row gets nothing, and a textless one stays retired (decision 8).
     - The fetch reads only those columns of the chat's members, so a read-state or flag write does
       not wake it, and `removeDuplicates` passes only real changes to the main actor. This is the
       one observation of `messageHeader` allowed outside small tables (memory 021): it runs only
       while a chat is shown and reads only that chat's rows.
     - A chat left on screen when the app goes to the background keeps observing, so a body that
       lands during background work asks its summary then, as the walk does at every background
       start.
     - Before this, the open asked once and a row without its body waited in the queue (below and
       decision 8); a body written by any other writer, a queue cancel, or a covered chat left the
       bubble on "Summarizing" until the chat was opened again.
   - Every request's work goes to the FRONT of both queues in the order asked, each request in front
     of the earlier ones (`QueueStorage.moveToFront`, `ActiveBodyQueue.enqueueBatch(first:)`). An
     email without its body waits in `ActiveAIQueue.chatAwaitingBody` (header id to account) and its
     job goes to the front when the body lands. There is no request numbering. *Amended 2026-11-15:*
     nothing waits (`chatAwaitingBody` is deleted); the observation asks for it once its body lands,
     and its job goes to the front.
   - The background walk takes each walked thread's newest `summaryWindow` emails, which is what
     an open asks for first.
   - The thread is the store's whole thread (`findRelatedMessages`, above), not the inbox list's
     loaded members; checked 2026-11-09.

   Where it opens: the opened email when it came from search or a notification (centered, with
   a brief glow), else the Unread line (at the top), else the bottom.
   - The list is a plain `VStack`. A `LazyVStack` starts rows at guessed heights and moves a
     `scrollTo` target while they measure (memory 036); with real heights, one `scrollTo` lands.
     Threads are short, and the AI work is bounded by what the chat asks for, not by the rows it
     builds. In a plain stack `onAppear` fires for every row at once, which is why the per-row ask
     uses `onScrollVisibilityChange` (`onGeometryChange` with `ChatRowVisibility` since 2026-11-16).
   - `defaultScrollAnchor(.bottom)` opens at the newest email. The landing `scrollTo` is issued once
     the thread is loaded, and again on every container size, content size or scroll inset change
     until the user's scroll or a jump-button tap (memory 036: a first scroll can be dropped while
     the screen settles; and the first pass shows the opened email alone, which
     `defaultScrollAnchor(.bottom)` sits at the bottom with a top inset filling the rest of the
     screen. That fill goes in the next layout pass after the landing scroll, and on that inset
     change the platform keeps the offset plus the top inset, which moves a bottom landing past the
     bottom by the fill. Main-thread stalls only widen the gap between the landing and that pass:
     3 ms in a two-email chat, 150 to 310 ms in 40-email chats behind stalls of a quarter to most of
     a second. The signed-in and ready AI Reply states add no update of their own: the AI
     Suggestion appears only once the thread and accounts have loaded (decision 16), never in the
     first pass, and a later arrival is a content size change, which re-issues the landing;
     amended 2026-11-20, mechanism measured 2026-11-21). **Amended 2026-11-18:** the landing first ended on
     a scroll of any kind; "any kind" dropped the pin on the chat's own animated or settling re-pin
     scroll, so a late height (the AI Suggestion, the reply field's measured height) left the chat
     short of the bottom. The landing now ends only on the user's scroll (`tracking`,
     `interacting`; `ChatThreadView.userTookOver`) or a jump-button tap. The first
     scroll records the members' unread state itself (`noteMembers`) before choosing where to land:
     SwiftUI runs the thread-loaded and members changes in either order, and the screen tests caught
     the chat opening at the bottom with the Unread line missing.
     **Amended 2026-12-30 (#2410): an email that joins the open chat is read once the user can see the
     chat.** The emails there at the opening are marked read as before. One that joins later was marked
     read at once too, also while the app was in the background or the chat lay under a reply, a card, a
     share sheet, the assistant's panel or another email: the badge fell and nobody had seen it. It is
     now noted (`noteMembers`, `noteCopies`: the read mark and the Unread line) only while the chat is on
     screen, its panel is closed, the app is active (it has one window) and nothing is presented
     over it (`canBeSeen`), else at the first moment all of that holds, by its read state then. The chat
     shows it all the while, summary included. Closed before that, it stays unread. A tip
     leaves the chat in sight and doesn't count; a share sheet, a file's preview, an alert, the app
     switcher and Control Center do. Nor does the calendar's import page count: it stays presented,
     unseen, after its question is done, and iOS doesn't say when that is, so an email that comes while
     the question itself is up is marked read too. What is
     presented is asked of UIKit (`PresentedOverScreen.isInSight`, ADR-IOS-030's 2026-12-27 amendment),
     and only while an email waits; the same unseen view that tells the pill of the end tells the chat,
     so there is no timer and no list of the chat's sheets. No query, no stored value, no change to the
     sync. Tests: `NewEmailSeenTests`.
   - Deleted with the old rule: `ChatSummaryWindow`, the visible-set tracking, the 300 ms
     `summaryAskSettle`, the landing hold (`ChatLanding`, `landingPasses`) and the request numbering
     (`chatRequestNumber`), with their tests.
   - Tests: `ChatSummaryQueueTests` (front order, a landed body first, the walk's bound),
     `QueueStorageTests` (`moveToFront`), and `ChatThreadViewLifecycleTests`. The last opens the real
     chat in a window and pins: where it lands (bottom, Unread line, searched email); every email
     marked read; the open's request is the newest 10, newest first; any other ask is an email that
     was shown; a jump to the top asks for the top and nothing it jumped past; and
     (`aBodyThatLandsWhileTheChatIsNotLookingShowsItsSummary`, 2026-11-15) an email whose body lands
     while the chat is on screen, after a background return that cancelled and rebuilt the queue,
     while another screen covers the chat, or across a relaunch shows its summary once the chat is
     shown again.
   - No automated test fails without the landing's re-issue on the insets (2026-11-21). A hosted
     test that held the chat's thread lookup until a display frame showed the first pass's fill saw
     the fill go in the same frame as the landing, with or without the re-issue, in every run:
     nothing there stalls the main thread between the landing and the next layout pass, and a test
     can make such a stall only by blocking the main thread, so that test was dropped. A settled
     check passes either way (a later platform update sometimes clamps the offset back), and a real
     top bar that shrinks keeps the bottom by itself (memory 036). The fix rests on the debug-gated
     geometry log: without the re-issue the chat showed 488 and 386 points past its bottom, and with
     it the landing came back 2 ms after the jump. A phone check before the chat view merges to
     main is the check.
   - The bottom inset in the re-issue's key (2026-11-21): the keyboard's arrival changes only the
     bottom inset, neither the scroll view's size nor its content's. `ChatThreadViewLifecycleTests`
     `bottomLandingFollowsABottomInset` and `unreadLandingKeepsItsAnchorThroughABottomInset` grow
     only the bottom safe area (the hosting controller's additional safe-area inset, about a
     keyboard's height), check that the field rose and the scroll view kept its size, and require
     the landing to hold: the chat at its bottom, neither short of it nor pulled past it, with the
     newest bubble as far above the risen field as it was above the field at the landing; the
     Unread line where it landed; both for half a second of frames after. Where the platform keeps
     the scroll offset the newest bubble would end under the risen field, and where it keeps the
     bottom the Unread line would move up with it, so the two tests see the bottom-inset term
     wherever the platform does not hold the landing by itself (amended 2026-11-22: they do not
     prove that it never does; if both hold without the term, its removal is invisible on that
     input).

   **Superseded 2026-11-09: the chat asks for the emails in view (decided 2026-11-06).**
   In the decision's words: "add a safety bound that you load up to something like 10 emails from the current visible
   oldest message. scrolling triggers everything "in view" to be prioritized once scrolling stops,
   and then again 20 in both directions". As built: the open asked for the emails on screen and the
   10 above the oldest of them; once a hand scroll stopped, the screen and 10 each way
   (`ChatSummaryWindow`). It asked once the screen had stayed the same for 300 ms with the scroll at
   rest. A request number kept the latest screen first, and a landing hold re-scrolled until a
   settled screen showed the target. Decided 2026-11-06 on its calls: one number, 10,
   everywhere (`ChatViewConfig.summaryWindow`). It was replaced on 2026-11-09 with the simpler
   rule above; the mechanism had needed four layers to land reliably on iOS 27.
   **Decided 2026-11-05:** until the reply field (decision 10), today's pill stays and acts on the NEWEST email;
   "Sent" under every own bubble; the 15-minute gap; tutorial and demo-AI-off keep today's view; a
   reminder open highlights its email; triage rows keep the snippet, with no text message; the
   agent's toast is not shown in the chat. The User Interface Settings section, which holds the
   toggle, sits at the top of Settings.
   **The hidden release switch is deleted (decided 2026-11-05).** Until then release builds kept the
   chat view off (`isAvailableInBuild = false`; a debug-menu override turned it on while debug was
   unlocked; `isReachable` showed the toggle and moved User Interface to the top), so `main` stayed
   releasable while the chat view was built in parts. It was decided that the whole chat view is
   tested, merged and released at once, so that reason is gone and the switch, the override and the
   two Settings positions went with it.
   *Amended 2026-11-24 (#1447):* a long press on a person copies their bare address, never the name
   (`AddressCopy`, `copyAddressMenu`): the header's avatars, the avatar beside a bubble, and each
   person and searched contact of the "Reply to" / "Add recipient" sheet open the standard menu with
   "Copy Address" (an avatar's preview keeps its circle). VoiceOver does not reach the bubble's
   avatar, so while the bubble shows its sender it offers the same copy as a named action, "Copy
   <name>'s Address". A person kept as written (`support team <support@localhost>`) copies the
   address it names. The email view's sender and recipient lines and compose's chips offer it too.
   Every place reads the address with the same parser, so a stored sender holding more than the
   address (`ann@example.com (Ann Lee)`) copies the address alone. Tests: `CopyAddressTests`, and
   `ChatBubbleActionTests` for the VoiceOver action through the real clipboard.
   *Amended 2026-12-04 (#1726, owner's phone smoke):* in a group chat the sender's avatar no longer
   has a column of its own left of each incoming bubble, which indented the bubble, its chips and
   its invite card by the avatar and its gap. It starts the sender's name line instead: [avatar]
   Name (replied only to …) (`ChatSenderLine`, `showsAvatar`), so the bubble keeps a two-person
   chat's leading edge. Its size is `ChatViewLayout.nameLineAvatarSize`, growing with the name's text
   (`@ScaledMetric` relative to footnote), with `nameLineAvatarGap` before the name. At accessibility
   text sizes it stays at the start of the name's own line and the label still wraps below. It keeps
   the Copy Address menu above; own messages and two-person chats are unchanged ("the avatar beside
   a bubble" above now means this one). Tests: `ChatGroupAvatarNameLineTests`,
   `ChatBubbleNameLineLayoutTests`, `CopyAddressTests`.
   *Amended 2026-12-05 (#1737):* every chat avatar (`ChatAvatar`: the header's, the name line's, the
   "Reply to" / "Add recipient" sheet's rows) shows the person's photo from the user's Contacts when
   their address belongs to a contact with one, as Apple Mail does, and initials otherwise.
   `ContactPhotoStore` reads it only while Contacts access is already granted (full or limited,
   `CNContactStore.authorizationStatus`); it never asks, so opening a chat never shows the permission
   prompt, and without access nothing is looked up. The match is by email address
   (`CNContactStoreHelper.thumbnailImageData(forEmail:)`, `predicateForContacts(matchingEmailAddress:)`,
   key `thumbnailImageData`). Photos are kept in memory only, by lowercased address and including "no
   photo", bounded by `ChatViewConfig.contactPhotoCacheLimit`, and dropped on
   `CNContactStoreDidChange` (an answer running during the change is not kept; the avatars look up
   again, and a lookup cancelled by a newer one never writes its answer). The store keeps one
   `CNContactStore` alive for its lifetime, only so that Contacts posts that notification (reported, not
   documented, to need a live store)
   (`CNContactStoreHelper` makes one per call and keeps none). Each photo is decoded once at
   `ChatViewLayout.contactPhotoPixelSide` pixels a side, enough for the largest avatar, so the memory
   per photo is bounded. Nothing is stored and nothing reads the database. The lookup runs off the main thread, so
   the initials show first and the photo swaps in. The photo stays on the device, so the Contacts
   usage text is unchanged. No network source (Gravatar, brand logos) for now. Tests:
   `ChatContactPhotoAvatarTests`.

10. **The reply field (amendment 2026-11-05).** In the chat, today's
   pill on the newest email is shown as a reply field, [mic] [field] [Send]: `DynamicIslandChat`
   with a `ChatReplyField`, so it is the same agent session (`msg:{accountId}:{stableId}`; the
   thread's `thread:{accountId}:{threadId}` since decision 14, 2026-11-16) and the
   same sheet. The field holds the ready AI Reply's text message (`ChatReplyField.readyText`: someone
   else's email, a full `cachedReply` and a `replyTextMessage`, not a no-reply sender), with an
   "AI Reply" caption while unchanged. Send with it unchanged (`ChatReplyField.route`, trimmed
   compare) opens today's Reply All compose with the full AI Reply in its suggestion box and calls no
   agent. Any other words, typed or said, go to the agent as today's Chat pill message on the newest
   email with a short nudge (`ChatReplyField.agentMessage`): they came from that email's reply field,
   so an unclear request is a reply to it; for a no-reply sender (`EmailFilter.isNoReply`, with the
   "Replies won't be read" line) the nudge says not to write a reply. While the agent works the
   words pulse in the field and the line above shows the agent's own step labels, writing a reply as
   "Writing your email" (`ChatReplyField.statusLine`). An answer or a confirmation card opens the
   sheet and empties the field, except after a compose the request opened (the compose was the
   answer). Dictation in the field replaces an unchanged AI Reply rather than appending to it, and
   the field never starts dictation by itself.
   *Amended 2026-12-05 (ios#1746, owner):* with Auto-Enable Dictation on, the closed field still
   never starts dictation by itself, but the open TabMail panel does, as the inbox's pill does: when
   the user opens it by dragging the field up (or with the drag's VoiceOver equivalent), and again
   after each answer that comes back while it is open (not an answer that opens it, nor the end of
   the closed field's compose). See ADR-IOS-085's amendment of that date.
   **Superseded 2026-11-25: the UI state decides what the field's words mean, and no model guesses
   it.** The routing above, where any other words went to the agent with a nudge
   (`ChatReplyField.agentMessage`) and the agent chose between writing a reply and answering, is
   kept here as history only. Decided 2026-11-25, in these words: "so the agentic replies ONLY ever
   happen when the chat pill is open. In all other cases, this is directly the composition, so we
   don't need that guessing part nor the directed system prompt, because the system prompt no
   longer needs any edit other than any composition giving the text version and the summary giving
   the text version. Because when the pill is closed and it's acting as just a text message box,
   that's when we're doing the edit-based composition, right? So in that case, it's clear, and no
   replies should be sent to the agent chat. And only when the agent chat is open, then that's when
   the agent chat acts on that chat thread. [...] You should look into the architecture flow we had
   already that assumes that our agent is gonna figure out whether it's an edit prompt or a chat
   agent request, and then sever this, because the figuring that out is unreliable, and I think
   it's almost impossible, so we're gonna split it explicitly." This deviates from the mock and the
   original design. Now: with the TabMail panel closed, the field's Send never reaches the agent
   (`DynamicIslandChat.composeFromField`). The words, typed or said, are the request of the reply's
   compose edit, as compose's own field takes them (`EmailReplyTool.composeFromField`, through the
   registry's tool, `composeWithRegisteredTool`; mode `edit_reply`, Thunderbird's
   `runComposeEdit`): with the AI Suggestion showing they edit it (an edit that keeps its envelope
   rewrites it in place, decision 17), otherwise they write the reply. The card opens for review
   carrying the composition's whole result, its text version and change command included
   (`ComposeRequest.suggestion`), so nothing has to summarize what was asked. The words pulse in the
   field under "Writing your email" (`ChatReplyField.writingStatus`); a compose that writes nothing
   ends the send with the words kept in the field and a note (`ChatFieldFill.Change.notWritten`,
   `DynamicIslandChat.notWrittenNote`). A no-reply sender's field composes too, under its "Replies
   won't be read" line. Each field Send is the user's own ask and opens its card, and so does every agent run: no reply or forward tool refuses a re-run on the same email (the 120-second repeat check, `RecentlyCompletedComposeCache`, was deleted, amendment 2026-12-02; main #1686). With the panel open the words go to the
   agent about this chat, with no nudge. The placeholders say which: "Write your reply" in the closed
   field (`ChatReplyField.writePlaceholder`), "Ask TabMail" in the open panel
   (`ChatReplyField.panelPlaceholder`, `PillDictationMode.placeholder(isChatPanel:)`). The agent
   request's field branches (`sendAgentChat(field:)`, and the recovery of a field request) remained
   only for the tutorial's scripted field ask until the tutorial moved that ask into the panel
   (decision 13, amendment 2026-11-25); they are deleted: `sendAgentChat(_:script:replacing:)` takes no field,
   a failed send holds only its text and its turn (`FailedSend`), a pending resume its request and origin
   (`PendingResume`), `ChatMessage` has no `fieldSend`, and no path from the field reaches
   `sendAgentChat` (`ChatReplyFieldRuntimeTests.agentSendsCarryNoField`);
   the field-reply logic of ADR-IOS-053 amendment 3 in `EmailReplyTool` (the shown row's check,
   who it goes to, the edit of the shown suggestion) is now reached from the field only through
   `composeFromField`, and the agent's requests from the panel carry no field. A new email's chat (amendment 24 and *Every new email*) sent its field's words to the agent with its own nudge (`ChatNewEmailField.agentMessage`) in the first round of its Send. Since 2026-11-25 its closed field composes the same way: the words are the request of the new email's compose edit (`EmailComposeTool.composeFromField`, the registry's tool, `composeWithRegisteredTool`; mode `edit_new`, Thunderbird's `runComposeEdit`) to the people picked, given as mailboxes under their names (`ChatNewDraft.toEntries`), never a turn for the agent; the card opens over the chat with the written email and its text version (`ChatNewThreadModel.card` passes `ComposeRequest.suggestion`), and its To is the chat's people, so recipients the edit would add or remove are not applied. With nobody picked, Send asks and stops, as before. A compose that writes nothing ends the send with the words kept in the field and a note (`DynamicIslandChat.newEmailNotWrittenNote`); the reply field and the new email share one runner (`runFieldCompose`). The nudge is deleted. Tests:
   `EmailComposeToolOutcomeTests.fieldComposeOpensTheWrittenEmail`, `ChatNewThreadScreenTests.sendWithPeoplePicked` and
   `failedSendKeepsTheWords`, `ChatNewThreadTests` (the new email's field Send),
   `ChatReplyFieldTests.fieldSendWiring` and `noAgentNudge`, `ChatComposeRoutingTests` (case 3: the
   words reach only the compose edit; a failed compose keeps them), `ChatReplyRecoveryTests`
   (an edit in place or on the field's own card asks the agent nothing),
   `ChatFieldWordsRuntimeTests` (sections 9 and 10, the card's Send completes the words).
   **One path for the closed field's words (amended 2026-11-25).** Until this amendment what a Send
   showed depended on the edit: an edit of the AI Suggestion that kept its envelope was stored in
   place and opened no card, while a subject or recipient change, or no suggestion, opened the card
   at once; and the ghost was hidden while the chat worked, so a suggestion on screen disappeared.
   Now every Send from the closed field takes one path. The words are written; the AI Suggestion's
   bubble shows the writing (a suggestion on screen stays in its place and pulses under "Writing",
   `ChatSuggestionBubble(writing:)`, `ChatFieldWriting`; with none yet, the working bubble,
   `ChatSuggestionWorkingBubble`); the written text lands in the bubble (`ToolInvocation.landWritten`,
   called by `EmailReplyTool.openReplyCard` for the field's own reply only, into
   `ChatThreadView.landFieldWritten`); it stays to be read for `ChatSuggestionConfig.writtenHold`
   after the fill animation (the hold alone under Reduce Motion); then the field's own card opens,
   with the landed text held behind it as the ghost (`ChatThreadView.openAgentCompose` hands
   `fieldWriting` to `heldGhost`). An edit that keeps its envelope is still stored in place first
   (decision 17). Stop during the hold cancels the request, and no card opens; an edit already
   stored in place stays the AI Suggestion, as when its card is closed unsent, and the words are
   back in the field. A new email's card
   that reports `sent` completes the field's words at once (`EmailReplyTool.Written.sent`,
   `ChatFieldFill.Change.completed` in `DynamicIslandChat.composeNewEmailFromField`): the card
   reports `sent` before it closes, so applying `notWritten` there put the words back into the
   field under the closing card and emptied them a moment later, a visible blink. It is the one
   completion the pill applies through its own fill: a new email's chat has no `ChatFieldWords`
   key, so its words are the pill's own, and the send's end holds the pill as it was at Send; a
   request with a chat key ends on that key. Tests:
   `SuggestionRewriteRouteTests.writtenLandsBeforeItsCard` and `stopDuringTheHoldOpensNothing`,
   `ChatSuggestionBubbleTests.fieldSendWritesIntoTheGhost`,
   `ChatReplyRecoveryTests.heldFieldEditThroughTheGhostAndItsCard`,
   `ChatReplyFieldTests.fieldWritingBubble` and the new email's `ended` check,
   `ChatReplyFieldRuntimeTests.clearWiring`,
   `EmailComposeToolOutcomeTests` (the `sent` outcome).
   **Superseded 2026-11-26 (the next paragraph):** the compose edit of the closed field's words, the
   edit of the AI Suggestion showing, the landing of the written text in the ghost and the "e.g."
   line. The two paragraphs above stay as history.
   **The closed field's words are the user's own message (amended 2026-11-26).** The compose edit
   above sent the words wrapped in an instruction ("Reply to email with subject ... with request:"),
   so the model read them as a request about a reply: it could answer them, or describe them, instead
   of saying them, and with an AI Suggestion showing it edited that suggestion. Now the words, typed
   or said, are the user's own message, as a text message is, and the email says exactly them.
   - **The field.** Its placeholder is "Write your message" (`ChatReplyField.writePlaceholder`; a
     new email's chat the same). While an AI Suggestion shows, the line under the field reads
     "alt: " and a one-line alternative reply (`ChatSuggestionConfig.alternativeLine`,
     `ChatReplyField.alternative(shown:)`, `DynamicIslandChat.alternativeLineId`); a tap puts its
     text in the field and sends nothing. The alternative is the suggestion's `change_command`,
     which the reply precache already returns, now defined as at most ten words, no greeting or
     quotes, the opposite of the suggestion's body; it is kept in the same column
     (`ReplyResult.changeCommand`, v108), so no migration. With no suggestion showing there is no
     line. The configured "e.g." lists and their random pick are deleted
     (`ChatSuggestionConfig.replyExamples`, `newEmailExamples`, `randomExample`, `exampleLine`,
     `DynamicIslandChat.exampleLineId`), with `ChatViewLayout.fieldPulseOpacity`/`fieldPulseDuration`
     (the words no longer pulse in the field) and `ChatSuggestionConfig.fieldEditRewritesInPlace`.
     *Amended 2026-11-26 (owner's pick of mock E3, after mock pages of the line's look):* the
     alternative left the field, which is one line again. It is a light line under the AI
     Suggestion's caption, on the ghost's right edge (`ChatAlternativeLink`, inside
     `ChatSuggestionBubble`): a gray "or", then the reply in the link's blue, a little bolder, and a
     chevron (`ChatSuggestionConfig.alternativeLead`, `alternativeChevron`); VoiceOver reads
     "Or reply: <reply>" (`alternativeLabel`). A long reply wraps to a second line
     (`alternativeLineLimit`). *Amended 2026-12-03 (owner's simulator smoke):* the chevron is gone
     ("serves no purpose"; `alternativeChevron` deleted), and "or" and the reply are two texts side
     by side, so a wrapped line starts under the reply's first word, not under "or"
     (`alternativeLeadGap`; the block stays on the ghost's right edge; ios#1723; pinned by `ChatAlternativeLinkLayoutTests`). It shows only while the field is empty and signed in, never in the
     tutorial or while a dictation is under way, and only with an AI Suggestion that has one
     (`ChatThreadView.alternativeLink`); it reads the field's words itself (`ChatFieldWords`), so
     a keystroke redraws the line and not the chat, and a tap never replaces words the user wrote.
     The field tells the chat when a dictation starts and ends (`ChatReplyField.dictationChanged`,
     from `DynamicIslandChat.isDictating`), as the field's own line hid during one: a tap then
     would cut off an on-device transcript (it drops a transcript once the words changed) or have
     a dictation's text added after the reply. A tap carries the reply to the
     field (`ChatAlternativeTap` in `ChatReplyField.alternativeTap`), which puts it there with the
     cursor at its end (`DynamicIslandChat.putAlternative`, as before); nothing is sent, and the
     ghost keeps its own tap. Removed: `ChatSuggestionConfig.alternativeLine`,
     `ChatReplyField.alternative` (the property; `alternative(shown:)` stays),
     and `DynamicIslandChat.alternativeLineId`.
     Tests: `ChatSuggestionBubbleTests.alternativeLineFillsTheField`,
     `ChatReplyFieldRuntimeTests.alternativeTapPutsTheReply`, `ChatThreadLayoutTests.signedInEmptyField`,
     `ChatReplyFieldTests.alternativeLine` and `suggestionLookWiring`.
   - **Send.** The words go up at once, verbatim, as the user's own bubble in the AI Suggestion's
     place (`ChatFieldMessage`, `ChatFieldMessageBubble`, `ChatThreadView.fieldSent`), pulsing
     while the email is written; the field shows its placeholder and the status line reads "Writing
     your email" as before. With an AI Suggestion showing, the bubble replaces it on screen; the
     stored suggestion is not touched. The email is written by the compose-text request
     (`AIService.performComposeText`): one system message, `system_prompt_compose_text`, no tools
     (`disable_tools`), with the words as `user_text`, never inside an instruction, and no AI
     Suggestion, request or edit history. Its `mode` is `text_reply` when the email the field shows
     is someone else's, `text_followup` when it is the user's own (`PromptVariables.isSentByUser`,
     the Sent folder included; the email goes to the same people and does not answer it), and
     `text_new` in a new email's chat (`ComposeTextMode`). The thread modes carry that email
     (`message` and `quotes_section` from `EmailFilter.splitMessageAndQuotes`, and its date,
     subject and people); every mode carries the sender's name, the user's composition prompt and
     knowledge base, the time, the subject and the draft's recipients by role. A thread's subject
     stays, a new email takes the chat's subject or the one written.
     *Superseded 2026-12-09 (the next amendment):* "The answer is the compose edit JSON, read by the
     code every compose edit uses (`AIService.runComposeEditRequest`, shared with
     `performInlineEdit`; `parseInlineEditResponse`): recipient changes apply only when the answer
     gives them (`ChatFieldCompose.envelope`)."
     *Amended 2026-12-09 (owner: in the text message compose, recipients never change; "Thanks, CC
     Priya" becomes something like "Thanks for letting me know. Can you CC Priya?"; "No tools, fix
     the form, but benchmark so that the system prompt is clear enough that the agent never even
     requests it or tries to do it"):* the words are a text message TO the people of the email,
     never an instruction to the app, so they never change who it goes to. The request stays
     one-shot with no tools. Its answer is the email alone, `{subject, body, text_message,
     change_command}` (backend `compose_text` schema, no recipient field, its prompt saying the
     recipients cannot change and a name to copy, add or drop is a request to these people), read
     by its own reader (`AIService.parseComposeTextResponse`, `ComposeTextResult`, which has no
     recipient fields; any other key, a stray recipient change included, is ignored) over the
     shared run (`AIService.runComposeRequest`). The card goes to the suggestion's envelope, or the
     people chosen in Reply to, or for a new email the people picked in the chat, and no one else;
     `ChatFieldCompose.envelope` is deleted. The agent (the open panel) still changes recipients
     when asked. A behaviour bench on Sam's thread ("Thanks, CC Priya", "drop Chris", "add Dana
     here") went from 28/30 runs changing recipients on the compose edit form to 0/30, every body
     asking Sam (backend#267). Tests: `ComposeTextRequestTests.strayRecipientsAreIgnored`,
     `ChatFieldComposeTests.cardEnvelope` (stray recipient changes), `onlyToIgnoresStrayRecipients`,
     `ownOnlyKeepsItsAudience`, `newEmailWritesTheWords`, and end to end from a backend answer in
     the compose edit's form, `ChatFieldNoRecipientChangeTests`.
     *Amended 2026-11-26 (on the simulator: "it starts pulsing too quickly ...
     so that it doesn't seem like blinking. perhaps make it pulse a bit less strongly. also,
     shouldn't writing your email be at where the "sent" is? aligned more with the bubble?"):* the
     bubble stays at full for `ChatSuggestionConfig.fieldMessagePulseDelay` after it goes up, then
     pulses from full, smoothly (a cosine), down to `fieldMessageDimOpacity` and back over each
     `fieldMessagePulsePeriod` (`ChatFieldMessageBubble.pulseOpacity`, timed from the bubble's own
     appearance); before, it pulsed at once, from whatever phase the clock was in, down to the
     working dots' 0.3. "Writing your email" is the bubble's own line, under it at its right edge
     in the look of "Sent" (`ChatFieldMessageBubble.status`), for as long as the field's message is
     up (the pulse and the written hold); none while it is held behind its card. The status line
     above the field is deleted (`ChatFieldStatusLine`, `ChatFieldStatusKey`, the screens'
     `fieldStatus`): every Send from the closed field is this compose, so the line had no other use.
     Tests: `ChatReplyFieldTests.fieldMessagePulse`, `writingLineUnderTheBubble`;
     `ChatSuggestionBubbleTests.fieldSendShowsTheUsersMessage` (the line inside the bubble's frame).
   - **Written.** The bubble stops pulsing and stays `ChatSuggestionConfig.writtenHold` to be read
     (`ToolInvocation.fieldWritten`, `ChatThreadView.fieldMessageWritten`); then the card opens with
     the email, its text version the words themselves (`ReplyResult.textMessage`), so the sent email
     shows in the chat as exactly what the user said. While the card is up the bubble is held
     (`ChatHeldGhost.isMessage`) and turns into the sent reply as before. The reply card saves to a
     draft of its own (`Draft.separateReplyKey`), as the ghost's card does.
     *Amended 2026-12-06:* the bubble keeps pulsing through the hold, from Send until its card
     opens; it is still only once held behind the card (`ChatOutgoingRows` passes `pulses: true`;
     `ChatFieldMessage.pulses` is deleted). The pulse stopping as the email was written, a moment
     before the card opened, read as a jerk. Test:
     `ChatSuggestionBubbleTests.fieldSendShowsTheUsersMessage` (the first still bubble is the held one).
   - **Nothing written.** Stop while the bubble pulses or during the hold, a failed request (no
     JSON, a missing field, an empty body, an HTTP error), or an email that changed since the Send
     (the row bound to the email the field showed, `ComposeEditContext.relatedBodyText(of:db:)`):
     the bubble goes and the words are back in the field (`ChatFieldFill.Change.notWritten`). A card
     closed unsent keeps the words too, and a sent card completes them.
   - **One path, no stored edit.** The field's path is its own type (`ChatFieldCompose`, `reply`
     and `newEmail`); `EmailReplyTool` serves only the agent, and no field state reaches it
     (`ChatFieldReply` holds the email and the Reply to choice only). Deleted:
     `EmailReplyTool.composeFromField`, `composeWithRegisteredTool`, `finishSuggestionEdit`,
     `StoreSuggestionEdit` and the edit in place, `EmailComposeTool.composeFromField` and its
     registry call, `ToolInvocation.landWritten`, `ChatFieldWriting`,
     `ChatThreadView.landFieldWritten`, `ChatSuggestionBubble(writing:)`,
     `ChatFieldReply.audienceApplies`/`isOwnReply` and the field's `suggestion`. Nothing is stored:
     no suggestion is rewritten and no edit history is kept (ADR-004). A new email's chat goes the
     same way with no email, from the account bound as the Send started
     (`ComposeOrigin.fromAccountId`), to the people picked (`ChatNewEmailField.Write`); its message
     is held until the card's send shows.
   Tests: `ComposeTextRequestTests` (the request's variables per mode, no tools, the words
   verbatim), `ChatFieldComposeTests` (each mode, the hold before the card, the text version,
   nothing stored, a failure or a changed email opens nothing, Reply to, and no recipient change from the answer),
   `AISettingAppliesToEveryRequestTests` (compose text with AI off), `ChatReplyFieldTests` (the
   placeholder, the alternative line, `ChatFieldMessage`), `ChatNewThreadTests`.
   **The AI Reply shows only while the field holds no words of the user's, and never on the user's
   turn (decided 2026-11-07):** `ChatFieldFill.offer`. An empty field, or the AI Reply the app itself
   put there, takes the ready reply whenever it arrives, collapsed or in the open sheet; typed or
   dictated words are never replaced. Three things hold it back, and nothing else (no sheet or
   timing condition): (a) the user spoke last and is still waiting, a dictation bringing their
   words or the agent answering them; (b) the user emptied the field by hand, which keeps it empty
   for that newest email (`emptiedByHand`; only the user's own edits count, and a newer email
   shows its own reply); (c) it is the user's turn: the newest email is theirs, or a reply of
   theirs is still in the outbox below it (`ChatThreadView.pill`, `unsentReplies`), from the moment
   of Send, online or offline, until someone else's email arrives. Words sent to the agent are not a
   turn: once it has answered, the email still awaits a reply, so the reply shows again. The field
   is offered the reply when the reply changes, when a dictation ends, when the agent has answered
   and whenever the field empties.
   **Each send names the email it is about, and the field's words stay out of logs (review,
   2026-11-05):** a send looks up the pill's current email as it starts
   (`DynamicIslandChat.contextNumber`), never the number found for an earlier newest email. A failed
   send from the field logs without its text (`DynamicIslandChat.loggedText`, and
   `AIService.sendChatMessage(logsUserText:)` for the request's own failure lines): the field's text
   is often the AI Reply, written from the email, and the chat error log is kept with debug logging
   off. Text typed in the chat is logged as before.
   **Superseded (review, 2026-11-06):** a resend or rewind replayed the field's words
   without that flag and logged them. The gate moved to the one writer instead:
   `BackgroundSyncLogger.logChatError` always keeps the error line and adds the user's words only
   while debug logging is on, for every caller (typed chat text included), and the flag and
   `loggedText` are deleted. Tests: `ChatReplyFieldRuntimeTests.chatRequestFailureLog` (every
   request failure branch, debug off and on) and `BackgroundSyncLoggerTests.chatErrorRoundTrip`.
   Decided 2026-11-06: typed chat text no longer reaches the production chat error
   log either (debug logging keeps it), following the rule that diagnostic logging is debug-gated.
   **Amended 2026-12-19:** debug logging no longer keeps the words either. `logChatError` adds
   only their length (`User message: len=N`), because debug logs carry names, ids, operations and
   lengths, never user or model text, in the AI services and tools, search, the providers, the
   views, the view models, and the outbox, sync, calendar-import and HTTP files the fence names,
   the chat view's and the email render scripts' log lines included
   (`DebugLogsNoUserTextFenceTests`). A resumed turn
   logs no user message at all.
   **Amended 2026-12-22:** an error's text can quote the user's words (a refused recipient, or the
   search in a failed request's URL), so a failed send, mail or calendar search, and assistant tool
   log its kind and the server's code (`Error.textFreeSummary`), a refused calendar change its kind,
   a failed Graph request its error code, a refused login the server's response code, and a mail
   answer the app cannot read its length
   (`IMAPResponseText.withoutServerText`, applied by both log writers). The notification extension's
   system log, written in every build, gets an account address shortened (`NSELog.step`). The calendar row
   keeps the whole text for the user; a failed Outbox row shows a plain line, with a mail server's words when it refused the message (#673). The short messages of our own backend and
   sign-in service are still logged. A double-escaped stored body logs its length, not its first characters. Tests: `DebugLogsNoUserTextBehaviourTests`.
   **The Sending bubble is read from the outbox (rebuild, 2026-11-09):** every outbox row whose
   In-Reply-To is the Message-ID of an email in the chat, from any account, and whose own email is
   not one of the chat's emails yet, shows as
   the user's bubble at the bottom (`ChatUnsentReply.fetch`, one `ValueObservation` per open chat
   keyed by the chat's Message-ID set, `ChatUnsentReply.changes`): "Not sent" with the red mark,
   Retry and Delete when the row has failed (`retryOutboxMessage` and
   `deleteUnsentMessage`), "Sending" otherwise. Its text is the summary made at Send (the
   AI cache under the row's `sentMessageId` in its Sent folder), "Summarizing" until then. Once the
   provider takes the email the send stamps `sentAt`, then writes the optimistic Sent copy
   (`insertOptimisticSentHeader`) under the row's Message-ID, then may delete the row once the
   Sent append is done. The chat's list of emails is not observed (it reloads its emails on
   `.nseMergeDidCommit`; decision 9's observation, from 2026-11-15, reads only their summary
   state), so a sent row keeps its bubble until its copy is one of the chat's emails: when the copy
   is in the database (`ChatUnsentReply.filed`; superseded 2026-11-27, `filed` removed and the reload
   now follows the filing's move, see that amendment below) or a shown row leaves the outbox, the chat reloads
   its emails (`MessageDetailViewModel.reloadThread`), the copy's
   Message-ID joins the chat's set and the bubble ends, the copy showing as an ordinary email with
   "Sent" under it. A sent row without its Message-ID cannot be handed over and shows nothing. Ending
   the bubble at the `sentAt` write, as the rebuild first did, left neither on screen until the
   next merge signal; the screen tests now hand over with no merge signal posted.
   Undo or a discard deletes the row, and the bubble goes. Nothing
   is kept in memory: the in-memory entries and their progress, the Message-ID watch across
   accounts, the gone-row rule, the 24-hour prune (`sentReplyLifetime`) and
   `ComposeOutcome.sent(outboxId:)` are deleted; a sent compose card only empties the field
   (`composeEnded`). A reply sent outside the chat to one of its emails shows the same way. An
   email that joins the open chat (a Sent copy the provider filed under a Message-ID of its own has
   no summary from Send) asks for its summary like the open's newest (`noteMembers`); a draft that
   joins, from any account, never gets one: the queue refuses it (`chatSummaryAllowed`, decision 8,
   2026-11-15).
   *Amended 2026-11-15:* `noteMembers` no longer asks. A joining email changes the chat's member
   ids, which restarts the summary observation (decision 9), and its first value asks for the
   newest emails, the joining one first. The summary at Send (`SentEmailSummary`) and the
   Message-ID at the queue write are unchanged.
   *Amended 2026-11-25 (the text version in hand; simulator smoke):* a sent reply's text in the
   chat is a text version already in hand, and the summary at Send runs only when there is none.
   The compose card keeps the email a writer last put in it with the text version written with it
   (`ComposeView.writtenEmail`): the suggestion it opened with (the closed field's composition,
   `ReplyResult.textMessage`, or the AI Suggestion, the ghost's own text), a Recompute, or an edit
   of the card (a field edit such as "more formal", only when the edit returned one). Sent with
   exactly that body (`ComposeDraftGuards.sentTextVersion`), the text version travels with the send
   (`queueSend(textVersion:)`) and is written inside the queue write's own transaction
   (`SentEmailSummary.writeTextVersion`) into the same AI cache entry the summary takes (Sent folder
   plus Message-ID), blurb and text message alike, as `summarizeLocally` writes the demo account's:
   the Sending bubble shows it from its first value, never "Summarizing", the held ghost morphs into
   the same words, and the Sent copy restores it; no summary call is made. A body edited by hand,
   or a card with no text version (an agent's card opens on the body only), is summarized as
   before. Same gate as the summary (`mayRun`, or the demo account's own sends): with it closed
   nothing is written and the Sent copy is summarized as it arrives. An Undo carries the undone
   send's text version (`ReopenSnapshot.sentTextVersion`, read with the row before it is deleted),
   and the compose it reopens keeps it for the kept row's body, so a send again with the body
   unchanged needs no summary. Nothing new is stored: no column, table or migration. Accepted: the
   entry's blurb is the text version, so the other readers of a Sent copy's summary get the text
   version: a Device Sync peer's AI cache probe, the classic email screen's summary bubble, the Sent
   list's summary line and the agent's inbox read tool. Tests: `ChatUndoSendRoutingTests` 1h (the
   real card's Send, on the demo account so no request can reach a backend; Undo and send again),
   `ChatSendingBubbleTests.queueSendWritesTheTextVersionInHand`,
   `ComposeSuggestionPersistTests.sentTextVersionOnlyForTheWrittenBody`.
   *Amended 2026-11-26 (a Sent copy under the provider's own Message-ID; main #1554 merged in):*
   the send now writes its Sent row as the provider lists the copy it named (ADR-IOS-019 amendment
   2026-11-26), and Gmail gives that copy a Message-ID of its own, so on Gmail the four reads keyed
   by the row's `sentMessageId` missed the copy: the bubble never became `filed` and stayed beside
   the email until the row's cleanup, a new email's chat never became its thread
   (`ChatNewEmailSend`), and the Sent row showed "Summarizing" (the summary made at Send and the late
   summary are under the send's Message-ID). The send records the pair before it writes the row,
   only when the two differ (`SentCopyLink`, in memory for the run of the app: no column, table,
   query or registry row), and the reads look under the copy's Message-ID: `ChatUnsentReply.fetch`
   (`filed`, removed 2026-11-27, and the end of the bubble), `ChatNewEmailSend.sentCopy`, and `SentEmailSummary.write`'s
   waiting copies. The Sent row's restore reads the summary under the send's Message-ID
   (`MessageAICache.restoreIfCached(from:)`) and saves the entry under the copy's, so the summary
   lives with the email; the entry under the send's Message-ID is left to the orphaned-entry purge.
   Accepted: after a relaunch the pairs are gone, so a send killed between its Sent row and its
   cleanup keeps its bubble until the next drain removes the row (seconds after launch), as a send
   whose copy could not be read does. Tests: `ChatSendingBubbleTests` (both copy shapes):
   `summaryAtSendIsTheEmailsOwn`, `lateSummaryReachesTheSentCopy`, `sentReplyHandsOverToItsCopy`,
   `newEmailFollowFindsItsCopy`.
   *Amended 2026-11-27 (the bubble stays through the send's cleanup):* when the provider files the
   copy itself, the send's cleanup deletes the row milliseconds after the Sent copy is written, before
   the chat's reload shows the copy (a thread), or before the new email's chat has read the sent
   email's thread (decision 24): frames with none of the user's words, then the email. A bubble is now
   one pointer that moves (`ChatSendBubbles`, display state in both chats): its outbox item while the
   row waits and sends, then the Sent copy the send's filing names (`MailPointerMove.sent`, posted
   before the row can be deleted), then the server's copy that replaced it (`MailPointerMove.row`).
   A bubble the filing moved stays after its row has gone, reading "Sent" with no Undo, as the email
   that takes its place does, until the chat shows that email: in a thread, until the copy is one of
   the chat's rows (`MessageDetailViewModel.chatRows`, so a copy left out for another folder's copy
   counts), hidden in the same pass that shows the email, and never shown again after; in a new
   email's chat, until the chat is the sent email's thread. A row that goes with no move (Undo, a
   discard) ends its bubble at once, as before. An ended send is remembered by its outbox id for the
   life of the view, so a later read of its row never shows it again. The thread reads its emails
   again on the filing itself (the `.sent` move that moved one of its bubbles, after the bubble points
   at the copy) and when a shown row leaves the outbox. `ChatUnsentReply.filed`, the per-row
   `messageHeader` count that made the chat reload once the copy was in the database, is removed, and
   memory 021's exception for it with it: that reload could draw the copy before the move reached the
   bubble, beside a bubble still "Sending", and the words showed twice. No query, column, observation
   or registry row is added: the bubbles follow the moves every holder of an email already follows
   (`.mailPointersMoved`). A chat's send bubbles are display state and follow a move at once, also
   while the preview freeze holds the chat's reloads (the view model buffers its own moves and
   reloads, not the bubbles): the caption can turn "Sent" during a swipe, and a bubble is hidden only
   when the chat shows its own email, which no reload does while the freeze holds. Accepted: (1) a
   send with no Sent copy written (the move names no copy) stays "Sent" in a thread's chat until the
   chat closes; if the server's copy then arrives by sync while that chat is open, the words show
   twice for the chat's life. A new email's chat finds that copy in Sent by the send's Message-ID and
   ends the bubble at its swap to the thread. (2) A chat opened between the filing's post and the
   row's cleanup reads the row with no move to follow, as does a chat showing a send finished in an
   earlier run (`drainPendingSentAppends`, the outbox reconcile), which posts no move: the row's going
   ends its bubble and reloads the chat, and until the reload and the outbox observation catch up,
   frames can show none of the words, or twice (the copy beside the row's "Sending" bubble). (3) Two
   rare timing races, each recovered by closing and reopening the chat: the server's copy replacing
   the Sent copy while the chat's read after the filing is under way (tabmail-ios #1591), and the
   copy's replacement posted before the filing's move, which goes out after the copy's indexing
   (tabmail-ios #1592). Tests: `ChatSendBubblesTests` (the rule),
   `ChatSendingBubbleTests.sentReplyKeepsTheWordsOnScreen` and
   `ChatNewThreadScreenTests.realSendKeepsTheWordsOnScreen` (every frame through the real send shows
   the user's words, never twice), `ChatNewThreadScreenTests.filedSendKeepsTheWordsUntilTheThread`
   (a new email's chat keeps the "Sent" bubble from the filing until it is the sent email's thread,
   every frame showing the words once), `ChatSendingBubbleTests.copyAndItsMoveShowTheWordsOnce` (the
   copy in the database before, or after, the filing's move reaches the chat; the bubble stays ended
   once the email leaves the chat), `ChatSendingBubbleTests.sendingBubbleHandsOver` (the bubble goes
   as the email shows).
   *Amended 2026-11-27 (the user's own words kept apart; supersedes the 2026-11-25 amendment's "no
   summary call" and "no column", tabmail-ios #1619):* the text version in hand stood in for the
   email's summary, so a Sent copy sent with one never got the summary's to-dos and reminder. The
   text version is now the user's own words, kept apart from the summary in a column of its own on
   the header and in the AI cache, `userTextMessage` (`v118_addUserTextMessage`: nullable, no
   backfill, no index; read only from a row already fetched by its key). The queue write puts the
   words in the entry under the Sent folder and the Message-ID (`SentEmailSummary.writeTextVersion`)
   and writes no AI field; `queueSend` then asks for the summary at Send whether or not there are
   words, and a summary that returns after the Sent copy arrived lands on it through the existing
   catch-up (`SentEmailSummary.write`'s copies with no blurb). `MessageAICache.restoreIfCached`
   restores the words on their own, before any summary and never over a header's own, and no
   summary or reply write changes them (`MessageAICache.writeThrough`); they go with their cache
   entry. Only the chat's bubbles read them, before the summary's text message:
   `ChatThread.Item.textMessage` and `SentEmailSummary.texts(of:)` (the Sending bubble, a new
   email's chat). Nothing else does:
   the summary, to-dos and reminder are made and shown exactly as for any email, and every other
   reader of a Sent copy's summary, the list preview (`MessageSnapshot.preview`) among them, reads
   the summary; the chat's "Report a concern" sends the summaries' text messages, never the words
   (`ChatThread.Item.summaryTextMessage`, `ChatUnsentReply.summaryTextMessage`). `queueSend` reads
   the gate (`SentEmailSummary.mayRun`) once, at the queue write, and both the words and the summary
   follow that one answer. An Undo keeps only the user's words (`SentEmailSummary.textVersion(of:)` for
   `ReopenSnapshot.sentTextVersion`), never the summary's text message, so a send again never takes
   an AI text as the user's. A duplicate merge carries the words to its survivor with the other AI
   fields (`SyncEngine.canonicalizeLocalRows`); the pre-sync reclaim, which matches Inbox rows only,
   does not, since the words are kept only under the Sent folder's key. The 2026-11-25 Accepted item
   (other readers of a Sent copy's summary get the text version as its blurb) no longer holds for new
   sends. Earlier sends whose text version stood in as their summary keep it; nothing converts them.
   A Gmail copy that a sync stored before the send's own filing write takes the words when the send
   files it: the filing write's existing-row branch restores from the send's Message-ID as its insert
   does (`AccountManager.insertOptimisticSentHeader`, tabmail-ios #1628).
   Accepted (P4): a Gmail copy whose read right after the send failed (tabmail-ios #1629) does not
   get the words, and its bubble shows the summary's text message.
   Tests: `ChatSendingBubbleTests.ownWordsKeepTheSummarysTodosAndReminder` (both copy shapes; a
   summary that lands before or after the copy arrives puts its to-dos and reminder on the copy, a
   failed one leaves the words, the chat shows the words on the copy throughout, and a copy a sync
   stores again under its own Message-ID gets them all back), `ChatSendingBubbleTests.copyASyncStoredFirstGetsTheWords`
   (both copy shapes), `ChatSendingBubbleTests.sendingBubbleKeepsTheUserWords`,
   `ChatSendingBubbleTests.newEmailKeepsTheUserWords`,
   `ChatSendingBubbleTests.queueSendWritesTheTextVersionInHand`,
   `ChatSendingBubbleTests.queueSendDecidesOnce` (the chat view turned off, or on, while the queue
   write is held at its outbox insert), `ChatSendingBubbleTests.reportSendsTheSummariesOfTheChatsSends`
   (from rows the real paths wrote; the inbox preview stays the summary),
   `ChatAISummariesNoticeHostedTests.reportSendsSummariesNotTheUsersWords`,
   `ChatUndoSendTests.undoKeepsOnlyTheUsersWords`, `AITextMessageStorageTests` (v118 as nullable TEXT
   with no default, an upgrade from v117, the cache write-through, the restore),
   `FolderIsFollowedMigrationTests` (v118 pending on a released install),
   `HeaderCanonicalizeTests.userWordsCarryToTheSurvivor`, `ChatUndoSendRoutingTests` 1h.
   *Amended 2026-12-21 (tabmail-ios #1632):* only the Sent copy holds the words, so a note to self
   shown by its Inbox copy (the copy the thread's read kept, or the one the chat was opened on)
   showed its own summary's text message. A bubble whose copy has no words takes them from another
   copy of the same email (`ChatThread.Item.userWords`, by `copyKey`, from the copies the thread's
   read left out, `MessageDetailViewModel.threadCopies`); the copy shown, the row the chat acts on
   and the summary "Report a concern" sends are unchanged.
   Tests: `ChatThreadTests.wordsFromAnotherCopy` and the wiring check in `ChatThreadTests.chatViewUsesCopyKey`.
   **Undo on the Sending bubble (tabmail-ios #986, 2026-11-21):** a reply sent from a compose the
   chat opened offers its Undo on its Sending bubble ("Sending · Undo", the seconds left under it)
   instead of the undo-send toast, which is not shown for it. Who offers a send's Undo
   (`PendingSendService.UndoOwner`) is decided once, at Send, from what was read as the operation
   started, never from what is on screen later: the chat view setting read at the Send tap; the
   screen the compose was opened on (`ComposeView.openedOn`, given by that screen as the compose
   opens: `ComposeScreen.chat` for the chat view's AI Suggestion, the agent's compose cards it opens
   and its Forward); and whether the send has an In-Reply-To, by which the chat finds its bubble
   (`PendingSendService.sendHasBubbleUndo`). Every other send keeps the toast: a new email, and a
   reply from a compose opened anywhere else (the Drafts list, the inbox, an email screen, the
   compose an Undo reopens), whose screen shows no bubble; such a reply still shows in its chat as a
   Sending bubble, without Undo. Both presenters count down to one deadline,
   `OutboxCancellationPolicy.undoDeadline` (the row's durable `holdUntil` less the claim buffer), with
   no timer or time of their own, and both Undos take one path (`PendingSendService.undoAndReopen`,
   then RootView's `UndoReopenPresenter`), so a confirmed Undo returns the message to Drafts and
   reopens its compose the same way from either. A toast that stops showing a send still in its
   window hands its Undo to the bubble (`releaseToast`); a send not made in this run of the app (a
   relaunch) has its Undo on the bubble only. A chat in the Search sheet closes the sheet once an
   Undo's outcome is known, so RootView alone presents the reopen or the "Couldn't undo" notice.
   *Amended 2026-11-21:* the first rule read only the setting and the In-Reply-To, so a reply opened
   from the Drafts list, or sent again from the compose an Undo reopened, put its Undo on a bubble
   that no screen showed; the screen the compose was opened on now decides as well.
   *Amended 2026-11-22:* an agent's card can name an email of another thread, whose send shows only
   in that thread's chat; recorded as `.chat`, it had no visible Undo from the chat that opened it.
   A chat now records itself only for a compose whose target is one of its own emails, by the same
   rule that finds a bubble's chat (`ChatUnsentReply.answers`, through
   `ChatThreadView.composeScreen`), decided as the compose opens; any other keeps the toast.
   It is judged on the In-Reply-To the send's outbox row will carry (`ThreadUtils.outgoingInReplyTo`,
   the value `outgoingThreadHeaders` gives the send), not on the target's stored Message-ID: a
   Message-ID written with spaces inside its brackets matched the chat at open but not the row the
   chat looks for after Send, which lost the Undo. Every way of sending (Send, Send with the shown
   suggestion, the Empty Body alert's Send Anyway) reads the setting in one place
   (`ComposeView.startSend`). RootView's toast is its own presenter (`PendingSendToastPresenter`),
   so a test draws it over the real chat and counts the Undos on screen.
   *Amended 2026-11-22 (later):* the origin is the compose's state, set once as it opens
   (`ComposeView.openedOn`): a chat builds its cover's compose again whenever it redraws, and with
   a plain input a merge of threads while the compose was open could change the origin it had
   opened with. The bubble's redraw schedule (`ChatUndoSendSchedule`) makes its instants one at a
   time, once a second until the fill's window and every frame inside it: a queued row's hold can lie
   far ahead of a clock set back, and a schedule laid out in memory at 30 frames a second up to it
   could exhaust the app's memory. The sequence closes with `Date.distantFuture` after the deadline:
   the mounted bubble's TimelineView was seen not to redraw at its schedule's last date, so ending on
   the deadline left it offering Undo past it. The agent's cards open through their one presenter on every
   host (`AgentToolRouter.ComposeRequest.composeView(account:openedOn:onOutcome:)`): the chat gives
   it its `composeScreen(answering:)` for the card's email, the inbox and the email's screen give
   none, and a new email records none.
   *Amended 2026-11-24 (#978):* a new email's chat records itself (`ComposeScreen.newEmailChat`)
   for its own card, whose send it shows as its bubble, found by the card's draft rather than an
   In-Reply-To; that send's Undo is on the bubble with the chat view on, and the compose it reopens
   opens over that chat (decision 24, *The compose card and its Send*). Tests:
   `ChatUndoSendTests`, `ChatUndoSendRoutingTests` (the real Send of each kind of compose; the
   agent's cards, the AI Suggestion and the toolbar Forward from the mounted chat with the toast
   over it, one Undo on screen, checked on the hold Send gave the email; a compose built again with
   another origin), `UndoSendReturnsToDraftsTests` (the return to Drafts from the toast and from
   the bubble).
   *Amended 2026-11-27 (an Undo made in Search, tabmail-ios #1463):* the compose a bubble's Undo
   reopens records the bubble's screen, so its send again keeps the bubble. But a bubble's Undo made
   in a chat in the Search sheet closes the sheet for its outcome, and the compose reopens at
   RootView with no chat under it: its send again put its Undo on a bubble no screen showed, so it
   had none. A reopen now records the bubble's screen only when the chat modal on top presents the
   outcome over itself (a new email's chat), or none is open; under the Search sheet it records
   none, and the send again keeps the toast (`PendingSendService.chatModalOpened(_:closesForOutcome:)`,
   `reopenStaysOverTheUndo`). Never two Undos for one send, and never none. Test:
   `ChatUndoSendRoutingTests.searchReopenedComposeHasTheToast`.
   *Amended 2026-12-27 (a send that has to wait, #2327):* in place of "Sending" the bubble says why, with the
   same line as its row in the Outbox (`OutboxWait.line`, drawn by `OutboxWaitLine` in both, so the two can't
   say different things): its mail server asked to try again later, in the server's words as plain text, or its
   account waits for a sign-in. VoiceOver reads the line once, as a stop of its own after the bubble, like
   "Sending", "Not sent" and "Sent". Tried again, it reads "Sending" by itself; an email the send already filed
   reads "Sent" whatever its row said last. No query, nothing stored. Tests: `OutboxWaitingTests.theChatSaysWhy`,
   `ChatSendingBubbleTests.waitingLineKeepsTheChatAtItsEnd`.
   **Superseded by the rebuild (2026-11-09), kept for history:**
   **The Sending bubble follows its queued email (decided 2026-11-07):** a reply sent from
   the chat (the ready AI Reply, or an agent compose) reports its queued email's outbox row
   (`ComposeOutcome.sent(outboxId:)`), and `ChatSentReplies` follows that row and the email's AI
   cache entry with one GRDB observation. The bubble shows from the queue write, Undo window
   included: "Summarizing" until the email's summary is made, then that summary, even while still
   sending; under it the grey caption every own email has, "Sending", then "Sent" once the provider
   took it (`sentAt`). Undo or a discard deletes the unsent row and the bubble with it; a filed row
   (sent, then appended to Sent) keeps the bubble, "Sent", until the email itself, by its own
   Message-ID, is in the chat (`isInChat`, `settle`), or until no email of its account carries that
   Message-ID any more, or after `sentReplyLifetime`. Found 2026-11-07: Outlook files
   its own copy under a Message-ID of its own and the Sent sync then drops our optimistic copy, so
   with no chat on screen at that moment the bubble stayed under its own email for up to a day and
   held the user's turn; `ChatSentReplies` now follows a filed row's Message-ID and ends the bubble
   when no email carries it. Ending it at filing instead was tried and rejected: the chat reloads
   its emails only after the Sent sync commits, so the bubble would vanish a moment before the
   email shows. The summary is
   made at Send (`SentEmailSummary`, chat view on and AI allowed only): the outbox row gets its
   Message-ID at the queue write (`persistQueuedSend`; the claim keeps it and the send uses it),
   the summary is written to the AI cache under the Sent folder and that Message-ID, and the
   optimistic Sent copy (`insertOptimisticSentHeader`) and every synced copy restore it, so the
   email's own bubble shows the same summary with no second bubble. A copy that arrived before the
   summary returned takes it when it does. The reason: the words typed in the chat are not
   guaranteed to be the summary, so a real summary of the final email is the simpler, correct
   source. Outlook does not keep our Message-ID, so its server copy is summarized as it arrives;
   offline the bubble stays "Sending". **A send that failed for good (decided 2026-11-07):** it reads
   "Not sent", with a red exclamation mark beside the bubble as in Messages; touch and hold offers
   Retry and Delete (`ChatUnsentReply.retry` / `delete`) for the same outbox row, so no new state: Retry
   is the Outbox's own (`AccountManager.retryOutboxMessage`), queues that row again and the bubble follows
   it back to "Sending". Delete (`AccountManager.deleteUnsentMessage`, amended 2026-12-25) removes the row,
   the bubble with it, and in the same write the draft the send kept, which otherwise came back in Drafts;
   an uploaded draft's server copy goes through the queued draft removal, as with compose's Discard: final on
   Gmail and IMAP, recoverable for a while in Outlook. Only this Delete does that: Undo Send and the Outbox's swipe keep the draft. A draft edited since the Send stays, and so does
   an uploaded one whose address can't be proved. VoiceOver reaches both as the mark's named actions. The
   words are kept nowhere; nothing new is persisted (ADR-004).
   Tests: `ChatSendingBubbleTests` (`failedSendRetryAndDelete` drives the hosted chat's own actions;
   `bubbleEndsWhateverIdTheProviderFilesUnder` sends through a provider that files its own
   Message-ID and one that keeps ours; `summaryAtSendGate` turns each input of the gate off).
   **Superseded by the above (2026-11-07), kept for history:**
   *The Sent bubble before its email arrives:* a reply sent from the chat (the ready AI Reply,
   or an agent compose asked for in the field) is kept in memory (`ChatSentReplies`, keyed by the
   account and the replied-to Message-ID) and shown as the user's words in a pending Sent bubble at
   the bottom until an own email answering that Message-ID, dated no earlier than the send minus
   `ChatViewLayout.sentReplyDateSlack`, is in the chat (`settle`), or after `sentReplyLifetime`.
   The words never go on an email: an email shows only its own text message, "Summarizing" until
   then. Found 2026-11-07: the date match had put a chat reply's words on a different
   reply sent elsewhere to the same email; nothing proves which email is which send, so the match
   now only ends the pending bubble. Decided 2026-11-07, with the summary-at-Send
   decision: the arrived email reads "Summarizing" for the few seconds until its summary, instead of
   the user's words. Nothing is persisted (ADR-004).
   **Product choices of the reply field, decided 2026-11-08:** the chat-view pill drops today's Reply
   and Archive menus (swipes are decision 12, Forward and recipients decision 11); the field-to-sheet
   change has no morph animation yet; the sheet is not sized to its content; a request that only
   acts (archive, label) opens the sheet with the agent's answer.
   **The paperclip in every chat's reply field (amendment 2026-11-22).** Every chat's reply field,
   not only a new email's (decision 24), shows the paperclip at the end of its text, inside the
   field, so the row's mic, text and Send keep their places (`ChatReplyField.paperclip`,
   `ChatPaperclipButton`): Photos, Camera or Files. It shows once the chat knows to whom the reply
   goes: the thread has loaded, and every email's account and its folders are read, so a
   pick never opens a card for the wrong people. The pick checks it again as it lands, since an
   email can join while the picker is open: if the chat no longer knows, no card opens. The AI
   Suggestion waits for the same test. A read of the context that fails is not a loaded context and
   replaces nothing on screen (a chat reopened in the same view starts with its own, and reads again), so the user's own address is never taken for another person's
   (`ChatThreadContext.load`, 2026-12-23, #1241). A pick opens the reply's compose card with it
   attached, through the presenter the ghost's tap uses
   (`ChatReadyReply(attaching:to:onlyTo:shown:accounts:)`), read as the pick lands
   (`ChatThreadView.attachPicked`), as a send from the field is: on the newest email, to whom the
   field's reply goes (Reply All with the suggestion's
   envelope, `ChatReplyCompose.suggestionEnvelope`, or a plain reply to only the people chosen in
   Reply to, `ChatReplyCompose.onlyTo`), with the AI Suggestion the chat shows in its box and no
   other. So the box is empty while the reply goes only to some of the people (the suggestion was
   written for everyone), on the user's turn and while the agent writes; every ready-reply card (the
   ghost's tap and the paperclip's) passes `ComposeView.offersStoredSuggestion` false, so it never
   reads the email's stored suggestion itself. Each card saves to a draft of its own (`Draft.separateReplyKey`), so it opens and
   overwrites no other reply draft. That key is new with each card, so the card reads no draft (a
   failed read lost the pick until 2026-12-23, #1240). It adds the pick as it opens, after the
   fields' starting state is recorded (`ComposeView.attachmentPick`, `addAttachmentPick`), through its
   own Photos, Camera and Files steps: a photo still loading holds Send (ADR-IOS-074), a photo or
   file that cannot be read is reported, and Close asks before losing the pick. The library's
   photos load through the step the card's own Photos button uses (`ComposeView.addPickedPhotos`,
   item by item with `DraftAttachmentImport.providedItem`). The card opens only once the picker has
   closed (`ChatThreadView.openPendingAttachCard`, from each picker's `onDismiss`): UIKit refuses a
   presentation while the chat is still closing the picker. A pick a picker reports after its
   `onDismiss` (the Files picker can close itself first) opens the card at once, since nothing is
   closing any more (`paperclipPickerOpen`). So Photos and Files are UIKit pickers a
   sheet presents (`PhotoLibraryPickerView`, `FilePickerView`), as the camera's is
   (`CameraPickerView`); the SwiftUI `photosPicker` and `fileImporter` tell only that a pick landed,
   not when their picker has gone. The field's words stay as they are; a sent card clears "Replying
   only to" (decision 11). The tutorial's mail actions keep the paperclip off. Tests:
   `ChatReplyAttachTests` (the card's value, its wiring, the pickers, and a camera photo and a
   library photo through the hosted chat for Reply All and for a reply to only some of the people;
   the real Files picker reporting before and after it closes, `hostedFilesPicker`; the photo
   library and Files pickers closed without a pick, `hostedPickerClosedWithoutPick`),
   `DraftAttachmentImportTests` (the library item's loading).

11. **Who gets the reply, and Forward (amendment 2026-11-05).** The
   reply is a Reply All to the newest email's people by default (`ChatReplyTarget.replyAll`).
   Tapping the header's names opens "Reply to" (`ChatReplyToSheet`; untitled since ios#1890, decision 24): the newest email's people, all
   ticked; untick someone or add someone (today's contact search, or a typed address; never the
   user). Done with everyone ticked and nobody added stays Reply All (`ChatReplyTarget.chosen`);
   anything else replies only to the ticked people, shown as a gray "Replying only to" line of chips
   above the field (two names, then "+N"; tap for everyone). Nothing forks: the header stays the
   whole group. The chosen people become the compose card's To (Cc empty) for a reply asked for in
   the field. With recipients changed, Send on the unchanged AI Reply goes to the agent, so the
   email is written again for the people chosen (`route(recipientsChanged:)`), and the agent's
   message names them (`agentMessage(onlyTo:)`). A sent reply, or a new newest email, returns to
   Reply All. Forward is the chat's top-right button: today's forward compose for the newest email.
   **Replied only to:** an email that left out someone already in the chat (on an earlier
   email) carries who it went to (`ChatThread.Item.repliedOnlyTo`, `OnlyTo`): a gray
   "(replied only to you, David Kim +1)" after the sender's name, or "You (replied only to …)" above
   the user's own bubble; tap for the full list (`ChatPeopleList`). The user is one person whichever
   address an email used. VoiceOver reads it (`ChatBubbleView.accessibilityText`).
   *Amended 2026-11-26:* a one-to-one chat (`ChatThread.isGroup` false: the header shows one person)
   carries it on no bubble, so it shows plain bubbles with no name line, as decided for one-to-one
   chats on 2026-11-04. The label counts everyone ever on an email, while `isGroup` counts the newest
   email's Reply All people and the senders. So a thread whose first email went to two addresses, and
   that only one of them answered, showed one person in the header and still put "(replied only to …)"
   and a name line over the later bubbles. Group chats keep the label unchanged (mock R3). The reply
   field's "Replying only to" line is a separate rule, unchanged. Test:
   `ChatThreadTests.oneToOneCarriesNoOnly`.
   *Amended 2026-11-27 (the user's own addresses):* Reply All leaves out every address of the user's,
   so an email that went only to their own addresses (a note to self, a forward to another of their
   accounts) showed nobody in the header, and a reply from the chat went to nobody. The chat's one
   Reply All builder (`ChatThread.replyAllAudience`, under `ChatReplyCompose.suggestionEnvelope`) now gives such
   an email its own To and Cc addresses, by role, when its Reply All holds nobody; the header reads
   the same builder (`ChatThreadView.thread`), so the header's people and the reply's audience stay
   one list. Those addresses show as ordinary people: the account's name when it has one, else the
   address, with initials from the part before the @. An email with anyone else on its Reply All is
   unchanged (the user's addresses stay hidden), and the user's own addresses never make a chat a
   group. The rule is per email, as the builder is: a thread whose newest email is such a note shows
   its addresses even when earlier emails had others. The inbox's and the email screen's Reply All
   (`buildReplyAllRecipients`) are unchanged. Tests: `ChatThreadTests.ownAddressesOnly`,
   `ownAddressesHiddenBesideOthers`, `headerIsTheReply`.
   *Amended 2026-11-27 (later; the agent's reply tool, and a copy received at another own account,
   tabmail-ios #1614):* "unchanged" above holds for the Reply All button outside the chat only. The
   agent's reply tool (`EmailReplyTool.reply`) builds its card's envelope with the same
   `ChatReplyCompose.suggestionEnvelope`, on every screen, so its card for an email that went only to
   the user's own addresses now opens with those addresses in To where it opened with none. The To
   shows on the card before Send, and a change from the reply tool keeps it
   only while the change adds nobody else: a change that adds anyone who is not one of the user's
   addresses (the reply tool's `add_recipients`, `add_cc` or `add_bcc`; an entry that names no
   sendable address counts, as someone the user still has to name) applies to the email's Reply All without them, which is nobody, so the card opens to the
   people added alone and never shows the user's other addresses to them, as it did before this
   fallback. It stays a Reply All. An address of the user's that the change itself adds stays, and
   people the user chose in Reply to stay as chosen. One step applies the reply tool's change
   (`ChatReplyCompose.applying`, tabmail-ios #1627). *Amended 2026-12-09 (decision 10):* the
   field's Send changes no recipient, so its card keeps the user's own addresses as they are. An edit on the card
   itself (`ComposeView.applyInlineEdit`), or typing, changes the fields as they show, the user's
   addresses among them in plain view. (Reworded 2026-11-27; it read "The To shows on the card
   before Send and only the user's own mailboxes are involved, so it is kept.", which stops holding
   once someone else is added.) Tests: `EmailReplyToolTests.ownOnlyFallbackWithAChange`,
   `ChatFieldComposeTests.ownOnlyKeepsItsAudience` (*was* `ownOnlyFallbackWithTheWordsChange`
   until 2026-12-09).
   (`ComposeView.suggestionEditTarget` reads the envelope too, but such an email has no AI
   Suggestion: the AI Reply skips self-sent mail.) A copy one of the user's accounts sent to another,
   opened where it was received (a forward from A, received at B), went from B to B alone: the
   fallback read only To and Cc. It now puts the email's own reply target (Reply-To, else From)
   first when that is an address of the user's other than the holding account's
   (`MessageHeader.accountId`), so the reply from B goes to A, then B; a Sent copy, held by the
   account it came from, is unchanged. Test: `ChatThreadTests.receivedOwnCopyAnswersItsSender`
   (header == envelope; the Sent copy unchanged).
   *Amended 2026-11-28 (adding the user's own address):* "never the user" above is withdrawn. In
   Reply to, and in a new email's Add recipient (below), an address of the user's that they type or
   pick is added and ticked like anyone's (`ChatReplyToChoice.add(_:name:)`), so a note to self can
   be started and a reply can copy one of their own accounts; the sheet refused it silently before
   (Return and Done did nothing), which a simulator smoke test of 2026-11-28 found. This is an explicit
   add, so the own-only rule above does not touch it: that rule drops only own addresses that came
   from the email's Reply All when a change adds someone else, and people chosen in Reply to stay as
   chosen. Recent still lists only other people (`ChatRecentPeople`). Tests:
   `ChatNewThreadTests.addRecipientAddsOwnAddress`, `ChatReplyFieldTests.replyToChoice`,
   `ChatNewThreadScreenTests.pickedPeople` (typed into the real sheet).
   **Product choices of who gets the reply, decided 2026-11-08:** an email that only adds someone new is
   not "only" (the new person joins the chat's people), and an email is never "only" for someone who
   joined after it; a new newest email resets the choice to Reply All; with recipients chosen the
   agent's own recipient changes are replaced by the chosen people on the compose card.
   **Reply All is recorded as the reply goes (2026-11-15):** the ready AI Reply and a reply asked
   for in the field open compose as Reply All (`ComposeView.isReplyAll`, which the send records on
   the original) exactly when nobody is chosen in Reply to; with people chosen they open as a plain
   reply to only them, with no Cc or Bcc. A reply the agent writes in the open sheet keeps the
   agent's recipients and opens as Reply All only when the agent opened it as one and those
   recipients are the whole Reply All audience. One helper decides the kind and the recipients
   together (`ChatReplyCompose.make`), once, as the card opens, so a newer email resetting the
   choice does not change an open card. Before this, the ready AI Reply always went to everyone and
   neither card opened as Reply All. Tests: `ChatReplyFieldTests` (`readyReplyToEveryoneIsReplyAll`,
   `readyReplyToChosenIsPlainReply`, `agentReplyFromTheFieldFollowsTheTarget`,
   `agentReplyFromTheSheetKeepsItsRecipients`).
   **Reply All only to the whole audience (2026-11-16):** a chat reply records Reply All only when
   its recipients (To, Cc and Bcc, compared case-insensitively) equal the full Reply All audience.
   This now holds for a reply the agent writes from the field with nobody chosen too: it keeps the
   agent's recipients, and when the agent left someone out or added someone it opens as a plain
   reply. Before this, such a reply opened as Reply All whatever the agent's recipients were.
   `ChatReplyCompose.make` checks the audience once for every agent reply. Test:
   `ChatReplyFieldTests.agentReplyFromTheFieldIsReplyAllOnlyToTheWholeAudience`. (History: the
   containment rule of 2026-11-16 below replaces this equal-audience rule.)
   **Reply All when the recipients contain the whole audience (2026-11-16, current):** a chat reply
   records Reply All when its recipients (To, Cc and Bcc, compared case-insensitively) contain
   everyone in the full Reply All audience, whether or not the agent added people. This matches what
   Outlook's own apps record; the kind drives the Outlook last-verb marker on the original. A reply
   that drops anyone in the audience stays a plain reply; from the open sheet the agent must also have
   opened it as a Reply All, as before. Before this, a reply the agent widened was a plain reply.
   `ChatReplyCompose.make` checks containment once for every agent reply (since decision 18,
   `ChatReplyCompose.with`; `make` is gone). Tests:
   `ChatReplyFieldTests.agentReplyThatAddsPeopleIsStillReplyAll`,
   `agentReplyFromTheFieldFollowsTheTarget`, `agentReplyFromTheSheetKeepsItsRecipients`.
   *Amended 2026-11-22:* containment is judged by mailbox address, read as compose reads its
   fields (`RecipientEntry`). A `"Name" <address>` recipient counts as its address, compared
   case-insensitively, wherever it appears (To, Cc, Bcc or several of them). An audience entry with
   no sendable address counts as its text. Before this, whole strings were compared, so a recipient
   kept with its name (#1039) did not match the same bare address. Tests:
   `ChatReplyFieldTests.agentReplyThatMovesSomeoneToCcByNameIsStillReplyAll`,
   `agentReplyAudienceIsComparedAsComposeReadsIt`.
   **Who a field reply is for travels with its request (2026-11-16, current):** whether a reply was
   asked for in the field, and who was chosen in Reply to, are read once, as the field's send
   starts, and travel with the request (`ChatFieldReply`: `ToolInvocation.fieldReply`, stamped on
   the `ComposeRequest` by the reply tool only for a reply to the email the field replies to). The
   agent's compose card is read from its request alone (`ChatReplyCompose.make(agent:)`; since
   decision 18, the reply tool's start envelope, `ChatReplyCompose.suggestionEnvelope` or
   `onlyTo`, through `ChatReplyCompose.with`, and one presenter): with
   people chosen when it was sent, a plain reply to only them; otherwise the agent's recipients,
   under the containment rule above. The chat that shows the card decides nothing from its own state
   at that moment. Before this, the chat replaced any agent reply's recipients with its current
   choice whenever its sheet was closed as the card arrived, so a reply asked for in the open sheet
   whose sheet closed while the card waited, or a reply about another chat's email delivered to this
   chat, went only to this chat's chosen people. Tests: `ChatReplyComposeOriginTests` (a held real
   reply, the chat opened and its Reply to chosen through the sheet: `panelClosedBeforeDelivery`,
   `requestFromAnotherChat`, `fieldRequestAboutAnotherEmail`, `fieldRequestUsesItsCapturedChoice`,
   `fieldRequestToEveryoneKeepsItsRecipients`).
   *Amended 2026-11-16:* a recovered send keeps its origin and choice. The field's send is read once
   as it starts (`ChatFieldSend`: the email, the people chosen, whether the email takes replies).
   A turn cut off in transit keeps its `ChatFieldReply` beside its checkpoint
   (`ChatPillState.Session.pendingResume`, in memory only), and the resumed turn's tools get it.
   Retry after a failed send re-sends the send as it was (`Session.lastFailedSend`): from the
   field, with the same email and choice, or from the sheet; it never reads the field again. Before
   this, a resumed turn lost the field's request, so its compose card took the agent's recipients
   instead of the people chosen, and Retry re-read the field (its current choice, or a sheet send when the sheet was open). Tests:
   `ChatReplyRecoveryTests` (connection lost then resumed, and a server failure then Retry, the
   choice changed in between).
   **The words of a reply to the people chosen are written for them (2026-11-22, tabmail-ios#1175):**
   the email's stored AI Suggestion (`MessageHeader.suggestion`) was written for its whole Reply
   All audience, so a reply narrowed in the field never takes it. With a request, the reply tool
   writes for the narrowed draft (`start`, ADR-IOS-053 amendment 3). With neither a request nor a
   body from the agent, its words are written for the people chosen as Thunderbird's `email_reply`
   writes every reply, for the draft's recipients: the same compose edit, with an empty request
   (`EmailReplyTool`, `onlyToChosen`). If writing fails, with or without a request, the card opens
   with the agent's own body when it gave one, else with no words; never the stored suggestion. The card never reads it either: the one presenter
   (`ComposeRequest.composeView`) sets `ComposeView.onlyToChosen` from the request's field choice,
   and `ComposeDraftGuards.suggestionToShow` then skips the row's suggestion. Recompute on that card
   writes for the card's people and From account as the tool writes (`ComposeView.recomputedReplyForChosen`:
   the compose edit with an empty draft and request, in the card's identity-checked context,
   `composeEditContextForRequest`) and stores nothing. An edit of its suggestion is never stored as
   the email's, for the card's whole life: the card's edit decision (`ComposeView.suggestionEdit`,
   given the card's `onlyToChosen`) names no email to store over, also after the card's recipients
   go back to everyone. Value equality cannot stand in for that: a Device Sync reply (a body, no
   text message or change command) can hold the very words written for the people chosen, and the
   one writer's compare (`MessageHeader.replaceSuggestion(with:ifStill:)`) would then pass. A reply
   with nobody chosen, from the sheet or another screen, or about another email or another account's
   copy is unchanged. The compose prompt's "primarily to the last sender"
   is tabmail-backend#213. Before this, a narrowed reply with no request opened on the stored
   suggestion ("Hi all", names of people left out), a failed writing fell back to it, and Recompute
   wrote for everyone and stored the result. Tests: `EmailReplyWordsTests`,
   `ComposeSuggestionPersistTests.cardShowsTheTappedSuggestionNotTheRowsLaterReply`,
   `ComposeSuggestionPersistTests.cardEditUsesTheCardsOwnInputs`,
   `ComposeRecipientWiringTests.recomputeControlRunsTheRecompute`.

12. **Swipes in the chat (amendment 2026-11-05).** Swiping left
   anywhere between the header and the field slides the whole chat to reveal Trash, then Archive at
   the edge, so a full swipe archives; swiping right on a bubble reveals "Unread from here"
   (this email and every newer one become unread, never the user's own) or, on an unread bubble,
   "Read up to here" (this email and every older one become read), and Move for the whole chat
   as well. The Unread line then marks the emails unread (`ChatSwipe.unreadIds`). One reveal
   is open at a time (`ChatSwipeReveal`, `openId`); the pan starts only on a horizontal motion
   toward its buttons (`ChatHorizontalPan`), so vertical scrolling stays the scroll view's.
   Only a drag the user finished acts: one the system cancels or fails (a call, a system
   gesture) closes the reveal and runs nothing, however far it went (`ChatHorizontalPan.finished`,
   `ChatSwipe.settle(finished:)`; review, 2026-11-05).
   *Amended 2026-12-21 (ios#1235):* a finger held still `ChatViewLayout.flickRest` or longer before it
   lifts lets go at rest, so the swipe settles by its distance alone: UIKit's pan reports at its end
   the speed of the finger's last move however long it then held still, and a quick, short swipe
   held before the lift still flicked open (measured in `ChatSwipeUITests`). One rule for every chat
   pan, the swipes, the card's swipe to close and the field's drag up (`ChatRestingPan`,
   `ChatHorizontalPan.letGo` in `ChatHorizontalPan.deliver`). Tests: `ChatSwipeTests.heldSwipeLetsGoAtRest`,
   the `ChatSwipeUITests` quick, short drag pairs.
   *Amended 2026-11-16 (the user-interaction freeze rule):* from the moment a swipe's pan begins
   until it has let go and settled (`ChatViewLayout.swipeSettleHold`: the spring, then the rule's
   200ms cooldown), data that lands waits: the pan drives the app's one freeze, `PreviewFreezeGate`,
   whose readers keep what lands and apply it on release (`ChatSwipeHold`, through
   `ChatHorizontalPan.handle`). A cancelled or failed pan releases the same way, and a reveal that
   goes away mid-drag releases at once. Several swipes hold it together; a preview that froze first
   keeps it. Tests: `ChatThreadViewLifecycleTests.swipeHoldsTheFreezeUntilSettled`,
   `summaryWaitsForTheSwipe` (a real summary write under a held pan, with a no-swipe control),
   `teardownLetsGo`.
   *Amended 2026-11-16:* the hold keeps state only for swipes that hold the finger or still settle:
   each settle has its own token, and an id leaves once it settles, is taken again, or lets go at
   once (every bubble that leaves the screen lets go of its id), so the state stays bounded and a
   reused id's newer swipe is never released by an earlier settle. Before, a counter per id grew
   with every bubble ever shown. Test: `swipeHoldKeepsNoStateOnceSettled`.
   VoiceOver reaches every button as a named action. *Amended 2026-11-16:* a bubble's own buttons
   and the chat's ("Archive chat", "Trash chat") are actions of the bubble itself
   (`ChatBubbleView.actions`), not of its whole row: actions on a row of several elements made
   VoiceOver read the bubble between its own attachment chips. Tests: `chipsStopAtTheCap`,
   `chatSwipeWiring`.
   *Amended 2026-11-18 (the back swipe, as Mail does it):* iOS 26 goes back on a rightward drag
   anywhere on the screen, so a bubble's swipe popped the chat. One owner, `ChatSwipeOpen`, holds
   what is open (one reveal and its frame). With nothing open, a reveal's pan takes a drag toward
   its buttons, except that a rightward drag from the screen's left edge
   (`ChatViewLayout.backSwipeEdgeWidth`) is the back swipe's (`ChatSwipe.takesDrag`); both back
   swipes wait for the pans. While a reveal is open only it takes sideways drags on itself, either
   way (further open, a full swipe, or shut), and its buttons stay tappable. Any sideways drag or
   tap anywhere else (another bubble, empty space, the reply field, the header, the navigation bar,
   the screen's edge) only closes it, through one closer, `ChatSwipeCloser`, which owns a pan and a
   tap on the navigation controller's own view (not a view over the chat, so VoiceOver and every
   control see the chat as before). A vertical drag while a swipe is open, anywhere (on the open
   reveal too), both scrolls the chat and closes the open swipe, as in Mail. The closer takes a
   touch only while something is open; a sideways drag is the open reveal's only inside its frame,
   a tap only on its buttons (a tap on a bubble while anything is open only closes), and only
   between the header and the reply field, so the header, the reply field and the navigation bar
   are never the open reveal's, though the chat's scroll view runs under them. Every frame and the
   touch are measured in one space by construction: the chat's named coordinate space
   (`ChatSwipeOpen.space`), which the closer's anchor fills and reads the touch in. The screen's
   recognizers on that touch wait for the closer (the bubbles' taps and swipes, the reply field,
   the bar's buttons, both back swipes); the scroll views' pans run alongside its drag, which is
   how a vertical drag also scrolls; and the window's own recognizers run alongside it too, so the
   window-level keyboard-dismiss tap (`dismissKeyboardOnTap`) drops the keyboard on the same tap
   that closes a swipe: the keyboard rule holds with no exception, through its one dismiss path
   (review, 2026-11-18). *Amended 2026-11-19:* the dismiss tap's own delegate also runs it alongside
   every recognizer (`KeyboardDismissView`), because a SwiftUI gesture on the tapped bubble shut it out
   at touch down before the closer could; test: `testOpenActionsTapOnAnotherBubbleClosesAndDropsTheKeyboard`.
   The screen-edge back swipe is off while something is open. The next drag
   goes back. A closing drag or tap holds the interaction freeze like any swipe, and lets go when
   the system cancels or fails it or the closer is torn down. A swipe runs alone (no
   simultaneous recognizer), so a swipe never also opens the bubble's card. An open reveal whose
   view leaves the chat (its email moved away by a sync) is no longer open, so the next swipe works
   (ios#1004). Tests: `ChatSwipeUITests` (real drags: the four open states, the edge, close then
   back, the reply field, the header and the navigation bar with a bubble or the chat open, a tap
   on the reply field, on Forward and on a bubble, the open bubble's own Move, the chat inside a
   presented sheet and opened from a mailbox through a collapsed split view's
   `PushedMessageDestination`, left drags, a vertical drag that scrolls and closes, a closing tap
   that drops the keyboard, the email leaving), `nothingOpen`, `onlyTheOpenRevealTakesDrags`,
   `openState`, `openRevealOnlyWhereATouchReachesIt`,
   `closerTakesOnlyTouchesOutsideTheOpenReveal`, `closerTakesEveryDragButTheOpenRevealsOwn`,
   `closerBeatsOnlyTheScreensRecognizers`, `closerCoversTheWholeScreen`,
   `backSwipesWaitForTheRule`, `closingHoldsTheFreeze`.
   Archive, Trash and Move act on every email the
   chat shows, wherever it is filed ("always the whole thread", 2026-11-04), except the user's sent
   copies and drafts, which stay in their folders, and emails already at the destination
   (`MessageDetailViewModel.archiveChat` / `deleteChat` / `moveChat`), and close the chat as closing
   the email does today. **Amended in review (2026-11-06):** they first took only
   the opened email's folder, which left the chat's archived and filed emails behind. One Undo puts
   each email back in its own folder: `UndoableAction` keeps one command per source folder and epoch,
   because `AccountManager.undoMove` moves a command back to one source; this also fixes Undo of an
   inbox thread whose emails sat in different folders. They are ONE action each: the detail view model's
   `archiveMessages` / `deleteMessages` / `moveMessages` push one undo entry and queue one move for
   every email (`recordMove`, one `enqueueMove` closure with the read op before the move); the
   single-email `archiveMessage` / `deleteMessage` / `moveMessage` are now the one-email case of
   these. Grouping a move by account and building its one undo entry is one shared helper
   (`UndoableAction.byAccount`, `UndoableAction.move`; rebuild 2026-11-09), used by the
   chat here and by the inbox's thread actions. `setRead` sets each email's read state through today's gesture intent. In the inbox, Read
   on a collapsed chat reads every email in it when the chat view is on (`ChatSwipe.inboxReadIds`,
   as opening it does); Unread stays on the newest email.
   *Amended 2026-12-06 (ios#1772):* one email delivered twice to the inbox, to two of the user's
   addresses, is shown once (one chat, one thread row, one email screen) and is read or unread
   together, with the chat view on or off. A read or unread swipe on an inbox row, collapsed or a
   row of an expanded thread, toggles the row's email and its copies in the row's group that are in
   the row's state (`ChatSwipe.inboxToggleIds`); Read on a collapsed chat with the chat view on
   still reads all of it (`inboxReadIds`). The email screen's Read/Unread and a thread card's toggle
   set the email's copies the thread loaded to the same state (`MessageDetailViewModel.setCopiesRead`),
   and its open reads the opened email's copies as the thread loads them (`noteOpenedCopies`, from
   `MessageDetailView`'s `.onChange(of: threadCopies ids, initial: true)`). A copy carries the
   email's Message-ID, which picks only among rows already loaded (ADR-IOS-068 D4); each is changed
   by its own row, and an email without a Message-ID has no copies. The notification's Mark Read,
   the triage list (each copy is its own row there) and the tag actions are unchanged. Tests:
   `ChatSwipeTests.inboxToggle`, `ChatSwipeTests.inboxReadWiring`, `EmailViewCopiesTests`.
   *Amended 2026-12-25 (ios#2042):* the open chat and the email screen read an email once, when it
   first shows, and remember it by its row's id (`ChatThreadView.seenIds`,
   `MessageDetailViewModel.notedOpenedCopyIds`). Those ids, and the chat's Unread line, follow a posted
   move to the row's new id (`MailPointerMoves`, posted once the new id is stored). Before, an email set
   to Unread was read again, here and on the server, when the server confirmed an earlier move of it. An
   email no posted move names is new to the screen, and is read as usual. Tests:
   `UnreadStaysAfterAMoveFinishesTests`.
   *Amended 2026-12-25 (ios#1021):* what the user taps wins over the automatic mark. A screen (the chat,
   the email screen) that marks an email read because it shows it (`markReadOnOpenIfNeeded`,
   `markReadAsShown`) leaves alone an email that the user set to Unread since the screen was opened, in a
   list, on a screen, or by an Undo from its tap on (the Undo on the notice of an assistant's change: once
   its move back has succeeded), and a copy of it, also one that loads or arrives later. `UserUnread` keeps the order of those taps in memory, as a running number and an entry per
   email, which follows a posted move. A Read tapped
   later, and opening the email anew, read it. Expanding a card is a tap and still reads. Tests:
   `UnreadWinsOverMarkOnOpenTests`.
   **Product choices of the swipes:** Unread from here skips the user's own emails. Decided
   2026-11-15. A bubble has no full swipe: this follows the 2026-11-04 swipe rules.
   *Amended 2026-11-25 (simulator check of the whole branch):* a bubble has a full swipe, which
   replaces the earlier "a bubble has no full swipe" (decided at that check). A long
   right swipe opened the buttons and stopped there (`allowsFullSwipe: false`, and the clamp held the
   drag at the buttons' width), so it never ran the read action and read as broken beside the left
   swipe's full Archive. The read action is the right swipe's edge button, so a full right swipe runs
   Unread from here or Read up to here. Both swipes show the full-swipe point: past it the edge
   button's round icon grows (`ChatViewLayout.swipeFullIconScale`, spring
   `swipeFullIconSpringResponse`), and the system haptic (`.sensoryFeedback(.impact)`) fires once as
   the drag crosses it; a full swipe that runs its button fires `.success`. The hint and the let-go
   read one rule (`ChatSwipe.isPastFull`, which `settle` uses). The clip that keeps the buttons inside
   the revealed width leaves room above and below for the grown icon, and the frame an open reveal
   owns for taps stays the buttons' row, so a tap above or below them still only closes. The swipe stays custom: SwiftUI's
   `.swipeActions` exist only on `List` rows. A label stays on one line, shrinking to
   `ChatViewLayout.swipeLabelMinScale`, and the round buttons are top-aligned in one row: "Unread
   from here" wrapped onto two lines and lifted its button above Move's. Tests:
   `ChatSwipeTests.fullSwipeHintMatchesTheLetGo`, `fullSwipeFeelWiring`, `bubbleSwipeWiring`;
   `ChatSwipeUITests.testFullRightSwipeOnABubbleRunsUnreadFromHere`,
   `testOwnActionsOpenTapJustAboveTheButtonsOnlyCloses`.
   *Amended 2026-12-04 (phone check: the growth was too subtle):* the grown icon is larger and pops on an
   under-damped spring (scale, response and damping in config). The room the clip leaves above and
   below is sized from the spring's peak (`ChatSwipeReveal.iconPeakScale`), not its target, so the
   clip never flattens the icon as it pops. Past the full-swipe point the edge button's label fades
   out on the same spring, because the grown circle reaches over it, and fades back when the drag
   backs off. Test: `ChatSwipeTests.grownIconFitsAtItsPeak` (checks the peak against a simulated
   spring, the button's width and the room).
   **Decided 2026-11-06:** a whole-chat action leaves the user's sent copies and
   drafts where they are (a draft must stay in Drafts to stay editable; on Gmail a sent copy is the
   same email as its other labels).
   *Amended 2026-11-15:* the button that moves the chat to Trash says "Trash", the inbox
   row's word, on screen and as its VoiceOver action ("Trash chat"); it first said "Delete", as the
   mock did.
   *Amended 2026-11-15:* a whole-chat Archive, Trash or Move acts on every row the chat loaded
   (`MessageDetailViewModel.chatRows`: the opened email, the thread's emails and their copies in
   other folders and accounts, decision 9), each by its own id through the same one move and one
   undo entry, so no copy of a chat email is left in an Inbox. Sent copies and drafts are still
   left where they are, per copy. The action set is that snapshot, never a lookup by Message-ID at
   action or drain time (ADR-IOS-068 D4): a copy the thread did not load (Spam), or one that arrived
   after the chat loaded, is not moved. Test: `ChatCopiesTests.wholeChatActionMovesEveryCopy`.
   *Amended 2026-11-15:* which rows of that snapshot each action takes is decided per row from its
   folder (`MessageDetailViewModel.ChatMoveSource`). Archive takes the Inbox copies (role `.inbox`, in
   every account). Move takes the copies in the folder the chat was opened from: a system folder by
   its role, in every account; a user folder, a Gmail label included, by its own folder id. Trash
   takes every row. Sent copies, drafts and rows already at the destination are still left where
   they are. A copy filed or labeled elsewhere therefore stays where it is: on Gmail, archiving the
   Inbox copy removes only the INBOX label, so the message keeps its other labels; on IMAP and
   Outlook a filed copy is a separate message and stays in its folder. This replaces "every row the
   chat loaded" above for Archive and Move. The role only decides which rows qualify; each row is
   still moved by its own id (ADR-IOS-068 D4 and clause 6), and nothing above `EmailProvider`
   checks the provider. A chat with no Inbox copy (opened from a label, Archive or search) offers
   no Archive: no swipe button, no "Archive chat" VoiceOver action, and no full swipe
   (`MessageDetailViewModel.chatHasInboxCopy`, `ChatSwipeReveal(allowsFullSwipe:)`), so the gesture
   that archives elsewhere never trashes there. *Amended 2026-12-07 (ios#1815):* the chat's body
   reads that answer on every render, so it is stored: the folder roles are read off the main
   thread whenever the folders of the chat's rows change, and the Archive offer can follow the rows
   by a moment (pinned by `ChatThreadViewLifecycleTests.renderReadsNoDatabase`). The actions return the ids they moved, and the
   list behind is told to hide the opened row only if it moved (`ChatThreadView.dismissChat`):
   archiving a chat opened on a label leaves that row in the label's list. Tests:
   `ChatCopiesTests.wholeChatArchiveLeavesFiledCopies`, `chatWithNoInboxCopyOffersNoArchive`,
   `archiveFromALabelKeepsTheListRow`, `wholeChatActionMovesEveryCopy`;
   `MessageDetailThreadActionTests.moveChatTakesTheOpenedFolder`, `archiveChatAcrossFolders`.
   *Amended 2026-11-16:* the roles are read once for the action (`lookupFolderRoles`) and fail
   closed. A row whose folder role cannot be read (no Folder row) may be a sent copy or a draft, so
   it stays where it is; if the read fails, nothing moves. A Move opened from a folder whose role
   cannot be read moves nothing, since that folder is not known to be a user folder. Before, an
   unknown role passed the sent and draft check, so Trash took such a row, and an unknown opened
   folder was moved as a user folder. Tests: `MessageDetailThreadActionTests.unknownRoleFailsClosed`,
   `systemFoldersByRoleAcrossAccounts`, `sameNamedFolderInAnotherAccountStays`.
   *Amended 2026-11-21:* the snapshot fixes which rows an action takes and their folder; it is not
   the source of the action tag that Undo restores. One read when the action starts takes the folder
   roles and the stored rows together (`MessageDetailViewModel.lookupChatRows`, which replaces
   `lookupFolderRoles` for the actions; a failed read still moves nothing). An email the store does
   not hold yet (a notification opened it while its row is still staged) is taken from the staged
   rows, with the projection the move's resolver uses (`AccountManager.stagedHeadersForAction`).
   `lookupChatRows` reads the staged rows before the store, and a stored row wins, so an email the
   merge stores and unstages during that read is in one of them. The move's own resolver
   (`AccountManager.resolveHeadersForAction`, which takes the same staged projection and serves
   every action) takes the staged rows before the store as well as after it (#1149, #2227); a stored
   row wins, then the newer staged one. An email that was staged before the read and is in neither
   place after it was stored in between, or a mailbox reset threw it out; each write refuses the
   second kind itself, by the folder's reset and numbering, and a tag stays with the email's own
   Message-ID. Tests: `ActionOnAnEmailBeingStoredTests`. A row neither stored nor staged is not
   taken, since there is no row to move or restore. Each moved row's undo entry records its folder as the chat holds it
   (the visible location is the undo source) and its action tag and sort order as read, with a
   pending tag change on top (`AccountManager.overlayAdjustedSnapshot(_:in:)`). The overlay snapshot
   is taken before the rows are read, so a pending tag whose write lands and whose overlay entry
   retires during the read is in one of them; both come before the action's own overlay writes.
   The rule is the same for every row: the opened email, the shown emails and the hidden copies.
   Before, the tag came from the chat's rows, which can hold an older tag (a row change waits for
   its display turn or for a freeze to end, a writer posts no per-row change, and a hidden copy is
   never refreshed), so Undo wrote the older tag back. Hidden copies are still not refreshed on a
   row change: no writer that posts a per-row change moves a row to another folder (they write AI
   fields, tags, read, flag or replied state), so a copy's folder stays as the thread load read it,
   and the next load reads it again. The notification merge's timing is unchanged (ADR-IOS-047: the
   first pass stores the header without AI fields, the second pass writes the tag, and its
   `queueSetTagPendingOp` creates the tag's local queue record, settled locally, not a provider
   write), and Undo writes its recorded pair as before (`AccountManager.undoMove`). So an action
   between the two passes records the stored "no tag": an Undo before the second pass ends tagged
   when that pass runs, and an Undo after it brings the email back untagged until the AI tags it
   again (tabmail-ios #1153: Undo to refill a missing tag from the AI cache, as every other move
   into the Inbox does; #1154: the second pass can tag a row archived between the passes, cleared
   by the next sync). Tests (`MessageDetailThreadActionTests`): `archiveUndoKeepsTheLatestTag`,
   `archiveDuringASwipeRecordsTheLatestTag`, `archiveWhileARefreshWaitsRecordsTheLatestTag`,
   `archiveAfterAnUnpostedTagWriteRecordsTheStoredTag`, `archiveRecordsAPendingTagChange`,
   `archiveRecordsAPendingTagClear`, `archiveRecordsAPendingNoneTag`,
   `archiveRecordsATagThatLandsDuringItsRead`, `trashAndMoveRecordTheStoredTagOnEveryRow`,
   `trashAndMoveRecordTheStoredTagOnFiledRows`, `archiveRecordsTheFolderTheChatHolds`,
   `archiveTakesAStagedOpener`, `archiveTakesTheStoredRowOverItsStagedCopy`,
   `archiveTakesAStoredRowWithNoTagOverItsTaggedStagedCopy`, `resolverTakesStoredAndStagedRowsInTheOrderAsked`,
   `archiveLeavesOutARowNoLongerStored`, `unreadableRowsMoveNothing`,
   `archiveRecordsTheStoredTagInEveryAccount`. Related, not changed here: a manual tag write after
   a mailbox reset between its resolve and its write (tabmail-ios #1150).
   *Amended 2026-11-15:* "Unread from here" and "Read up to here" change, with each email they
   target, its copies from the same snapshot (`MessageDetailViewModel.setRead`: the
   `threadCopies` rows that `excludeCopies` left out under that email's Message-ID), each by its
   own id, as the open reads them (decision 9). A copy the thread did not load keeps its state
   (ADR-IOS-068 D4). Test: `ChatCopiesTests.readSwipesChangeEveryCopy`.
   *Amended 2026-11-24 (simulator smoke):* every chat swipe, both ways, did nothing on the
   simulator while the inbox's list swipes worked; a finger's drag did work (the swipe UI tests
   passed on the same code). A UIKit pan takes no scrolls unless told to, and a list's swipe
   actions take a trackpad's two-finger swipe, so the swipes' pan now takes a trackpad's swipe and
   a mouse's scroll wheel as well as a drag (`ChatHorizontalPan.makePan`, `allowedScrollTypesMask`).
   A scroll has no touch, so it never starts at the screen's edge: the pan forgets where its last
   touch came down once each drag, tap or scroll is over (`ChatHorizontalPan.Recognizer.reset`,
   `Coordinator.gestureEnded`). The touch count at the begin decision cannot tell a scroll from a
   drag, since UIKit can decide a quick drag's start once its touch has lifted (the swipe UI run
   2026-11-25 took edge drags as bubble swipes that way). The closer's pan takes scrolls only while something is open, so a scroll
   elsewhere closes it as a drag does, and with nothing open no swipe waits for it to decline one
   (`ChatSwipeCloser.Coordinator.takesScrolls`). Tests (`ChatSwipeTests`): `swipesTakeScrolls`,
   `scrollNeverStartsAtTheEdge`, `closerTakesScrollsOnlyWhileOpen`; a trackpad's swipe itself
   cannot be made by a UI test on an iPhone simulator, so the simulator check is by hand.

13. **The tutorial in the chat view (amendment 2026-11-05).** A
   tutorial run teaches the view it starts in: with Chat View on and AI not opted out
   (`TutorialCoordinator.chatViewOnForTutorial`), `start` snapshots `teachesChat = true` and the run
   keeps it whatever the setting does meanwhile; with Chat View off or AI opted out the run is today's,
   unchanged. `ChatViewConfig.opensInChat` follows the run (`tutorialRunning ? tutorialTeachesChat :
   …`), so a chat-view run's emails open as chats and today's run keeps today's view. Part 2 opens
   Priya's email as a chat with everyone on the thread (the demo seeds Sam Lee's earlier email in the
   same thread, and Jordan's trip thread with the user's own Sent reply; every seeded email has its
   text message, every seeded AI Reply its reply text message). The reply field holds the AI Reply,
   prefilled and read-only (`TutorialChatInputBar` with the "AI Reply" label, `FieldMove.sendReadyReply`);
   Send opens today's compose, whose draft-chat edit is "Make it shorter", so the Sent bubble stays a
   yes (`TutorialChatScript.shorterReply`). After it is sent, the same field asks "Save my reply as a
   template." (`FieldMove.ask(.saveReplyAsTemplate)`, "Saving template" for a moment), which shows the
   real Create card for "Event RSVP: yes"; the inbox chat offers no template prompt in this run. Part 3
   asks the flights question in the inbox chat as today; the email reference opens Jordan's chat at his
   email, where the step's card says so (`chatShowsCard`). A last step (`Step.chatViewSwitch`, after
   the recap's Finish) shows TabMail Settings' Chat View switch, ringed, in a sheet
   (`TutorialChatViewSwitchSheet`, `ChatViewToggleRow`, shared with Settings); flipping it switches for
   real, and only the card's Finish closes it. The welcome and recap screens name the chat view's reply
   and the switch. Inside the chat, Forward, Reply to, Move, the read swipes, Archive and Trash ask the
   tutorial first (`admits(.other)`), as every mail action does in the tutorial. Outside the tutorial:
   the inbox's Reply tag opens the email's chat when the chat view is on (`executeTaggedAction`
   `.reply`), and an email opened from a chat's email reference highlights its referenced text as a
   message opened from the agent does (`PushedMessageDestination`, `highlightsMessage: true`).
   **Product choices of the tutorial (decided 2026-11-05):** today's
   tutorial still runs with Chat View off or AI opted out; the switch step is a sheet holding only the
   switch; the edit is "Make it shorter"; the template is "Event RSVP: yes"; compose keeps its Use
   Suggestion step; no attachment chip is seeded for the agenda; the Reply tag opens the chat in
   general, not only in the tutorial.
   *Amended 2026-11-22:* the tour reads only the opt-out (`TutorialCoordinator.chatViewOnForTutorial`,
   with Chat View on), not the AI choice, so a tour started before the AI choice teaches the chat
   view. It is a scripted demo that sends no AI request and touches no mail of the user's. While a
   run is active, four things follow the run's `teachesChat` through one gate,
   `ChatViewConfig.followingTutorial`: which view opens (`opensInChat`), the summary at Send
   (`SentEmailSummary.mayRun`, through `opensInChat`), the inbox rows
   (`MessageRowView.chatViewActive`) and the Enable Chat View switch (`ChatViewToggleRow`). Outside
   a run they follow the live setting. The tour never records an AI choice. Tests:
   `TutorialChatViewRunTests` (`runBeforeTheAIChoice`, `openBeforeTheAIChoice`,
   `classicRunStaysClassic`, `summaryAtSendFollowsTheRun`).
   *Amended 2026-11-25 (one tutorial; the panel teaches the agent and templates):* there is one
   tutorial, and it runs in the chat view whatever the Chat View setting or Opt Out of AI says;
   today's tutorial is deleted (`teachesChat`, `chatViewOnForTutorial`, the `.message` card host and
   the message view's card). `ChatViewConfig.followingTutorial(live, tutorialRunning:)` is
   `tutorialRunning || live`, so during a run every open, the summary at Send, the inbox rows and the
   switch follow the chat view, and outside a run the live setting. The welcome and the finish screen
   are the chat view's only (the finish lists four things to try: a tag, the AI Suggestion, the drag
   up to ask TabMail, the switch in Settings), and every run ends at the switch step. Part 2: the
   practice reply is sent from compose after "Make it shorter" (`TutorialCoordinator.editPrompt`,
   `TutorialChatScript.editedReply`), as before. Then, in Priya's chat, the card says the field writes
   to Priya and the hint in the field says "Drag up to ask TabMail" (`FieldMove.dragUp`,
   `DynamicIslandChat.tutorialDragHint`); the field holds no words and sends nothing in the tutorial,
   and the drag (or VoiceOver's "Show TabMail chat") opens the panel only at that step. The open
   panel shows the step's card above its input (`TutorialCoachHost.chatPanel`, `ChatReplyField.tutorialPanelCard`)
   and the request "Save this as my template." in its input (`TutorialCoordinator.panelPrompt`,
   `ChatPrompt.saveReplyAsTemplate`); its Send goes to the scripted agent as the inbox chat's prompts
   do (`sendTutorialPrompt`, `sendAgentChat(_:script:replacing:)`), sets `templateAsked`, and shows the real
   Create card; the panel's card then explains templates. After Create the card says where templates
   live (TabMail Settings, Reply Templates) with See template and Next; Next closes the panel and the
   chat. The inbox chat's close ring is the inbox chat's only. Why: the chat view's field writes the
   reply and only the panel asks TabMail (decision 10, 2026-11-25), so the tutorial teaches that move
   and that templates exist. The wording may still change at the simulator check. Tests:
   `TutorialChatViewRunTests.chatViewRun` (with the setting on and off), `runWhateverTheSetting`
   (with Chat View off or AI opted out, replacing the today's-run test),
   `runWithChatViewOffShowsTheChatView` (replacing `classicRunStaysClassic`),
   `summaryAtSendFollowsTheRun`, `replyIsReadyOnFirstRunAndRedo` (the panel opened by its VoiceOver
   action, its Send tapped); `TutorialChatViewContentTests` (`fieldMoves`, `panelAndInboxChatPrompts`,
   `dragHint`, `chatCards`, `welcomeAndRecap`); `TutorialChatViewWiringTests.fieldAndPanelWiring`;
   `ChatReplyFieldTests` (the drag's `opensPanel`); `ChatThreadContextTests.opensInChat`.

   *Amended 2026-11-25 (simulator check of the whole branch):* the panel's card is no longer above its
   input. It sits at the panel's top, directly under the email card ("Re: ... / sender"), so it never
   covers the conversation or the Create card's buttons; this holds for both panel cards (the request,
   then Create). And compose's practice reply has a new stage after "Make it shorter": the card says
   that Send sends the AI Suggestion as it is and asks for a tap on Send, which in the tutorial sends
   nothing, opens no undo window and turns the page (`TutorialCoordinator.practiceSendIsNoOp`,
   `sendAsIsTapped`); the next card asks for Use Suggestion, an edit by hand if wanted, then Send, the
   practice send as before. Use Suggestion is locked until that tap. Part 2 stays "2 of 3"; Skip works
   from every stage. Detail in ADR-IOS-038's amendment of the same day. Tests:
   `TutorialTests.composeFollowsTheSuggestion` (the stage order), `skipFromTheSendAsIsStageResetsIt`,
   `TutorialChatViewWiringTests.composeSendAsIsWiring` and the placement check in `fieldAndPanelWiring`.
   *Amended 2026-12-05 (the Reply tag starts the reply):* the inbox's Reply tag (an inbox row's tag, an
   expanded thread's row tag, the triage row's stripe, all one `executeTaggedAction` `.reply`) does what
   opening the chat and tapping its AI Suggestion does: the chat opens, and once the suggestion shows,
   its compose card opens through the ghost's own tap (`openSuggestion`), with no second path. The open
   carries the request (`MailNavigationView.replyStartId`, beside the selection, `startsReply`), and
   `ChatReplyStart` takes it at most once. It ends unfired when the selection changes, the chat leaves
   the screen, something comes up over the chat (read each time the request is read, so a sheet
   still up when the chat lands ends it too; on iPad the list's own sheet and a compose or preview
   up anywhere count, as for the contact pill), the user sends their own words from the field, or
   the chat's newest email changes before the suggestion is ready. The selection rule is the
   notification highlight's (`MessageDetailViewModel.keptAfterSelecting`, one helper for both).
   With no suggestion (the user's own email, signed out, the AI failed) the chat stays as it
   opened. In the tutorial, the Reply tag on Priya's email goes straight to the review card, past
   the chat's "Tap the AI Suggestion" coach card; the review card's own coaching shows as after
   the tap (the step stays `replyToPriya`, and the tutorial's gate stays inside `openSuggestion`). The chat's email card keeps its tag chips, and its Reply tag does the same from
   inside the chat: the card closes, and once it has closed (the sheet's `onDismiss`, `cardClosed`) the
   chat starts its own request under the same rules (`MessageDetailView.onChatReplyTag`); the compose
   card never races the closing sheet. The card's bottom bar Reply / Reply All / Forward menu is
   unchanged. Tests: `ChatReplyStartTests`, `InboxReplyTagTests`.
   *Amended 2026-12-05 (ios#1756, the request survives the phone's second build):* "the chat leaves
   the screen" is read from the open, not from the chat's `onDisappear`. On iPhone, for a
   Reply-tag open, the collapsed split view builds the chat, sends it a disappear and builds it
   again for the same open (ADR-IOS-054, amendment 2026-12-05); ending the request there left the
   chat built again with none. The chat's disappear now only marks it off screen (so it never fires there) (superseded 2026-12-06, ios#1780: the chat is on screen as the navigation's slot says, `ChatNavigationSlot`, ADR-IOS-054), and the
   inbox tag's request ends when the open ends it: any selection change, going back included
   (`keptAfterSelecting`), or a screen pushed over the chat (`pagesOverEmail`,
   `pushedMessageId` and `pushedShowsAccount` clear `replyStartId`); the chat drops a pending request when `startsReply`
   turns false. The email card's Reply tag asks from a chat already on screen and has no open
   behind it, so leaving the chat still ends that request.

14. **One TabMail chat per thread (amendment 2026-11-16).** An email's TabMail chat belongs to its
   thread, with the chat view on or off. Decided 2026-11-16: "per-mail chat sessions now should be
   per-thread chat sessions, which is fine even when chat view is off", with "a simple migration +
   going forward identity using threads not individual messages".
   - **Identity.** The session key is `thread:<accountId>:<threadId>` (`ChatThreadKey`), the thread id
     being the one the inbox groups by: `computedThreadId`, or the header id when it is empty. A demo
     keeps its `demo:` scope (`DemoModeStore.scopedSessionId`). The in-process session
     (`ChatPillState.session(for:)`) is keyed by the bare thread key; the agent dot on an inbox row
     (`MessageRowBackgroundModifier`), the row glow and the agent toast (`AgentToastDestination.thread`,
     which opens the thread's newest email, `ChatThreadKey.newestMessageId`) read the same key. The
     per-email key `msg:<accountId>:<stableId>`, `ActiveAgentTracker.messageStableId`,
     `isMessageWorking`, `ChatStore.isMessageInInbox` and `InboxView.resolveMessageIdByStableId` are
     deleted.
   - **The newest email is the context, everywhere.** Decided 2026-11-16: "for the chat in the chat
     view, it is ALWAYS regarding the most recent email in context", and for the email screen's Chat
     pill: "the context email that gets sent in the request still should be the most latest email ...
     in the thread ... since that's most useful. And even if that changes due to timing issues, that's
     fine and not a problem. Since it will just be as if we were interrupted mid-discussion and the
     next message will be properly contexted. The message on top should thus be the most recent
     message." So every request, from the chat view or from the email screen's pill while an older
     email is on screen, names the thread's newest email (`MessageDetailViewModel.chatNewest`: the
     chat view's `ChatThread.newest` rule, drafts left out, latest by date then id), and its turns are
     written under that email's current thread key. The pill's top card shows the newest email. A
     request already running when a newer email lands finishes with the context it was sent with;
     nothing else is done about it. The email screen keeps the email the user picked
     (`chatContextMessage`) for its own bottom-bar actions. The chat view's panel card is unchanged.
     *Amended 2026-11-16:* the newest email is the context in the chat view only. The email
     screen's Chat pill is about the email that is open, as before the thread chat: its requests
     name that email (`chatContextMessage`, else the screen's email), its top card shows it, and its
     turns are written under that email's current thread key, so the thread's chat is still one
     chat, read whole by `ThreadChatReader`. `MessageDetailViewModel.chatNewest` is deleted. Tests:
     `ThreadChatTests.emailScreenUsesTheOpenEmail`, `chatViewUsesTheNewestEmail`.
   - **One reader** (`ThreadChatReader`), for what the pill shows and for the history a request sends,
     on both surfaces. Its keys are the own key of the email the chat is about (the chat view's
     newest, the email screen's open one, 2026-11-16) and those of every other email of the
     thread on the device (`ThreadDetection.related`, every account, copies included), so a copy in
     another account or two threads a newer email joins read as one chat with no re-keying. It merges
     their turns by time (a stable k-way merge, so a session's own order is kept), shows each key's
     live confirmation card in place (the card stays in the session that raised it, where its request
     is waiting), and sends the newest turns within `ChatStore.maxExchanges` exchanges and
     `maxExchanges * charsPerExchange` characters. An inbox chat still sends its own session's turns.
     The re-send and rewind menu acts on the shown session's own turns only.
   - **Email pills stay resolvable.** The `ChatIdTranslator` mapping is global and a move remaps it
     (`ChatIdTranslator.remapRealId`, called by the move's effects in `AccountManagerOperationEffects`), so every `[Email](N)` in a merged chat, whichever email's chat it
     was written in, still resolves. The per-email remap on open is deleted: the translator already
     follows moves, and a merged chat has no single email to remap to.
   - **Clearing old chats** (`ChatStore.evictMessageDetailSessions`) counts threads: a thread chat is
     kept, uncounted, while any email of its account and thread is in the Inbox
     (`ChatStore.isThreadInInbox`, `ChatThreadKey.memberSQL`, one index search). A leftover `msg:`
     chat (one the migration found no email for) has no Inbox email and is counted and cleared as it
     was before. Inbox chats
     (`inboxSessionScopeSQL`, which keeps `thread:` and leftover `msg:` keys out) and compose chats are
     unchanged.
   - **Migration `v107_rekeyChatSessionsByThread`.** One set-based statement per turn table
     (`chatTurn`, `chatHistory`, `AppDatabase.rekeyChatSessionsByThreadSQL`) moves every `msg:` and
     `demo:msg:` session to its email's thread key, finding the email as the app found it
     (`MessageHeader.stableId`: a UID `messageId` with a Message-ID by the Message-ID, otherwise by
     `messageId`; account-scoped; Inbox copy first, then lowest id). Two emails of one thread end
     under one key in time order. A chat whose email is not on the device keeps its key and stays as
     it was; no cap is added. Turn ids do not change, so memory index entries (`memory_meta`) still
     name their turns. Each email lookup is a hinted index search (`messageHeader_rfc822MessageId`,
     `messageHeader_accountId_messageId`), with or without planner statistics.
   - **No write changes a thread id under a chat; a fence keeps it so (2026-11-16).** The one write
     of `computedThreadId` to an existing email is the fragment merge
     (`ThreadUtils.runFragmentMergeOnce`), and its only caller is `v54`, which runs before `v107`
     creates thread keys, so it never strands a chat and no chat-moving code exists.
     `ThreadIdWriteFenceTests` fails any caller of the merge other than a migration registered
     before v107, and any other write of `computedThreadId` to an existing row (a migration from
     v107 on included); its message says the new caller must move the thread chats to their new key.
   - **Tests:** `ThreadChatTests` (a card raised for an earlier email answered after a newer one
     lands, also across accounts; a newer email's question carries the earlier exchange; the email
     screen on an older email shows the thread's chat with the open email's card and context
     (`emailScreenUsesTheOpenEmail`), the chat view the newest email's (`chatViewUsesTheNewestEmail`); two joined
     threads; the upgrade; eviction keeps a thread with an Inbox email; inbox chats unchanged; through
     the pill's Send and the production reader, the history of a chat stored under two keys,
     interleaved and over the budget by turns and by characters, is in time order with equal times
     the newest email's key first and keeps the newest turns that fit,
     `historyAcrossKeysIsChronologicalAndBudgeted`; a live card keeps its place, `liveCardKeepsItsPlace`),
     `ThreadIdWriteFenceTests` (the fragment merge's callers and the write sites of
     `computedThreadId`, with planted violations),
     `ThreadChatKeyTests` (key round trip, reader keys, merge, budget, migration key equals the runtime
     key, migration plan and time, thread-in-Inbox plan, toast).

**Release order:** an iOS build at protocol 2.0.0 must not reach users before the backend change
(its protocol 2.0.0 JSON shape) is deployed to production: an older backend sends 2.0.0 the labelled text, which this
parser does not read.

**Tests:** `AISummaryParsingTests`, `AISummaryResponseTests`, `AIReplyParseTests`, `AIReplyTests`
(parsers and `ReplyResult`); `AICachePurgeTests` (the orphan purge, driven for real, including
`legacyEntryWithoutMessageIdPurged`, `entryKeptOnlyByItsOwnAccount`, `maintenanceRunsThePurge` and `clockOffWallClockEnds`, the clock behind and ahead of the wall clock);
`ComposeSuggestionPersistTests.editClearsReplyTextMessage`; the migration and merge tests;
`AITextMessageCallerTests` (the queue's summary and reply jobs, a failed reply asked again and the next
one stored (`queueReplyFailureRecovers`), the "no content" summary clearing the text message
(`noContentClearsTextMessage`, `confirmedEmptyClearsTextMessage`), the opened-email direct path in full and
reply-only, a peer result through both, a whole queue job adopting a peer's action while keeping this
device's summary and reply text messages (`queuePeerActionKeepsLocalPairs`), compose's recompute
(`ComposeView.recomputedReply`) and its refusal to store on a replacement email at the same address
(`composeRecomputeReplacedEmail`), a filtered recompute and one from the snippet
(`composeRecomputeFiltered`, `composeRecomputeFromSnippet`), and the extension's request, each through its real producer and a
fake backend or peer); `AITextMessageStorageTests.upgradeKeepsResults` (a v94 database with results,
upgraded) and `legacyEntriesSurviveUpgradeAndPurge` (the purge keeps only the entries v106 filled; including v106 filling the Message-ID that a peer's
probe then finds); `RFC822IdentityMergeGuardTests.preSyncInboxReclaimCarriesTextMessages`;
`NSESummaryTextMessageCarryTests` (the staging writes, `NSEStagingDB.open(path:)` upgrading an older
file, the extension bundle's protocol version, a later push whose only change is the text message,
including to none (`sameSummaryNewTextMessage`), the merge's second stage creating a header the first
stage could not and caching its result with the text message (`secondStageCachesTextMessage`), a merged
cache entry kept through the orphan grace (`mergedCacheEntryGetsTheGrace`), and a push through `NotificationService.didReceive`
staging the text message, via `NotificationService.stagingPathOverride`).
Decision 8: `ChatSummaryQueueTests` (including a chat offer made while its ordinary twin is in flight, just after it ended, or when it runs again, and the foreground pass's walk, two-sided on the chat view; the walk leaving drafts out of its window (`walkLeavesDraftsOut`), looking a thread up once (`walkLooksEachThreadUpOnce`, statements counted) and losing no email to that (`walkLosesNoEmailOfAThread`); the draft gate for every caller (`draftGateRefusesEveryCaller`)); `ChatSummaryExecutionTests` (the own-email field, two-sided; the executor refusing an ordinary summary outside the Inbox, with an Inbox control, and a chat summary of a draft, with a Sent control (`chatSummaryRefusesADraft`)). Decision 9: `ChatThreadTests`,
`ChatThreadContextTests` (including `draftOpensInTheDraftEditor`, `everyOpenPathRoutesDrafts` and `chatDismissesTheKeyboardOnTap`), `ChatThreadViewLifecycleTests`, `ChatCardIdentityTests`, `ChatSummaryQueueTests.chatViewSwitch`/`activeMatrix`, `ThreadGroupTests.displayInfoUnionLabels`.
Decision 10: `ChatReplyFieldTests` (the ready text, Send's route, the agent's message, the status
line, and the field and chat wiring read from the source),
`ChatReplyFieldRuntimeTests` (the ready AI Reply in the mounted field, the send's email lookup,
a failed request's log with and without its text, and the send wiring),
`ChatSendingBubbleTests` (`whichRowsShow`, the hosted hand-over and Retry/Delete, the summary at
Send and its gate), `ChatThreadViewLifecycleTests.aJoiningEmailAsks`, `aJoiningDraftDoesNotAsk`, `aJoiningDraftFromAnotherAccountDoesNotAsk`,
`newestBubbleClearsATallField` and `sentReplyTakesTheTurn`.
Decision 11: `ChatThreadTests.repliedOnlyTo`,
`someoneNewIsNotOnly`, `userIsOnePerson`; `ChatReplyFieldTests` (`changedRecipientsRoute`,
`agentMessageOnlyTo`, `replyTarget`, `replyToChoice`, `accessibilityOnlyTo`, `recipientsWiring`);
`ChatReplyComposeOriginTests` (who gets the agent's reply, by where its request came from).
Decision 12: `ChatSwipeTests` (the read swipes' targets, the Unread line after them, the whole-chat
members, the inbox's Read, letting go, an interrupted drag running nothing, and the drag limits, and the swipe wiring read from the
source); `MessageDetailThreadActionTests` (a chat's Archive, Trash and Move as one undo entry and
one queued move, one undo restoring every email, one undo command per source folder and epoch
(`archiveChatUndoSplitsByEpoch`), the no-ops, `setRead`); `UndoableActionAccountMoveTests`
(the shared by-account grouping and its one undo entry); the single-email detail
actions stay pinned by `MessageDetailViewModelMoveTests`, `MessageDetailMarkReadOnArchiveDeleteTests`,
`SameFolderNoOpTests` and `MessageDetailStagedFallbackTests`, green before and after the refactor.
Decision 13: `TutorialChatViewContentTests` (each step's card where it happens, compose's order, the
progress lines and titles, Send only on screens that have it, the field's moves, the inbox chat's
prompts and working status, where a chat shows the card, the edit staying a yes);
`TutorialChatViewSeedTests` (the request shows the Create card without reaching the model, the seeded
chats and inbox groups, every seeded email's text message); `TutorialChatViewRunTests` (a chat-view run
from Part 2 to the switch with the setting flipped mid-run, and today's run with Chat View off or AI
opted out); `ChatThreadContextTests.opensInChat`; the tutorial locks in the chat read from the source
by `ChatSwipeTests.bubbleSwipeWiring` and `ChatReplyFieldTests.recipientsWiring`. Since 2026-11-25
(one tutorial, the panel step): the tests listed at the end of decision 13's amendment of that date.

15. **Where the field and the header sit (amendment 2026-11-17).** The chat is laid out as Messages
   is. The reply field's bottom edge sits `ChatViewLayout.fieldBottomGap` (8 pt) above the bottom
   safe-area line, collapsed or opened, with `ChatViewLayout.fieldSideInset` (16 pt, measured in
   Messages) on each side. The safe area already clears the home indicator, so nothing else is
   added; the 34 pt the pill used to add counted it twice. The inbox and email-screen pills keep
   theirs. The header (`ChatHeaderView`, the avatars and the names that open "Reply to") is the
   navigation bar's principal item, level with Back; the subject and labels are one thin line under
   the bar (`ChatSubjectLine`), with no band of their own: they sit in the chat's top
   `safeAreaBar`, not a plain `safeAreaInset`, so the navigation bar's scroll-edge backdrop reaches
   under them and the chat scrolls under the whole header instead of drawing through the subject,
   with `ChatViewLayout.subjectLineBottomGap` under the line. The chat screen never hides its
   navigation bar, even while the opened pill has focus, since the bar holds who the chat is with;
   the inbox and the email screen keep hiding theirs then. Tests: `ChatThreadLayoutTests` (the
   hosted chat's measured field position, the opened pill between the bar and the safe area at the
   largest text size, the header inside the bar and the subject under it, and the scroll area
   clearing the subject and its gap at sampled scroll positions),
   `TutorialChatViewRunTests.chatCardHoldsItsRoom` (no bubble under the coach card in the bar, nor under the subject once it goes) and
   `ChatReplyFieldTests.messagesLayout` (the top bar, never a plain top inset).
   *Amendment 2026-12-05 (#1741), the header is ready before the chat slides in:* a chat opened
   from a list (`MessageOpenView`: inbox and thread rows, triage, a notification or reminder,
   search, a chat pill) has its header in the navigation bar on every frame of its push. The
   principal item is one `ChatHeaderView` from its first build, its people updated in place
   (`ChatThreadView.headerPeople`): before the thread's context is read, the emails read so far,
   else the email the open's route read already found (`MessageOpenView.resolve` hands it over as
   `openedHeader`; same query, no new one), with the user's own addresses left out by the accounts
   the app holds (`NavigationStore.accounts`, read only until the context has its own, so a sidebar
   refresh does not redraw the chat); once the context is read, `ChatThread.replyPeople`. A message
   the chat finds gone shows nobody in the header beside its Not Found; no email found shows an
   empty header, which still takes up one avatar's room (`headerAvatarSize`; 2026-12-27, #2308): iOS
   26.0 puts no title view into the bar for a title first laid out with no size and adds none when
   its people come, so a chat opened by the notification of a stored email (it opens on the
   notification's own id, so the route's read finds nothing) never showed its names there. "Reply to"
   lists its people only once the thread's emails and its context are in,
   with every email's account and folders in it (`ChatThreadView.knowsReplyAudience`, the same test the reply
   field's paperclip uses): before that the sheet, built from `ChatThread.replyPeople`,
   could list nobody, or the user beside the other person, while the header showed only the other
   person; a tap then opens the sheet at once on a spinner with Cancel (`ChatReplyToLoader`,
   2026-12-22, #1813), which turns into the list in place and, once shown, stays whatever a later
   read says. Until then such a tap was dropped. A press that waited and opened the sheet later by
   itself was tried first and rejected: it had to notice everything else the user could open
   meanwhile. *Superseded:* the item's content was
   `if viewModel.message != nil { ChatHeaderView(thread:) }`, empty on the first build; content the
   item gained later reached the bar only as the push ended (phone log: the email and context in by
   49-94 ms, the header at 510-539 ms, with the bubbles shown mid-push), and until the context it
   listed the user's address beside the other person. A prefetch of the inbox rows' Contacts
   photos, first proposed for this, was dropped: the photo lookups took 0-14 ms.
   Accepted limits; nothing is stored or sent. The first lasts until the context is read (about
   50-95 ms after the open on the phone, or to the end of the push if the bar holds in-place
   updates until then). The second lasts until the thread's emails are in, and the window in which
   a tap on the names shows only the spinner until the thread's emails and its context are in (after a
   failed context read, until a later read succeeds): the thread's read starts only once the opened email's body is
   in, which may mean a server fetch, so on a slow network that can be seconds after the push:
   - `NavigationStore.accounts` leaves out calendar-only and inactive accounts, and in demo mode
     holds only the demo account, so an email sent to one of those addresses (in demo mode, a real
     email to the user's real address) shows that address beside the other person.
   - The first-frame people are the opened email's Reply All; the settled ones are the thread's
     newest email's. When the opened email is not the newest (a search, notification or reminder
     open of an older email, or a thread whose newest is the user's own reply to changed people),
     the header changes once the thread's emails are in, as it did before; only reading the
     thread before the push would avoid it.
   Tests: `ChatHeaderPushTests` (the header on every sampled frame of an animated push, one-to-one
   and group, never the user, red on the earlier code; and, hosted, a tap on the names while the
   thread's read or its context is held opening the spinner, then the same sheet listing the other
   person, never the user, and nothing coming back once cancelled), `ChatHeaderFirstFramePeopleTests`
   (first-frame people for a one-email thread, the context changing nobody, no email found showing
   nobody, Reply to waiting for each of the three, the route handing over the email),
   `ChatReplyFieldTests.recipientsWiring` (the one principal header, Not Found dropping the opened
   email, the accounts read only before the context, `openReplyTo`'s guard), and
   `ChatReplyAttachTests` (the paperclip's `knowsAudience` through the same helper). For #2308:
   `ChatHeaderPushTests.headerAfterNotification` (red on the earlier code on iOS 26.0 only),
   `ChatHeaderFitAndRowOpenTests.emptyHeaderHasASize` (red on it on every system) and
   `ChatNewThreadHostedTests.hostedThreadHeaderWithNobodyIsNotSpoken`.
   *Amendment 2026-12-05 (#1757), the chat slides in only once it is read:* an inbox row's tap and
   its Reply tag read the chat before the selection that pushes it is set
   (`ChatOpenPreparation.open`, then `ChatThreadOpened.read`): the email, the thread's other emails
   (`MessageDetailViewModel.threadReadEnded`, set however the thread's read ends) and the context of
   all of them, all local rows. The chat (`MessageOpenView.chat`, an open with no witness) takes
   that read in its first build (`ChatThreadView(prepared:)`), so every frame of the push has the
   subject line, the bubbles and the field. The read is held while its open is the selection
   (`selectionChanged`, from `MailNavigationView`'s selection change, beside the Reply tag's
   `keptAfterSelecting`): on iPhone the collapsed split view builds the chat again for the same
   open (ADR-IOS-054), and the chat built again takes the same read and view model. Before,
   only the header was ready (#1741) and the rest dissolved in after the slide. No bound and no
   second mode: the slide always waits for the read, which never waits for the server. While it
   reads, the tapped row keeps its selected look (`pendingId`); a later tap, or the list going away,
   drops it (the last tap wins, nothing queued); the Reply tag writes `replyStartId` then the
   selection only when its open wins, so a dropped tap leaves no request, and the request then ends
   as #1756 set (a selection change, a push over the chat, `startsReply` turning false). A thread read that throws
   or is held back by a preview still ends the read: the chat opens and shows that read's handling
   as before, with no retry. The thread's read now starts as soon as the opened email is resolved
   (`loadBody`), not after its body: it was chained behind every body outcome since the first
   public code, with no reason recorded, and nothing it reads comes with the body (the scan reads
   the Message-ID, In-Reply-To, References, folder and thread keys; the body fetch writes the
   snippet, the body flags and the AI fields; the chat's summary requests read the rows again). An
   open reads the thread once, at the tap: the read that followed a server fetch is removed, as the
   body fetch writes only the opened email's body and its body and AI columns, never another email
   or a thread key, and replies that arrive meanwhile come in through sync's merge refresh
   (`refreshAfterMergeCommit`). The body poll's reads stay: they list an opened email that was
   recovered or replaced while its body was missing. The query is the same
   (`ThreadDetection.related`, unchanged). While a preview shows, the open's read waits for its
   end as every thread reload does (`reloadThread`: `pendingThreadRefreshOnRelease`), and
   `threadReadEnded` is set at once, so a chat read before its slide never waits on a preview.
   This ends the #1741 limit that a tap on the
   names waited for the body. Opens from a notification, search, a reminder or a chat pill keep
   their read after the push, except that an open without a witness (a chat pill, a reminder, a
   remote search result) of the same email as the selection, while the selection's read is held,
   takes that read: two chats then share one view model, whose per-view state stays each chat's
   own, which shows nothing different. `ChatThreadOpened.read` waits for the thread too, so a new email's
   chat (decision 24) also becomes its thread whole. Tests: `ChatOpenReadFirstTests` (the thread
   read while the body fetch is held, the read before the slide holding the whole thread and its
   context before the body, a held-back thread read still ending it, the last tap winning with no
   Reply request left behind, the read held while its open is the selection and let go after it, a read during a preview ending without reading the store and the thread read at the preview's end, an open whose body comes from the server reading the thread once,
   the list going away dropping the open, and, hosted, every frame of
   the push with both bubbles, the user's own email on the user's side, the subject line and the
   field and no spinner; and the inbox's wiring in source: the row tap and Reply tag through the
   read, the selected look, the drops, the release and the witness check), and the Reply tag
   fences in `InboxReplyTagTests` and `TutorialChatViewTests`.

   *Amendment 2026-12-06 (cv-title-delayed-again), a row's open is its list's selection alone, and
   the header fits the bar:* after #1757 the header of a chat opened from an inbox row reached the
   bar only as the push ended (phone log: the toolbar item built 21-80 ms after the tap, the header
   in the window at 493-564 ms on all 15 row opens), while a Reply-tag open had it with the push
   (72-104 ms). Each row held a hidden `NavigationLink(value:)` beside its `.tag` in the list's
   `List(selection:)`, so a tap wrote the selection twice: the second write started the open again
   (`ChatOpenPreparation.open` dropped the first read), and the link began the list's push on its
   own, before the read had ended and the selection was set, so the chat's toolbar item came in as
   an update applied at the push end. The inbox, folder, expanded-thread and triage rows hold no
   link now: the list's selection (`listSelectionBinding`) is the row's only open, as the Reply tag's
   always was. The link had no other use: no destination is registered for its value, its own
   chevron was hidden with it (`.opacity(0)`), the selected look comes from the list's selection
   (and `pendingId` while the read runs), and VoiceOver selects the row as it selects any row of
   a selecting list. On the phone with the link removed (diagnostic build), every row open had one write and no dropped
   read, and the header came into the window 10-15 ms after the content (60-145 ms after the tap).
   The header itself (`ChatHeaderView`: a 32 pt avatar row, 2 pt, the names in footnote, about
   50 pt) was taller than the 44 pt navigation bar, which clips its content to its bounds while the
   push animates and not at rest: for the whole push the avatars' top 3 pt was cut flat at the
   bar's edge, and came back at the push's end (simulator recording, the same with an initials
   avatar and with a same-colour photo, so neither avatar branch causes it). The owner picked a
   header that fits (mock D3): `ChatViewLayout.headerAvatarSize` 30 pt, the names tucked 2 pt up
   under the avatars (`subjectLineSpacing` -2), and the names' text size capped at
   `headerNamesMaxTypeSize` (`.large`, the default), so the header is at most `headerMaxHeight`
   (44 pt) at every text size. Accepted limit: the names in the bar no longer grow past the default
   text size; the subject line under the bar and the chat's text still do. Tests:
   `ChatHeaderFitAndRowOpenTests` (the header's fitted height at the smallest, default, largest and
   largest accessibility text sizes, red at 32 pt and 2 pt; a row tap through the list starting one
   open, hosted; and the inbox's source holding no row link). The hosted row-tap test was dropped
   afterwards with the open counter only it read (`ChatOpenPreparation.opensStarted`): driving the
   list's collection view writes the selection once even with the link, so it stayed green on the
   old code. The second write needs a real touch, so the source check (red on the old code) pins
   the link's absence and the owner's phone smoke covers the touch.

   **Amendment 2026-12-05 (#1764): a chat loads no body.** Nothing a chat shows reads the opened
   email's body: its bubbles show the emails' text messages (`ChatSummaryState`), a missing summary
   is made from the search index's text (`ActiveAIQueue`), its attachment and invite extras are read
   from the store by the context (`ChatThreadContext`), and its card is the email's own screen,
   which loads the body when it opens (decision 9). The open used the email screen's load
   (`loadBody`), so it read the stored body, and when the body cache had let it go (bodies outside
   every inbox, 72 hours after caching, past each folder's newest 50; or the attachment budget,
   the index limit or "Delete All Email Attachments") it fetched it from the server, and after a failed fetch
   polled for it every 2 seconds, for a body no one saw. A chat's view model now loads no body
   (`MessageDetailViewModel(loadsBody: false)`, made so by `ChatThreadOpened.read` and
   `ChatThreadView`): it resolves the email, reads its thread and marks it read, and never reads,
   fetches or polls for the body, at its open, at a merge refresh or a preview's end
   (`refreshAfterMergeCommit`), or at a notification's staged seed. A load whose resolve was
   cancelled is not handed to the body poll: it runs once more on a task of its own, which the
   cancelled view task cannot cancel, and ends after the thread read (`deferAfterCancel`); going to
   the background brings no new appearance, and one that comes before the cancelled read ends finds
   the load already started, so nothing else would load the chat. The open-time AI pass that came
   with a stored body (`processOpenedMessage`) no longer runs at a chat's open: the chat asks for its
   summaries and suggestion itself, and the opened email's action tag is asked from the local search
   text (`ActiveAIQueue.openedActionJob`, to the front of the queue, window-exempt as every open,
   Inbox only). It is asked for an Inbox email with its body downloaded, a summary and no action
   tag; one without a summary gets its tag from the summary job's chain (window-exempt after a chat
   summary); one whose search text is not there yet waits for the background queue, as before. No
   body read and no server fetch. The email screen is unchanged. Tests:
   `ChatOpenReadFirstTests.aChatOpenLoadsNoBody` (no stored body: no fetch, no poll, the thread
   shown and the email marked read), `aChatLeavesAStoredBodyUnread` (a stored body is read neither
   at the open nor at the preview's end), `aChatsViewModelsLoadNoBody` (both places a chat makes
   its view model, in source), `aCancelledChatOpenLoadsAgain` and `aChatOpenCancelledAfterAMissLoadsAgain` (a
   resolve cancelled while it waits, or after its reads found no email: the email and its thread
   arrive by themselves, no poll), `aChatOpenAsksForTheActionTag` and
   `theOpenedActionJobNeedsAnInboxEmailWithASummaryAndNoTag` (the open's action job, at the queue's
   front, and when it is asked), and `MessageDetailStagedPublishTests.chatSeedAdoptsNoBody` (a notification's staged seed:
   the header and the thread read, no staged body, no poll).

16. **The AI Suggestion as a ghost bubble (amendment 2026-11-18; supersedes the parts of decisions
   10 and 13 that put the ready reply in the field).** The ready reply no longer sits in the reply
   field. It shows as a ghost of the user's next message, where the reply lands once sent (after the
   last email and any outbox bubble): `ChatSuggestionBubble`, drawn as a filled bubble, not a clear one: a dashed 1.5 pt accent outline (75% light, 85% dark) on a faded accent fill (14%
   light, 22% dark) with dark-blue text (`Palette.chatSuggestionStroke`, `chatSuggestionFill`,
   `chatSuggestionText`; `ChatViewLayout.suggestionStrokeWidth`, `suggestionDash`), with "AI
   Suggestion · Tap to use" under it. The name is "AI Suggestion", the one compose's suggestion box
   uses (`ChatSuggestionConfig.label`); "AI Reply" is gone from the chat view's strings. Its text is
   the reply's text message, read from the email's row (`ChatReplyField.suggestionText`; since
   decision 18, the one shown value `ChatReplyField.shown`), so a new
   text message there rewrites the ghost in place, with no second copy. None shows on the user's
   turn, for a no-reply sender, or while the reply goes only to people chosen in Reply to (the
   suggestion was written for everyone; the field has the agent write one for them).
   - **Tap** (the bubble or its caption, one button): opens today's Reply All compose card with the
     full reply in its suggestion box, as Send did (`ChatThreadView.openSuggestion`,
     `ChatReplyCompose.make(replyAllTo:)`; since decision 18, `ChatReadyReply` with
     `ChatReplyCompose.suggestionEnvelope`); Send there sends and the Sent bubble replaces the ghost,
     and the field's words stay (the card is not a send from the field); Close goes back with the
     ghost still there. An edit or a Recompute in the card that is stored on the row posts
     `.messageDataDidChange`, so the ghost shows the stored change once the card closes. While its
     card is up, and after a send until the reply's own bubble takes its place, the tapped ghost is
     held in its place (`ChatHeldGhost`) with nothing to tap: no button, no hint, and "AI
     Suggestion" alone under it (#1529). How a thread reload
     is ordered against such a refresh (a reload that read its rows before the change and finishes
     after it puts the older row back, #992) is not decided here: it is superseded by "one display
     read at a time", fixed on its own (ADR-IOS-049's #992 amendment, `MessageDetailViewModel.inDisplayTurn`). The card saves to a draft of its own
     (`Draft.separateReplyKey`, the parent in its tail as a reply key's): the chat ignores saved
     drafts, so a reply draft already saved for the email stays as it is in Drafts, never opened,
     saved over or deleted by the card; each card has its own key, so two cards' drafts never
     overwrite each other. The ghost shows only once the thread and the email's own account have
     loaded, and not while the agent works on a request from the field.
     A late suggestion stays hidden while "Writing your email" runs or a compose card is open, shows when the card closes without sending, and waits as the ghost while the field has words (`ChatReplyField.shown(writing:cardOpen:)`).
     In the tutorial only the step that asks for it
     (`FieldMove.tapSuggestion`, ringed by `TutorialPulseRing`) opens the card; elsewhere the
     locked notice shows.
   - **The field** holds only the user's words (`ChatFieldFill`: `shown`, `emptiedOn` and
     `ChatReplyField.route` removed): "Reply or ask anything", and under the empty field an "e.g."
     line with one change from `ChatSuggestionConfig.replyExamples`, picked at random once per chat
     open (`ChatThreadView.example`). A tap puts the change in the field (`DynamicIslandChat.putExample`)
     and never sends it. Every Send from the field goes to the agent. When the compose prompt
     returns its own suggested change with each draft, the line will show that one while a
     suggestion shows; until then it always shows the config example.
     *Superseded:* the placeholder and the Send (decision 10, amendments 2026-11-25 and
     2026-11-26), and the line (2026-11-26: "alt: " and an alternative reply while a suggestion
     shows, no line otherwise, no configured examples).
   - **Tried and reverted (2026-11-20): holding the card's bubble until the card is on screen.**
     Following an owner ruling that the bubble must never animate in while the compose card slides
     in, ComposeView briefly held the bubble's insertion until a zero-size child controller saw
     `viewDidAppear`. It was reverted. In the hosted chat test that "appeared" signal fired while the
     full-screen cover's transition was still running (`isBeingPresented` and a transition
     coordinator were both still set), so it was not a "presentation finished" signal. The saved-draft
     test's missing card body, which motivated the hold, was not a timing issue either: with the
     bubble inserted only after the signal, the card's scroll content (bubble and editor) was still absent from the hosted view tree. The question moved to a UI test in the
     running app (`ChatSwipeUITests`).
     The hosted harness intermittently leaves the card's bubble and editor out of the accessibility
     tree, so the card's body content is checked only in XCUITest
     (`ChatSwipeUITests.testSavedDraftGhostCardShowsTheSuggestionAndUseSuggestionFillsTheBody`).
     **Superseded 2026-11-21:** the text above is not a harness limit. The cause is the compose
     scroll view's class swap (`DisableAutoScrollToVisible`'s `object_setClass`), tabmail-ios#1124,
     and it hides the AI Suggestion box, Dismiss and Use Suggestion from accessibility in the running
     app too. Until #1124 is fixed the UI test holds those queries under a strict
     `XCTExpectFailure`, and the card's transitions are pinned by hosted model-entry-point tests
     (`ComposeSuggestionPersistTests.useSuggestionFillsTheBody`,
     `cardShowsTheTappedSuggestionNotTheRowsLaterReply`,
     `cardSaveWritesItsOwnDraftAndLeavesTheSavedOneAlone`).
     **Fixed 2026-12-22 (tabmail-ios#1124):** compose changes one method of its scroll view and no
     longer its class (`CaretAwareScroll.install`), so the box, Dismiss and Use Suggestion can be
     read and pressed; the UI test above checks them on every open and taps Use Suggestion.
     The owner ruling that the bubble must never animate in while the compose card slides in is
     still unmet after the revert; it remains open.
   Tests: `ChatSuggestionBubbleTests` (the ghost, its tap opening the card, the in-place rewrite,
   no "AI Reply" string), `ChatSwipeUITests.testSavedDraftGhostCardShowsTheSuggestionAndUseSuggestionFillsTheBody`
   (the card's body, Use Suggestion, the saved draft left in Drafts), `ChatThreadViewLifecycleTests.suggestionSitsAtTheSentPosition` and
   `sentReplyTakesTheTurn`, `ChatReplyFieldRuntimeTests.exampleLinePutsTheChange` and
   `suggestionNeverEntersTheField`, `ChatReplyFieldTests.suggestionText` and `exampleFromConfig`,
   `TutorialChatViewTests.fieldText` (since 2026-11-25 `TutorialChatViewContentTests.dragHint`: the
   tutorial's field holds no words, only the drag-up hint at its step).

   **Amended 2026-11-20 (the working bubble):** while the suggestion is written its row is the
   working bubble, `ChatSuggestionWorkingBubble` (the ghost's dashed bubble with three pulsing dots,
   "AI Suggestion · Writing", identifier `chat.aiSuggestion.writing`; the ghost keeps
   `chat.aiSuggestion`), always the last chat row above the field. "Being written" is the inbox
   row's "AI is working" rule under the ghost's own guards (`ChatReplyField.suggestionPhase`). The phase is keyed by the newest email, so
   a new email that arrives above a ready ghost puts the row back to Writing at once. Only Writing to
   ready animates (`ChatSuggestionPhase.fills`): the row grows into the ghost over
   `ChatSuggestionConfig.fillDuration` (0.3 s) with the landing's re-pin `scrollTo` in the same
   `withAnimation` (`ChatThreadView.showSuggestion`); under Reduce Motion the height changes at once
   and the ghost fades in (`ghostFadeDuration`, 0.2 s), as the mock's M2. A ghost with no working
   bubble before it still shows at once: the working bubble is held only while a grow is pending, so
   opening on a ready suggestion never shows it, and the ghost's removal always follows its
   transaction. The dots cap at 30 fps. The arrival rise of the new email is not built here (it is decision 23).
   On an arrival in a landed chat (decision 23) the swap back to Writing rides the arrival's rise
   (at once under Reduce Motion); the fill and its re-pin stay their own, on Writing to ready.

   **Writing rule (2026-11-20):** Writing shows when the newest email meets the inbox row's one shared
   predicate, `AIWorkingRule` (tagged with no reply processed, or untagged in the Inbox with an AI
   source on), which `MessageRowView` calls too; a filtered email's empty-reply sentinel never writes.
   Tests: `ChatReplyFieldTests.suggestionPhaseWritingThenReady`, `suggestionPhaseNewEmailResetsToWriting`,
   `workingDots`, `suggestionPhaseWritingRule`, `suggestionFillWiring`;
   `ChatSwipeUITests.testWorkingBubbleBecomesTheGhostAboveTheField`.

   **With the late-suggestion rule (2026-11-21):** the row's ghost is the suggestion the chat shows
   (`ChatThreadView.shownSuggestion`, `ChatReplyField.shown(writing:cardOpen:)`), and only the working
   bubble comes from `suggestionPhase`. So a suggestion stored while a compose card is open shows no row
   until the card closes, then the ghost at once; while "Writing your email" runs neither shows.
   *Amended 2026-11-22:* `ChatReplyField.suggestionPhase` itself returns only `.writing` or nothing,
   never `.ready`; a stored suggestion that `shown` would show without its gates gives no working
   bubble. Tests: `ChatReplyFieldTests.suggestionPhaseWritingNeverReady` (renamed from
   `suggestionPhaseWritingThenReady`) and `suggestionPhaseNewEmailResetsToWriting`.

17. **A change asked in the field is a compose edit of the AI Suggestion (amendment 2026-11-18).**
   Every compose returns its email with its text version (the backend's compose prompt, not a
   summary), so the ghost always shows the text of the email it stands for.
   - **The compose edit is JSON at 2.0.0.** The backend answers a 2.0.0 client's compose edit
     (`edit_reply`, `edit_forward`, `edit_new`) with one JSON object: `response`, `add_to`/`add_cc`/
     `add_bcc` as `[{name, email}]` (both strings, the email non-blank, the name may be ""),
     `remove_to`/`remove_cc`/`remove_bcc` as email strings (`["*"]` alone clears; `[]` in both lists
     leaves a field unchanged), `subject`, `body`, `text_message`, `change_command`. The one reader is
     `AIService.parseInlineEditResponse`: keys it does not know are ignored; a missing or malformed
     known field (blank body or text message, a wrong type, an add item or removal that names no
     mailbox or several, `"*"` beside others) is an error, and the draft stays as it was. The labelled
     `Response:`/`+To:`/`Body:` reader and its "whole text is the body" fallback are deleted. This
     build sends the 2.0.0 marker, so it must never ship without this reader: a build with the marker
     and the labelled reader puts the raw JSON into the draft
     (`ComposeEditMarkerTests.markerAndReader`, fed the backend producer's own example). Each item
     is exactly one mailbox, read by SwiftMail's one-element parser (`AddressListEntry`: the same
     mailbox twice, or a group, is malformed, never deduplicated into one) and written with its
     name by `RecipientEntry.text`; nothing joins or splits two items. A written `subject`
     replaces the draft's; a blank one is no subject from the model (the backend sends `''` for
     one, and refuses a non-string), so the draft keeps the subject the edit started from: "Re: X"
     stays "Re: X", and a subject the user cleared stays empty.
   - **The field's request edits the suggestion showing.** The field's send snapshots the AI
     Suggestion's full email as it shows then (`ChatReplyField.suggestion`, `ChatFieldSend`,
     `ChatFieldReply.suggestion`: its body, text version and change command as one value, so the
     edit never looks them up again). Only a reply to the exact row the field shows
     (`ChatFieldReply.email`, the row and its identity) takes the field's suggestion; its audience
     applies to the same account's copies of that email, never another account's (decision 18). When the agent answers a reply request on that email with
     `email_reply` and a `request`, `EmailReplyTool` runs the compose edit with that email as the
     draft and the user's words as the request, Thunderbird's inline-editor call
     (`compose/modules/inlineEditor.js` -> `runComposeEdit({body, request})`). Questions still go to
     the agent as before; with no suggestion showing, a request writes a fresh reply on the card as
     before. `EmailReplyTool.finishSuggestionEdit` ends it, the one choice point
     (`ChatSuggestionConfig.fieldEditRewritesInPlace`, tested both ways): in place (the default),
     an edit that touches only body, text version and change command replaces the suggestion in one
     guarded write (`ComposeView.writeCachedReplyToDB(replacing:)`, stored only while the row still
     holds the whole suggestion edited, body, text and command: a newer one stored meanwhile wins),
     written through to the on-device AI cache in the same transaction; the ghost shows it, and no
     card opens; a tap on the ghost opens it (decision 16). An edit that changes the subject or
     recipients, which the suggestion cannot hold, or not in place, opens the card with the edited
     email, subject and recipients, and the suggestion is unchanged. The tool's answer says which
     path ran. The protocol witness `execute(arguments:invocation:)` reads the choice and calls
     `run(arguments:invocation:rewritesInPlace:)`, so registry dispatch takes the same route.
     A failed edit leaves the suggestion as it was and the agent says so; no fallback.
     TB-parity exception: TB has no ghost, so TB's chat request always opens compose.
     *Amended 2026-11-25:* the card opens either way. In place still stores the edit first through
     the same guarded write, and a refused store opens nothing; then the edited email lands in the
     ghost and, after `ChatSuggestionConfig.writtenHold`, its card opens (decision 10, *One path for
     the closed field's words*). "No card opens" above is history. The tool's answer still says
     whether the suggestion was changed in place, then the card's outcome; a card that writes
     nothing after an in-place store still ends as done, since the edit is kept.
     *Superseded 2026-11-26:* the closed field's words no longer edit the AI Suggestion; they are
     the user's own message, written into an email by the compose-text request, and nothing is
     stored (decision 10, *The closed field's words are the user's own message*).
     `finishSuggestionEdit`, `StoreSuggestionEdit`, `fieldEditRewritesInPlace`,
     `run(arguments:invocation:rewritesInPlace:)` and `ChatFieldReply.suggestion` are deleted; the
     bullet above is history. The agent's own `email_reply` request (panel open) still runs the
     compose edit on a fresh card.
   - **A card edit keeps the ghost.** `ComposeView.writeCachedReplyToDB` stores the edit's text
     version with its body (it cleared `replyTextMessage`); an edit with no text version still clears
     it, so a text never describes another body. Each edit turn records the text version stored with
     the body it was asked on (`InlineEditTurn.textMessageAtRequest`, from the suggestion value the
     card carries, `ComposeView.currentSuggestionTexts`), and a resend or rewind that puts that body
     back stores it again, so the ghost stays (it vanished before). The resent request edits the
     restored turn's body and subject (`sendComposeEdit(from:)`), not the card's draft from before
     the restore reached it. The restore and the edit's result are applied, and stored, awaited
     inside the request's compose fence admission (`applyInlineEdit` is async); the text's fade is
     presentation only. Edit history saved by older builds decodes it as nil and clears it as before.
   - **A superseded recompute never lands over a newer suggestion.** A card's Recompute reads the
     suggestion it replaces as it starts and stores its reply only over that one
     (`ComposeView.recomputedReply` -> `writeCachedReplyToDB(replacing:)`, `cachedReply IS ?` in the
     same guarded write). The card owns its recompute (`recomputeTask`): a new Recompute, an edit of the
     suggestion landing, or the card closing cancels it, and a cancelled one stores nothing and leaves the card alone. So Recompute,
     Discard while it waits, reopen, Recompute again finishing first: the ghost shows the second
     (`AITextMessageCallerTests.supersededRecomputeLosesToTheNewer`).
     *Amended 2026-11-22:* only the card closing cancels `recomputeTask` (`ComposeView.cardClosed`). A
     new Recompute or an edit of the suggestion does not cancel it: the compose agent fence
     (`agentSendFence`) admits Recompute and edits one at a time.
   - **The field's example follows the suggestion (v108).** A reply result and each compose edit
     carry `change_command`, a short command that would change the reply. It is stored with the
     reply as on-device AI cache, the same class as `replyTextMessage` (`v108_addReplyChangeCommand`
     adds `replyChangeCommand` to `messageHeader` and `messageAICache`, nullable, no backfill), so
     ADR-004 is not touched. Every writer that sets `replyTextMessage` sets it the same way (the
     reply jobs, peer replies clear it, the sync carries, the cache write-through and restore, the
     edit and recompute writes, the resend and rewind restores via `changeCommandAtRequest`).
     While the AI Suggestion shows, the field's "e.g." line offers it
     (`ChatReplyField.example`); otherwise, or when the reply has none, a configured example
     (`ChatSuggestionConfig.randomExample`). Tests: `AIReplyParseTests.changeCommand`,
     `AITextMessageStorageTests.migrationAddsChangeCommand`, `changeCommandFollowsReply`,
     `ChatReplyFieldTests.exampleLine`, and the change-command checks in
     `AITextMessageCallerTests`, `SuggestionRewriteRouteTests.rewritesInPlace` and
     `ComposeSuggestionPersistTests`.
     *Superseded 2026-11-26:* the stored value and its writers are unchanged, but its meaning and
     its line are not. `change_command` is the one-line alternative reply (at most ten words, the
     opposite of the body), shown as "alt: " under the field while the AI Suggestion shows
     (`ChatReplyField.alternative(shown:)`); with none there is no line, and the configured
     examples are deleted (decision 10, *The closed field's words are the user's own message*).
     Since the same day's mock E3 it shows under the AI Suggestion instead, as "or <reply> ›" (no chevron since 2026-12-03)
     (`ChatAlternativeLink`, decision 10's amendment).
   - **The tutorial's practice edit is a whole compose result.** `TutorialChatScript.editedReply`
     returns the edited reply with its text version (`ReplyResult`), passed through the card's edit
     path like a real edit's. Before, "Make it shorter" then Discard left Priya's chat without an AI
     Suggestion while its card still said "Tap the AI Suggestion", and the run waited forever.
   Tests: `ComposeEditMarkerTests`, `ParseInlineEditResponseTests`, `SuggestionRewriteRouteTests`,
   `TutorialChatViewRunTests.editThenDiscardLeavesTheSuggestionToTap`,
   `TutorialChatViewContentTests.practiceChatCardsHaveTheirMove`,
   `ChatSuggestionBubbleTests.composeEditUpdatesTheGhost`, `ComposeSuggestionPersistTests.storesTheEditsTextVersion`,
   `AITextMessageCallerTests.supersededRecomputeLosesToTheNewer`,
   `ComposeSuggestionPersistTests.restoreKeepsTheTextVersion` (resend and rewind),
   `ComposeSuggestionPersistTests.olderHistoryDecodesNil`.

18. **Amendment: one suggestion value with one guarded writer; one reply envelope for card and field.**
    
    - **One value.** The AI Suggestion is one value, `ReplyResult` (body, text version, change command).
      Every reader takes it from one accessor on the header and the on-device AI cache.
    - **One writer.** Every writer goes through one function that states the value it expects to replace
      and writes only if the row still holds exactly that value, both read as shown, with a copied address exact
      (memory 125). The write runs inside the identity-guarded
      header write, updates the on-device AI cache in the same transaction, and goes through the app's
      prioritized writer.
    - **What the writer prevents.** Automatic producers expect the value they read (empty, or the filtered
      sentinel; the chat reply job of decision 8's 2026-12-04 amendment also a suggestion without its
      text message), so a late automatic reply never replaces an accepted edit or a newer value. A user edit or
      recompute expects the suggestion it was shown.
    - **One envelope.** The suggestion slot holds only the Reply All draft. The reply envelope (subject,
      sender, To, Cc and Bcc by role) is built once, by the same builder for the ghost tap and the chat
      field's edit.
    - **Publish or card.** An edit is published to the suggestion only when its envelope equals the
      starting one (`ChatReplyCompose.holds`: per role the same addresses, and the same entries that
      name no sendable address, each as its text in any case). Anything else opens the compose card
      with exactly the edited envelope, under a separate reply-draft key, or stays in the card. A narrowed audience therefore never becomes the shared
      suggestion.
    - **Identity.** The field's edit is bound to the displayed row and its identity, re-checked before the
      body is read. The field's audience applies to copies with the same account and Message-ID.
    - **One presenter.** The reply tool builds the agent's reply card once, into its request
      (recipients by role, exactly, an empty field included; the subject; the suggestion's own
      draft key for an edit of the AI Suggestion). The chat, the inbox and the email's screen open
      it through one presenter, so leaving the chat while an edit runs opens the same card. Every
      reply card takes its fields exactly: an empty To is never refilled from the reply's Reply-To.
    - **Value boundaries.** The ghost, the "e.g." line and the field's edit read one shown value
      (`ChatReplyField.shown`); the on-device AI cache reads and writes the value whole; the demo
      and preview seeds go through the same value API (the screenshot seed too). A source fence
      (`SuggestionSinglePathFenceTests`) keeps any read or write of a column outside the value's
      accessors, any SQL that names a column other than to schedule (`IS [NOT] NULL`), and a second
      envelope builder out.
    - **The kind follows the final audience.** A reply card is Reply All only while its To, Cc and Bcc
      still hold the whole Reply All audience (people added included); narrowed, even to one person,
      it is a plain reply, so the send records a reply on the original (`ChatReplyCompose.with`).
      Both sides are read as compose reads its fields: each mailbox as its address, and an entry that
      names no sendable address (a Reply-To's `undisclosed-recipients:;`) as the text written, in any
      case, so leaving that entry out narrows the audience too. An own-only email's audience is the
      one start a change can drop (decision 11, amended 2026-11-27): a change that adds someone else
      applies to that email's empty Reply All, so the card stays a Reply All without the user's own
      addresses, other than any the change itself adds (`ChatReplyCompose.applying`).
      The reply tool derives one start envelope (`ChatReplyCompose.suggestionEnvelope` with the call's
      recipient changes, or `onlyTo` for people chosen in the field) and uses it for both the model's
      context and the card; the subject is the edit's when it writes one, else the start's.
    - **Ordering and identity in the card.** Recompute and an inline edit are admitted through the
      compose agent fence, one at a time, and an edit stores over the suggestion it started from.
      The edit is applied and stored awaited under that admission. Every compose edit's body is read
      by one identity-checked read (`ComposeEditContext.relatedBodyText`, the card's included, read
      when the edit is sent); another email seated at the address refuses the edit. The card's edits
      and Recompute ask the chat's one AI service (`ChatPillState.shared.aiService`).
      A Recompute from another sender than the email's own account stays in its card. A Recompute,
      and a field request about the row the field showed, check that row's identity before any
      read or AI call; another email seated at the address refuses the request.
    - **Trade-off.** There is one more indirection at every suggestion write, and envelope comparison
      instead of a cheaper delta check. In exchange, ordering and audience are properties of one writer and
      one builder, rather than of each caller. The rejected alternative was patching each caller with its
      own guard: review found a new missed caller in each round.
    Decided 2026-11-18.

19. **The field, compact (amendment 2026-11-20).** Every open field bar (the chat's reply field,
   the opened pill's input bar in the inbox, over a draft and on an email, and the tutorial's
   copy) draws one row, `ChatFieldBarRow`, with the `ChatViewLayout.field*` values: the mic glyph
   12 pt in from the field's edge, 10 pt from glyph to text, the 28 pt Send circle 6 pt in, 10 pt
   above and below the text. The buttons sit on the text's LAST line, not its middle, and stay
   there as the field grows; each lays out at its glyph's width and one line's height while its
   tap area stays 44 pt tall and may reach past the field's edge. One line is 42 pt, the collapsed
   field's corner `min(height / 2, 21)`. The collapsed Chat pill keeps its size. The line height
   scales with the text size (`@ScaledMetric`), so at the largest sizes the buttons still centre
   on the last line. The Stop and Retry glyphs keep their size. Tests:
   `ChatThreadLayoutTests.fieldButtonsOnTheLastLine` and `signedInEmptyField` (the "e.g." line is
   the last line, as in the option-B drawing), `ChatReplyFieldTests.everyOpenBarSharesTheRow`,
   `statusLinePadding` and `tutorialArrowOnTheMic`.

   **Amendment 2026-11-25: the agent's status shows above the field, never inside it.** While the
   agent works on a Send from the field, what it is doing ("Thinking...", "Writing your email", its
   own reports) used to be a line inside the field's glass, above the row, so the field grew.
   It is now a line above the field, outside its glass, among the field's other notices
   (`ChatFieldStatusLine`): the field keeps its size and its contents, and its words still pulse.
   The field hands the line to its screen (`ChatFieldStatusKey`), and both chat screens, a thread's
   and a new email's, show it right above the field. The stack the bar measures grows by the line,
   so the chat above moves up with the pill's spring and back down when it goes. The AI
   Suggestion's working bubble (decision 16) stays the chat's own row. `statusLinePadding`, which
   pinned the line's padding inside the glass, is replaced by
   `ChatReplyFieldTests.statusLineAboveTheField` and `statusKeyKeepsTheFirst`.

   **Amendment 2026-11-26: no status line above the field.** Since decision 10's 2026-11-26
   amendment every Send from the closed field is the compose-text request, so the only status the
   line showed was "Writing your email". It is now the user's bubble's own line, under it at its
   right edge (decision 10, `ChatFieldMessageBubble.status`); `ChatFieldStatusLine`,
   `ChatFieldStatusKey` and the screens' `fieldStatus` are deleted, and the bar no longer grows on
   a Send. `statusLineAboveTheField` and `statusKeyKeepsTheFirst` are replaced by
   `ChatReplyFieldTests.writingLineUnderTheBubble`.

20. **The field is the chat's bottom bar (amendment 2026-11-20).** The reply field is the scroll
   view's `.safeAreaBar(edge: .bottom, spacing: 0)`, as the header is its top bar (decision 15), so
   the chat scrolls under it and the system blurs the strip below it, as in Messages; no field
   floats over the chat in a `ZStack` any more. There is one field, always in the bar: the bar is a
   slot of the collapsed field's measured height, and the opened pill grows upward out of it as an
   overlay, so the bar's inset, and the chat under the panel, do not move when it opens. The field
   keeps its 8 pt above the safe-area line (or the keyboard) inside the bar. The last row keeps only
   `pillGap` (the inset keeps the field's room), and the landing is issued again when the bottom
   inset changes (the field's height and the keyboard arrive as that inset). Tests:
   `ChatThreadLayoutTests.chatScrollsBehindTheField` and `openingThePillKeepsTheChat`,
   `ChatReplyFieldTests.messagesLayout` (the bottom bar, no plain bottom inset).

   **Amendment 2026-11-25: the bar holds only the slot; the field is drawn on the page over it.**
   The bar's content is hosted by UIKit's floating bar container, which takes touches only inside
   the bar's own bounds. The opened panel drawn above the slot was visible but could not be
   touched: a drag in its history did not scroll it, and taps on it fell through to the page's dim,
   so Close only seemed to work because the dim closed the panel (a UI test recorded the touch
   reaching only the page's hosting view). So the bar now holds only the clear slot of the
   collapsed field's measured height. The field (`pill(on:)`, with its two geometry reads) is a
   bottom-aligned page overlay right after the bar, sitting on the same safe-area or keyboard
   bottom. The inset, the blur and the chat under the panel are unchanged. The opened panel is
   sized by the overlay's own proposal, so the chat-height state that used to frame it is gone. The panel
   keeps drawing its own dim as on the other screens, but in the chat view that dim takes no
   touches (`allowsHitTesting(replyField == nil)`), so a tap outside the panel reaches the page's
   dim, as before. Tests: `ChatSwipeUITests.testDragInsideTheOpenPanelsHistoryScrollsIt` and
   `testDraggedOpenPanelClosesOnCloseAndOnTheDim`, plus the fences in `messagesLayout`.

21. **Drag the field up to open the TabMail chat (amendment 2026-11-20).** Until now the panel
   opened only on an agent answer, a confirmation card or `.openMessageWithChat`. A drag up on the
   collapsed reply field now opens it too (a new email's field takes the same drag since
   2026-11-25, decision 24), and the field itself swells into the panel: while the
   finger moves, the field's top follows it (`ChatReplyField.drag`, `ChatFieldDrag.swell`, at most
   `ChatViewLayout.fieldDragMaxSwell`); on let-go the panel opens with the pill's spring once the
   swell, or a flick's predicted swell, reaches `fieldDragOpenDistance`, and otherwise the field
   settles back. Only a drag more up than sideways counts, so the chat's sideways swipes are
   unchanged. The swell is not the field's room: `pill(on:)` takes it back out of the layout right
   after the field (`ChatFieldDrag.Swell(model: fieldDrag, sign: -1)`; formerly
   `.padding(.top, -fieldDragProgress.swell)`), so the field's glass grows upward while its
   measured height, the bar, its inset and the chat stay put; the two paddings read the same drag
   state and spring back in the same reset transaction, so they cancel through the settle too.
   They cancel only up to floating point (amended 2026-11-22): at some swells the measured height
   reads an ulp off (a UI run: 158.287109375 as 158.28710937500003 under a 125 pt swell), which set
   the bar's height, ran the chat's body and built the reply field again under a held drag; the
   bar takes a measured height only once it moved by `ChatViewLayout.fieldHeightTolerance` (0.1 pt,
   `ChatThreadView.pillHeightMoved`). **The drag state is read only in modifiers (amended 2026-11-22):** it lives in an observable
   model (`ChatFieldDrag.Model`, held by `ChatThreadView.fieldDrag`) that only the two `Swell`
   paddings, the drag's start and end watch (`ChatFieldDrag.Watch`) and the debug marker read, so a
   moving finger redraws those modifiers and never rebuilds the chat's body or the reply field
   (a UI run showed the field's text scrolling to its caret after the let-go, on the first layout
   after builds made while the finger moved). While the field is dragged up, its swollen glass grows over the "Replying only to" line or
   the no-reply notice above it, and the bar, the chat and its inset stay still, as designed. *Superseded 2026-11-21 (the compensation below needed three fixes and was deleted
   for the padding above):* "from the drag's start until its swell has settled
   (`ChatThreadView.fieldDragSettle`, the pill spring's own `settlingDuration`, so the two cannot
   drift apart) the bar keeps its resting height, so the chat does not move during the swell or the
   settle. The bar also ignores the field's height while the drag is in progress
   (`fieldDragProgress.isDragging`): the drag's start queues the bar's geometry action and the
   `onChange` that sets the settle token together, and SwiftUI runs deferred actions in an
   unspecified order." The drag is a UIKit pan (`ChatFieldPan`, amended 2026-11-21), the
   swipes' pan bridge (`ChatHorizontalPan`) turned vertical: it builds its pan as the swipes do
   (`ChatFieldPan.makePan`, after `ChatHorizontalPan.makePan`) and takes its events through the same delivery
   (`ChatHorizontalPan.deliver(_:moved:ended:)`: one two-axis `Sample` while it moves, then its last
   sample and one outcome, finished or not), while its own rules (when it begins, what it waits
   for) stay in its delegate and what it does with a sample stays in `ChatThreadView`. It starts only on a first movement more
   up than sideways (`ChatFieldDrag.begins`), and once it starts it cancels the touch for the views
   under it (`cancelsTouchesInView`), so a drag, short or long, never ends as a tap that focuses the
   field; a tap never starts it and focuses the field as before. The field's text view keeps its
   own gestures: the pan waits for its long presses (caret, loupe, selection), and its taps wait
   for the pan. **Overflowing text (amended 2026-11-21, mock v15 H2):** while the focused field's
   text (over its six lines) can still scroll, the text keeps the drag; once it reaches its end,
   the rest of the SAME drag is the field's: its swell, its open distance and its flick, as for a
   short draft. The pan runs beside the text's own scroll (`shouldRecognizeSimultaneouslyWith`),
   notes the text under the drag's first touch, and hands on only the field's share of each sample
   (`ChatFieldPan.Coordinator.share`, `ChatFieldDrag.fieldShare`): the finger's travel past the
   point where the text reached its end; short of the end, no travel and no velocity, either way,
   so a flick inside the text never opens the panel. Both axes of
   the share count from the hand-off, where the text reached its end, found within the sample that
   crosses it from the finger's travel (amended 2026-11-21, and 2026-11-22 for the crossing sample).
   The hand-off is ONE point of the finger's travel, both axes (amended 2026-11-22): sideways taken
   at the same point of the crossing sample, upward the previous sample's travel less the text's
   remaining room, and a sample that reaches the end with no upward move hands off at its end; no
   second origin (where the touch found the text) remains, so an axis cannot keep counting from an
   earlier crossing after a reversal. Sideways
   travel made while the text had the drag is not the field's, and a drag that reverses until the
   text scrolls again drops the hand-off and takes a new one when the text is back at its end. Only
   the finger takes the drag back (amended 2026-11-22): the hand-off drops when the text reads short of
   its end once the finger has come down from its highest point since the hand-off by more than
   `ChatViewLayout.fieldTextReversalSlack` (`ChatFieldPan.Coordinator.fingerCameBack`; 1 pt of text
   the field keeps, one to three pixels by screen scale). The rule takes the text's own scroll to
   follow the finger point for point while the finger drags it, so a finger that came down is taken to
   have brought the text back whenever the text shows it. It is read from the finger's
   distance, not from a sample's direction nor from how far short the text reads, and from the
   farthest, not from where the finger is now, because the text's scroll and the pan run side by side
   and UIKit does not say which hears a move first: the text can show a downward move one sample late,
   when the finger is already going up again, or only at the let-go, and can show its end first in the
   sample the finger turned down in, so that sample's move down counts too, from the sample before.
   A text short of its end with the finger not come down moved without it, and an earned hand-off
   survives that move, so the rest of the drag stays the field's; once the finger has come down, a text
   short of its end drops the hand-off whatever moved it. Observed in a UI run, not documented by UIKit: on a layout
   after the field was built again under a held drag past the end, UIKit scrolled the field's text to
   its caret at its start, and the let-go read no share and the panel stayed shut; the
   field's segment keeps the more-up-than-sideways rule, and whether the pan begins at all is
   still decided on the drag's first movement. UIKit cannot
   start a recognizer that failed earlier in the same touch, so waiting for the scroll could never
   hand the rest of a drag to the field; sharing the touch keeps one delivery and one release path.
   The collapsed reply editor's text never bounces vertically: the pan turns its vertical bounce off
   (`bouncesVertically`) when a touch first lands in it, before the touch moves, and never turns it
   back on, so past its end the text stays at its end while the field swells, as in H2; its own
   scroll, caret and selection are unchanged (amended 2026-11-21; it replaces the known limit
   "past its end the text's own bounce runs while the field swells"). Text that does not
   scroll (a short draft) leaves the field the whole drag. *Superseded 2026-11-21 (overflowing
   text could never drag the panel open):* "The field's text view goes first where it did: the pan
   waits for its scroll (text overflowing the six lines) and its long presses (caret, loupe,
   selection), and its taps wait for the pan." Its state (`ChatFieldDrag.Progress`) is
   reset with the pill's spring however the drag ends (`fieldDragEnded`), so a cancelled drag (the
   panel opening on an agent answer mid-drag, or a system interruption) springs back too. **The
   panel opening cuts a held drag off itself (amended 2026-11-22):** UIKit cancels an active pan once
   it is actually turned off, but the configuration update turning the pan off (`isEnabled`) did not
   end a drag already held (a UI run showed it running on to its let-go with the swell held), so the chat's `onChange(of: chatExpanded)` calls `ChatFieldPan.Cut`, which sets
   the held pan to cancelled (`Recognizer.cut`; a pan with no drag held is left as it is). The text
   counts as at its end within `ChatViewLayout.fieldTextEndTolerance` (0.1 pt) of the end its sizes
   give (`ChatFieldPan.Coordinator.isAtEnd`, amended 2026-11-22): UIKit holds the text on its own
   value, which read a hair short of it, and the field then never got its share. **The release policy** (`ChatFieldDrag.opens(letGo:)`, amended 2026-11-21):
   only a finished drag can open the panel. It opens when its swell (its upward travel, counted
   only while it goes more up than sideways) reaches `fieldDragOpenDistance` (60 pt), or when its
   predicted end does: the travel plus `ChatViewLayout.fieldFlickCarry` (0.25 s) of travel at the
   let-go velocity (`ChatFieldDrag.predictedEnd`), which is SwiftUI's own projection
   (`DragGesture.Value.predictedEndTranslation`), and only when that predicted end is more up than
   sideways. The parity is for equivalent samples (amended 2026-11-21): a let-go with the same
   travel and velocity SwiftUI's drag reported, on a drag that passes the begin rule, opens the
   panel exactly when it did before the pan; it is not a promise for every physical flick, which
   UIKit's pan and SwiftUI's drag measure in their own ways. A drag 30 pt up
   let go at 90 pt/s predicts 52.5 pt and settles back; at 120 pt/s it predicts 60 pt and opens. The
   pan stays on while the field has focus (mock v15 M2: "Type a question ... Drag up: your words ride
   along"), so a short draft in the focused field opens the panel the same way and keeps its words,
   and its keyboard (amended 2026-11-23, mock v15 H2: "Both open above the keyboard"): the reply
   field and the panel's input are two text fields, each with its own focus value
   (`DynamicIslandChat.InputFocus`), and the panel's opening (`onChange(of: isExpanded)`) moves the
   focus a typed-in field holds to the panel's input. SwiftUI documents no order between that action
   and the field's removal, so the swipe UI tests' drags from the typed-in field check on screen that
   the panel's input has the keyboard. One shared value had let the field's focus go with it as it
   left, and the panel opened with no keyboard (UI run 2026-11-23);
   only the open panel and the tutorial turn it off. *Superseded 2026-11-21 (it carried a flick about
   twice as far as SwiftUI's drag had, so slower flicks opened the panel):* "only a finished drag can
   open the panel, from its swell or a flick's predicted swell (`ChatFieldDrag.predictedEnd`, a
   scroll view's normal deceleration)." *Superseded
   2026-11-21 (a short drag on the field ended as a tap and focused it):* "The drag's state is a
   `@GestureState` (`ChatFieldDrag.Progress`) reset with the pill's spring, so a cancelled drag (the
   panel opening on an agent answer mid-drag, a system interruption) springs back too; the let-go
   only decides whether the panel opens." The drag holds the user-interaction freeze through `ChatSwipeHold` under
   its own id (`ChatThreadView.fieldDragHoldId`) from its start until its swell has settled
   (`ChatThreadView.fieldDragSettle`, the pill spring's own `settlingDuration`, so the two cannot
   drift apart) plus the freeze rule's cooldown (`ChatViewLayout.freezeCooldown`, the part of
   `swipeSettleHold` past the swipe spring) after it ends, finished or cancelled: one
   `ChatSwipeHold.release(_:after:)` at the let-go, which a newer drag's `begin` cancels.
   *Superseded 2026-11-21:* "One timer chain does both: at the settle the bar takes the field's
   height, after the cooldown the freeze is released, so the hold always lasts at least the settle
   plus the cooldown."
   VoiceOver opens the panel with the named action "Show TabMail chat" on the element it focuses:
   the text field, the sent words while the agent works, the waveform while dictating
   (`showChatAction`), only while the panel is closed. Not in the tutorial, whose steps open the chat themselves
   (*amended 2026-11-25:* in the tutorial only at part 2's drag-up step, `FieldMove.dragUp`, for the
   drag and the action alike, `ChatThreadView` `opensPanel`). The panel stays dimmed
   with the rest of the chat as built (the ghost dims with it). Tests: `ChatFieldDragTests`,
   `ChatSwipeUITests.testDragUpOnTheReplyFieldOpensTheChatPanel`,
   `testShortDragUpOnTheReplyFieldSettlesBack` and `testDraggedOpenPanelClosesOnCloseAndOnTheDim`
   (taps), `ChatReplyFieldTests.fieldDragWiring`, the pan's rules in `ChatFieldDragTests`, and
   `testDragUpInOverflowingTextScrollsIt` (the text keeps a drag short of its end: scrolled to its
   top, a drag up within its scroll room moves another line to the top, read by tapping the
   top-left corner and typing a mark, and the panel stays shut),
   `testDragUpInOverflowingTextPastItsEndOpensThePanel` (signed in, the same drag carried past the
   end opens the panel, whose editor holds the whole draft and keeps its focus, inside the panel
   and above the keyboard when one shows), `testDragUpPastTheOpenDistanceInsideTheTextsRoomIsAllTheTexts` (a
   sixteen-line draft: a drag past the open distance inside the text's room leaves the field's
   glass still and the panel shut), `testDragUpPastTheTextsEndByLessThanTheOpenDistanceSettlesBack`
   (past the open distance in all but past the end by less: the glass rises only by the rest, the
   panel stays shut, and the debug marker's `over`, which the field's pan must have read, shows the
   text reached its end and never went past it),
   `testDoubleTapInOverflowingTextSelectsAWordToReplace` (the text view's own selection in an
   overflowing draft: the typed word replaces the double-tapped one),
   `ChatFieldDragTests.fieldShareOfATextDrag` and `panSharesWithTheTextUnderTheTouch` (the field's
   share, from a touch-down offset that is not zero; `handOffClearsOnAReversal` and
   `diagonalThenStraightUp` the hand-off's state, both axes; `handOffSurvivesATextScrollTheFingerDidNotMake`
   the hand-off kept through a scroll of the text the finger did not make, a flick let go there, and
   dropped by the finger coming back down, also after such a move; `handOffDropsWhenTheTextShowsTheFingersMoveLate` the
   finger's reversal read when the text shows it a sample late, at a second crossing or at a rested
   let-go; `handOffFoundOnAMoveDownCountsThatMove` a reversal in the very sample the text first shows
   its end; `reversalHistoryEndsWithItsHandOff` each hand-off reading only its own reversal, after a
   second crossing and in the next drag; `reversalSlack` the rule's own boundary and `reversalSlackThroughThePan` the same boundary through the
   pan's share, speed included; `slowReversalAddsUp` a descent in half-point samples adding up past it; `pillHeightIgnoresTheSwellsRemainder` the bar's height through the swell's
   floating-point remainder; `handOffInsideACrossingSample` and
   `handOffInsideACrossingSampleAfterAReversal` the hand-off inside a sample that crosses the end, where
   the text reached it; `upwardShareCountsFromTheSecondHandOff` the upward share after a reversal,
   `handOffWithNoUpwardMove` a crossing with no upward move, `noShareWhileTheTextHasTheDrag` no
   travel and no speed in the text, up or down; `textUnderTheTouchDoesNotBounce` the
   no-bounce rule; `textViewOrdering` pins the pan beside the text's scroll and not beside any other
   pan in or on the text view, a selection handle's among them; the first was
   `testDragUpInOverflowingTextScrollsItAndShortTextOpens`, whose short half ran signed out, where
   the sign-in bar replaces the panel's editor), the text's long press
   (`testLongPressInTheFocusedFieldMovesTheCaret`: a held press at the text's start puts the caret
   there; `testLongPressThenDragUpInTheFocusedFieldStaysTheTexts`: a held press then a drag up
   stays the text's; `ChatFieldDragTests.textViewOrdering`: the long press never waits for the
   field's drag), `testDragUpOnAShortFocusedDraftOpensThePanelWithIt`
   (signed in through the fixture's `--chat-swipe-signed-in`: the panel's editor holds the draft
   and keeps its focus, above the keyboard where one shows, and Close gives the field back without
   it; `testDragUpOnTheUnfocusedSignedInFieldOpensThePanelWithTheKeyboardDown`: with no keyboard
   the panel opens with none; `ChatReplyFieldTests.fieldDragWiring` pins the two focus values and
   the hand-over, in code, not comments),
   `testDragCutOffByThePanelOpeningSettlesAndTheNextDragWorks` (the fixture's
   `--chat-swipe-open-panel-under-drag` opens the panel the moment the debug marker sees the held
   drag swollen past the open distance, which turns the pan off: the marker records the opening's
   request and then the cut, in that order, so the drag ended with the finger still down (the
   panel's own opening is read from its Close button); the freeze is
   released, the field is back at rest, the next drag opens),
   `testOpenActionsDragUpOnTheReplyFieldOnlyCloses` and the back swipes that start at the field
   (`testNothingOpenRightDragOnTheReplyFieldGoesBack`, `testNothingOpenEdgeDragOnTheReplyFieldGoesBack`
   from the margin beside it, and `testNothingOpenEdgeDragStartingOnTheReplyFieldGoesBack` from
   the field's glass where it overlaps the back swipe's zone at the left edge).
   `testDraggedOpenPanelClosesOnCloseAndOnTheDim` taps the dim halfway between the nav bar's bottom
   and the open panel's top as the marker reads it, and checks the dim's own tap handler counted the
   tap (`ChatFieldDragMarker.dimTapped`), so a tap that lands on the panel cannot pass. The swell and the settle are covered by
   `ChatSwipeUITests.testShortDragOnTheReplyFieldKeepsTheChat`, which reads the debug marker
   `ChatFieldDragMarker` (the newest row's largest move from the drag's start until well after the
   settle, whether the freeze is still held halfway through the cooldown, and how far the glass's
   top rose while the finger was down against where it rests after), by
   `testDragThatOpensThePanelReleasesTheFreeze` (the same marker's freeze state) and by
   `ChatReplyFieldTests.fieldDragSettleIsThePillSpring` (the settle is the pill spring's).
   (`fieldDragSettleFences`, which pinned the deleted settle token, gate and timer chain, was
   removed with them on 2026-11-21.) The VoiceOver action:
   `ChatThreadLayoutTests.showChatActionOpensThePanel`.

   **Amendment 2026-11-25: the open panel closes like a sheet.** In the chat view the panel closes
   on a drag down on its header (the drag, or a flick's predicted end), or on a pull of its history
   down past the history's top, let go. A drag in a history that is not at its top scrolls it, so
   the history scrolls to its top first and only then does a pull close the panel. The history
   bounces even when it fits, so a short history can be pulled too. Both go
   `ChatViewLayout.panelCloseDistance`, the distance the drag up opens it by. For the pull that is
   the history's own travel past its top, which the rubber band keeps under the finger's. Only the
   let-go closes it (the scroll leaving `.interacting`), never a bounce settling. Both close the
   panel as Close does: the history and the words in the input stay, and nothing is sent. The other
   pills are unchanged: the header drag and the bounce are the chat view's only (`replyField != nil`).
   A tap outside the panel already closed it (the page's dim, decision 20's amendment). Tests:
   `ChatReplyFieldTests.panelPull` and `panelPullWiring`,
   `ChatSwipeUITests.testDragDownOnTheOpenPanelsHeaderClosesItKeepingTheDraft`,
   `testPullingTheOpenPanelsHistoryDownPastItsTopClosesIt` (a short pull leaves it open) and
   `testDragInsideTheOpenPanelsHistoryScrollsIt` (a drag in a long history scrolls and leaves it open).

22. **The first-time drag tip (amendment 2026-11-20).** Once, above the collapsed reply field, a
   tip in today's TipKit style (`ChatFieldDragTip`, behind the onboarding gate, shown at most once)
   says "Drag up to see what you asked TabMail about this conversation." It is an inline `TipView`
   with `arrowEdge: .bottom` in an overlay whose bottom sits on the field's top, not a popover: it
   pushes no layout and takes no touch from the field, so the user's first tap focuses the field
   and their first drag opens the panel (a popover tip would swallow that first touch). It goes
   away for good when a drag starts, the field takes focus, the panel opens, or on its own close
   button (TipKit invalidates it with `.tipClosed`; the drag, the focus and the panel opening call
   `ChatFieldDragTip.close()`, `invalidate(reason: .actionPerformed)`), and is not shown over the open panel or in the
   tutorial; there is no tutorial step for it. The overlay hangs on the whole stack in
   `pill(on:)`, so it sits above "Replying only to" and the no-reply notice, never over them. It shows
   only while the whole card fits between the header's bottom and the field stack's top
   (`ChatFieldDragTipPlace`, amended 2026-11-21): at a large text size, in landscape (supported on
   iPhone) or above a tall draft the card could run off the top of the screen, so it waits for room
   instead, not shown and still eligible for its one showing. `ViewThatFits` measures the card
   without showing it, but keeps a refused card in the accessibility tree, where VoiceOver read a
   tip nobody sees, and hiding it there did not take. So a refused card leaves the view, and is
   offered again when the room's height or width or the text size changes (amended 2026-12-22,
   #1255). An ended card leaves by the place's own state, read from the tip's status updates: after a
   tap on the field, the tip ended while the keyboard was changing the room, and `TipView` alone left
   its card on screen (amended 2026-12-22, #2092). Tests:
   `ChatReplyFieldTests.fieldDragTip`, `ChatFieldDragTests.firstDragWithTheTipOpens`,
   `ChatSwipeUITests.testFieldDragTipShowsAndLeavesTheFieldItsTouches` (launched with
   `--chat-field-drag-tip`, which resets the TipKit datastore and forces the tip on),
   `testFieldDragTipCardIsWholeOrWaitsForRoom` (forced on, for the card's geometry: landscape at a
   large text size, read once the card shows or waits, then upright; the whole card read from the
   debug marker `ChatFieldDragMarker.TipCard`, the waiting from `ChatFieldDragMarker.TipWait` on
   the tip's place). The tip's lifecycle is tested under the app's own TipKit rules, nothing forced,
   on a datastore of the test's own that a relaunch keeps (`--chat-field-drag-tip-store`, emptied
   first with `--chat-field-drag-tip-fresh`; amended 2026-11-21, since forcing the tip on bypasses
   its eligibility and brings it back after it is ended). The app configures TipKit once with its
   live pacing and the debug fixture changes only where the datastore is: one fixed folder of the
   swipe fixture's (`TabMailApp.fieldDragTipTestStore`, honoured only with `--chat-swipe-ui-test`;
   amended 2026-11-22); a debug launch on it stops when the folder cannot be prepared or TipKit
   cannot open it, so the lifecycle tests never run without their store. Those launches mark the chat's AI summaries notice as already shown for
   that launch only, since with the onboarding gate open it would otherwise open over the first
   landing of a fresh install:
   `testFieldDragTipWaitingForRoomKeepsItsOneShowing` (landscape at the largest text size the tip
   waits, shows no card and leaves none of its words to VoiceOver; relaunched upright on the same datastore it shows whole),
   `testFieldDragTipWaitingForRoomShowsOnceTheDeviceTurnsUpright` (the same wait ends in the open chat once
   the device turns upright), `testFieldDragTipStaysGoneAfterAShortDrag`, `testFieldDragTipStaysGoneAfterATap`
   and `testFieldDragTipStaysGoneAfterItsCloseButton` (ended, it stays gone in the chat opened again and after
   a relaunch on the same datastore), and
   `testFieldDragTipShownOnceStaysGoneAfterLeavingTheChat` (shown at most once: after its whole card
   has shown, leaving the chat without touching the field or the tip spends it).

23. **A new email rises into the open chat (amendment 2026-11-20).** When the newest email changes
   after the chat has landed (`ChatArrival.isArrival`), the new bubble rises from behind the reply
   field (`.move(edge: .bottom)`) over `ChatViewLayout.arrivalRiseDuration` (0.42 s) and the rows
   above move up with it: the stack's layout animates with the same rise, so the row's height grows
   inside the animation. While the landing still holds the chat at the bottom, the arrival re-pins
   it through the landing's own target in the same animation, so the new email ends fully above the
   field. Under Reduce Motion the space opens at once (no layout animation, the chat jumps up) and
   the bubble fades in over `arrivalFadeDuration` (0.2 s). The open's own load never animates, and
   only the arriving row has the transition, so Reduce Motion does not fade in a load's rows. The
   user's own newest email (their reply, filed from Sent) is not an arrival and does not rise.
   Not decided here and left for later work: the AI Suggestion's working bubble and its growth into
   the ghost. *Since built:* decision 16's working-bubble amendment (2026-11-20). Tests: `ChatArrivalTests`, `ChatThreadLayoutTests.arrivalEndsAboveTheField`,
   `ChatReplyFieldTests.arrivalWiring`, and `ChatThreadLayoutTests.arrivalInALongChatMovesItUpWithTheRise`
   (2026-11-21: the first chat is shorter than the screen and has nothing to scroll; in a chat
   longer than the screen, held at its bottom, the scroll position as drawn passes through places
   between where it was and where it ends, rather than jumping in one frame, and the new email
   ends at the bar, on screen, as far above the field as the newest email was before it; it
   measures the chat's motion, not the row's own transition).

24. **A new email starts as an empty chat (amendment 2026-11-21).** With the chat view on, the mailbox
   list's compose button pushes an empty chat (`ChatNewThreadView`, `ChatNewThreadModel`) instead of
   presenting compose; off, compose opens as before (`ChatNewThreadRoute.composeButton`, renamed
   `ChatNewThreadRoute.newEmail` on 2026-11-22 when every new email took it, the setting read once at
   the tap). A second rule, separate from the chat view setting, decides with it:
   signed out of TabMail (mail only), compose opens even with the setting on, since the chat's field
   cannot send then and compose is the only way left to write. The setting alone does not show this
   case: signing out keeps the last known plan (`AISubscriptionGate.noteSignedOut`), so
   `ChatViewConfig.opensInChat` can still read on while mail navigation stays. So both the compose
   button and a saved draft's reopen ask for the session too (`signedIn:`, read at the tap or as the
   open starts; review ruling 2026-11-22). The mailbox list (`InboxView`) is the list of every folder, so this is the
   compose button of the Inbox, Sent, Drafts and every other folder alike. Other ways of starting an
   email (a contact, the email screen, links, the iPad split view) still opened compose until the
   2026-11-22 amendment (*Every new email*, below), which sends them to the chat too.
   - *The chat.* The header sits where every chat's header is, with one empty avatar and "Add
     recipient" until people are picked (`ChatHeaderView(people:emptyTitle:hint:)`); the line under
     it reads "New email" (the subject a link brought or a reopened draft holds, since 2026-11-22);
     the chat area says "New email. Type what you want to say, or ask TabMail
     to write it.", then "New email to Maria and Sam." once people are picked
     (`ChatNewDraft.recipientsLine`). The field is the chat's reply field (`ChatReplyField.newEmail`,
     `ChatNewEmailField`) with "Message or ask anything", an "e.g." line from its own config set
     (`ChatSuggestionConfig.newEmailExamples`), focus as it opens, and a paperclip at the end of the
     text (Photos, Camera, Files; `ChatPaperclipButton`, sized by `FieldButtonSlot`); the row's mic,
     text and Send keep their places. Its field takes the same drag up as a thread's (decision 21:
     `ChatFieldPan`, `ChatFieldDrag`, VoiceOver "Show TabMail chat") to open the TabMail chat, since
     its Send writes the email itself and the drag is the way to ask TabMail to do something.
     `DynamicIslandChat.isInboxChat` is false for it, so none of
     the inbox chat's history, reminders or idle clear applies.
   - *Add recipient.* The header's tap opens the "Reply to" sheet (untitled in every mode since
     ios#1890: its From and To sections say what it is; To shows once someone is listed), starting from the people already picked (none at first) with its
     contact search and typed address; Done needs someone ticked (`ChatReplyToChoice.canFinish`), and
     its result replaces the picked people (`ChatNewDraft.people(after:current:)`). The user's own
     addresses (every account's address, read as the chat opens) are never added
     (`ChatReplyToChoice.add(_:name:ownAddresses:)`), as in the "Reply to" sheet. **Amended
     2026-11-28:** they are added when typed or picked, as anyone is (decision 11's amendment of that
     date; `ChatReplyToChoice.add(_:name:)`). Cancel closes the
     sheet and leaves the picked people as they were. No "Recent" section: a recent-people source is
     separate work. **Amended 2026-11-22 (ios#1177):** the sheet now has it.
   - *Recent people.* Below "Add someone", a "Recent" section lists the people the user recently
     sent email to (`ChatReplyToSheet(recentPeople:)`, read by `ChatRecentPeople.load` as the sheet
     opens): the To, Cc then Bcc people of the newest `ChatViewConfig.recentPeopleScanCount` emails
     across the folders whose role is Sent, newest first, each once, at most
     `ChatViewConfig.recentPeopleCount`, each under the newest name a sent email's recipient fields
     give them (else the part of the address before the @; a sent email's From is the user and names
     nobody), never the user's own addresses (every account's, from the same read, #1260). Each Sent folder's newest are read on its own
     (folderId, date) index and the newest of those kept (`SearchView.recentHeaders`), so no read
     sorts a whole Sent history; with no Sent folder nothing is read. The read takes the raw GRDB
     pool (`AppDatabase.rawPool`), as the search's local pass does, so it never waits for the
     notification staging merge that `PrioritizedDatabase`'s async read runs first. In demo mode only the demo
     account's Sent folder, otherwise only real accounts' (`Folder.demoScope`, demo state read as the
     sheet opens). It is computed from the stored headers each time and nothing new is stored
     (ADR-004). A row shows only someone not in the list above (`ChatReplyToChoice.unlisted`); a tap
     adds them there, ticked, and clears the search, as a search result does (so Done does not add
     the typed text too). A read that fails shows no Recent section. The "Reply to" sheet of an
     email's chat has no Recent section. Tests: `ChatRecentPeopleTests.swift` (the people, their
     order and names, the Sent-folder read against a real database including demo mode and the scan
     across folders, the section on screen with Done and Cancel).
   - *Attachments.* Picked photos and videos, a camera photo and files wait above the field
     (`ChatAttachmentTray`: photos as thumbnails, files as chips, each with an x). They are named and
     typed by the rules compose uses (`DraftAttachmentImport`, moved out of `ComposeView` with tests
     pinning its behaviour first), and picked photos load through the loader compose uses
     (`DraftAttachmentImport.loadPicked`); a save waits for photos still loading
     (`ComposeAttachmentCarryGate`); items that do not load are listed in "Couldn't add". A file
     whose name the attachment store refuses is listed there too and never joins the email, in the
     chat and in compose alike, so a file never makes the email's saves fail
     (`DraftAttachmentImport.importFiles`, 2026-12-23, #1227).
   - *Send.* With nobody picked, Send asks "Who is this to?" ("Add at least one recipient to send
     this email.", Add recipient / Cancel) and the words and attachments stay
     (`ChatNewDraft.send(people:)`); Cancel closes the ask and changes nothing. Writing the email for
     its recipients, the compose card that follows, and the Sending bubble after the card's Send are
     later work; until then Send with people picked does nothing, and keeps the words and
     attachments. (Built 2026-11-24: *The compose card and its Send*, below.)
   - *The agent chat.* Each new email's chat has its own session key, in memory only
     (`ChatNewEmailField.newSessionKey`, held by `ChatNewThreadModel.sessionKey`), never carried into
     another chat; no chat turn is stored for it (ADR-004). The screen ends it as it closes
     (`ChatPillState.endSession`), since nothing else would (2026-11-22).
   - *The draft.* Its key is `chat-new:<uuid>` (`Draft.newEmailKey`, `Draft.isNewEmailKey`): local to
     the device, like every draft key, and never written to a provider or a wire header (the placeholder
     header's id is made colon-safe from it as for every key); no migration. Nothing is asked when
     leaving: Back and the app going to the background save the draft silently when there is
     something to keep (`ChatNewDraft.needsSave`): a chat with no saved draft saves only words or
     attachments (people alone are not kept, and an empty chat leaves nothing in Drafts); a saved
     draft is saved whenever what the chat holds changed, emptied included. Nothing here deletes a
     draft: an emptied draft is removed only by compose's Discard. The save is compose's own writer,
     which compose's Save also uses (`ComposeDraftSave.run`: a fail-closed read, the attachments
     staged, the row saved through the chat's generation (`ComposeGenerationCursor`), staged or
     superseded files removed only after the commit), then `queueDraftSave` (`ChatNewDraftSave.run`);
     the background, and the screen closing other than by Back, save what the email holds at once,
     since the app may be ended while a photo is still loading, then again once that photo is in
     (2026-12-23, #1202). The background's second save runs only while the chat still writes
     that email (`ChatNewThreadModel.isLeft`). The closing's
     (`ChatNewThreadModel.saveAsClosed`) carries the time the chat closed, so it is skipped when the
     reopened draft was saved since (`DraftStore.applySave`): older words never replace newer ones.
     A save still waiting for a photo writes nothing once the email was sent, discarded or left
     without saving (`ChatNewThreadModel.letGo`: the chat may be shown again while it waits);
     a subject, Cc or Bcc the row already holds is kept (a new row gets the ones a link brought,
     *Every new email*, below). In Drafts, a draft with no subject reads
     "Draft (no subject yet)" in the list and in Triage alike (`MessageRowView.subjectLine`); display
     only, the stored and uploaded subject stays empty. Back leaves
     only once the save is durable; a refused save keeps the chat open and offers "Leave without
     saving" or "Stay", and a photo that failed while Back waited for it keeps the chat open with
     "Couldn't add" shown. Back waits for loading photos only
     `ChatViewConfig.newEmailPhotoWaitSeconds`, dimmed meanwhile, since the photo library may never
     answer; then it asks: "Leave without them" (one photo: "it") saves the draft without those photos and leaves
     (they are not added when they land, `ChatNewThreadModel.leavesOutLoadingPhotos`; words entered
     meanwhile are saved as the chat closes), "Stay" keeps the chat (2026-12-23, #1202). These alerts sit on the screen's container, not on
     the new email: Back stays when the chat becomes the sent email's thread, and must still be able
     to answer. One of them shows at a time: while "Couldn't add" is up, the photo question and a
     refused save wait for the next Back. Back replaces the system Back; the system back swipes go back only while there is nothing to save
     (`ChatNewThreadModel.savesBeforeLeaving` false: no unsaved words or files, no photo still loading, no save
     running and no saved draft's push waiting, as while a send shows Sending and on the sent email's thread), through `ChatBackSwipeGate`. With something to save the swipe does not start: a swipe cannot
     wait for a save or show a refused one, so Back stays the way out (ios#1891, 2026-12-10). The gate passes on to UIKit's
     own delegate only the questions the delegate protocol declares: UIKit's private touch check, asked first, refuses every
     touch while the system Back is hidden, and passed on it kept both swipes from starting on device (amended 2026-12-11).
     The screen closing any other way (on iPad, another mailbox picked while it is open replaces the
     list it sits on) saves the draft the same way, unless "Leave without saving" was chosen. The
     contract is that a new email's words and files are never lost without the user seeing why: Back
     and the background keep the chat and say so when a save is refused. When the save is refused as the
     screen closes any other way (another email opened beside it, a notification tapped in either
     orientation; on iPhone, picking a mailbox keeps the new email open), the email comes back (2026-12-26,
     #1227): the mail root (`ChatNewEmailReturnHost`) shows it as the cover every other new email uses
     (`ChatNewEmailCover`), on the same model, with the alert Back shows, over what the user opened. It
     waits for a sheet, cover or alert in its way, comes back once however often its screen closed, and
     not at all when its card sent, discarded or saved the email, when its screen is shown again before
     then, or when a save worked meanwhile. A screen it was only covered on closes itself when shown
     again after that, so the email is never open twice (`hasComeBack`). A late photo's save brings the
     email back too, but not when a newer version of the draft won or the draft is gone
     (`ChatNewDraftSave.staleMessage`). A photo of an earlier closing whose save is refused while the
     email is already back brings it back once more after the user decided: accepted, no words are
     lost. Its draft stays marked open until the user decides. A saved draft the mail root opens takes a
     new email's cover away and gives it back when it closes (2026-12-30, #2414). A field's words live only
     as long as its screen, so the model keeps them as each screen closes (`ChatNewThreadModel.closed`)
     and the next screen starts with them, whatever closed the one before; else the empty field's next words were saved
     over the draft. An email that had already come back once closes itself instead; its words are in Drafts.
     What presents the chat goes on holding the email it opened with after that one's
     card sent, discarded or saved it: a screen opened on it shows the email the chat had gone on to
     (`ChatNewThreadModel.shown`), with the words typed for it, so a sent email is never offered for
     sending again. That is the next new email even where the chat was already the sent email's thread. Nothing
     more is stored: the words are lost if the app ends, or the mail root is replaced (the demo, a
     sign-out), before then. On a full iPhone (`ComposeDraftSave.isStorageFull`: the database or the attachments' files) the reason
     shown is that the storage is full and what to do, here, after Back and in compose; every other
     refusal shows its own. The camera's cover does not
     close it. While the chat is open its draft is exempt from eviction (`DraftSessionRegistry`),
     given back only once the closing save is done.
   - *Reopening.* A `chat-new:` draft opened from any path while the chat view is on reopens as its
     chat (`ChatNewThreadRoute.savedDraft`, decided in `DraftComposePresenter` once its preparation
     has checked the row), with the words in the field, the attachments above it, the people its To
     names (an address without a saved name shows its fallback name) and "Draft, saved <time>"
     (`ChatNewDraft.savedLine`). A person still under the name the draft gives keeps the draft's own
     spelling on save; one picked again under another name is written as picked (2026-11-22). With
     the chat view off, signed out, or for any other key, the draft opens in
     compose as before. A draft with no local row (another device, a reinstall) has no `chat-new:`
     key to find, so it is adopted as any server draft is and opens in compose. Attachments that cannot
     be read block saving from the chat, so the saved files are never replaced by an empty set, and
     the chat says so as it opens ("Attachments couldn't be loaded", 2026-11-22). The
     saved-draft path of decision 9's 2026-11-15 amendment is unchanged for every other draft.
   - *Every new email (amendment 2026-11-22, ios#1191).* The chat replaces compose for every new
     email, not only the list's compose button: the email screen's compose button, a contact pill in a
     TabMail chat, a `mailto:` link tapped in an email, and a `mailto:` URL from outside the app
     (TabMail as the default email app). One rule decides for all of them
     (`ChatNewThreadRoute.newEmail`: chat view on and signed in, the setting and the session read once
     as the request arrives); otherwise compose opens filled with what the request brought, as before.
     Replies, forwards and the undo-send reopen are not new emails and are unchanged.
     - *Where it comes up.* Except for the list's compose button, which pushes as above, the chat
       comes up where compose came up: a full-screen cover with its own navigation stack, whose Back
       closes it (`ChatNewEmailCover`, `ChatNewEmailCoverView`). The cover shows only what was
       captured as the request arrived.
     - *What a link brought.* Its To entries become the picked people (`ChatNewDraft.people(fromTo:)`,
       as a reopened draft's To: a quoted name with a comma stays one person, and entries that name
       no address are written back as written). Its body becomes the field's starting words, editable.
       Its subject shows in the line under the header instead of "New email"
       (`ChatNewEmailSubjectLine(subject:)`), and its Cc and Bcc as "Cc: Sam." and "Bcc: Alex." lines
       in the chat area under the recipients line (`ChatNewDraft.copyLine`). Add recipient edits To
       only; the subject, Cc and Bcc are changed on the compose card, and Bcc never becomes To or Cc.
       They are written into the draft on its first save (`ChatNewDraft.Carried`,
       `ChatNewDraftSave.run(carried:)`); a reopened draft shows its own subject, Cc and Bcc the same
       way and keeps them.
     - *Saving.* What the link brought is the chat's starting point
       (`ChatNewDraft.needsSave(current:saved:opened:)`): Back, or the app going to the background,
       saves nothing until the user typed, picked or attached something beyond it, so a link opened by mistake leaves nothing in Drafts
       and tapping it again starts over.
     - *The account.* The chat starts from the primary account (`Account.primary`: the active primary
       account, else the oldest active one), the rule the list's compose button already used, now one
       function both use. Compose keeps its own default where it was given none.
     - *One screen takes each request, the one on top.* The list takes it only while no email is
       open over it (by a row, an email pill, or in Search); an open chat (`ChatThreadView`) while it
       is on screen with none of its own sheets or covers up; the email screen while it shows
       (`MessageDetailViewModel.isViewVisible`, so not while another screen is pushed over it),
       including the one in a chat's email card. Before this an open chat took no request, so a contact pill or a
       link did nothing while a chat was open. A request that arrives while another screen is
       presented over the chat, or while Search is open with no email opened in it, is not taken
       (as before for Search): the user taps again once it closes.
       A screen with a sheet or cover of its own up takes none either, its own new email's included
       (review ruling 2026-11-22): a second request never replaces a new email being written, and
       nothing is queued for later. The list counts every sheet and cover it presents
       (`InboxView.isAnyListPresentation`), the email screen its own (`isAnyCoverPresented`), a chat
       its own (`isAnyPresentation`). The list also takes none while the new email its compose
       button pushed is open (`newEmail`): that screen takes no request, so none is taken until it
       closes. On iPad the screen in the detail column stays on screen behind
       the list's Search or any other sheet or cover the list has up, so the list reports what it
       has up (`ListPresentationState`, written through `listPresentationWriter` on the list column)
       and the detail column's chat and email screen take nothing while it is up. The list writes it
       only as what it has up changes, never on disappearing: on iPhone a screen pushed over the
       list while Search is up (a notification tap, an email pill in Search's email) hides the list,
       not its Search (ADR-IOS-054: a list's `onDisappear` is no "user left" signal). Only the screens
       that open in the detail column read it (`listPresentationBesideDetail`: the selected email,
       `MessageDetailContainer`, and an email pill's email, `PushedMessageDestination`), so an email
       opened inside Search, which carries the list's environment, still takes the request.
       Some covers are presented out of every taking screen's sight: a draft a compose button opens
       (`ComposeToolbarButton`), an email pill's draft opened at the navigation's root
       (`MailNavigationView`), and an attachment preview (`AttachmentQuickLook`). So no screen takes
       a request while a compose or a draft is up anywhere (ADR-IOS-030's presentation count, which
       every `ComposeView` and `DraftComposePresenter` keeps, read as `AgentToolRouter.isComposeUp`)
       or while a preview is up (`PreviewFreezeGate`); one check, `ChatNewEmailCover.composeOrPreviewIsUp`,
       in all three screens (review ruling 2026-11-22). A preview counts from the moment its
       attachment starts downloading, so a request that comes during a slow download is not taken
       either. The attached-email sheet and a chat's swipe (with its settle hold) hold the same
       freeze, so they count as previews: no screen takes a request while one is up, a `mailto:`
       inside the attached email included. Popovers and sheets a screen's own parts show are not
       counted (the AI summaries notice and its report sheet, menus, alerts, a chat's email card),
       nor are the sheets and covers the navigation's root presents (templates, sign-in, the trial
       feedback sheet, the tutorial's sheets and replay cover). No tap in the app reaches a screen
       under one of these; a link from outside the app waits for it to close (next item). A request
       taken twice beneath a chat's email card could not be reproduced (ios#1259). An agent's compose released as a cover closes goes only to the screen
       whose chat asked for it, once that screen is shown and uncovered (ADR-IOS-053 amendment 2;
       before it, ADR-IOS-030's one global slot gave it to whichever screen observed it first,
       ios#1172).
     - *A link from outside opens over any screen (amendment 2026-12-26, #2287).* Only the inbox, an
       open chat and an open email take a request, so a `mailto:` link opened from another app did
       nothing over Mailboxes, the account and settings pages, Reminders, Calendar or Contacts, and
       nothing while a sheet was up. Such a link is now kept in `PendingMailtoStore` (memory only; a
       later one replaces it) and announced without its content. The mail screen on top takes it out
       inside the announcement, as it takes a tap (`ChatNewEmailCover.request`). If it is still there,
       the mail root presents the new email over the screen the user is on, which stays as it is
       (`ChatNewEmailReturnHost`, the presenter of an email that came back, #1227). Whoever takes it
       takes it out, so one new email opens. A new email started from the inbox in the chat view is a
       page, not a cover: the link's email opens over it, the first keeps its words, people, sender and
       files, and each has a draft of its own. While a sheet, cover, alert, compose or preview is up
       (also a picker, menu or question of that first email), or the tutorial runs, nobody takes it
       (`linkMustWait`), and the root looks again every
       `ChatViewConfig.refusedEmailReturnCheckMilliseconds`. A tip counts as something up, but the
       root closes it (`closeTipOverLink`): nobody would know that a link waits for it. The root also
       looks once as it appears, for a link that started the app or came while a sign-in or launch page
       was up. A tap on an address or a link inside the app keeps the rule above: nothing is queued for
       later. There is one root: the app has one window (`UIApplicationSupportsMultipleScenes` is
       false), and `RootView` shows one mail root at a time. Known limit, from reading the code, not
       tried: a change of that root is animated (the demo closes, a sign-out that keeps the mail
       accounts, a sign-in from there), so a link that arrives in that moment could be taken by the
       screen that leaves, and its new email lost; tapping the link again works. Rejected: going to the inbox first, which would leave a settings
       page with something half typed.
     - *The agent's compose waits for it.* The new email's chat cover keeps ADR-IOS-030's
       presentation count while it is up, as `DraftComposePresenter` does for a draft's chat, so an
       agent's compose finished meanwhile is queued and comes up once the cover closes, instead of
       being sent to a screen that is already presenting (review ruling 2026-11-22). The hold is
       the cover's own (`ChatPresenterComposeHold`): it does not hold the chat inside it, whose
       field's Send opens its card over the cover (ADR-IOS-030 amendment 2026-12-09, ios#1861).
     - *Logs.* Taking a request is logged without its recipients (debug logs are kept on the device
       and can be shared).
     - *A save whose push was refused (review ruling 2026-11-22).* A save writes the row on the
       device first and then queues its push to the server's Drafts; when only the queue refuses,
       the row still holds that version. From then on the row is what later saves compare with, not
       what the link brought: going back to the link's own words, or emptying the field, is saved
       over it, and the next save writes and queues the push again even when nothing changed
       (`ChatNewDraftSave.run` reports `committed`; `ChatNewThreadModel.pushPending`).
   - *Later, with the compose card.* The compose card stays today's compose; the chat's draft is
     deleted only once the card's Send has a durable outbox row (never-drop). The card's delivery and
     the Sending bubble come with that work, decided now so it is built on them:
     - The card reaches this chat through `ComposeOrigin`, the way every agent compose card reaches
       the screen that asked for it; the new chat counts as a chat origin and has no origin concept
       of its own.
     - The Sending bubble finds the email's outbox row by the email's own Message-ID (a new email
       has no In-Reply-To for `ChatUnsentReply` to find it by).
     - When that email's Sent copy lands, the new chat becomes the ordinary chat of its thread
       (`ChatThreadView`), as a reply's bubble hands over to its Sent copy (decision 10).
     - The undo toast follows the chat's rule for every send: it is hidden only for a send that has
       a Sending bubble, so a new email sent from this chat shows its bubble, not the toast.
     - Send's ask offers Add recipient: Done in the sheet it opens continues that Send for the people
       now picked, so the user does not press Send again; Cancel there leaves the words, files and
       picks as they were.
   - *The compose card and its Send (built 2026-11-24, #978).* Send with people picked sends the
     field's words to the agent as a new email to them; the agent's `email_compose` card opens over
     the chat (`openAgentCompose`) with the chat's people, Cc, Bcc, subject and attachments and the
     agent's words, on a draft of its own (since 2026-11-25 the words are the request of the new
     email's compose edit, not an agent turn, and the card carries the written email and its text
     version, decision 10) that the chat names (`ChatNewThreadModel.card`,
     `newCardDraftId`: a plain id, so a card closed with Save is an ordinary draft, which reopens in
     compose). A card the agent opens for another email (a reply or a forward) opens through the
     agent's one presenter (`composeView(account:onOutcome:)`), and its send is not this chat's.
     Closed with compose's Discard (`ComposeOutcome.discarded`, amended 2026-12-12 from the 2.0.0 build 407
     smoke), the chat goes on as the next new email in the same way as after a Send (below), with nothing
     of that email left to save, so with nothing typed since, the system back swipes go back and Back saves
     nothing; the words sent to the card go as the card reports it. Before, a Discard gave the words back like any unsent close, the swipes stayed, and
     Back saved the discarded words as a draft. A chat draft saved earlier is kept as saved, as compose's
     Discard keeps a saved draft (`discardDisposition`, #254). Closed with compose's Save
     (`ComposeOutcome.savedDraft`, amended 2026-12-12), the chat goes on the same way: the email is in the
     card's saved draft, so leaving the chat saves no second copy; a chat draft saved earlier is kept as saved, as after
     a Discard. Any other unsent close gives the words back.
     Once the card's Send has its durable outbox row (`ComposeOutcome.sent`):
     - The chat does not close. When the card has gone it goes on as the next new email to the same
       people, with the subject, Cc and Bcc it carries, only newer words in its field and no attachments, in a draft
       and agent session of its own (`ChatNewThreadModel.init(after:)`; left as it is, it saves
       nothing, and the sent email's discarded generation is never written again). The sent email's
       chat draft, if it was saved, is discarded through compose's own Discard after any save in
       flight, except a reopened draft whose attachments could not be read: it is kept as it is, as
       its save is refused, since those files were not in the email sent and may exist only in that
       draft (`ChatNewThreadModel.discardSavedDraft`, `ComposeDraftDiscard`, which removes the
       server's copy too), and its session ends. The sent words leave the field as the
       card reports the send (`ChatFieldFill.completed`, a thread's rule); words typed since are newer: they stay in
       the field and are the next email's (`DynamicIslandChat.startNewEmail`, amended 2026-12-25; before, the next
       email's start emptied the field whatever it held). Once the chat becomes the sent email's thread (below), its
       field is gone and they are saved as the next email's draft at once (`ChatNewThreadView.readThread`, amended
       2026-12-25; before, they were in memory only until Back closed the chat).
     - The chat shows the email's Sending bubble (`ChatUnsentReplyBubble`: the fill, "Sending · Undo
       Ns", Not sent with Retry and Delete) for that send's outbox row, found by the card's draft id,
       which the row keeps (`ChatNewEmailSend`, one observation). This replaces the plan above to
       find the row by the email's Message-ID: the row is found by its draft, and the Message-ID the
       row names (`OutboxMessage.sentMessageId`) is kept with the chat's key, so the Sent copy is
       still found after the row has gone. A compose the bubble's Undo reopens keeps the card's
       draft, so its send again is found the same way.
     - *One layout for the user's side (amended 2026-11-26).* A new email's chat shows its send
       through the thread's own rows (`ChatOutgoingRows`, used by `ChatThreadView` and
       `ChatNewThreadView`): the outbox bubbles, hidden while a bubble is held; the bubble held while
       its card is up, which turns into the newest outbox bubble as the hold ends (one morph id,
       `ChatOutgoing.sentMorphId`, and one ending, `ChatOutgoing.endAnimation`: a spring after a send
       the chat shows, at once under Reduce Motion or with nothing sent); else the field's message;
       else the chat's own last row (a thread's AI Suggestion, nothing in a new email); then the gap
       above the field. *Superseded:* the new email's own copy of these rows, which showed the
       Sending bubble and the held message together while the card closed (the words twice, the
       second copy under the field), had no gap above the field, and dropped the held message with no
       morph; seen in the simulator 2026-11-26.
     - *An email's bubble hugs its words (amended 2026-11-26).* A bubble in the chat is as wide as
       the wider of its words and its Details pin, never wider (`ChatBubbleStack`: the words at the
       leading edge, the pin under them at the trailing edge), as the user's message and Sending
       bubbles hug theirs, so a sent email keeps its bubble's width when its Sending bubble gives way
       to it; long words wrap at the bubble column (`ChatViewLayout.bubbleMaxWidthFraction`).
       *Superseded:* a spacer before the pin, which took every email's bubble to the whole column.
     - *Every bubble of an email carries its Details pin (amended 2026-11-27, ios#1565).* The user's
       message from the field (`ChatFieldMessageBubble`), its Sending bubble (`ChatUnsentReplyBubble`)
       and the email's own bubble (`ChatBubbleView`) all lay out their words and the pin with
       `ChatBubbleStack`; the pin (`ChatDetailsPin(isActive:color:)`) is active only on the email's
       own bubble, whose tap opens the email, and inactive (dimmed, `ChatViewLayout.detailsPinInactiveOpacity`,
       not hit-testable, hidden from VoiceOver) while there is nothing to open. Active and inactive
       take the same size, so the same words keep one bubble, width and height, from the message
       through the Sending bubble to the sent email (`ChatBubbleWidthTests`). The AI Suggestion and
       its "Writing" dots carry no pin: a suggestion, not the user's email, with its own caption and
       tap. *Superseded:* the pin only on a stored email's bubble, so the bubble grew when the email's
       own bubble took the Sending bubble's place.
     - Its Undo is on the bubble with the chat view on (`ComposeScreen.newEmailChat`;
       `sendHasBubbleUndo` is true for that screen with no In-Reply-To), and the toast is not shown
       for it. The compose the bubble's Undo reopens records the bubble's screen
       (`undoAndReopen(_:bubbleScreen:)`, `ReopenSnapshot.openedOn`), so its send again keeps the
       bubble.
     - The bubble's Undo reopens the compose over the chat, not at RootView. The screens over
       RootView's that can hold a chat are an ordered stack (`PendingSendService.chatModals`): the
       Search sheet (`chatModalSheet`) and a new email's chat (`undoOutcomesPresented`). The one on
       top deals with an Undo's outcome: Search closes itself for it (`closesForOutcome`), a new
       email's chat presents the reopened compose and the "Couldn't undo" notice over itself
       (`reopen(presentedBy:)`, `undoFailureMessage(presentedBy:)`), and RootView presents only while
       none is open (`topLevelReopen`). That compose closed unsent returns to the new email's chat,
       to the same people, with only words typed since the send in its field.
     - Once the email's copy is in its account's Sent folder (the optimistic copy the send writes,
       or the server's, read by folder and Message-ID through `messageHeader_rfc822MessageId`), the
       chat is that email's thread for good (`ChatThreadView(opened:)` on the Sent copy): later
       replies land there, and the chat's own Back closes it. The change waits while anything is open
       over the new email (a card, a picker, "Add recipient", and since 2026-11-25 the TabMail panel,
       which the field's drag opens at will), which it would take down; it happens as the last of
       them closes. It also waits while the next email is being written or its card waits for a photo
       (`chatWorking`, 2026-12-25, #2181): only this chat's pill can take that card. And it waits until a card
       sent, discarded or saved has closed and the chat has gone on to the next email (`cardClosed`,
       2026-12-25, #2218): in between, the save at the change would write the email the card is done with. And it waits
       as long as the field shows a dictation (`fieldDictating`, #2218), whose words would be thrown away with the
       field: they are in the field as the wait ends. The panel
       is not part of `newEmailCovered`, which also decides whether a compose card may present (the
       panel's own cards present over it). The new email and the thread share one container (a `ZStack`, never a `Group`: a Group gives its
       modifiers to each child, so the change would run the screen's close and open and take down
       what it presents, a reopened compose included). In a cover the container is the chat's own `NavigationStack`
       (`inOwnStack`), with no `ZStack` in it: under one, a card over the chat was made anew (memory 181).
       There the thread's header comes up to a few frames after the thread (IOS-UI-015).
     - *The thread is read before it shows (amended 2026-11-26).* The chat reads the thread first
       (`ChatThreadOpened.read`) and becomes it only then, if nothing came over the new email
       meanwhile (else the next close reads it again), so the thread's first frame is the whole
       thread: its header, its field and the email on the user's side. It reads with the reads the
       thread makes anyway, in its order: its view model resolves the email
       (`MessageDetailViewModel.loadBody`, waited for only until `message` or `messageNotFound` is
       set, never for the body; since #1764 a chat's load reads no body at all),
       then its context (`ChatThreadContext.load`) tells the user's own emails apart. No new query.
       The header is the chat's own principal toolbar item, one for a page's whole life (in a cover made
       with each branch, IOS-UI-015): the
       new email's header, then the thread's (`ChatThreadHeader`, its people from the read, then
       kept by the thread, whose names' tap opens the thread's Reply to). A hosted thread
       (`ChatThreadView(opened:)`) brings no header item of its own. *Superseded (2026-11-26):*
       each branch's own principal item; the new email's left with it and the thread's came into
       the navigation bar 1 to 7 commits after the thread's content, so for those commits the bar
       had no header, on every swap.
       *Superseded:* "`ChatThreadView(messageId:)` on the Sent copy". Built from the copy's id, the
       thread read after it showed: a spinner frame with no header, no field and no email, the email
       fading in on the other person's side, then moving to the user's side once the context was
       read: a blink between the Sending bubble and the thread, seen in the simulator 2026-11-25 for
       a new email only (a reply's bubble hands over inside a thread already read).
     - Accepted: a card for another email opened from a new email's chat keeps the toast, which the
       chat's cover hides until it closes.
     - Known limits of the newer words, accepted 2026-12-25 (#2218); found by reading, not reproduced; no words are lost:
       - Newer words saved with the current email when the app went to the background are in Drafts twice, there and with
         the next email, once its card is discarded or saved: an email the user is done with is not written again.
       - The app going to the background just as a card closes saves the email the card is done with once more.
       - A save the user declined with "Leave without saving" is tried once more if the Sent copy arrives while the chat closes.
       - If the app stalls for as long as a sent card takes to close, the sent words stay in the field for the next email.
     - Known limits of a new email that comes back, accepted 2026-12-30 (#2414); no words are lost:
       - One whose closing save was refused, which the user reaches again before it comes back and leaves with
         "Leave without saving", comes back once more.
       - One that came back once and is then replaced by a saved draft closes itself; its words are in Drafts.
       - A chat taken away between Send on its card and the card's closing can leave a draft of the sent email.
   Tests: `ChatNewThreadTests` (routing, the pure decisions, the saves against a real database, the
   reopen route, the source wiring, including the camera's cover not closing the screen, which is
   checked only in the source: the simulator has no camera; since 2026-11-25 `fieldDragWiring`, the
   field's drag up, its freeze and the swap's wait for the panel, in the source because a hosted
   test can neither move the pan nor find it: SwiftUI keeps a representable's recognizer out of the
   views' `gestureRecognizers`), `ChatNewThreadScreenTests` (since 2026-11-25 `fieldOpensThePanel`,
   VoiceOver's Show TabMail chat, offered on the drag's condition, opening the panel and not offered
   over it, and `sentCopyWaitsForTheOpenPanel`, the swap to the thread waiting for the open panel; since
   2026-11-26 `sentCopyTurnsIntoTheThreadWithNoBlink`, every frame from the Sending bubble to the
   thread read from the screen's accessibility elements, none between the new email and the whole thread,
   for a Sent copy with its body (as the send's optimistic copy is written) and one without it (as a
   copy synced from the server is until its body is fetched), three swaps each; a frame is read after
   each Core Animation commit, never on a display-link tick, which can fall between SwiftUI's update
   and the commit that lays it out and read a navigation bar whose new title view has no size yet
   while the screen still draws the header before it; and `threadHeaderOpensReplyTo`, the thread's
   header in the chat's bar, its names opening Reply to; since 2026-11-26 `cardSendShowsTheWordsOnce`,
   the user's words read after each commit from the field's Send to the settled Sending bubble, never
   two of the user's bubbles one above the other, and the Sending bubble's gap above the field a
   thread's; the whole
   screen hosted: Back, background, closing and their alerts, the empty field, the tray, Send's ask,
   the sheet, the chat hidden by another screen and shown again keeping what was typed, the Drafts
   row and the opens from Drafts, since 2026-11-22 a link's chat saving on background only once
   changed, and since 2026-11-24 the card's Send: the chat kept as the next new email with the
   Sending bubble, its Undo reopening the compose over the chat, the thread once the Sent copy is
   in), `ChatUndoSendTests` and `ChatUndoSendRoutingTests` (since 2026-11-24 the new email's chat:
   the bubble rule, finding the send by the card's draft, the chat modal stack, the real Send and
   send again of its card), since 2026-12-25 (#2218) in `ChatNewThreadScreenTests` `newerWordsStayAfterTheCard`,
   `newerWordsAreSavedWhenTheThreadTakesOver`, `cardEndsBeforeTheThreadTakesOver` and `sentCopyWaitsForTheDictation`
   (words newer than the sent ones, and what the change to the thread waits for), `ChatNewEmailRequestTests` (every new email: the route, what a link brings and its
   draft, the primary account, the source wiring) and `ChatNewEmailRequestHostedTests` (each screen
   hosted taking a contact pill's or a link's request, or not, compose filled through the email
   screen when the request goes to compose, and the agent's compose waiting for the cover),
   `ComposeDraftSaveTests` (the shared writer
   against a real database), `DraftAttachmentImportTests`, and since 2026-11-26
   `ChatReplyFieldTests.newEmailSharesTheOutgoingRows` (both chats use the one set of rows and the
   one ending) and `ChatBubbleWidthTests` (an email's bubble as wide as the user's bubble of the
   same words, as wide as the pin for words narrower than it, the pin at the trailing edge).

25. **Choosing the account an email is sent from (amendment 2026-12-11, ios#1890).** One invariant: **a card is
   always signed as the account it sends from.**
   - *A thread's chat.* The "Reply to" sheet has a From row (`AccountFromPicker`, the list compose's own From
     also uses). It shows the account picked, else the account of the email the reply answers (the thread's
     newest: `ChatThreadView.sender`). Done keeps only a pick other than the one shown (`ChatThreadView.kept`),
     so with no pick From follows the newest email. The pick lives as long as the chat screen.
   - *Where a pick reaches.* The chat's own cards: the AI Suggestion's card, a swiped Forward, and the reply the
     field writes (`ChatFieldCompose.reply`), which is signed as the pick for an email with a Message-ID (one
     without goes from its own account, the card showing it). The agent's `email_reply` and
     `email_forward` take it only for an email of this chat's thread. Each turn binds the pick with the thread's
     Message-IDs as it starts (`ComposeOrigin.pick`). The tools sign as `ComposeOrigin.sendingAccountId(for:)`,
     and the card opens from `ComposeRequest.fromAccountId`; both read the one `pickedAccountId(for:)`. An email
     outside the thread, or one with no Message-ID, keeps its own account for both. A request bound to a pick
     ends if that account is removed (`ComposeRequest.accountIds`, `AgentToolRouter.canOpen`).
   - *A new email's chat.* Its sheet's From sets the chat's account (`ChatNewThreadModel.setAccount`). The
     account list is the app's accounts as the sheet opens. With no pick, a new email the agent writes in a
     thread's chat is bound to the newest email's account, what From shows. Before ios#1890 it was the account
     of the email the chat opened on; the two differ only in a merged thread spanning accounts.
   - *Held while the email is written (2026-12-23, #1520, #1904).* From the field's Send in a new email's
     chat until its card opens or the send ends, the header opens no sheet, so neither the people nor From
     change under the email being written. In a compose card, From takes no tap while the AI edits or
     recomputes. The answer is for the people and the account it was asked with.
   - *The email's account is gone (2026-12-23, #1622).* A reply or forward given no account opens only on
     its email's own account (`ComposeDraftGuards.openingAccount`), never on the first of the others. With
     that account removed the card says so and its From asks, also with one account left; Send and Save
     refuse until the user picks. The card shows no AI Suggestion, not even the one the chat handed it: that
     text is signed as the removed account. A new email with no account given still opens on the first.
   - *The draft (amended 2026-12-24, ios#2134).* A draft follows From: a save after a From change moves it to
     the picked account's Drafts, here as in compose (ADR-IOS-126 decision 6). A pick alone counts as a change
     (`ChatNewDraft.Content.fromAccountId`), so leaving the chat saves it. Its push goes to the account the row is
     saved under (`ComposeDraftSave.Outcome.committed` names it), and reopening it shows that account.
   - *Left as they are (each recovers by reopening, and nothing is lost):*
     - an account removed or added while a chat stays open is not re-read: a card bound to a removed
       account fails as it opens, and an account added after a new email's chat opened is refused at Send
       ("the email account to send from was not found");
     - a reply draft already saved under the email's reply key opens with its own row's account, and the
       card's From shows it;
   - *The AI Suggestion follows the sending account (ios#1902, amends decisions 16 and 18).* The stored
     suggestion is written and signed for the email's own account, and it is never rewritten for another. So
     it is used only by a card that sends from that account:
     - the chat shows no ghost and no working bubble while From is picked to another account
       (`ChatReplyField.shown`, `suggestionPhase`); picking the email's account back shows it again;
     - the agent's `email_reply` with no body and no request opens the card empty under such a pick
       (`EmailReplyTool.reply`);
     - compose opens without it from another account (`ComposeDraftGuards.suggestionToShow`), and a From
       change drops the shown suggestion and its bubble with no automatic rewrite
       (`ComposeDraftGuards.suggestionAfterFromChange`); the compose pill still writes for the new sender on
       request;
     - compose's Recompute from another account asks the model, not a Device Sync peer's stored reply
       (`ComposeView.recomputedReply` passes `askPeer` only for the email's own account, ios#1670;
       `AITextMessageCallerTests.composeRecomputePeerReplyOnlyForOwnAccount`).
   Pinned by `ChatFieldComposeTests.replySignsAsTheAccountItSendsFrom`,
   `SuggestionSendingAccountTests`, `ComposeEditSenderAccountTests.storedSuggestionOnlyForItsOwnAccount`,
   `ComposeEditSenderAccountTests.pickReachesOnlyTheThreadsEmails`, `ChatReplyFieldTests.cardsOpenFromThePickedSender`,
   `ComposeSendingAccountHostedTests`, `ChatRecentPeopleHostedTests` (From and To), `ChatNewDraftSaveTests` and
   `ComposeDraftSaveTests` (the row's account).

## The longer index line (routed 2026-11-09)

The DECISIONS.md row grew with each decision of the chat view; it moved here when the index went
back under its size budget. The index keeps one short line. The migration names were corrected to
the renumbered `v105`/`v106` on 2026-11-15, and the build-stage labels were replaced by decision
numbers.

```text
- **[ADR-IOS-114](Companion/Decisions/V3/Active/adr-ios-114.md)** — Active. Protocol 2.0.0: summary + precomputed reply arrive as JSON with a text message (`summaryTextMessage`, `replyTextMessage`, `v105_addAITextMessages`, `parseReplyResponse`, NSE `X-Client-Version`); AI results live as long as their email (`runPurgeOrphanedAICache`, `aiCacheOrphanGraceDays`; TTL purge deleted); decode JSON as sent (no `normalizeUnicode`), reply body "None" is data, legacy cache entries filled by `v106_repairAICacheMessageIds`, the purge keeps an entry only while a header of its OWN account has its Message-ID (`aiCacheEntryHasEmail`; key branch and writer account guards dropped, 2026-11-09), purge only in storage maintenance (`runWALMaintenance`), one clock read per pass (`now`), extension cache entries stamped as a date (`upsertAICacheFromStaging`, shared with #395), "no content" summaries clear the text message; compose recompute (`recomputedReply`) writes through `aiGuardedHeaderWrite`; queue peer check via `AIService.peerProbe`; the backend's protocol 2.0.0 JSON shape; TB-parity exception. Decision 8: chat summaries for every thread member, any folder (`AIJob.forChat`, `enqueueChatSummaries`, `chatWalkCandidates`, `summaryDone`, `ChatViewConfig`, `noContentSummary`, textless answers in `textlessChatJobs` until `aiReenabled`). Decision 9: the chat screen (`MessageOpenView`, `opensInChat`, `ChatThreadView`, `ChatThread`, `ChatThreadContext`, `ChatInvite`, `chatViewEnabled` toggle, `isActive` = toggle + AI on (hidden release switch deleted, the chat view ships whole), `MessageSnapshot.preview`, `UserLabel.union`); what it asks for and where it opens (decided 2026-11-09, supersedes the 2026-11-06 window): newest `summaryWindow` on open, newest first (`askForNewest`), older rows as they come on screen (`askAsShown`, `onScrollVisibilityChange`), chat work always at the front (`moveToFront`, `chatAwaitingBody`, no request numbering), plain `VStack` + `defaultScrollAnchor(.bottom)` + one `scrollTo` re-issued on size change until the first scroll (the Unread line, a searched email); `ChatSummaryWindow`, `ChatLanding`, `summaryAskSettle` deleted. Decision 10: the reply field (`ChatReplyField`, `readyText`, `route`, `agentMessage`, `statusLine`, `DynamicIslandChat` `replyField`), the Sending bubble read from the outbox (`ChatUnsentReply`, `ChatUnsentReplyBubble`, row by In-Reply-To until its Sent copy is in the chat, `filed` + `reloadThread` hand-over, no in-memory state; rebuild 2026-11-09), summary at Send `SentEmailSummary`, a joining member's summary (`noteMembers`). Decision 11: who gets the reply (`ChatReplyTarget`, `ChatReplyToSheet`, `ChatReplyToChoice`, "Replying only to", `route(recipientsChanged:)`, `agentMessage(onlyTo:)`), Forward button, "replied only to" labels (`repliedOnlyTo`, `OnlyTo`, `ChatPeopleList`, VoiceOver `accessibilityText`). Decision 12: chat swipes (`ChatSwipe`, `ChatSwipeReveal`, `ChatHorizontalPan`, Unread from here / Read up to here, `readTargets`, `unreadIds`), whole-chat Archive/Trash/Move as one undo + one move (`archiveMessages`, `deleteMessages`, `moveMessages`, `recordMove`, shared `UndoableAction.byAccount`/`move`, `chatMembers`), `setRead`, inbox Read on a collapsed chat reads it all (`inboxReadIds`), an inbox read swipe toggles the email's copies too (`inboxToggleIds`). Decision 13: the tutorial in the chat view (`teachesChat` snapshot at `start`, `chatViewOnForTutorial`, `opensInChat` follows the run, `FieldMove` `.sendReadyReply`/`.ask(.saveReplyAsTemplate)`, `chatShowsCard`, `Step.chatViewSwitch`, `TutorialChatViewSwitchSheet`, `ChatViewToggleRow`, "Make it shorter" `shorterReply`, "Event RSVP: yes", seeded threads `computedThreadId`/`inReplyTo`/`textMessage`, chat mail actions `admits(.other)`), Reply tag opens the chat and starts its reply (`ChatReplyStart`, `replyStartId`, `startsReply`), reference highlight.
```
