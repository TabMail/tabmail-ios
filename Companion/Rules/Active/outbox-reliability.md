<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Current routing note:** Post-compaction amendment; this current rule extends the frozen numbered list below.

11. **Provider loss after claim** — If the runtime provider disappears after the exact row is claimed but before provider I/O starts, return only that row from `sending` to `queued`, fenced by exact id, `status == sending`, and `sentAt IS NULL`, and require exactly one changed row. Never broaden or apply this rollback after provider I/O.

**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "7. **No auto-discard, ever** — Outbox messages are NEVER automatically deleted. ":

   Since #1689 (2026-11-29) the user's exit is "Move to Drafts" (or Cancel Send inside the hold), which returns the message to Drafts. Decided exception: a row whose kept draft is gone or of another generation, or that names no draft, cannot be moved; it keeps only Retry, and a queued one is still sent (the causes are tracked as #1685 and #1696).

Added after the line beginning "10. **Discard guard** — Cannot discard a `sending` message. The email may have a":

    Since #1689 (2026-11-29) the Outbox swipe no longer discards: Cancel Send and "Move to Drafts" both
    cancel the row and return its kept draft to Drafts in one write (all or nothing), and the guard is
    unchanged: a `sending` row, or one with `sentAt`, is refused.

Added after the line beginning "9. **Auto-retry then escalate** ":

   Since #2101 a mail server's reply code decides which failures count: a final refusal (5yz) is a strike; 421 (the
   server closes the connection) keeps the message `queued` with no strike. Every other 4yz ("not now") was a strike too
   until #654: now the message is `waits`, with the server's words on its row and no strike. The words of the reply are never read for this;
   they are read only for an error without a reply (`AccountManager.isTransientSendError`). A connection lost after the
   whole message went out has no reply: see `lookThenSend` below.
   Since #2110 this holds before the message too: a refusal in the server's greeting, of `EHLO` or of `STARTTLS`
   arrives as `SMTPError.unexpectedResponse` with the reply, and is judged by the same codes. It is never a refused
   sign-in. A connection that closes or is lost has no reply and keeps the message `queued`. A server that connects and
   never answers is a strike: the app ends connecting and signing in after `SyncConfig.smtpConnectTimeoutSeconds` (30 s).
   This also covers a server that accepts STARTTLS and then says nothing, where SwiftMail waits without a limit.
   Since #2167 the send after that has no limit as a whole, only SwiftMail's per step (RFC 5321: 3 minutes per 64 KB,
   10 minutes for the last answer). Never put a limit around the whole send: it ends a big message or a slow
   server's answer, and the next try delivers the message twice. A round waits for one send at most
   `SyncConfig.outboxSendWaitSeconds` (30 s), then sends the next message while the slow send continues
   (`AccountManager.sendWithinRound`), so no send holds up the others or a sync pass. `liveOutboxSends` names the
   messages being sent: anything that resets a `sending` row or files a Sent copy skips them. When iOS is about
   to freeze the app, an SMTP send ends, while connecting too (`IMAPProvider.send`), costs no strike, and the return
   sends the message again. Its result can't be written then, so the return's `reconcileOutbox` does that; when a round
   still holds the Outbox at the return, it runs as soon as the round ends (`outboxReconcileIsDue`). When a round is
   asked for while another holds the Outbox, that round's next look for a message serves it, and what is asked after its
   last look gets one more round when it ends (`outboxRoundIsDue`, #2438). A round tries each message once, so a failed
   one waits for the next round whatever was asked meanwhile, except after the person's own Retry or a new sign-in:
   those get a round after the open one (`sendInARoundOfTheirOwn`). One more exception is the network (#2439):
   `NetworkMonitor.reconnects` counts each time it came back or changed between wifi and cellular. When it has risen since
   a try began and the try failed without a strike, the message goes out again, in the open round or in one of its own:
   one more try, however often the network came back meanwhile. A failure that costs a strike waits for the next round as
   before, also when the lost network was the cause: a mail server that stays silent until a time limit ends the send
   (`OutboxServerReplyTests`). A send that ends because iOS freezes the app starts no round; the return sends it.
   A send that ends while connecting or signing in has sent nothing of the message: it stays
   `queued` and never goes through the look below.
   Since #2167 a message that may already be out is `lookThenSend`: its whole text went out and the answer was lost
   (`SMTPSendError.acceptance == .ambiguous`), or the app ended while sending it (reconcile). Rule 4 holds, with a look
   first: after each round `AccountManager.startLooksForLostAnswers` searches Sent for its exact Message-ID. Found: it is
   stamped `sentAt` and finished like any send. Not found once `holdUntil` has passed: it goes out again by itself. The
   gap counts from the end of the failed try: 10 s after the first lost answer, then 30 minutes, 1 h, 2 h and so on
   (`OutboxTries.waitForAnotherSend`); it never ends as Failed, and the user is never asked, since nobody knows more
   than the app does. An end of the app is not counted and waits 10 s. `retryCount` holds both counts: refusals (rule 9)
   in the units, lost answers in the tens; read it only through `OutboxTries`. The looks run beside
   the rounds, one at a time per account, so a slow one holds up no send and no other account's look, and sync waits for at
   most one on the connection they share. A look that fails changes nothing; each step of it has a time limit. On Gmail and Outlook accounts (#2169) an
   answer is lost (`HTTPAnswerLost`) only when the whole request went out, by the byte count of its own metrics: an
   upload that broke off goes out again at once. Gmail replaces our Message-ID, so a send carries its
   random part, without the domain, in `X-Outgoing-ID` too, and the look reads that line of the messages in Sent since the message was queued; Outlook
   is searched for the exact Message-ID in the whole mailbox, on every page of the answer, drafts not counted. A server error (5xx) to the request that
   sends is an `HTTPAnswerLost` too, since the message may be out: Google says of 500, 502, 503 and 504 that the error
   "arises while processing the request". Outlook's 503 is not, because Microsoft says that request can be repeated. Such
   an error keeps the count and the rhythm of a refusal: a look at once, then a look and the next try with each round, at
   least 10 s after the error and with no timer of its own; the third ends as Failed, when Sent doesn't have it. Gmail's 503 is no strike.
   Only a round asked for from outside the Outbox since the error counts (`outboxAskedAt`): the rounds the Outbox starts
   for lost answers would let several such messages start each other's tries, all three within a minute.
   The requests that carry an email being sent, or its files (`AuthedHTTP.sendsEmail`), have no limit as a whole either:
   they end after 180 s without movement (`HTTPConfig.sendIdleTimeoutSeconds`, which says why no sooner). Draft uploads have the same
   limits (#2317). Every other web request keeps 60 s without movement and 300 s as a whole.
   Since #654 and #2108 a message that was not taken but only has to wait is `waits`; it goes out by itself and never ends
   as Failed for this. Two causes: (1) the server asked to try later (4yz except 421, a 454 to the sign-in too):
   `holdUntil` is its next try, with the growing gap of a lost answer (10 s, 30 minutes, 1 h, 2 h and so on, counted in
   the tens of `retryCount`), and rounds and returns to the app don't try earlier. It needs no look in Sent, because the
   reply says that the message was not taken. (2) The sign-in was refused and the app shows the account's sign-in
   warning (`authFailedAccounts`): `holdUntil` is NULL and nothing is counted. When the warning ends, whatever ended it,
   `AccountManager.sendWhatWaitedForSignIn` queues what waits; at a launch the messages of an account without a warning
   get one try. A refused sign-in without a warning stays a strike. Move to Drafts stays offered, Retry isn't.
   An account whose sign-in is missing counts the same (#2481); one with a password has no connection then, and the
   round writes the wait without a send. So rule 11's return to `queued` is for an account without that warning.
<!-- COMPANION-CURRENT-NOTE-END -->
## Outbox Reliability Rules

**A dropped send or double-send is a product-ending bug. These rules are non-negotiable.**

1. **Never drop a message** — `queueSend()` throws. The caller (ComposeView) MUST show the error and NOT dismiss. The compose view is the user's last chance.
2. **Never `try?` on outbox state transitions** — Every DB write that changes status (queued→sending, sending→failed, success→delete) uses `do/catch` with 3 retries. Silent swallowing = message loss or double-send.
3. **`sentAt` before delete** — After `provider.send()` succeeds, stamp `sentAt` FIRST, then delete. Crash between send and delete? `reconcileOutbox` sees `sentAt != nil` → deletes (not re-queues). This is the double-send firewall.
4. **Prefer double-send over drop** — Two-generals problem is inherent. When in doubt, re-queue and retry. Duplicate email >> lost email.
5. **No silent data corruption** — `loadAttachments()` throws if ANY file is unreadable. Never send an email with missing attachments. Mark as failed instead.
6. **File I/O outside DB transactions** — Attachment disk ops outside `dbPool.write`. File failure inside a transaction rolls back the DB too.
7. **No auto-discard, ever** — Outbox messages are NEVER automatically deleted. Failed messages stay visible. User always has agency.
8. **Only drain `.queued`** — `.failed` messages require explicit user Retry. Prevents infinite retry loops and spam.
9. **Auto-retry then escalate** — retryCount < 3 keeps as `queued` (auto-retry). retryCount >= 3 marks `failed` (user action). Manual Retry resets retryCount to 0.
10. **Discard guard** — Cannot discard a `sending` message. The email may have already left the server.

See `Companion/Decisions/Active/adr-ios-019.md` for the full **ADR-IOS-019** architectural context.

---
