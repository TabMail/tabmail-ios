# A Graph attachment list without `$select` carries every file's bytes

**Added 2026-11-09 (#434). Corrected 2026-11-11 after the first review and live measurements; the
attached-email rule (files listed on open) added the same day.**

Microsoft Graph returns each `fileAttachment`'s bytes (`contentBytes`, base64) with the attachment
list unless the request has a `$select` that leaves them out, and `GET /messages/{id}?$expand=attachments`
embeds them the same way. Opening an Outlook message therefore downloaded every attachment it carried,
in the main app (`ExchangeProvider.readMessage` listed `/attachments` with no `$select`) and in the
notification service extension (`GraphAPI.messageFull` read the message with `$expand=attachments`,
which also put every file in the extension's small memory budget).

The same holds one level down: an attached email (`#microsoft.graph.itemAttachment`, what Outlook's
"Forward as attachment" produces) expanded with `$expand=microsoft.graph.itemattachment/item` comes
back with its own attachments, every file with its bytes (learn.microsoft.com/graph/api/attachment-get,
Example 4; measured below). An older code comment read Microsoft Q&A 1013332 as saying the expansion
leaves them out; it says the opposite.

## Measured (2026-11-11, Graph Explorer, a consumer Outlook test mailbox, GETs only)

| Request | Result |
|---|---|
| `/attachments`, no `$select` | 200, 6.2 MB for 2 files, `contentBytes` present |
| `/attachments?$select=id,name,contentType,size,isInline` | 200, 1.1 KB, no `contentBytes`; `@odata.type` still returned |
| `/messages/{id}?$expand=attachments` | 200, 6.2 MB, `contentBytes` present |
| `/attachments?$select=id,name,contentId` | 400, "Could not find a property named 'contentId' on type 'microsoft.graph.attachment'" |
| `/attachments?$select=id,size,isInline,microsoft.graph.fileAttachment/contentId` | 200, `contentId` returned, no `contentBytes` |

Attached email, measured the same day on test drafts (nothing sent):

| Request | Result |
|---|---|
| POST an itemAttachment whose inner message carries a file | 201, but the inner file is dropped (`hasAttachments=false`); a draft cannot hold the nested-file case |
| `/attachments/{att}?$expand=microsoft.graph.itemattachment/item` | 200, the item (subject, body, hasAttachments); no `attachments` key when it has no files |
| the same with `item($select=id,subject)` | 400, "Could not find a property named 'subject' on type 'microsoft.graph.outlookItem'" |
| `/attachments/{att}/microsoft.graph.itemAttachment/item/attachments`, with or without `$select` | 400, "Resource not found for the segment 'attachments'" |

Attached email carrying a file, measured on a draft created from MIME (`POST /messages` with a base64
MIME body keeps the inner file, where the JSON itemAttachment POST drops it):

| Request (`M` = `microsoft.graph.message`) | Result |
|---|---|
| `/attachments?$select=id,name,contentType,size,isInline` | 200, the itemAttachment (`message/rfc822`) only, no bytes |
| `/attachments/{att}?$expand=microsoft.graph.itemattachment/item` | 200, `item.attachments` lists the inner file WITH its full `contentBytes` |
| `...?$expand=microsoft.graph.itemattachment/item($select=M/subject,M/from,M/toRecipients,M/ccRecipients,M/receivedDateTime,M/body,M/hasAttachments)`, with or without `;$expand=M/attachments($select=id,name,contentType,size,isInline)` inside | 200: subject, from, toRecipients, body, `hasAttachments=true`; NO `item.attachments` and no bytes (the nested `$expand` is accepted and dropped). `receivedDateTime` was not returned for the draft's inner item |
| the same with an uncast nested `$expand=attachments(...)` | 400 |
| `/attachments/{att}/microsoft.graph.itemattachment/item/attachments/{inner}` | 400, "Resource not found for the segment 'attachments'" |
| `/attachments/{att}/microsoft.graph.itemAttachment/item/microsoft.graph.message/attachments/{inner}` | 400, "Resource not found for the segment 'Microsoft.OutlookServices.ItemAttachment'" |

So an attached email's files have exactly one route, the plain expansion, and it carries all their
bytes; there is no list of their metadata and no GET of one file by id. **Not measured:** whether
Graph ever pages an expanded `item.attachments` (`attachments@odata.nextLink`).

An attached item POSTed onto an EVENT (`/events/{id}/attachments`, itemAttachment), measured 2026-11-13 on the Outlook.com
test mailbox (#563):

| Request | Result |
|---|---|
| a message as `$expand` read it (6 `internetMessageHeaders`) | 400 `InvalidInternetMessageHeaderCollection`, at most 5 headers |
| an event as read (`isOrganizer`, `isDraft` present) | 400 `ErrorInvalidPropertySet`, either one alone |
| an event with `location` and `locations` | 400 `ErrorPropertyUpdate`; without `locations` 201 |
| a message with an `attachments` array (as read, or only type/name/contentType/contentBytes/isInline) | 201, the files DROPPED |
| a message copy, read back | `isDraft` true, no `sentDateTime`; `conversationId`, `webLink` new |
| request size | no 3 MB or 4 MB cap: 18,863,281 bytes accepted, 19,000,000 refused (`ErrorMessageSizeExceeded`, the mailbox's message size on the stored item, about 37.7 MB) |
| an event's start labelled Eastern | read back as the same wall clock labelled UTC (an expanded item is already UTC, so a copy round-trips) |

The writable properties per kind are `ExchangeCalendarProvider.copiedItemKeys`; contacts keep every common property. (That allow-list and its successors are deleted: #854, files only.)

Read back field by field (second probe): a message copy keeps subject, body, people, importance, categories, read state,
receipts and flag, but reads as an unsent draft (`isDraft` true, no `sentDateTime`) and loses its own files. An event created
as an item attachment reads `isDraft` true and `isOrganizer` true whether or not they were sent (the hand-made source event
did, with neither sent); `allowNewTimeProposals` and `hideAttendees` are not kept, and an attached event's read returns
neither them nor `locations`, so they can't be carried. A contact keeps every common property sent (34 fields), only
reordered. Owner rule 2026-11-13 ("wrong things should not be copied"): a split copies an attached CONTACT only
(`copiedItemJSON`, `copiedContactKeys`); an email (#845, #846) and an event are left on the series' old part, and a carried
changed occurrence holding any item not copied refuses the split before any write (#847). See memory 142, fifth amendment.
Superseded the same day (owner ruling #854, kept above as history): a split copies FILES only; no attached Outlook item of
any kind, a contact included, is read or copied. On the series it stays on the old part; a carried changed occurrence holding
one refuses the split (#847). `copiedItemJSON`/`copiedContactKeys` are deleted. See memory 142, seventh amendment.

A contact's PHOTO on an attached contact (measured 2026-11-13): the expanded read has no photo property, the
`.../microsoft.graph.itemAttachment/item/microsoft.graph.contact/photo` segment answers 405 to GET and to PUT
`/photo/$value` ("The OData request is not supported"), and a nested `item($expand=microsoft.graph.contact/photo)` is
accepted and dropped. So a photo can't be read, written or detected through Graph, and a copy (built from the read) carries
none. Whether a contact attached with a photo in Outlook keeps it on the copy was not measured (none can be made through
Graph Explorer, which holds no Contacts permission).

## The rule

- List attachments with `GraphAPI.attachmentMetadataQuery` (`$select=id,name,contentType,size,isInline`),
  as Microsoft's large-attachments guide does (learn.microsoft.com/graph/outlook-large-attachments,
  Step 4). `ExchangeProvider.isFileAttachment` keeps working off `@odata.type`.
- `contentId` unqualified in that `$select` is a 400. The type-qualified
  `microsoft.graph.fileAttachment/contentId` works (measured above) but is not used: an inline image's
  content id comes with its bytes from the attachment's own GET (`/messages/{id}/attachments/{attId}`),
  one request per image.
- A `$select` nested inside `$expand` is not documented for Outlook attachments (Graph's
  query-parameter page: not every relationship supports it), so the extension reads the message and
  its attachment list in two requests. `GraphAPI.messageFull` makes 2 + k requests for k inline images
  fetched, one more per extra list page (it made 1).
- **Which inline images are fetched.** Both readers fetch the listed inline images (`isInline`,
  `image/*`) only when the HTML body has a `cid:` reference (case-insensitive), sequentially, until
  `BodyRenderer.maxInlineImages` are resolved. The gate is "the body has some `cid:`", not "this image
  is referenced": the list does not carry the content id, so an image is matched to a `cid:` only after
  its GET. So an unreferenced inline image is fetched too, and an image that does not resolve (no
  content id, failed GET) does not count toward the cap.
- **No image is lost, in either reader (#550, 2026-12-21).** An inline image whose GET returns bytes
  and a content id goes to the render with its listing (`InlineImageRef.file`); the shared step in
  `BodyRenderer.render` shows it where the body references it and lists it otherwise
  (`BodyRenderer.showsInlineImage`), and it counts toward the cap either way. One whose GET fails or
  returns no bytes or no content id, and one not fetched (no `cid:` in the body, or past the cap), is
  listed as a file. A failed inline GET also leaves its `cid:` unresolved, so the main app reads the
  body again. The same shown-or-listed rule holds on IMAP and Gmail (#831).
- **An attached email: envelope at read, files on open.** A read expands it with the cast `$select`
  (`ExchangeProvider.attachedEmailEnvelopeExpand`): envelope and body, no files, no bytes. They become
  the `tm-eml-section` marker in the stored body exactly as on IMAP and Gmail, so the preview sheet,
  search (FTS) and the AI see the attached email's text. A missing `receivedDateTime` leaves the
  marker without a date, as an IMAP or Gmail attached email with no Date header does. The chip carries
  `AttachmentInfo.filesListedOnOpen` when `hasAttachments` is true. Opening the attached email
  (`EmlAttachmentPreview`) calls the generic `EmailProvider.fetchAttachedEmailAttachments`, which on
  Outlook is the plain expansion (all the files' bytes, accepted on that gesture and not kept); a
  failure is shown in the sheet and opening it again retries; an expanded list that says it continues
  fails rather than shows part of it. Opening one of its files (`"<att>|<inner>"`) takes that file's
  bytes from the plain expansion again, downloading its siblings too, since no route by id exists.
  IMAP and Gmail never set the flag: their attached emails' files come with the message's MIME.
- The message's own list (both readers) follows `@odata.nextLink` up to
  `GraphAPI.maxAttachmentListPages`, and only to a Graph page link (`GraphAPI.isGraphPageLink`: https,
  graph.microsoft.com, default port, no user info; shared by `ExchangeProvider.requestAbsolute` and the
  extension). A list that cannot be read fails the whole read, so the extension never stages a body
  without its attachment list.
- **Bytes still fetched on a read:** the inline images above, and, by design, a file-uploaded `.eml`
  read whole for its preview, the first `text/calendar` attachment, for the invite, and a signed
  email's `smime.p7m`, read whole for its files (amendment 2026-12-08 below). Nothing else is fetched
  until the user opens it.

## Limits

- Opening a file inside an attached email re-downloads all of that email's files (one plain expansion
  per tap); Graph has no route to one of them.
- A non-file attachment inside an attached email (a further attached email, a reference attachment)
  is listed but has no bytes in the expansion, so opening it fails with a plain error.
- A body the notification service extension staged has no attached-email marker (it never expanded
  item attachments); unchanged by this rule.

## Tests

`GraphAttachmentBytesTests` runs both readers against `GraphAttachmentServer`, a fake that serves
bytes the way Graph does and counts them at the HTTP boundary: with the list unless `$select`,
embedded on `$expand=attachments`, with an attached email's plain expansion; none for the cast
`$select` expansion, which drops a nested cast `$expand`; 400 for an unqualified `contentId`, an
uncast `$select` or nested `$expand` inside the expansion, and anything below an attachment (the
attached email's own list, one of its files by id, plain or cast); 501 for a shape it does not model.
It also covers an upper-case `CID:`, the cap in both readers, an inline GET that fails or has no
bytes, a tap download with no bytes, and, for an attached email: a read downloads none of its files'
bytes, no made-up date, one without files is not marked, opening it lists its files (not its inline
image or an unnamed file), a failed open is shown and a second open lists them, a continued list
fails, and opening one of its files returns its bytes. `AttachedEmailFilesListerTests` pins which chip
gets a lister (`AttachmentListView.filesLister`), and `BodyAddressGateTests` that the list is refused
mid-move. `GraphPageLinkTests`
pins `isGraphPageLink` both ways.

## Amendment (2026-11-14, #863): an exception holds COPIES of its series' attachments

Measured live on the Microsoft 365 work test account (2026-11-14): a plain occurrence lists its series'
attachments read through (ids of its own; the series' sizes, `lastModifiedDateTime` and content). An
occurrence changed on its own (an exception) holds its own COPY of each series attachment, made when it
became one: same name, kind and content (a file's `contentBytes` sha256 equal; a link's beta fields; an
item's `$expand` fields), but a new id, a larger listed size (+16 for a file and a link, more for an item)
and a new `lastModifiedDateTime`. A series attachment added later does not reach an existing exception; a
copy removed or replaced on it stays removed or replaced. A whole-series time or pattern reset discards an
exception's whole set, and it reads the series' again. Content is comparable on v1.0 for a file
(`contentBytes` or `$value`), an attached message (`$value` MIME) and an attached event (`$expand`
fields; its `$value` has a random `UID` per read); a link only on beta. So attachments are compared by
name, kind and content, never id, size or timestamp: `AttachmentPairing.unpaired` (memory 142, #863
amendment).

## Amendment (2026-12-08, ios#1822): a signed email's `smime.p7m` is read whole at body read

Measured 2026-12-08 on the consumer Outlook test mailbox (Graph Explorer), on a draft created from a
clear-signed MIME (`POST /messages` with the base64 MIME; deleted after):

| Request | Result |
|---|---|
| `/messages/{id}` | `hasAttachments` true; the body (`text`) is the signed text only |
| `/attachments?$select=id,name,contentType,size,isInline` | one `fileAttachment`: `smime.p7m`, `multipart/signed`, 2,863 bytes, `isInline` false |
| `/attachments/{att}` | `contentBytes` is the whole signed MIME entity, CRLF lines, starting `Content-Type: multipart/signed; protocol="application/pkcs7-signature"; micalg=sha-256; boundary=...`: the content (`multipart/mixed`, the text and a PDF), then the `smime.p7s` signature |

**Not measured:** a signed email received from outside (the probe could only create a draft).

**Why.** Without this the list shows one `smime.p7m` chip, which opens as MIME text, and the email's own
files cannot be reached, where IMAP and Gmail list those files and leave the signature out (memory 048).
Reading the file at body read, as a file-uploaded `.eml` already is, gives the same list on every
provider (master ruling, option A).

**What.** `ExchangeProvider.readMessage` (not for a draft read) fetches a `fileAttachment` whose content
type begins `multipart/signed` (`isSignedMessageFile`; an `application/pkcs7-mime` p7m, encrypted or
opaque-signed, is not one and stays a plain file) and parses it with `EmlParsing.parse`. Its files, the signature left out, are listed in its place at
the top level as `<p7m id>|eml-nested|<i>`, with no `parentEmlSection`; no marker is added, since Graph's
body is already the signed text. A tap fetches the p7m again and takes the file by index
(`fetchAttachment`'s nested-section path), as for an `.eml`. An attached email among them has no body
marker (markers are built only for a whole part), so `AttachmentListView.opensRenderedEmail` sends a tap
on any `|eml-nested|` chip to the file path (its bytes, open or share), not the rendered-email sheet. A
failed GET or bytes that do not parse leave the plain `smime.p7m` chip, as before.

**Cost.** One GET of the whole signed email, all its files' bytes included, per body read of a signed
Outlook email. Every path that reads a body through `ExchangeProvider.fetchMessage` pays it: opening the
message, pull-to-refresh and a thread bubble's expansion (`AccountManager.fetchBody` ->
`BodyFetchProcessor.fetchAndProcess`, whose read also feeds the opened message's AI pass; there is no
separate AI read), the chat invite card and
the AI's PDF tool when no body is stored (both through `fetchBody`), the active body prefetch
(`ActiveBodyQueue`) and the background body backfill (`BackfillBodyQueue`), both through
`fetchMessagesBatch`'s per-message loop, and the inbox snippet loader's network tier
(`InboxViewModel`). Not paid by `fetchBackfillBatch` (catch-up and the backfill walk) or
`fetchTextBodies`, which read no attachment list, nor by the extension. On top of the read: a signed
invite (a `text/calendar` part inside the p7m) is listed with a compound section, so the render's
on-demand ICS fetch is a second whole-p7m GET (and one more per ICS retry); and opening or forwarding
one of its files fetches the whole p7m again unless that file is already cached for the message, so N
files cost up to N downloads.

**Known leftovers, no code (ruled 2026-12-08):**
- The notification service extension (`GraphAPI.messageFull`) is unchanged: a body it stages lists the
  plain `smime.p7m` chip, as before.
- A signed email with no files of its own keeps the paperclip in the list: its `hasAttachments` comes
  from Graph, which counts the p7m.
- A p7m that does not parse stays a plain chip; there is no other fallback.
- A signed Outlook message's attached email opens as a file, not rendered as on IMAP (rendering it needs
  Graph's body shape for that case measured, and a merge of the marker into Graph's plain-text body;
  ios#1826).
