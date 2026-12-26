# 168 — An AI request needs a sign-in, and a waiting refinement belongs to its TabMail account

**Status:** Current (2026-12-24). Applies to every AI request of the app and to `BackfillAIQueue`.

## One check where every AI request leaves

`BackendClient.refuseWithoutSignIn` stands beside `refuseIfAIOff` in the two private sends (`aiBytes`, `aiData`), so a
new AI feature gets it without doing anything. It reads the request itself: no `Authorization` header, not sent.

- Signed out (`TabMailAuthService.signedInUser() == .nobody`), it throws `BackendError.unauthorized`, as the server's refusal does.
- Signed in or in the demo, with no token to be had now, it throws a connection failure, which a caller may try again.
- `SignedInUser.unknown` is a session the Keychain can't read for a moment. It is never a sign-out.
- The demo sends with its own token.
- `BackendClient.isSignedOut` (also on `AIService`) is the same answer before a request, for a button. Recompute opens
  the chat panel, whose bar already says to sign in.
- Tests: a client over an injected session doesn't check unless it is made with `needsSignIn: true`.

## A waiting refinement carries its account

`ActionRefineSnapshot` and `KBRefineSnapshot` hold `tabMailUserId` in their stored JSON (no column).

- `BackfillAIQueue` makes an entry only while somebody is signed in, and writes that account into it.
- `processOne` sends it only for that account. Signed out, under another account, or with no account in it (stored
  before the field), it is deleted. While the sign-in can't be read, it waits.
- `RootView`'s `.tabMailDidSignOut` receiver calls `retryNow`, so nothing waits for the next launch; an app killed
  before that drops the entries at its next start.
- `AIService.autoUpdateUserPromptOnTag` and `KBRefinementService.refineKB` throw a failed request, and the queue tries it
  again (`SyncConfig.maxQueueRetries`, then deleted; `backfillAIJobTTLMillis` as before). Before, a failed request
  counted as done and the entry was lost. AI off and a refusal of the privacy filter still end the entry.
- Offline, or while the sign-in can't be read or renewed, an entry waits without using a try (`waitWithoutRetry`), longer
  each time up to `backfillAIBackoffCap`.
- While the provider of the user's own key limits requests or rejects the key, an entry waits without using a try too
  (see below); leaving Settings > API Keys (`retryNow`) sends it at once if the key changed.
- A `DecodingError` is no proof of a bad entry: an answer cut off in transit gives one too. Every error is tried again.
- `awaitDrain` ends once every entry left only waits. The background job's older mail runs after it, so an entry that can't
  go out must never hold it.
- An open chat outlives a sign-out. `ChatPillState.turnsToLearnFrom` leaves out what it held before the last one of this
  process.

## The user's own key: a limit or a rejection holds the automatic requests

The backend answers HTTP 200 with a `final` event whose `error_code` is `byok_rate_limited` (also for no credit left) or
`byok_key_rejected`, with `retry_after_seconds` only when the provider named a wait. `AIRequestLimits` keeps both per key config
(provider, model and key, as a digest), in memory only.

- Automatic requests are those sent with `AIRequestLimits.queueJob` set: a job of `ActiveAIQueue` and an entry of
  `BackfillAIQueue`. Every other request is the user's and is always sent.
- Under a limit none goes out before the named wait is over, or, with none named, `BackfillAIQueue.delay` (doubling). Then ONE
  goes first (`takeProviderTurn`, given back by `endFirstTry` however it ends); the rest follow once the provider answers. In the mail queue that one then stands
  last, so an email whose request fails every time takes one turn, not every turn.
- The wait is a time on the clock, read at each launch, so it holds after the app was away. No job sleeps through it: a wait can
  be longer than `SyncConfig.llmJobDeadlineSeconds`.
- An answer to a request sent before the wait began does not end it, nor does one with an error: the backend names the tier also when
  it could not reach the provider (`internal_error`, no `error_code`).
- The user has a config for each of two tiers, and the backend picks the tier by the prompt (`byok_tier` in its
  `systemPromptTiers.json`). Automatic work runs on the background one, except a prepared reply (`system_prompt_compose`,
  interactive). `JobType.byokTier` is the one place that says so; `executeJob` passes it on as `AIRequestLimits.queueTier`. The mail
  queue holds, wakes and lets one go first per config, so two tiers with the same config share one wait. A new automatic
  prompt on the interactive tier has to set `queueTier`; an answer from another tier is logged.
- A rejected key stops only what runs on its own tier (ios#2249): a learning entry waits, and the mail queue drops that tier's
  waiting jobs (`dropJobsOfRejectedKeys`), so that it still counts as done and new mail's reminders come. The next repopulation
  finds an email by its missing part and asks only for that part. Settings > API Keys names the key and what it pauses.
- A new AI queue sets `queueJob` around its sends, and treats `BYOKRateLimitedError` and `BYOKKeyRejectedError` as no failure of
  its entry.
