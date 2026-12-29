# 175. A file marked as inline is a file (ios#2330)

`Content-Disposition` is the sender's program's wish, not a fact about the part. On a mail server account
`IMAPFetchMapping` took `inline` for "the text shows it" and left the part out of the list, the
paperclip and, through the stored list, a forward and the assistant's tools. #831 brought back the pictures only.

- **The rule.** A named part is a file unless the email shows it. (The mail library names a media part without a
  file name after its Content-ID; it counts as named.) Shown are a picture marked inline
  (`inlineImageParts` reports one the page can't show) and a text marked inline. A plain text beside an HTML page of the
  same message isn't shown (#2324), so it is listed; one that is the page's other version in a
  `multipart/alternative` is not. In an attached email without a page such a text is listed too: its sheet shows the first
  text only, and offers the listed files alone once there is one. An `.eml` file sent as `text/plain` is always listed: it
  is the attached email, never the words of the email it came with (#2324). Inside an attached email it can still be
  taken for that email's text.
- **A plain text shows no picture**, it can only mention one, as in "[cid:photo@example.com]". Where it is put into a page
  that still gets its pictures (beside an attached email, or as an attached email's text), `EmailFilter.plainTextToPagePart`
  writes that colon as an entity. An invitation's title, place and notes are plain text as well: `BodyRenderer.render` does
  the same with the finished invitation (`namingNoPicture`). Otherwise `BodyRenderer` puts an internal address into the words and leaves the picture
  out of the list (#2324). `plainTextToHTML` alone is for a page whose pictures are already in, and for the local copy of a draft or a sent email.
- **Every read of a header asks this rule**, so it goes over the parts a fixed number of times, whatever the sender built (thousands of
  texts and pages, or of attached emails).
- **One rule** for the list and the paperclip, in the app and in the notification: `IMAPFetchMapping.listedFiles(of:)`.
- **A picture sent as `application/octet-stream`** is listed also when the page shows it, as on Gmail: being there twice
  is better than not at all.
- **The paperclip of a stored email** (`MessageHeader.hasAttachments`) is written when its row is created and by no
  ordinary later sync. The file list comes anew with the body.
- **An email of files only** that was once taken for empty ("This message has no content.", Delete) is cured by a pull
  on the open email: `persistDisplayableBody` clears both while `bodyEmptyConfirmed` is set. Smart Reindex doesn't cure
  it: it clears that mark, but the stored empty body stays, and a later pull then leaves the summary and the tag.
- **Inside an uploaded `.eml`** (ios#2331) `EmlParsing.files(of:)` decides: SwiftMail's `Message.attachments`, then the
  files that list leaves out of those not marked as an attachment: a named one with a Content-ID, and a picture that is
  inline, has a Content-ID or has no name. A part without a name that is neither a picture, a calendar
  nor marked as an attachment is still not listed; for a nameless attached email that is a fault (#2348, not planned).
  A file's place in this list is stored with the carrying email (`<parent>|eml-nested|<place>`), so a new kind is only ever added
  at the end. The sheet shows no picture the `.eml` carries, so one its text refers to is listed too, a logo included; the
  same goes for a signed email on Outlook, whose files are read from `smime.p7m`. An email read before keeps its old list
  until it is read again.
- **Not covered, very rare:** the header rows of an attached email (`EmlMarker`), when its subject holds "cid:" and the id of a
  picture in the same email.

Tests: `InlineFileListedTests` (raw BODYSTRUCTURE; the same emails as Gmail answers them); `everyFileInsideAnUploadedEmail` in
`AttachedEmailOpensOnATapTests` (each kind of file inside an uploaded `.eml`, on each kind of account); the mention in
`InlineImageShownOrListedTests`.
