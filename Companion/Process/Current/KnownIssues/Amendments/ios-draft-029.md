# IOS-DRAFT-029

- Register classification: `accepted`
- New post-freeze record (2026-12-26, #2298) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #2298).** A photo can fail while Save asks "A photo is still loading". After the
answer "Save without it", the message "Attachments Not Added" may close by itself before it is read: SwiftUI can set its
binding to false while the question is still closing, which counts as acknowledged. Save then goes on, saves the draft
without the photo and closes the email. Otherwise the message stays, and the user saves again after OK.

When it stays and the photo was the only change to the email compose was opened with (a mail link's or the
assistant's words, a reply), nothing is left to save: Close closes it without a question or a draft, though the user had
chosen Save.

The message closing by itself was seen only with a test's own presses (8 of 40). With real touches in the simulator it
stayed in 14 of 14.

## Recoverability

Nothing the user typed is lost: words of their own are in the draft, or Close asks about them. The photo is still in the
photo library.

## Subsystem and search terms

`ComposeLoadingQuestionAlert`; `AttachmentPreparationFailureAlert`; `clearAttachmentPreparationFailures`; Save without
it; Attachments Not Added closes by itself; `ComposeLoadingAttachmentsTests`; #2298

## Related

ADR-IOS-074
