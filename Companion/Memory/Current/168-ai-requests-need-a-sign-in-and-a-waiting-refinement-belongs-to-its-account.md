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
- `RootView`'s `.tabMailDidSignOut` receiver calls `dropAfterSignOut`, so nothing waits for the next launch; an app killed
  before that drops the entries at its next start.
- `AIService.autoUpdateUserPromptOnTag` and `KBRefinementService.refineKB` throw a failed request, and the queue tries it
  again (`SyncConfig.maxQueueRetries`, then deleted; `backfillAIJobTTLMillis` as before). Before, a failed request
  counted as done and the entry was lost. AI off and a refusal of the privacy filter still end the entry.
- Offline, or while the sign-in can't be read or renewed, an entry waits without using a try (`waitWithoutRetry`), longer
  each time up to `backfillAIBackoffCap`.
- A `DecodingError` is no proof of a bad entry: an answer cut off in transit gives one too. Every error is tried again.
- `awaitDrain` ends once every entry left only waits. The background job's older mail runs after it, so an entry that can't
  go out must never hold it.
- An open chat outlives a sign-out. `ChatPillState.turnsToLearnFrom` leaves out what it held before the last one of this
  process.
