# IOS-UI-009

- Register classification: `accepted`
- New post-freeze record (2026-12-22) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-22, #1330, #1310, #1284, #1591, #1592; 2026-12-25, #2209, #1044).** Seven
rare glitches that only show something wrong, not fixed (the standing rule for harmless display
glitches). None of them writes, moves, sends, deletes or marks an email.

## Subsystem and search terms

Inbox sync line "Checking"; `AccountManager.foregroundSyncOne`; `setSyncPhase(.checking)`;
`clearSyncPhases`; chat arrival rise; `onScrollGeometryChange` re-pin; removed account's progress;
`SyncEngine.updateBackfillProgressForAccount`; `clearBackfillProgress`; incomplete-results warning;
`DynamicIslandChatButton`; "Sent" bubble beside the email; `ChatSendBubbles`; `MailPointerMove.sent`;
`InboxErrorBanner`; refusal for now inside a reconnect; gray chat link; `ChatIdTranslator.remapRealId`; `isRetiredPill`; #1330; #1310; #1284; #1591; #1592; #2209; #1044

## The seven cases

- **"Checking" in the sync line (#1330).** A sync start writes "Checking" before it is known whether
  it will run, and a poll clears the phase of every account at its end. So the line can say
  "Checking" over another pass's phase, or go early. The running pass's next phase, or its end,
  corrects it.
- **An arrival jumps instead of rising (#1310).** In a chat longer than the screen, under heavy
  load, a new email can appear at the bottom in one step instead of through the rise. It ends in the
  right place. Seen once in six runs of the hosted layout test; the cause is not proven.
- **A removed account's progress (#1284).** If an account is removed while its backfill progress is
  being read, the entry is published again after it was cleared, and the chat pill's
  incomplete-results warning can stay until the app is started again. Nothing is stored.
- **The sent words show twice (#1591, #1592).** In an open chat, the "Sent" bubble can stay beside
  the sent email when the server's copy replaces the Sent copy inside a short window: during the
  chat's own read (#1591), or before the send's filing move is posted (#1592). One email was sent.
  Closing and reopening the chat shows it once. ADR-IOS-114 describes both races.
- **The general error banner after a refusal for now (#2209).** When a mail server refuses a sign-in
  only for the moment, a refresh by the user shows no banner if the app's own sign-in met the
  refusal. If the connection had dropped and SwiftMail signs in again inside a command, the plain
  error reaches `InboxErrorBanner`, which shows its general banner. The "sign in again" warning
  isn't raised, and the next refresh signs in afresh. Found by reading the code, not reproduced.
- **A chat link turns gray (#1044).** Two links in the assistant's chats can name one email: a second
  link is made for its new place before the first has followed the move. A stored link's address is
  unique, so the first then turns gray, opens nothing and stays gray. The other link still opens the
  email. Storing "same as that link" would give the table a second meaning that every later change
  must honour.

## Why accepted, not fixed

Each needs two things to happen within moments of each other. Each corrects itself or is gone after
reopening the chat or the app, except the gray link, whose email the other link still opens. A report of one of them showing often would reopen it.
