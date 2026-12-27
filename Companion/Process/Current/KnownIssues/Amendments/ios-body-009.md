# IOS-BODY-009

- Register classification: `accepted`
- New post-freeze record (2026-12-26, #1827) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #1827).** In a Gmail account, an attached email that Gmail gives no attachment ID
can be read but not forwarded as a file. Forward names it in its "Attachments Not Carried Over" alert; the files inside
it are carried. If its email arrives with a notification and the attached email has no name either, it has no row in the
list; with a name it has a row, but a tap on it ends in the list's error line.

## Why it stays

Gmail hands out an attachment's bytes only by that ID. Without it the app would have to fetch the whole email in its raw
form and cut the attached one out, a new kind of request that needs a check with a real account. The alert's advice to
forward again doesn't help here; attaching a saved copy by hand does. The notification's reader stores no text for
attached emails, so a row there would have nothing to open. Before #1827 such an attached email wasn't listed at all,
and Forward left it out without a word.

## Subsystem and search terms

Gmail attached email without a name; forwarded email as attachment; bounce message with the returned email;
`message/rfc822`; `GmailProvider.attachedEmail`; `gmail-rfc822-`; `carryForwardAttachments`; `extractAttachmentRefs`; #1827

## Related

`IOS-BODY-008`; `AttachedEmailOpensOnATapTests.gmailForwardNamesEach`
