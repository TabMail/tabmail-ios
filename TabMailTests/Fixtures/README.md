# Provider Test Fixtures

> **Discipline:** every fixture file in this directory must cite the
> authoritative reference URL it was derived from (in a leading comment, or in
> this README for JSON files that don't allow comments). Fixtures encode our
> understanding of Gmail API / Microsoft Graph / RFC 3501 response shapes —
> if the shape is wrong, a mock-passing test can hide a prod-breaking bug.
>
> **Do NOT write a fixture from memory.** Before editing or adding a fixture,
> open the cited doc/RFC and verify.

---

## Gmail fixtures (`Gmail/`)

All Gmail fixtures model responses from the Gmail REST API v1.
Base URL: `https://gmail.googleapis.com/gmail/v1/`.

### Endpoint shapes

| Endpoint | Fixture | Reference |
|---|---|---|
| `GET /users/{userId}/messages/{id}?format=full` | `message-nested-eml.json`, `message-plain-text-eml.json`, `message-large-body.json` | [Method: users.messages.get](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages/get) |
| `GET /users/{userId}/messages/{id}/attachments/{attId}` | `attachment-body.json` | [Method: users.messages.attachments.get](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages.attachments/get) |

### Message schema invariants (verified 2026-04)

Source: [REST Resource: users.messages](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages) + [MessagePart Java SDK ref](https://developers.google.com/resources/api-libraries/documentation/gmail/v1/java/latest/com/google/api/services/gmail/model/MessagePart.html) + [MessagePartBody Java SDK ref](https://developers.google.com/resources/api-libraries/documentation/gmail/v1/java/latest/com/google/api/services/gmail/model/MessagePartBody.html).

- `payload: MessagePart` — the top-level MIME part.
- `MessagePart`: `{ partId, mimeType, filename, headers: [{name, value}], body: MessagePartBody, parts: [MessagePart] }`.
- `parts` only appears for container MIME types (`multipart/*`, `message/rfc822`); empty for leaf types like `text/plain`.
- `MessagePartBody`: `{ size, data?, attachmentId? }`. Exactly one of `data` / `attachmentId` is present for non-empty leaf bodies.
  - When `data` is set → body bytes are base64url-encoded (URL-safe alphabet, no padding in general).
  - When `attachmentId` is set → call `users.messages.attachments.get` separately; the `data` field on that response is ALSO base64url-encoded.
- A `message/rfc822` part has one child, the nested email, and the nested email's headers (From/To/Subject/Date/Cc) stand on that child; the part's own `headers` describe the part (Content-Type). Its body can be empty, without an `attachmentId`. A delivery report's `message/delivery-status` part is a container too, with a `text/plain` child. Not in Google's documentation: seen in recorded answers, for example [a public sample in FlowCrypt's browser extension](https://github.com/FlowCrypt/flowcrypt-browser/blob/master/test/source/mock/google/exported-messages/message-export-15f81b5e6ed91b20.json), checked 2026-12-26.
- The letter case of header names is server-dependent; our `GmailProvider.envelopeFromHeaders` is case-insensitive by contract.

### Attachment response schema (verified 2026-04)

Source: [Method: users.messages.attachments.get](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages.attachments/get).

```json
{ "size": 12345, "data": "<base64url-encoded bytes>" }
```

---

## Exchange / Microsoft Graph fixtures (`Exchange/`)

All Exchange fixtures model responses from Microsoft Graph v1.0.
Base URL: `https://graph.microsoft.com/v1.0/`.

### Endpoint shapes

| Endpoint | Fixture | Reference |
|---|---|---|
| `GET /me/messages/{id}/attachments/{attId}?$expand=microsoft.graph.itemattachment/item` | `itemattachment-expanded.json` | [Get attachment](https://learn.microsoft.com/en-us/graph/api/attachment-get?view=graph-rest-1.0) |
| `GET /me/messages/{id}/attachments/{attId}/microsoft.graph.itemattachment/item/attachments` | `itemattachment-children.json` | [List attachments](https://learn.microsoft.com/en-us/graph/api/message-list-attachments?view=graph-rest-1.0) + [double-expand limitation Q&A](https://learn.microsoft.com/en-us/answers/questions/1013332/how-to-fetch-the-second-level-of-embedded-messages) |
| `GET /me/messages/{id}/attachments/{outerId}/microsoft.graph.itemattachment/item/attachments/{innerId}` | `itemattachment-child-download.json` | [Get attachment](https://learn.microsoft.com/en-us/graph/api/attachment-get?view=graph-rest-1.0) |

### Schema invariants (verified 2026-04)

Source: [itemAttachment resource](https://learn.microsoft.com/en-us/graph/api/resources/itemattachment?view=graph-rest-1.0), [fileAttachment resource](https://learn.microsoft.com/en-us/graph/api/resources/fileattachment?view=graph-rest-1.0), [attachment resource](https://learn.microsoft.com/en-us/graph/api/resources/attachment?view=graph-rest-1.0).

- Polymorphic discriminator: `@odata.type` is one of `#microsoft.graph.fileAttachment`, `#microsoft.graph.itemAttachment`, `#microsoft.graph.referenceAttachment`. **The `#` prefix is part of the literal value in responses.** Casing of the type name (e.g. `itemAttachment` vs `itemattachment`) is server-returned with the "Pascal" form (`#microsoft.graph.itemAttachment`), while URL path segments prefer lowercase (`microsoft.graph.itemattachment/item`). Our code lowercases the discriminator before comparison.
- `itemAttachment.item`: contains a nested message's envelope (subject, from, toRecipients, ccRecipients, receivedDateTime), `body: { contentType: "html" | "text", content: String }`, and `hasAttachments: Bool`.
- The nested item's `attachments` property is NOT reliably populated by the outer `$expand`. To list them, make a second call to `.../microsoft.graph.itemattachment/item/attachments` (see double-expand limitation Q&A).
- `fileAttachment.contentBytes`: standard base64 (with `=` padding, NOT base64url).
- Recipients (`from`, `toRecipients[]`, `ccRecipients[]`): `{ emailAddress: { name?: String, address?: String } }`.

### Known server quirks

- **[Exchange BODYSTRUCTURE violation](https://support.microsoft.com/en-us/topic/the-response-of-fetch-bodystructure-command-of-imap-violates-rfc-3501-in-exchange-server-2019-and-2016-ce22e3bc-996a-2f2b-96ba-4683ddd8f99d)** — applies to Exchange's IMAP endpoint (not Graph). Listed here because if a user ever configures IMAP-over-Exchange instead of Graph, the IMAP mock needs to model this quirk.

---

## IMAP fixtures (`IMAP/`)

All IMAP fixtures are wire-level response scripts (text). The fake server
reads an expected-command-prefix + canned-response pair file per test.

### Reference specs (verified 2026-04)

| Spec | Section | Use |
|---|---|---|
| [RFC 3501](https://www.rfc-editor.org/rfc/rfc3501) | §6.3.1 SELECT | fixture sets untagged OK responses (EXISTS, RECENT, UIDVALIDITY, UIDNEXT, FLAGS, PERMANENTFLAGS) |
| RFC 3501 | §6.4.5 FETCH | FETCH BODYSTRUCTURE, BODY.PEEK[], BODY.PEEK[HEADER], BODY.PEEK[HEADER.FIELDS (...)], BODY.PEEK[N] |
| RFC 3501 | §7.4.2 FETCH response | BODYSTRUCTURE ABNF, BODY[section] response |
| RFC 3501 | §6.4.8 UID | UID FETCH, UID COPY, UID STORE — sequence-set argument holds UIDs instead of sequence numbers |
| RFC 3501 | §6.3.11 APPEND | fixture for OutboxMessage append → Sent folder |
| [RFC 6851](https://www.rfc-editor.org/rfc/rfc6851.html) | MOVE extension | UID MOVE preserves UIDs where possible; server returns untagged EXPUNGE for source msgs after copy |
| [RFC 9051](https://www.rfc-editor.org/rfc/rfc9051.xml) | IMAP4rev2 | where we rely on v2-specific capability (UTF8=ACCEPT, SEARCH RETURN, etc.), fixtures match v2 shape |

### BODYSTRUCTURE — `message/rfc822` part shape (critical for .eml tests)

Per RFC 3501 §7.4.2 (body-type-msg): `"MESSAGE" "RFC822" <body-fields> <envelope> <body> <body-fld-lines>`.

A `message/rfc822` BODYSTRUCTURE entry contains:

1. **media-message** — `"MESSAGE" "RFC822"` (literal).
2. **body-fields** — `body-fld-param body-fld-id body-fld-desc body-fld-enc body-fld-octets` (parameters list, Content-ID, Content-Description, transfer encoding, octet count).
3. **envelope** — the parsed RFC 2822 header structure of the encapsulated (nested) message: `(date subject from sender reply-to to cc bcc in-reply-to message-id)`.
4. **body** — the nested body structure of the encapsulated message (recursive).
5. **body-fld-lines** — number of text lines in the nested message body.

This nested envelope + body recursion is what our marker emission depends on: when a top-level BODYSTRUCTURE contains a `message/rfc822` part, SwiftMail parses through to the nested body so we can extract envelope + inner attachments without issuing a second FETCH.

### BODY.PEEK[<section>] vs BODY[<section>]

- `BODY.PEEK[...]` does NOT set the `\Seen` flag. All our fetches use PEEK.
- Section specifiers:
  - `BODY.PEEK[]` — full message.
  - `BODY.PEEK[HEADER]` — RFC 2822 headers only.
  - `BODY.PEEK[HEADER.FIELDS (...)]` — the named header lines, with their folds.
  - `BODY.PEEK[N]` — the Nth MIME part (1-based, dotted for nesting: `2`, `2.1`, `2.2`).
  - `BODY.PEEK[N.MIME]` — MIME headers of the Nth part.
  - `BODY.PEEK[N.TEXT]` — body text of the Nth part (no headers).

Our `IMAPProvider` uses section strings like `"2"`, `"2.1"` which map to
`AttachmentInfo.section`. The fake server script matches these verbatim.

### UID FETCH semantics

Per RFC 3501 §6.4.8: "a non-existent unique identifier is ignored without
any error message generated. Thus, it is possible for a UID FETCH command
to return an OK without any data." Our tests include a case for this
(UID remapped during backfill → FETCH returns just `OK`, no untagged FETCH).

---

## Calendar oracle fixtures (`CalendarOracle/`)

Expected occurrences of repeating events (ADR-IOS-110), generated, never hand-written, by
`Scripts/cal-oracle/generate.sh` (README there) from the inputs in `Scripts/cal-oracle/cases.json`.
Two engines expand the exact calendar text each case carries:

| Engine | Version | Source |
|---|---|---|
| libical | 4.0.7, Homebrew bottle, system zoneinfo | [libical](https://github.com/libical/libical) ([CHANGELOG](https://github.com/libical/libical/blob/master/CHANGELOG.md)) |
| ical.js | Thunderbird's `calendar/base/modules/Ical.sys.mjs` at comm-central `226a299e`, SHA-256 `968a58922da7b61cbc57655f9772bd70d2977237f7f9621c1ef3e2922c87173e` | [releases-comm-central](https://raw.githubusercontent.com/mozilla/releases-comm-central/226a299e/calendar/base/modules/Ical.sys.mjs) |

The rules the fixtures encode so far: [RFC 5545](https://www.rfc-editor.org/rfc/rfc5545) §3.3.5
(wall times a change skips or repeats), §3.3.10 (RRULE, including an invalid date such as 29
February in a common year being skipped), §3.8.5.1 (EXDATE) and §3.8.5.3 (RRULE and its examples),
and [RFC 4791](https://www.rfc-editor.org/rfc/rfc4791) §9.9 (the window overlap). No case uses RDATE
or RECURRENCE-ID yet. The `ruleDays` blocks are for a later slice's suites; no test reads them yet. Where the engines disagree, both answers are kept and the case's `resolution`
names the one followed and why; `cal-oracle-manifest.json` lists every file's SHA-256 and case
count, the engine versions, and every disagreement. Regenerate, never edit by hand.

---

## X-Wing fixtures (`XWing/`)

`xwing-draft06-vectors.json` holds the test vectors of
[draft-connolly-cfrg-xwing-kem-06](https://datatracker.ietf.org/doc/html/draft-connolly-cfrg-xwing-kem-06),
Appendix C (seed, public key, encapsulation randomness, ciphertext, shared secret), copied byte for byte. The
backend's copy of the same file has the same SHA-256, which the iOS test pins
(`2803aa73b7ac862636dfa5ac0389b8d7d4224d2422dc507dd4c5909e8338f839`), so both sides check their X-Wing against the
same vectors. Never edit by hand.

---

## Hidden-value placeholder vectors (`PrivacyFilter/`)

`privacy-filter-vectors.json` is shared by every TabMail app that hides values from the AI behind placeholders; each
app runs the same bytes against the same config (`Shared/AI/PrivacyFilter/privacy-filter-config.json`, whose SHA-256
the file records). It holds the character deletion before detection, the link site rule, the placeholder spellings,
the answer check (exact matches and leftovers) and detection of links, one-time codes, passwords and full card numbers (each input
goes through the deletion, then detection; cases that must stay visible have no detections; `htmlDetection` holds
HTML that each app runs through its own converter, then the deletion and detection, checking kinds and originals; every hidden span is marked by hand, and its offsets are in the text after deletion). `requestFilter` runs whole requests through
both passes; `chain` runs a first round and later rounds of tool outputs (each with its own scan-only texts when listed)
against one context, a round listed with no outputs being one the filter refuses to send, and a JSON tool output
being sent as the values the filter read; `requestParts` filters plain texts and JSON values together, a JSON value's
structural keys kept; `cuts` cuts a text to a limit in UTF-16 units, keeping its start or its end, after the
`contextTexts` were filtered into the same context, and gives the cut text. The cut lands on a character boundary
(an extended grapheme cluster's edge, as `Intl.Segmenter` gives it) of the text after deletion. The cut text is then
filtered with the vector's `scanOnly` texts plus the uncut text, and holds none of the `absent` values. `excerpts`
finds an `excerpt` cut and marked as SQLite's `snippet()` does when asked for U+0001 and U+0002 around a matched term
(marks the deletion removes) and `…` where it cut (most are its output with small token counts, a few are shaped by
hand) in the `sources` it came from, after the `contextTexts` were filtered into the same context, the vector's
`scanOnly` texts standing for the rest of the request. After the deletion the excerpt, its ellipses aside, is text of
a source; it counts wherever it is found and agrees with the ellipses (with no leading one only at a source's start,
with no trailing one only at its end); its start moves forward and its end back out of every value, cue, replaced
span and Markdown link of every such place, and `result` is the excerpt sent (source text with an ellipsis where it was cut), or null when it
is withheld whole. The result is then filtered with the vector's `scanOnly` texts plus the sources, and holds none of
the `absent` values. `pieceParts` sends parts holding pieces (`{"pieces": [...]}`, or a JSON string value written
`{"$pieces": [...]}`): a `text`, a `cut` with its `limit` and `keepingEnd`, or an `excerpt` with its `sources` (marked as
in `excerpts`) and the `withheld` text sent in its place when it is withheld. One call cuts, aligns and filters them,
after the `contextTexts` were filtered into the same context. Each piece is read with every other text of the call,
an assembled text holding a cut is also read uncut (so a cue beside the cut counts), and the assembled texts are
filtered with the sources and those uncut texts. Pieces under a structural key are assembled plainly and never read
(a cut at its limit, an excerpt withheld). `filtered` is the parts sent, `cuts` the range kept of each
cut's text after deletion, `withheld` whether each excerpt was withheld, and no sent text holds an `absent` value.
`keyedIds` pins the id a value stands under: HMAC-SHA256 over the kind in UTF-8, one 0x00 byte and the value's
UTF-16LE code units, keyed with the hex `key`; its first 50 bits (from the first byte's high bit) are written as 10
characters of the config's `id.alphabet` (Crockford base32 in lower case), 5 bits each, high bits first. The exact code
units count: two spellings of one value (precomposed and decomposed) are two ids. `idGrammar` reads each `text` as
written (the answer check projects it first, as `answers` shows): `tokens` are the `[KIND_id]` and `[LINK_id site]`
tokens it holds (a listed kind as written, upper case; exactly 10 `id.alphabet` characters in any letter case, read
lower case, with no alias for i, l or o; a site only on the site kind), and `shaped` is whether it holds a token-shaped
run, the form the literal rule and the answer check act on: a listed kind, `_`, then either a run of
`id.shapedAlphabet` characters or exactly 10 `id.alphabet` characters in any letter case, ended by `]` or a space.
`answers` lists each request's `carried` placeholders by `kind`, `id` and `site`, and the ids the scope issued
(`issuedIds`); a carried id is matched in any letter case.
JSON values are read with object keys
sorted by their UTF-16 code units. Placeholders are
written `{n}` in first-written order (`{n:k}` is its first `k` UTF-16 units), and JSON is compared decoded. Offsets are UTF-16 code units. Expected sites were computed with
an encoder independent of the app's, following [RFC 3492 (Punycode)](https://www.rfc-editor.org/rfc/rfc3492). Hosts
are `example` names and IANA's reserved test names ([IANA reserved domains](https://www.iana.org/domains/reserved)).
A Swift string cannot hold an unpaired surrogate, so the iOS test works out its own expected output for those deletion
cases: U+FFFD kept where the shared output deletes the surrogate.
The country second-level cases use `example` names under real country suffixes (`example.co.uk`, `example.com.au`,
`a.example.uk`): the rule reads a configured list of real suffixes, so no reserved name can test it. They are no one's
site or address, and no test contacts them.

## Update protocol

When Gmail/Graph change schemas, or a new RFC is relevant:

1. Update the "verified YYYY-MM" date next to the affected section.
2. Update any impacted fixture and cite the new URL / revised wording.
3. Add a regression test if the schema change is a breaking one.

---

## Added recipients (`AddedRecipients/`)

`added-recipients-cases.json` is shared with the Thunderbird add-on, byte for byte; each app's test pins its SHA-256, so
a changed case is changed in both. Each case gives a draft's recipients before (`null`: a new email or a forward) and
now, the user's own words and the contacts, and then the addresses the draft names as added, by field, or the one To
recipient shown by address (`shownInFull`). `lines` holds the text of the line. Rule: ADR-IOS-130.
