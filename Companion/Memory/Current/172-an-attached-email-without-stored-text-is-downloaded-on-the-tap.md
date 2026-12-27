# 172 — An attached email whose text isn't stored is downloaded on the tap

**Status:** Current (2026-12-26, tabmail-ios #1827). Applies to `AttachmentListView`, `EmailProvider.fetchAttachedEmail`,
`GraphParse` and `GmailProvider`.

An attached email's text is stored with the email that carries it, as a `tm-eml-section` block. A tap shows the block of
exactly that attachment (`EmailFilter.emlSheetHtml(_:partSection:)`, by section and not by file name, up to the next block or the end, without counting
`<div>`s: its HTML may leave some open or close too many).
The sheet gets that block alone: an element that the carrying email's own HTML leaves open would hide it. Without one it
downloads the attached email, builds the same block and opens the same sheet. Nothing downloaded is stored.

**When there is no block:** the email was stored by the notification's reader, which writes none (Gmail, Outlook); on
IMAP, the attached email has only plain text; on Outlook, the expansion failed when the email was read.

An attached email's block holds its own text first. An email it carries is read into it only below that (IMAP), or when it
has no text of its own (Gmail), and always below its own header rows (`EmlMarker.nestedEmailHtml`), never under the
attached one's sender. An empty text part counts as none, and the next one is read: mail programs can write one before the
real text. Outlook hands over the attached email's own body, so nothing else can stand there. Emails stored
before 2026-12-26 keep what was stored.

**The download.** `EmailProvider.fetchAttachedEmail` answers nil by default, which means: these are its bytes, fetch the
attachment. Outlook gives no bytes for an attached item, so `ExchangeProvider` asks for the attachment first (bytes = an
uploaded .eml) and, for an item, repeats the expansion its own reader makes. Bytes that aren't an email open as a file.

- The list may have left the screen when the download ends. It then opens nothing, and the freeze gate was never
  taken (`isShown`; `PreviewFreezeGate` is on or off, not counted).
- An Outlook attached email's name is its subject and may hold a slash. Only the way through a file checks the name.

**What counts as an attached email.**
- Outlook: `GraphParse.isAttachedItem` reads `@odata.type`; the app and the notification share it. Its content type can
  be missing: that comes from Microsoft's documentation example, not from an answer we saw.
- Gmail (one draft looked at, 2026-12-26): the part `message/rfc822` holds no text, its only child does. The one with a
  file name had an attachment id, whose size is that of the whole email. The one without a name had no id. One with a
  name and no id was not seen.
- Gmail without an id: `attachedEmail(_:)` names the row and the block from one place, by the part's `partId`. Its files
  stay in the main list, so a forward carries them; the email itself can't be carried (`IOS-BODY-009`). One inside
  another attached email isn't listed: no block exists for it. An email that is itself `message/rfc822` isn't its own
  attachment (`fetchMessage`); what is attached to it is listed.

Tests: `AttachedEmailOpensOnATapTests` (the hosted list, a tap, the page that opens), `EmailFilterStripEmlTests`,
`GraphParseTests.attachedItemRefs`, `BodyAddressGateTests.attachedEmailFileListIsRefusedMidMove`.
