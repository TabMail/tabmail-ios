# IOS-UI-009

- Register classification: `accepted`
- New post-freeze record (2026-12-22) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-22, #1330, #1310, #1284, #1591, #1592; 2026-12-25, #2209, #1044, #818, #1282,
#1298; 2026-12-26, #887, #971, #1141, #1204, #1205, #1346, #1530, #1690, #1691, #954, #1105, #1170, #1430, #1435; 2026-12-27, a window resized in steps, #2341).** Twenty-one rare glitches that only show something wrong, and five that show nothing at all, not fixed (the
standing rule for harmless display glitches). None of them writes, moves, sends, deletes or marks an email.

## Subsystem and search terms

Inbox sync line "Checking"; `AccountManager.foregroundSyncOne`; `setSyncPhase(.checking)`;
`clearSyncPhases`; chat arrival rise; `onScrollGeometryChange` re-pin; removed account's progress;
`SyncEngine.updateBackfillProgressForAccount`; `clearBackfillProgress`; incomplete-results warning;
`DynamicIslandChatButton`; "Sent" bubble beside the email; `ChatSendBubbles`; `MailPointerMove.sent`;
`InboxErrorBanner`; refusal for now inside a reconnect; gray chat link; `ChatIdTranslator.remapRealId`; `isRetiredPill`; Undo offered for a refused move; `UndoService.push`; `AccountManager.move`; "Some messages were not moved back."; `markReadBeforeRoleMove`; #1330; #1310; #1284; #1591; #1592; #2209; #1044; #818; #1282; #1298;
draft placeholder's conversation, `AccountManager.writeDraftsEntry`; `retireStoredMappings`, COPYUID; `recomputeThreadSplit`;
`ChatThreadView.scrollTarget`; `followSends`; "Unable to refresh mail", `finishSyncRun`; `ChatHeldGhost.ends`;
`monitorHeightJS`, `lastH`; `lastMeasuredWidth`, `fitViewportJS`, `toFix`; sender `<details>`, `toggle`; LOGOUT; `folderWaiters`, `folderCapacityWaiters`; Settings reset,
`BackfillBodyQueue`; `sweepStaleActionTags`; `purgeBodyAssetsForFolder`, `pruneOrphanFiles`;
#887; #971; #1141; #1204; #1205; #1346; #1530; #1690; #1691; #954; #1105; #1170; #1430; #1435; #2341;
list highlight in landscape, `HeaderRekeyReceiver.emailCovered`, `InboxView.showsSelected`

## The twenty-one cases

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
- **Undo is offered for a delete that was refused (#818).** On IMAP, an email just archived has no
  number in the Archive until the server has answered. A delete there in that time is refused and
  the email stays, but the Undo toast shows. Tapping it says "Nothing was moved back.", which is
  right. Brought about in a test: a full sync from a mock mail server, then the lists' own actions,
  with the server's answer held back.
- **A notice after a conversation's Undo (#1282).** The same, for a conversation of which one email
  is refused: Undo brings the deleted one back (one command per folder and UIDVALIDITY since #1851)
  and still says "Some messages were not moved back.", although both are where they were before.
  Brought about the same way.
- **Several accounts' emails stay unread (#1298).** Deleting or archiving emails of several accounts
  marks them read in one write, so one account's refusal would leave the others unread; they are
  moved all the same. Seen only in a test that forces the refusal.
- **A reply draft beside its conversation (#887).** The entry the phone writes for a draft carries no
  conversation, so a reply draft can stand on its own line in Drafts instead of with its conversation.
  Its words, its recipients and the email it answers are right.
- **A chat link to a moved email turns gray (#971).** A mail server that doesn't say where a moved email
  went leaves no proof of which email it now is, so the link is retired instead of guessed. The email
  itself is in its new folder.
- **Emails on the wrong side of the opened one (#1141).** The email screen shows older emails of a
  conversation above the opened one and newer ones below. If a sync changes only the date of the opened
  email, that order stays until the email is opened again.
- **The "Sending" bubble below the screen (#1204).** A chat opened at a search hit or at the Unread line
  holds that place until the user scrolls. A reply sent before that has its bubble, with its Undo, below
  the screen.
- **A "Sending" bubble that stands still (#1205).** If the database read behind a chat's sending bubbles
  fails once, they keep their last state, and a new one doesn't show, until the chat is opened again.
  The email is sent as asked.
- **"Unable to refresh" after a good pull (#1346).** When the check of older mail holds the account at
  that moment, a pull that worked can leave the line standing until the next poll that reads every
  account.
- **A held AI Suggestion goes a moment early (#1530).** With an earlier reply still being sent, or with
  the user's own email as the newest, the held suggestion ends when the card closes, not when the new
  reply shows.
- **An email's card keeps an old height (#1690).** Fixed-size content whose height changed and came back
  can leave the card too short or too tall until the email is opened again. Kept on purpose: every other
  email relies on the same check (memory 167). Its other case, a card fitted again at a new width such as
  a turned phone, is solved since 2026-12-27 (#2321).
- **A wide email after the width changed.** Two small faults of the fit, seen with a made-up email in fixed
  boxes. When the email screen's width changes in several steps, only the first step was fitted: from 508
  to 668, 718 and 812 points the page kept the scale of 508 (hosted test). And after a phone was turned
  there and back, the card was 532 points high instead of 537: the fit ran while the page was still laid
  out at the old width and took the fixed width off a box that was wider than the new card. All text was
  there. Opening the email again corrects both.
- **The open email's row without its highlight (#2341).** On a large iPhone in landscape the list stands
  beside the open email. If a sync gives that email a new id while a page it opened covers it, the
  selection keeps the old id, because a changed selection would close the page. After Back the email shows,
  but its row has no highlight until it, or another row, is tapped. A tap or a swipe on the row acts on the email.
- **A sender's details section below the card (#1691).** In an email laid out only with fixed positions,
  text the sender hid until a section is opened can open below the card's edge. Traced in the code, not
  seen in real mail.

## Five that show nothing

- **A connection closed without a goodbye (#954).** Canceling a request that is on its way closes its
  mail connection without LOGOUT. The server ends that session by itself.
- **A canceled request keeps its turn (#1105).** A request that timed out while it waited for a
  connection still takes its turn. It sends nothing then, but the next request of that folder can wait
  behind it, and another folder may connect again.
- **Texts downloaded for nothing after a reset (#1170).** After a reset in Settings the emails already in
  line, at most `SyncConfig.bodyFetchRepopulateLimit` per account from one refill, plus those that older
  mail added, are still asked for. Nothing is stored or shown.
- **Old action tags stay stored (#1430).** The clean-up of expired tags outside the Inbox reads only the
  first emails of a folder. Tags show only in the Inbox, and the server is not touched.
- **A clean-up reads a whole list (#1435).** When a server renumbers a folder, the clean-up of its stored
  pictures reads the list of all of them once.

## Why accepted, not fixed

Most need two things to happen within moments of each other, and #1298 a refusal nobody has seen. Each corrects itself or is gone after
reopening the chat or the app, except the gray links, whose emails can still be opened from their folder, the reply
draft's own line, and the unread mark. The five that show nothing cost at most some extra work. A report of one of them showing often would reopen it.
