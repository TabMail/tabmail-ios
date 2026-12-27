# IOS-BODY-008

- Register classification: `accepted`
- New post-freeze record (2026-12-26, #2264) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #2264).** In a Gmail account, a text file that was sent as an attachment without
any file name can still be shown as part of the email's text, joined to the email's own words (since #2323; before, it
could stand in their place). Both readers do it, the app's and the notification's, and search and the summary follow.

## Why it stays

`GmailParse.isTextFile` takes a text part for a file only when Gmail gives it a file name and an attachment id, which
is what the app's list of attachments needs. A part without them stays text, so that no words are lost. How Gmail
answers for a file without a name isn't measured; one draft with a named file is all that was looked at. Such files are
rare, and the app did the same before #2264. If a real email shows it, look at Gmail's answer for that email first.

## Subsystem and search terms

Attached .html file; attached .txt file; nameless attachment; `Content-Disposition: attachment` without `filename`;
`hasUnnamedText`; `GmailTextPart`; own text; #2264

## Related

`IOS-UI-005`; `GmailOwnTextTests.textThatIsNoFile`
