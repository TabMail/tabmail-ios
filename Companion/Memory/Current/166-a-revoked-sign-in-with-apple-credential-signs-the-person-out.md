# 166 — A revoked Sign in with Apple credential signs the person out

**Status:** Current (2026-11-28). Applies to every change to `AppleCredentialRevokedCheck`, its two triggers in
`TabMailApp`'s ready Group, `AppleIDSignIn.appleUserID(accessToken:)`, or `TabMailAuthService.signOut()`.
Related: memory 164 (Sign in with Apple), memory 124 (the ordinary sign-out), memory 165 (a sign-out reaches
`RootView`), memory 042 (the startup budget), ADR-IOS-089 (superseded: an account change resets nothing).

## What the app does

When a person chooses "Stop using" for TabMail in their Apple Account's Sign in with Apple settings (on this
device or another), Apple reports the credential `.revoked` and asks the app to return to its signed-out state.
`AppleCredentialRevokedCheck` (`TabMail/Services/AppleCredentialRevokedCheck.swift`) does that:

- **Whose credential.** `AppleIDSignIn.appleUserID(accessToken:)` reads the app's own access token, decoded and not
  verified: `user_metadata.sub`, only when `user_metadata.iss` is an Apple issuer (`https://appleid.apple.com` or
  `https://account.apple.com`, the list Supabase Auth uses) and `amr` holds an entry whose `method` is `oauth`.
  `amr` entries are objects (`{"method": …, "timestamp": …}`). Supabase Auth merges each provider sign-in's
  identity data into `user_metadata`; an email-code sign-in leaves it alone and records `amr` `otp`; a refreshed
  token keeps the session's `amr`. So an email-code session is never checked: a person who keeps the account by
  email code after stopping Sign in with Apple stays signed in. The payload decode is shared with
  `isAppleAccount(accessToken:)` (`AppleIDSignIn.claims(accessToken:)`).
- **When.** Two triggers, both in `TabMailApp`'s ready Group beside `RootView` (whose `.tabMailDidSignOut`
  receiver resets the signed-in screens): Apple's `ASAuthorizationAppleIDProvider.credentialRevokedNotification`,
  and `.onChange(of: scenePhase, initial: true)` on `.active` (the `initial: true` covers a cold launch into the
  foreground). `.revoked` persists, so a notice missed while the app was closed is read at the next open. The
  existing notification-cleanup handler is separate and unchanged.
- **The check.** It reads the session's user id with the Apple id, asks
  `ASAuthorizationAppleIDProvider().credentialState(forUserID:)`, and signs out only on `.revoked`, and only if,
  when Apple answers, the session still belongs to the same TabMail user AND its current token still gives the same
  Apple id: one comparison on the main actor with no await between it and `signOut()` (memory 124's subject rule).
  The second half matters because an email-code sign-in of the same user, installed while Apple answered, keeps the
  user id but its token gives no Apple id; that session is not signed out. A refreshed token of the same Apple
  session still matches. No session or no Apple id: Apple is not asked.
- **Single flight.** At most one check runs, until the `signOut()` it causes has returned; a trigger that arrives
  meanwhile is absorbed (safe because `.revoked` persists).
- **The action.** The ordinary `TabMailAuthService.signOut()`: release the push registration, end the server
  session, deactivate the local session. Mail accounts, the on-device AI cache and the Device Sync copy stay, as
  with any TabMail sign-out. No new screen; an open compose closes with the signed-in navigation and its unsaved edits are lost (rare and
  accepted: `ComposeView` saves only on Save, Send, agent autosave and, since #2290, when the user leaves the app; this
  is the first sign-out that starts without a tap in the app). The same is accepted when TabMail Account's own check
  finds the sign-in ended while a compose is open: the page was left before its answer, or Undo Send reopened the
  email over it.
- **Timing.** Its triggers start it and return; launch, sync passes and IDLE never wait on it. Each return to the
  app costs one Keychain session read and one token payload decode on the main actor, plus Apple's local
  `credentialState` call.
- Nothing is stored and no request goes to TabMail's servers beyond the existing sign-out. Its diagnostic lines go
  through `BackgroundSyncLogger.logDebug` and never hold the Apple id or the token.

## Why `.notFound` does nothing

Apple's "Verifying a user" guidance also asks an app to sign out when the state is `.notFound` (for example after
the device's Apple Account changed). The app cannot tell that case from memory 164's Known limitation: a TabMail
Apple account made with a different Apple Account than the device's also reads `.notFound`, and that person must
stay signed in. So only `.revoked` acts; `.authorized`, `.notFound`, `.transferred` and an error change nothing. Apple's header says
`.notFound` comes with an error, and the async `credentialState(forUserID:)` throws whenever an error is passed, so
on a device `.notFound` takes the error branch and logs "Apple gave no credential state", not "notFound". An
Apple Account deletion is covered here only if Apple then reports `.revoked`; otherwise the billing worker's
`account-deleted` notice schedules the account deletion on its own.

## Known limitations

- The claim names the latest provider sign-in on any device. An Apple session here gets no check after a later
  Google sign-in elsewhere; a Google session here is checked after a later Apple sign-in elsewhere, and a revoked
  answer signs it out once (signing in again with Google ends that).
- TabMail's own revoke during the failed age check's sign-out can post the notice while
  `RootView.signOutAfterFailedAgeCheck` is signing out, giving a second `signOut()` and the "Signed Out" alert that
  path otherwise hides. Rare and cosmetic; nothing is lost.
- The account deletion has the same shape: the server revokes the Apple token while handling `/account/delete`, and
  if Apple posts the notice before `AccountDeletionView` deactivates the session, the check's sign-out overlaps the
  deletion's. The person may see "Signed Out" as well as, or instead of, the deletion confirmation (the root shows
  one presentation at a time, memory 165). The deletion is already scheduled, so nothing is lost.
- `TabMailAuthService.signOut()` calls are not serialized (ios#1682, P4, rare races). If the person taps Sign Out
  while the check's sign-out is waiting on its push release, then completes a new sign-in within that window, the
  check's sign-out deactivates the new session once. Signing in again ends it; nothing is lost. The fix belongs in
  `signOut()` itself (one shared in-flight sign-out), not here.
- A `credentialState` call that never returns holds the single flight until the next launch. A sign-out the notice
  started and the system suspended in the background completes or runs again at the next return.

## Tests

`AppleCredentialRevokedCheckTests.swift`: the claim reader (each Apple issuer with `oauth`; another issuer, `otp`
only, no or malformed `amr`, no `user_metadata`, no or empty `sub`, malformed tokens); the check through stand-ins
for Apple, the session slot and the sign-out (`.revoked` signs out once with the token's Apple id; other states
and an error do nothing; no session or no Apple id never asks Apple; a change of user, an email-code session of the
same user, another user with the same Apple id, the same user with another Apple id, or a sign-out while Apple
answers prevents the sign-out, and a refreshed token of the same Apple session does not; triggers while Apple answers and during the sign-out are absorbed, and after both, a new session's check
runs; `start()` returns before Apple answers); log checks (with debug logging on, five of its seven lines run: a state, Apple's error, the
sign-out, the changed session and the email-code skip; no line carries an Apple id, a token or the error's text; the
two not run, no session and absorbed, have no session or token in scope; with it off, nothing
is logged); and a source fence over the two triggers (modifiers of the ready Group itself, never a DEBUG-only scene, `initial: true`, never awaited, not in
`AppDelegate`). `AppleSignInRevokeTests`' `isAppleAccount` cases pin the shared payload decode.

Device checks before a release (log the state only, never the id): a fresh Apple sign-in reads `authorized`,
which shows the token's `sub` is the credential's user id; "Stop using" in Settings while TabMail is closed signs
out at the next open.
