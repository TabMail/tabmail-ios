# IOS-DRAFT-027

- Register classification: `accepted`
- New post-freeze record (2026-12-26, #1569) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #1569).** Reply or Forward finds the draft saved for its email when TabMail
itself moved the email and the server proved its new address (ADR-IOS-091). In four cases Reply starts empty:

1. **The email was moved in another mail app.** Sync stores it as a new email under its new id, and nothing proves to
   the draft that it is the same one.
2. **The server didn't prove where TabMail's own move put the email,** or another entry already stood there. The next
   sync stores the email as in case 1.
3. **The phone doesn't know the server's numbering of the folder the email went to.** Only for an email without a
   Message-ID on a mail server: nothing proves that its new number is still this email's.
4. **A just-sent email's placeholder was replaced by the server's copy** after a reply to the placeholder was saved.

## Recoverability

Nothing is lost: the draft stays in Drafts, and opening it there continues it.

## Subsystem and search terms

Saved reply; saved forward; draft key; `ComposeDraftKey.resolve`; `draftSavedBeforeTheMove`; `Draft.replyToId`;
`MessageHeaderRekey.finishMove`; Outlook move; Graph id; empty reply; #1569

## Related

`IOS-OUTBOX-012` (a queued send's original, moved in another client); ADR-IOS-091
