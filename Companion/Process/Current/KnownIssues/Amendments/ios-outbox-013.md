# IOS-OUTBOX-013

- Register classification: `accepted`
- New post-freeze record (2026-12-26) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #1561, #1629).** Rare, and no email is lost or sent twice; not fixed.

## Subsystem and search terms

Outbox; Gmail; Sent copy; Sent shows an email twice; duplicate Sent row; `sent-<outbox id>` placeholder;
`AccountManager.readSentCopy`; `insertOptimisticSentHeader`; `SentCopyIdentity`; `SentCopyLink`; Message-ID; the
user's own words; text message; ADR-IOS-019; ADR-IOS-114 decision 10.

## The behaviour

Gmail gives its Sent copy a Message-ID of its own, which the send learns by reading the copy once, right after
Gmail took the email. When that read fails, the Sent row is the placeholder under the Message-ID the send wrote,
and a sync cannot match it to Gmail's copy:

- the email shows twice in Sent and in its conversation until the next full listing of Sent removes the
  placeholder;
- Gmail's copy shows the summary's text message in the chat view, not the user's own words;
- a reply written to the placeholder meanwhile names a Message-ID the recipients do not have, so it may not
  thread for them;
- in the chat view, once the placeholder is gone, a follow-up typed in the field writes nothing until the chat is
  opened again.

## If Gmail's Sent list is late (#1568)

If Gmail's Sent list doesn't have a just-sent email yet, its row can be missing until the next sync. The listing that
follows a send removes a row the list does not hold, and a row under Gmail's own id has no protection of its own
(`SyncConfig.sentPlaceholderProtectionSeconds` covers the placeholder). The next listing that has the email writes the
row again, and its text is fetched again. This has not been seen on Gmail.

## When it happens

Only on Gmail, and only when the one read right after a send that worked fails (a dropped connection, a Gmail
error, the app suspended at that moment) or answers without the copy's Message-ID.

## Recoverability

The double row goes with the next full listing of Sent, and opening the chat again cures the follow-up. The words
on that one bubble and the threading of a reply written meanwhile stay as they are.
