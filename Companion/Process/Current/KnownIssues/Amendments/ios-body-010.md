# IOS-BODY-010

- Register classification: `accepted`
- New post-freeze record (2026-12-27, #2301) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-27, #2301).** An email stored before its attached emails had an end mark can still show
their text in the wrong place. This needs an attached email whose HTML closes more `<div>`s than it opens. A reply, reply
to all or forward can then carry the end of the attached email's text in its quote, the open email can show it, and the
attached email's sheet can miss it.

## Why it stays

Where such a block ends can only be guessed from the sender's tags. Emails stored since #2301 carry the app's own mark
(`EmlMarker.endMark`) behind each attached email. Changing stored emails would need a pass over every stored body for a
case nobody has reported.

## Subsystem and search terms

attached email's text in the quote of a reply or forward; text missing in an attached email; surplus `</div>`;
`EmlMarker.endMark`; `tm-eml-end`; `EmailFilter.stripEmbeddedEmlSections`; `withoutMarkedEmlSections`; `emlSheetHtml`; #2301

## Related

`IOS-UI-005`; `AttachedEmailTextIsShownTests.nothingOfTheCarryingEmail`; `EmlMarkerBuildTests.withoutEndMark`
