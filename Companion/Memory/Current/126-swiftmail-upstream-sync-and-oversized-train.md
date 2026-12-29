# SwiftMail upstream synchronization and the parked oversized-metadata train

## Status checked 2026-09-09

SwiftMail upstream main is `64a9a861de7558733cae4e51be6fedcdb128dc4f`. Synchronization to this candidate is BLOCKED by reproduced receive-path compatibility regressions; neither fork main nor the app pin was changed.

The three contributions on the old combined fork pin `3a904d8a5257162cc3935ab0090bc94333dc8022` were incorporated upstream on September 7:

- Header/address encoding: #215 → #226.
- MIME parameter encoding/parsing: #216 → #230.
- Validated partial IMAP fetching: #219 → #228.

The replacement branches retained our original commits and added maintainer fixes. SwiftMail's latest published release is 1.11.0, which predates those merges. The app and notification extension share the exact `packages.SwiftMail.revision` in `project.yml`; changing the fork alone does not change the app dependency.

## Separate upstream release dependency

Draft iOS #103 and issue #74 remain parked. Apple swift-nio-imap #849 merged on September 9 as `26a69caf8487bc91da4fd10aaa119776b526e18c`, exposing `IMAPClientHandler.maximumBufferSize`. The latest tag, 0.4.0, does not contain this commit. SwiftMail at the candidate above still calls `IMAPClientHandler(parserOptions:)` without the new argument and retains its existing literal-limit restriction.

Wait for a containing NIO IMAP release, then SwiftMail adoption and effective limit wiring with fragmented-response tests. Do not file a duplicate implementation of #849 or treat partial-body fetching as a solution to the separate non-streaming metadata limit. The #849 description mentions a 1 MiB default, but the inspected source still defaults through `IMAPDefaults.lineLengthLimit`, defined as 8,192; use source and executable evidence when integrating.

Issue #10's header/MIME acceptance criterion is satisfied; its app synchronization and verification criteria remain separate. Issue #9 concerns pipelined-FETCH promise cleanup, not this NIO IMAP release dependency.

## Migration and resume boundary

Do not reserve a migration number or edit migration code while parked. When #103 resumes, choose the next free number from then-current main, update migration tests and the foreign-key-mode census, and account for development databases that ran the old draft before launching it. Earlier instructions prescribing a specific replacement number are superseded. No migration execution, reset, rebase, or release is part of the housekeeping scope.

Reconcile the shipped #105 `bodyMetadataOversized` admission state with the bounded-fetch recovery path. Reassess both metadata-overflow catches and the part-fetch classifier: fragmentation-dependent metadata overflow is not a deterministic unsupported-part response. Fresh integration validation is required before #103 becomes ready.

## Sources

- https://github.com/Cocoanetics/SwiftMail/pull/226
- https://github.com/Cocoanetics/SwiftMail/pull/230
- https://github.com/Cocoanetics/SwiftMail/pull/228
- https://github.com/apple/swift-nio-imap/pull/849
- https://github.com/TabMail/tabmail-ios/pull/103
- https://github.com/TabMail/tabmail-ios/issues/74
- https://github.com/TabMail/tabmail-ios/issues/10

## Candidate validation and hold

The independent dependency review covered all twelve incoming commits. Architecture was clean; correctness, robustness/security, and test coverage were unclean. No clean gate is claimed. SwiftMail build and strict lint passed (zero lint violations); 619 tests in 77 suites passed. Four CLI logging deprecation diagnostics also occur on the exact baseline. No iOS app/NSE build or device test was run because the collision check blocked adoption.

Reproduced against the exact old app pin and candidate, using unchanged app parsing/rendering helpers:

- Parsed raw `.eml` display names now remain RFC 2047 encoded in app output. Message addresses and body remain intact, so this is a display/index-text representation collision, not a wrong-recipient claim.
- Extended filenames with omitted charset or ASCII values labeled Windows-1252/ISO-8859-15 are discarded and become generated names; attachment bytes remain intact.
- MIME continuation parsing repeatedly scans the full header for each numbered segment. An optimized synthetic 72,635-byte header took 8.08 seconds versus 0.031 seconds on the baseline; a 146,363-byte case exceeded 25 seconds. Full MIME parsing was separately shown to reach the expensive path. Device timing was not measured.

The coordinator independently reran the name/filename assertions (baseline passes, candidate fails; payload/address/subject controls pass) and the 1,024-segment optimized workload (candidate approximately 0.48 seconds versus baseline 0.007 seconds). Retrying successful parsing does not repair either metadata loss or excessive work. Holding the dependency advance preserves the current consumer behavior and the draft's existing partial-fetch API without introducing a fork deviation.

Further acceptance-test gaps were reported for the actual installed reconnect callback and SMTP refusal-reason collection. These are coverage gaps, not reproduced runtime failures. Keep current pins pending a decision on focused upstream fixes and any required app display adaptation; do not advance the fork based solely on the passing library suite.

## Fixes prepared 2026-09-09 (owner decision: upstream PR for the library bugs, app-side decode for the display-name change)

Root causes, from the B→C source diff rather than the report's symptoms:

- **R1 (quadratic continuation parsing) and C2 (lost filenames) are both regressions introduced by upstream #230**, the maintainer's parameter-boundary hardening. Neither exists at the pinned baseline `a2d4a94f`, which had no RFC 2231 continuation support at all and decoded `filename*` with no charset check. #230's new `extendedContinuation` looked each numbered section up with `extractHeaderParam`, which re-tokenizes the whole header per call (N sections → ~2N full scans). Its new `decodeExtendedBytes` whitelisted `utf-8`/`us-ascii`/`iso-8859-1` and returned nil for every other label including the blank one that RFC 2231 §4 explicitly permits. The tests added with #230 cover only UTF-8-labelled happy paths and the injection cases, so the maintainer's suite stays green.
- **C1 (encoded display names) is a deliberate contract change in upstream #226**, not a bug: parsed addresses stay in header wire form. The app must decode at its own boundary.

What was done:

- **SwiftMail fix**, branch `fix/rfc2231-extended-parameters` on the fork, based on upstream `64a9a86`, one commit: the header is tokenized once into `EMLParser.parameters(of:)` and both the lookup and the continuation collector read from that list; RFC 2231 §3 section rules (decimal from 0, no leading zeroes, no gaps, first duplicate wins) are applied; a blank charset decodes as UTF-8 and any other label resolves through Foundation's `String.Encoding(ianaCharsetName:)`, the lookup the encoded-word decoder already uses; unknown labels still yield nil and fall through to the literal spelling. The RFC 2231 helpers moved to `EMLParser+RFC2231.swift` for the lint file-length limit. 624 tests pass; strict lint clean; the blank-charset, platform-charset and 4,096-section linear-work tests are red on unmodified upstream (the last after 34 s in a debug build). Upstream PR target: `Cocoanetics/SwiftMail`, head `TabMail:fix/rfc2231-extended-parameters`.
- **App-side C1 fix** in `EmlParsing.parse`: `RFC5322Parse.decodeRFC2047` is applied to subject, from, to and cc before they reach `EmlMarker`. The decoder is a no-op on text without an encoded-word, so it is correct against both the current pin (which decodes in the library) and the candidate (which does not). Consumer test `parseDecodesEncodedDisplayNames` in `EmlParsingTests`.
- **Red/green for C1 against the fixed candidate** was reproduced with the housekeeping consumer-probe harness (`LOCAL_SWIFTMAIL_HOUSEKEEPING_20260909/compile-probe.py`, compiled against the fixed SwiftMail build): with the pre-fix `EmlParsing`, `htmlContainsDecodedNames` is false and From/To/Cc carry `=?UTF-8?B?…?=`; with the fixed `EmlParsing`, all names decode and addresses are retained. In the same run every `filename*` charset variant (`UTF-8`, `us-ascii`, `iso-8859-1`, `windows-1252`, `iso-8859-15`, blank) projects `invoice.pdf`, closing C2. Evidence: `LOCAL_SWIFTMAIL_HOUSEKEEPING_20260909/fix-evidence/` (local, excluded from git).

Still required before the pin advances: upstream merge of the fix (or a fork-local deviation carrying it, which the sync skill then replays on every resync), then the fork-sync skill's reset/re-pin, then the iOS validations listed in the housekeeping report (app + NSE build via `Scripts/xcodegen.sh`, the consumer suites, real-provider EHLO acceptance for #229). `IOS-IMAP-016`'s "when revisited" items 1–3 appear to be delivered by #226/#230; verify against the final pinned source before closing that record.

## Sync executed 2026-09-09 (owner: carry the fix as a fork deviation, pin, merge)

- Fork `main` was reset to upstream `64a9a86` plus the fix commit and force-pushed: **fork `main` = `d87295e3e48b014ec7c225a68012186fddaff15a`**, identical to branch `fix/rfc2231-extended-parameters`. `git log upstream/main..main` is exactly ONE commit — the fork now carries a deviation again. Identify it by its subject ("Read RFC 2231 continuations in one pass and honor every charset the platform names"), not its hash; the next resync must replay it until upstream merges it, then drop it.
- Upstream PR: https://github.com/Cocoanetics/SwiftMail/pull/233 (head `TabMail:fix/rfc2231-extended-parameters`). When it merges, upstream's version of the change supersedes the deviation.
- `project.yml` `packages.SwiftMail.revision` → `d87295e3e48b014ec7c225a68012186fddaff15a` (app and NSE share it). Resolved checkout proven by `git -C <spm>/checkouts/SwiftMail rev-parse HEAD` before and after the build. App, NSE and TabMailTests built with only the pre-existing `AutoSizingHTMLViewRevealSeedingTests` deprecation warning.
- The old fork main `3a904d8` (our #215/#216/#219 originals) is gone from the fork; those changes live upstream as #226/#230/#228.

## Upstream PR #233 review rounds (status 2026-09-10)

The maintainer's automated reviewer requested changes three times, every finding on the one
charset guard in `EMLParser.decodeExtendedBytes` (`EMLParser+RFC2231.swift`): r1 SwiftCross's
non-Apple `.utf8` PLACEHOLDER for GBK/Big5/EUC-KR/KOI8-R/macintosh was trusted; r2 our UTF-8
allowlist normalized less than the resolver; r3 the guard also ran on Darwin (rejecting
CoreFoundation's `unicode-1-1-utf-8`) and a blank charset was decoded as UTF-8 against RFC 2231 §4.
Rounds 1–3 were pushed with NO review leg of our own (MIS-045 ×5, MIS-005 ×27).

Round 4, head **`9f1a2b6`** (pushed 2026-09-10, threads resolved, summary comment posted): blank
charset ⇒ US-ASCII bytes only, else nil; the guard is compiled only under SwiftCross's exact
platform `#if`; on non-Apple the discriminator is `label letters+digits hasPrefix("utf8")`, derived
from SwiftCross 1.2 `StringEncoding+IANA.swift` (read in `.build/checkouts/SwiftCross`). Reviewed
before push by a fresh-context Fable-max reviewer (Codex quota out until 2026-09-14). Non-Apple
branch verified by inspection only — no Linux toolchain here; upstream CI is its first run.

**Fork state:** fork `main` is still `d87295e` (the round-1 commit), and the PR branch
`fix/rfc2231-extended-parameters` is now four commits ahead of upstream. The deviation to replay on
the next resync is the WHOLE branch (or upstream's merged version once #233 lands), not the single
commit named above; the app pin `d87295e` predates the three review fixes.

## Sync executed 2026-09-11 — #233 merged, fork is a pure mirror again

Upstream merged #233 as `124e3cc` (approved at PR head `5e234fd`, five review rounds in all; round 5
was a missing `import SwiftCross` that compiled only through leaky member visibility). Fork `main`
reset to `124e3cc`, force-pushed with lease from `d87295e`; **zero deviations** — the resync skill's
"pure mirror" path applies again. `project.yml` `packages.SwiftMail.revision` → `124e3cc…` for app
and NSE (PR #159 on tabmail-ios; the earlier record-only update landed as PR #156). Verified:
resolved checkout hash, app + NSE build, 175 consumer tests in 7 EML/render suites. Pulled-in
upstream commits beyond the fix: #234 (test-only). The 2026-09-10 fork-deviation note above is
superseded.

## Sync executed 2026-10-04 — nine upstream commits adopted, two fork deviations

**Fork `main` = `585127337b829747521164a2f4c99c0807dfa902`** = upstream `b45ab8c` + two deviations,
fast-forwarded from `124e3cc`. App and NSE pin the same revision in `project.yml`. Identify each
deviation by its subject, not its hash; the next resync replays them until upstream merges them, then
drops them:

1. "Decode gb2312, GBK and EUC-KR mail with their superset charsets" — upstream PR
   [#248](https://github.com/Cocoanetics/SwiftMail/pull/248), head `TabMail:fix/mime-charset-supersets`
   (`34b6fa5`). Adds `String.Encoding(mimeCharset:)`; see memory 132.
2. "Pair each embedded message with the message/rfc822 part that carries it" — upstream PR
   [#249](https://github.com/Cocoanetics/SwiftMail/pull/249), head `TabMail:feat/embedded-message-parts` (`c9a2499`). Adds
   `Message.embeddedMessagesWithParts` → `EmbeddedMessage {part, message}`.

Upstream commits pulled in: #236 (ENABLE/QRESYNC), #237 (Outlook `.msg`), #239, #241, #242, #244,
#245/#246 (structured addresses), #247. The two that break the app's contract:

- **#237 `ownParts`**: `bodies`, `cids` and `attachments` now exclude parts under message/rfc822.
  `IMAPFetchMapping.renderBodyWithEmbeddedHeaders` renders own bodies and then one `EmlMarker` per
  carried message from `embeddedMessagesWithParts` (recursive, so a forward inside a forward renders
  once, inside its parent's block); `extractInlineImages` reads `message.parts`, so forwarded inline
  images still resolve. A nested pair's `part.section` is relative to its parent message.
  **Nested `.eml` attachment indexes cannot shift**: `EMLParser` recurses only into `multipart/*`,
  never into message/rfc822, so for an EML-parsed message `ownParts == parts`
  (`EmlParsingTests.nestedIndexesStableAcrossForwardedMessage`).
- **#245/#246 addresses**: `MessageInfo.from`/`to`/… are computed RFC 5322 text; the structured
  `fromAddresses`/`toAddresses`/`ccAddresses`/`bccAddresses` are `[AddressListEntry]`
  (`.mailbox`, `.group`, `.invalid`). Owner decisions 2026-10-03:
  - Sender = first mailbox of `fromAddresses`; no valid mailbox → the raw From text as the name,
    empty address (`IMAPFetchMapping.sender(from:)`, main app and NSE; since 2026-11-25
    `EmailAddress.sender(of:)`, shared with Gmail and raw headers, ADR-IOS-120).
  - To/Cc/Bcc stored one entry per mailbox, groups flattened, invalid entries kept visible
    (`IMAPFetchMapping.addressField`); `isValidEmailAddress` requires `AddressListEntry` to read a
    `.mailbox`, so invalid entries are never offered for reply-all.
  - Send normalises recipients through SwiftMail's parser (`IMAPProvider.sendableRecipients`; since
    2026-11-27 `OutgoingRecipients.sendableRecipients`, #1031); on IMAP and Gmail unparseable text
    throws `SMTPError.invalidEmailAddress` (fatal send error), no fallback. Graph's writer
    (`ExchangeProvider.graphRecipients`) reads each stored recipient with the same parser but, as
    before, passes text that names no mailbox on as the `address`, for Graph to refuse. Drafts keep
    recipients as typed.
- **C1 note above is superseded**: SwiftMail now decodes encoded display names itself, so the
  `RFC5322Parse.decodeRFC2047` calls in `EmlParsing.parse` were deleted (owner decision D).
- **BCC was dropped on send** (pre-existing, found during this sync): `IMAPProvider.buildEmail` never
  set `Email.bccRecipients`, which SwiftMail's SMTP send uses for RCPT TO; the old `withBCC` test
  blessed it ("handled by SMTP"). **Fixed in the follow-up PR**: `buildEmail` maps `draft.bcc` through
  `sendableRecipients` (unreadable → fatal). SwiftMail's `Email.constructContent` writes only
  From/To/Cc, so BCC recipients are RCPT TO only — never named in the delivered message or the Sent
  copy (`bccRecipientsAreSentButNotNamed` pins both sides). Same PR: `buildDraftEmail` writes a
  recipient the parser reads as one mailbox in parsed form (a pasted `Bob <bob@…>` had become one
  RFC 2047 word in the Drafts APPEND under #245/#246); unparseable text stays as typed. The IMAP Drafts
  APPEND still writes no `Bcc` header (SwiftMail never does) — unchanged, not investigated further.
  **Superseded 2026-10-17 — see "Bcc kept on every path" below; that "not investigated" was the
  miss.**

## Sync executed 2026-10-05 — both deviations merged upstream; pure mirror again

Upstream squash-merged #248 (`9f86b77`) and #249 (`07163dc`) unchanged from our heads (same
patch-id). A squash merge never fast-forwards a fork deviation: prove tree equality, then reset. Upstream `main` `07163dc`'s tree is byte-identical to the previous fork `main` `5851273`'s
tree (`b8b25145`), so nothing new was pulled in and the collision check is empty. Fork `main` was
reset to `07163dc03c37b4ed880426b2437e8b345762b2b9` and force-pushed with a lease from `5851273`;
**zero deviations** — the next resync is the plain mirror path. App and NSE pin `07163dc` in
`project.yml`. The two 2026-10-04 deviation entries above are superseded.

## 2026-10-17 — Bcc kept on every path; app pins a fork topic branch again

Owner: "fix the BCC bug in all pathways, including our IMAP library". Found by census of every
serializer that writes recipients:
- **SwiftMail** never wrote a `Bcc` header, so `IMAPServer.createDraft` / `append(email:)` lost Bcc
  for every caller. Fork branch `fix/bcc-header-in-stored-copies` (`1145028b`, based on the app pin
  `07163dc`, NOT on upstream main): `Email.constructContent(use8BitMIME:includeBccHeader:)`
  (default false, so SMTP is unchanged); `append(email:)` passes true (a stored copy is the sender's);
  `sendDraft` now strips every Bcc field (folded lines too, byte-preserving) from the SMTP copy and
  keeps it in the Sent copy. `IMAPTestServer` records APPEND literals (`appendedMessages`).
- **iOS IMAP**: `buildDraftEmail` passes `draftRecipients(draft.bcc)`; the Sent copy names Bcc via
  `append(email:)`; the delivered message still does not (`bccRecipientsAreSentButNotNamed`).
- **Gmail**: `buildRFC822` / `buildMIMEMessage` (shared by `send` and `saveDraft`) wrote no Bcc line,
  so Gmail SENDS never reached Bcc recipients. Google's `users.messages.send` reference: the message
  goes to the recipients in the To, Cc and Bcc headers. Both builders now write `Bcc:`.
- **Outlook**: send/create were right; the draft update is a PATCH, which keeps properties it does
  not name, and an empty `ccRecipients`/`bccRecipients` was omitted — removed recipients stayed.
  `buildGraphSendPayload` now always sends all three lists.
- Read paths already parsed Bcc (IMAP envelope, Gmail `metadataHeaders=Bcc`, Graph `bccRecipients`).
- **Recipient header injection (review round 1)**: Gmail wrote To/Cc/Bcc text raw, so a recipient
  from a mailto link carrying CR/LF could add a header (To/Cc were open before this change too).
  Both builders now write recipients through `IMAPProvider.recipientsFieldBody` (SwiftMail's
  formatter, which never writes a control character, as IMAP drafts already did), and Gmail `send`
  refuses a recipient that is not one mailbox (`sendableRecipients`, fatal, as IMAP send does).
- Tests: `BccRecipientsTests` (red on main for IMAP draft, Gmail send + both draft calls, Outlook
  clear; injection oracle compares header FIELD NAMES and treats a lone CR or LF as a line break,
  as a CRLF-only split passed the lone-CR/LF variants vacuously). SwiftMail: `BccHeaderTests`, and
  a `sendDraft` integration test over `IMAPTestServer` (now serves Cc/Bcc in ENVELOPE) plus a NIO
  `SMTPCaptureServer` in the IMAP test target (fork commit `8b907e68`). Review round 2 found the
  SMTP "no Bcc in the delivered copy" test pinned the MECHANISM (`constructContent()` default), not
  the send path: a mutant making `preparedContent` write Bcc passed every suite. Fixed in
  `d20af13a`: the test goes through `SMTPServer.prepareEmailForSend` and `sendEmail` (capture server).
- Gmail removing the Bcc header from delivered copies is OBSERVED behaviour; Google documents only
  delivery to the To/Cc/Bcc header recipients.
- ~~Not fixed (not reachable from TabMail, which never calls `sendDraft`)~~: `removingBccFields`
  treated a line starting with a bare CR as the end of the header section, so a later Bcc line in a
  malformed stored draft was kept in the SMTP copy. Tier 2 reproduced the disclosure over the wire;
  "TabMail never calls it" was no reason to leave a Bcc leak in the library we upstream. Fixed in
  `1959c9af`: a header with a CR not followed by LF is REFUSED (`IMAPError.invalidArgument`) before
  SMTP, the draft left in place; a body CR is kept. Fail closed rather than guess where such a line
  ends, since readers disagree. Tier 2 also found the tests blind to Bcc in a visible To/Cc field,
  to HTML drafts (the app saves HTML), and to tab/repeated whitespace before the colon; all fixed.
- **Resent-Bcc (Tier 2, 2026-10-18)**: RFC 5322 section 3.6.6 gives `Resent-Bcc` the meaning of `Bcc`,
  and two library paths passed it to every recipient: a stored draft sent with `sendDraft`, and an
  `Email` whose `additionalHeaders` held it (`Email(message:)` copies non-standard headers from a
  fetched message). Fixed in `bf833cb1` by REFUSING both before SMTP (sendDraft:
  `IMAPError.invalidArgument`, draft kept; sendEmail: `SMTPError.sendFailed` for a `Bcc` or
  `Resent-Bcc` additional header, any case). Not reachable from TabMail (no writer, no sendDraft).
  Lesson: when a fix strips one header, census every header with the same MEANING, not the same name.
- **Line break in an additional header (Tier 2, 2026-10-18)**: `writeHeaders` wrote each
  `additionalHeaders` entry as `name: value` unchecked. The header parser splits lines on LF only,
  so a lone CR in a stored message's field survives `Email(message:)`, and a stored draft with
  `X-Note: note<CR>Bcc: ...` was sent with that Bcc line in every recipient's copy. Fixed in
  `c629ec72` (`SMTPServer.checkAdditionalHeaders`): `sendEmail` refuses, before SMTP, any additional
  header whose written line holds a CR or LF other than a fold (CRLF then space/tab), with
  `SMTPError.sendFailed`. TabMail classifies `.sendFailed` as TRANSIENT (queued forever), and its
  only additional headers are In-Reply-To/References, built from message IDs in INCOMING mail
  (`MessageID(_:)` keeps a CR). So `IMAPProvider.threadingMessageIDs` now drops any ID holding a
  line break, on all four threading writers (IMAP `buildEmail`, Gmail `buildRFC822` and
  `buildMIMEMessage`, Outlook `buildGraphSendPayload`); without it a crafted Message-ID would wedge
  an IMAP reply, and on Gmail it would add a header line to the raw message Gmail delivers.
  `ThreadingMessageIDLineBreakTests`. Also `f8d71a92`: the sendDraft retirement test requires `+FLAGS`.
- **Every written header field, not one input (Tier 1 r5, 2026-10-18)**: the `c629ec72` check covered
  only `additionalHeaders`, but `Email.messageID` (copied by `Email(message:)`, which keeps a lone CR;
  or set via `MessageID(localPart:domain:)`) and the sender domain a generated Message-ID takes were
  written unchecked. A stored draft whose `Message-ID:` line ends in a lone CR swallows its `Bcc:`
  line on parsing: the Bcc recipient was skipped and the delivered Message-Id line named them. A name
  like `Bcc:x@example.com,X-Pad` also passed the Bcc-name check. Fixed in `a09a3e3d`: the header is
  built as a list (`Email.headerFields`, in `Email+HeaderFields.swift`), and
  `SMTPServer.checkHeaderFields` refuses, before SMTP, any written field whose name is not an RFC 5322
  field name or is Bcc/Resent-Bcc, or whose value holds a CR/LF other than a fold. It replaces
  `checkAdditionalHeaders`. TabMail is unaffected (its Message-ID is local, its header names are
  In-Reply-To/References), but any NEW TabMail header must still be filtered first, because
  `.sendFailed` is transient in TabMail. Lesson: census every WRITER of the header, not every
  field NAME (MIS-006).
- **Multi-mailbox Reply-To (Tier 1 r6, 2026-10-18)**: Gmail stores the raw Reply-To header, and
  a reply put it into ONE To token. Once Gmail send ran `sendableRecipients` (one mailbox per
  token), a reply to `Reply-To: Alice <a@...>, Bob <b@...>` failed fatally, and its Gmail draft
  wrote To as encoded-words naming no address; before, Gmail delivered to both. First fixed at the
  producer with `replyRecipients(for:)`; **superseded the same day by ADR-IOS-092** (owner: recipient
  fields are lists split as you type or paste, never free text). `RecipientEntry` now splits every
  entry point (typing/paste on `,` `;` or newline, contact pick, prefill, reopened draft, reply
  seeding via `RecipientEntry.reply(to:)`, AI edits, reply-all); text naming no address stays in the
  input line and Send refuses it with a message. `replyRecipients` was deleted. The 2026-10-03
  "drafts keep recipients as typed" rule now holds only for storage: leftover text is saved beside
  the addresses and returns to the input line on reopen.
- **ADR-IOS-092 Tier 1 r8 fixes (2026-10-18)**: a single-line SwiftUI TextField (a UITextField)
  turns PASTED line breaks into spaces and keeps tabs (observed iOS 26.5), so a pasted column
  arrives space-separated: `RecipientEntry` also splits on spaces/tabs after an address (unquoted
  `@` word or closing `>`), and any multi-character insertion is split whole. Reply-all passes
  the reply target's unsendable text to the To input line (To/Cc invalid entries still never
  offered, 2026-10-03). An unsendable contact pick goes to the input line. Leftover named mailboxes
  are quoted via `IMAPFetchMapping.mailboxText`. `sendableRecipients` now expands a recipient that
  is a comma list (legacy outbox rows from before the change; text that is not a mailbox still throws);
  `extractEmailAddress` deleted; Send's text refusal and cap live in
  `ComposeDraftGuards.sendRecipients`.
- **ADR-IOS-092 Tier 1 r9 fix (2026-10-18)**: the agent's autosave was the last draft writer
  dropping Bcc: its first save wrote `ccJSON`/`bccJSON` as `"[]"` and its updates kept stale
  recipients, so the pushed server draft lost Cc/Bcc (permanently if the app died before Save).
  It now reads the compose's live lists through the `composeRecipients` closure at write time.
  AI recipient deltas are applied synchronously in `applyInlineEdit` (were inside the 280 ms fade
  Task, after which the autosave could already have read). Transform extracted as
  `ComposeDraftGuards.applying(_:to:)` and tested. Census tell: `rg 'bccJSON'` over `TabMail/`
  lists every Draft-row writer.
- **ADR-IOS-092 Tier 1 r10 fix (2026-10-18)**: leftover text in an input line had no separator
  after it, so the next typed or pasted address was joined to it (`bob` + `dave@example.com` sent
  to `bobdave@example.com`). Every input-line writer (`committing`, `fieldState`, `applying`,
  `picking`) now ends leftover text with `, ` via `ComposeDraftGuards.inputLine`;
  `trimmedInput` strips it for storage and Send's message. Contact search uses `typedEntry`.
  Invariant tests drive every leftover route then type/paste/Return. Also pinned:
  `sendableRecipients` refuses an entry naming no mailbox as FATAL (without it an IMAP send with
  no recipient is `.sendFailed`, transient, retried forever). Root MIS-015 recurrence 6.
- **ADR-IOS-092 Tier 1 r11 fix (2026-10-19)**: `inputToSplit` re-split the line up to its last
  separator on EVERY keystroke, so fixing leftover text in place (what Send's refusal asks)
  committed it half-fixed: `bob, carol@example.com` + `@example.com` after `bob` sent to
  `bob@example.c` and `carol@example.comom`. Now only a keystroke that adds a separator splits.
  Tests type in place at a caret (caret jumps to the end when a commit rewrites the line, as a
  text field does) on every leftover route; two parameter cases that pinned the re-split were
  replaced. Every r10 follow-up appended at the END of the line, which is why it missed this.
- **ADR-IOS-092 Tier 2 (Codex) r4 fixes (2026-10-19)**: (1) at the recipient cap a pasted address
  waits in the input line; an AI clear/removal left it there and Send restored a REMOVED Bcc
  recipient. A clear now empties the input line; a removal also drops the address there. (2)
  `RecipientEntry` dropped entries naming nobody (empty group, lone comment): it now splits into
  entries itself (`entries`) and keeps any entry that yields nothing as text. (3) `inputToSplit`
  told a paste from typing by net growth, so a list pasted over a longer selection was not split;
  it now uses the inserted text (common start/end set aside). (4) The nine per-field `@State`
  vars became one `ComposeDraftGuards.Recipients` value, so the role mapping (Bcc stays Bcc) is
  tested instead of living in view code no test runs.
- **Tier 1 r13 fixes (2026-10-19)**: `removingBccFields` kept every header line it could not
  classify, so `sendDraft` delivered a Bcc field written as `Bcc` CRLF ` : x` (unfolds to `Bcc :`,
  RFC 5322 2.2.3/4.5), a header starting with a continuation, or a name holding a control byte
  (`Bcc<VT>:`). Fixed in `0919b08f`: those lines are refused like a lone CR (draft left in place);
  a field name must be non-empty printable ASCII, the `checkHeaderFields` rule. A lone no-colon
  line is still kept. Also pinned: `constructContent()` with no arguments writes no Bcc, and the
  contact-pick fallback keeps leftover text when the pick adds no recipient.
- **Tier 1 r14 fix (2026-10-19)**: `removingBccFields` took a bare LF as a header line end, so
  `Subject: x` LF CRLF `Bcc: h` read as end-of-header and the Bcc field went out as "body", while a
  CRLF-only reader (RFC 5322 4.1 allows a bare LF inside a field) saw a Bcc field. Fixed in
  `d2112168`: every header line, the blank line included, must end in CRLF; a bare LF is refused like
  a lone CR. That closes the line-boundary class (fourth correction to this stripper: lone CR,
  Resent-Bcc, unclassifiable lines, bare LF). All-LF drafts are now refused by `sendDraft`.
- **Tier 1 r15 fixes (2026-10-19)**: (1) the IMAP APPEND path (`append(email:)`, `createDraft`)
  wrote header fields unchecked while `sendEmail` refused the same `Email`, so a value with a
  non-fold line break (`Email(message:)` keeps a lone CR) stored a real Bcc/Reply-To field that a
  later `sendDraft` delivered to. Fixed in `8c72afef`: `append(email:)` uses `keptCopyContent`, which
  runs `checkHeaderFields` on every field except the library's own Bcc (`namesBccRecipients`) and
  throws `IMAPError.invalidArgument`. Both writers of the shared builder are now checked. (2) The
  ComposeView sites that choose a role were untested (8 Bcc-into-Cc mutants survived): the three
  TokenField blocks became one `recipientTokenField(role)`, and `ComposeRecipientWiringTests` fences
  every remaining site (reopen, prefill, AI edit, Send, Save, agent autosave) against ComposeView's
  source. Red-first: all 9 role-swap mutants (field, pick, commit, Send, reopen, prefill swap, Save,
  AI swap, agent autosave) fail it.
- **Scope narrowed (owner, 2026-10-19, at the 10-round cap)**: rounds 7 to 9 all landed in SwiftMail's
  `sendDraft` Bcc removal and header checks, which TabMail never calls. Owner: narrow to what the Bcc,
  recipient-list and draft (#217) fixes need; park the rest as issues and a follow-up PR. TabMail uses
  only `constructContent(includeBccHeader:)` and `append(email:)` (Drafts and Sent). New narrow fork
  branch `fix/bcc-header-in-sent-copies` (`c7cd6aa1`, on `07163dc`); upstream twin
  `fix/bcc-in-sent-copies` (`632e4eb9`, on `017693c`): `includeBccHeader`, `append(email:)` writes
  Bcc, `createDraft` keeps writing none (upstream `sendDraft` sends stored bytes to everyone), APPEND
  recording in `IMAPTestServer`, `BccHeaderTests` (4 mutants red). Everything else on
  `fix/bcc-header-in-stored-copies` / `fix/bcc-in-stored-copies` (sendDraft strip, `checkHeaderFields`,
  `keptCopyContent`, `SMTPCaptureServer`) is follow-up PR B: tabmail-ios #220. App-side, the
  `threadingMessageIDs` filter (`f57b3506`) existed only because the SwiftMail check would wedge a
  reply, so it was reverted with `ThreadingMessageIDLineBreakTests` and the outbox comment: #221.
  Other parked notes: Outlook legacy comma-list rows #222, MailtoParser naive split #223, Sent copy
  on servers that file their own copy (unverified hypothesis, owner doubts it) #224. The r13 to r15
  SwiftMail entries above describe PR B, not the pinned code.
- **Split first, never rewrite (Tier 2 t2r5, 2026-10-19)**: Codex found recipient text read or
  rewritten before it was split (decoded invalid text, the AI's first-`<...>` pre-parser, a contact
  name wrapped around a list); a census found the mailto comma split (#223, now fixed), the reply
  tool's raw-string removals and over-cap name loss. Owner rule and fixes: ADR-IOS-092 amendment.
- **Red chips (Tier 2 t2r6, 2026-10-19)**: I had told the owner that joining rejected text in the
  input line "fails safe"; t2r6 proved two entries rejected one by one (`"First` + `Second" <x@...>`)
  joined into a new recipient and a captured Gmail send went out. Owner chose red chips: each
  rejected entry is its own chip, never re-read until edited; Send refuses while any exist. Lesson:
  any step that JOINS separately rejected text and re-reads it undoes split-first. ADR-IOS-092
  second amendment.
- **Pin state**: app `project.yml` pins `9b48bdeb` (narrow topic branch: `c7cd6aa1` plus a doc commit after
  Tier 1 r16, which was clean; not fork main; was `c7cd6aa1`, `8c72afef`, `d2112168`, `0919b08f`, `a09a3e3d`, `f8d71a92`, `bf833cb1`, `c9d54d06`, `1959c9af`, `d20af13a`, `1145028b`). Fork `main` stays
  the pure mirror `07163dc`; upstream has moved (8 commits to `017693c` as of 2026-10-17), so the
  upstream PR branch is the same commit rebased onto upstream main. When upstream merges it, resync
  with `tabmail-swiftmailfork-sync` and re-pin to the mirror.
- **Resync after #263 (2026-10-20)**: upstream squash-merged #263 as `018ca90` with the same tree as our
  PR head `fe965e2`. Fork `main` fast-forwarded from `07163dc` to `018ca90`: a pure mirror again, with no
  deviations. The app and NSE pin moved from `9b48bdeb` to `018ca90`, which also brings in upstream
  #250 to #261. Collision check, all clear:
  - #256 raises the SMTP greeting, EHLO and STARTTLS defaults to minutes. `IMAPProvider.send` is still
    capped by `SyncConfig.smtpConnectTimeoutSeconds` (30 s) through `withTimeout`. SwiftMail now honours
    cancellation, so a send that times out no longer keeps running after the outbox has recorded the
    timeout.
  - #253 pins swift-nio-imap to the main revision containing #849. The decoder's line cap becomes
    `responseBufferLimit` (4 MB from `IMAPFetchMapping`) instead of 8 KiB. `PayloadTooLargeError`
    handling still applies above 4 MB, and lines between 8 KiB and 4 MB now succeed. This settles the
    "wait for an NIO IMAP release" note above, as far as adoption goes; #103/#74 stay parked.
  - The package floor is now iOS 18; the app targets 26.
  - #250 and #258 change only PARTIAL and SORT planning. The app never passes `partialRange` or a sort.
  - #251 and #257 are additive APIs. #254 changes how filenames are parsed. #259 keeps the 10 s default.

- **format=flowed parameters (#238, 2026-10-21)**: BODYSTRUCTURE part content types kept only
  `charset`, so the app could not see that another app's plain-text draft part is RFC 3676
  `format=flowed` (`.eml` parsing already kept every parameter but name, filename and boundary).
  Owner: fix it at our fork and upstream it. Fork branch `agent/format-flowed-content-type`
  (`a767603`, on `018ca90`) adds `format` and `delsp` after `charset` in
  `Array<MessagePart>.contentType(for:)`, with `MessagePartBodyStructureTests
  .textPartKeepsTheParametersItsTextIsReadBy` (red on `018ca90`). The app pinned `a767603` (#217), then `946ae36` (below);
  fork `main` stays the pure mirror `018ca90`. Census: the parameters appear only on text parts,
  which already carried `; charset=`, and every app consumer matches by prefix or normalises the
  MIME type. The upstream PR opens only after our own review of the commit is clean
  (`feedback_upstream_pr_rounds_need_our_own_review_and_the_dependency_source`). When upstream
  merges it, resync with `tabmail-swiftmailfork-sync` and re-pin to the mirror.
- **Quoted charset parameter (#217 review round 4, 2026-10-22)**: `MessagePart.declaredCharset`
  matched only an unquoted, lower-case `charset=` (its regex excluded `"`, so the quote-stripping
  after it never ran), so a part content type taken from the part's own header, as Gmail's draft
  read passes it, lost `charset="iso-2022-jp"` and decoded through the UTF-8 / Windows-1252 /
  Latin-1 fallback with no error. Commit `946ae36` on the same fork branch, after `a767603`, reads
  it with `EMLParser.extractHeaderParam` (any case, quoted value unquoted, comments removed);
  `MIMECharsetTests.quotedCharsetParameterIsDeclared` / `quotedCharsetDecodesText` (red on
  `a767603`). The app pins `946ae36`. It goes upstream in the same PR as the #238 commit, which now
  carries both.
- **Quoted BODYSTRUCTURE values and a public parameter reader (#217 Codex round 1, 2026-10-22)**:
  `contentType(for:)` wrote kept parameter values bare, so a value holding `;` (BODYSTRUCTURE hands
  over quoted values unquoted) split into a second parameter on read-back. Commit `c86900c` on the
  same fork branch writes a non-token value as a quoted-string and adds public
  `MessagePart.contentTypeParameter(named:)` (the app's flowed decoder reads `format`/`delsp` with
  it); `MessagePartBodyStructureTests.aParameterValueStaysOneParameter` and
  `textPartParametersAreReadInAnyNameCase` (red on mutants). The app pins `c86900c`; the upstream
  PR now carries three commits.
- **Round-trip test for escaped values (#217 Codex round 2, 2026-10-22)**: removing either the
  backslash or the quote escape left every test green. Commit `9ceb96b` adds
  `aParameterValueReadsBackAsWritten` (quotes, backslashes, `;`, whitespace-only, empty; red on
  both escape mutants). The app pins `9ceb96b`; the upstream PR carries four commits. Also found:
  `MIMECharsetTests.gbLabelsResolveToGB18030` FAILS on the iOS simulator for `chinese` and `x-gbk`
  (passes on macOS; pre-existing at `018ca90`), app issue #257.
- **Emitted parameter syntax (#217 Codex round 3, 2026-10-23)**: deleting `parameterValue`'s
  non-empty check emitted `format=` and every test stayed green, because the permissive reader
  reads it back as empty. Commit `3a0cdf7` adds `isMIMEParameterValue(_:)` (an RFC 2045 token or
  quoted-string) to `aParameterValueReadsBackAsWritten` (red on that mutant). The app pins
  `3a0cdf7`; the upstream PR carries five commits.

## 2026-10-24 — resync to upstream 06b341e and the PR #268 rebase

- Fork `main` fast-forwarded `018ca90` -> upstream `06b341e` (#265, #267: legacy Japanese charsets read
  as their supersets; unlabelled ISO-2022-JP recognised by `ESC $` before UTF-8; a gated
  plausible-Japanese reading before the Latin fallbacks, in `MessagePart.textContent` and EMLParser raw
  header lines). Collision check clean: viewing only gains; `MessagePart.draftTextContent` decodes a
  declared charset through `String.Encoding(mimeCharset:)`, which only widens; an undeclared draft part
  already read as `textContent` reads it.
- The upstream maintainer asked to rebase PR #268. The fork topic stack was rebased onto `06b341e` and
  lease-pushed (format-flowed `736e1c0`, text-part-content-id `1a26034`, rfc2231-content-type-params
  `d6979b5`, multipart-containers `7e3a28f`). Upstream CI runs `swiftlint lint --strict`, which our test
  additions failed; each branch got a lint commit, and #268's parameter tests moved to a new
  `MessagePartParameterTests` suite. `quotedCharsetDecodesText` had gone green on upstream's own code
  (its ISO-2022-JP detection), so it now also decodes a quoted windows-1251 part, red on upstream.
- The app's `main` pins `f29b998`, an orphaned commit after the rebase; fork branch
  `pin/ios-main-f29b998` keeps it fetchable until `main`'s pin moves (the #277 repin to `d6979b5`).

## 2026-10-24 — fork main carries every PR of ours; the app pins fork main

- Owner policy: fork `main` is upstream `main` plus every one of our open or queued upstream PRs, as
  if merged, and the app pins fork `main`. Upstream merges them whenever it decides; that no longer
  holds finished work out of the app. Closed or superseded upstream PRs are not carried.
- Fork `main` fast-forwarded `06b341e` -> `724d1b1`: the #268 stack (format-flowed, text-part
  Content-ID, RFC 2231 content-type parameters, multipart containers, through `0ca687a`) plus the
  senddraft Bcc commits (#220: `13acae8`, `2604cf5`, `724d1b1`). 980 package tests pass and
  `swiftlint --strict` is clean; no build warning is in a file our commits touch.
- The app pins `724d1b1` (#220). Collision check for the Bcc commits: the app calls only
  `sendEmail` and `append(email:)`, and writes only single-line `In-Reply-To` and `References`
  values, which pass the new header-field checks; `createDraft` and `sendDraft` are unused.
- On a resync, rebase fork `main`'s own commits onto the new upstream and drop each one upstream has
  merged (by content: upstream squash-merges). Push `pin/ios-main-<sha>` before any rewrite of
  `main`, or the app's pinned SHA becomes unfetchable.


## 2026-10-25 — every PR of ours merged upstream; fork main is a mirror again

- Upstream merged #268 (`f198086`), then the rest of the old stack, each opened on its own once
  #268 had merged: #271 Content-ID names media only (`04765d0`), #272 RFC 2231 extended and
  continued content-type parameters (`2656297`), #274 Bcc kept in drafts and stripped from
  `sendDraft`'s delivery, with header-field checks (`00eac72`), and #273 enclosing multiparts
  (`ffcaf0a`). Only #272 depended on #268 by code (it extends `contentTypeParameter(named:)`); the
  other three applied and passed alone on upstream, so the stack had been ordering, not dependency.
- #273's review found one LOW issue: an `.eml` multipart with an empty subtype (`multipart/`,
  `multipart/(comment)`) recorded the subtype `multipart`, because `split(separator:)` drops empty
  pieces. Fixed before merge (`dc2db84`, now the text after the first `/`), with a red-first test.
- Fork `main` reset to upstream `ffcaf0a`: a pure mirror, zero deviations. 981 package tests pass,
  `swiftlint --strict` clean. The interim fork `main` `36d6d00` (upstream `f198086` + #271-#274)
  was never pinned; `pin/ios-main-724d1b1` kept the previous app pin fetchable.
- The app and NSE pin `ffcaf0a`. Against `724d1b1` the only source change is the empty-subtype fix;
  the app compares the subtype only with `related` and `alternative`, which neither the old
  (`multipart`) nor the new (empty) value matches, so app behaviour is unchanged.
- Fork CI trap: `gh workflow run swift.yml --ref <branch>` also runs the experimental `build-windows`
  job, which always fails inside swift-nio-ssl (`#error("unsupported os")`); upstream runs it only on
  manual dispatch. Judge a branch by build-linux, build-macos, build-ios and build-android.

## 2026-10-26 — iOS GBK aliases (#257)

- Fork `main` fast-forwarded `ffcaf0a` → `b14f52a`, adding only the iOS GBK alias
  correction and regressions. App and NSE share that exact fork revision.
- [Upstream PR #278](https://github.com/Cocoanetics/SwiftMail/pull/278) folds
  `chinese`, `x-gbk`, `iso-ir-58` and `csISO58GB231280` to `gbk` before the platform
  lookup, then uses the existing GB18030 decoder. See memory 132.
- Upstream main had independently advanced to `806c55a` (#275–#277). This focused
  pin does not adopt those changes. At the next general sync, apply the normal
  collision checks and drop this fork deviation once upstream contains its content.

## 2026-11-08 — general sync to upstream `d16534f` and the 8bit body fix (#437)

- Fork `main` reset from `b14f52a` to upstream `d16534f` plus the four commits of
  [upstream PR #286](https://github.com/Cocoanetics/SwiftMail/pull/286) (head `4da3876`), our
  only open upstream PR. The GBK alias deviation is gone: upstream merged it as #278 (`5a62e3f`,
  identical content). `pin/ios-main-b14f52a` keeps the previous app pin fetchable.
- Upstream commits taken in (collision-checked against the app; none collide): #277 LIST response
  limit (default unlimited), #275 wider `isValidEmail`, #276 BODYSTRUCTURE filename ranking (RFC 2231
  names now decode), #279/#280 `fetchRawMessages` (unused), #281 append raw bytes (same bytes), #282
  reconnect inside commands (default unchanged), #284 CI on Swift 6.4.
- #286 (tabmail-ios #437): on an `8BITMIME` server the text and HTML bodies go out with CRLF line
  endings, and `isSafe8BitContent` is stricter: it counts each line in UTF-8 octets and ends a line
  only at CR or LF, so a long multibyte or joined-emoji line now falls back to quoted-printable.
  `crlfNormalized` searches with `.literal` (a CR or LF before a combining mark, U+FE0F or an emoji
  modifier is one `Character` with it, so a default search missed it), and the internal
  `IMAPServer.canonicalizeCRLF` is deleted in favour of it. The app calls none of these directly; it
  reaches them through `IMAPProvider.buildEmail` and the SMTP send, the Sent APPEND and the IMAP draft.
- Gate: tier-1 review, then Codex (coverage-only gaps closed with tests, each proven by a detected
  mutant). Package suite 781 tests and `swiftlint --strict` pass; upstream CI green on build-linux,
  build-macos, build-ios, build-android and lint.
- App and NSE pin `4da38768ceac62bd5f38250bebe50985608da1a3` (`project.yml` and the root
  `Package.resolved`).
- Since #430 (2026-11-11) the "single-line `In-Reply-To` and `References` values" in the #220
  collision check above no longer holds: the app folds both with CRLF and a space (a long parent id
  starts the `In-Reply-To` value with a fold), relying on `SMTPServer.checkHeaderFields` unfolding
  CRLF-space and CRLF-tab before it refuses a line break. `IMAPThreadHeaderFoldingTests` sends the
  kept-in-Sent and draft copies through the real APPEND, so a repin that tightens that check fails
  there. Check it on every collision review that touches the header writer or that check (memory 067).

## 2026-11-10 — upstream `faa1c2a` and address-list folding (#447)

- Fork `main` reset from `13bfaed` (the unsquashed commits of upstream PR #287) to upstream `faa1c2a`
  (#287 squash-merged, identical content) plus the one commit of
  [upstream PR #288](https://github.com/Cocoanetics/SwiftMail/pull/288) (head `f419115`), our only
  open upstream PR. Upstream had no other new commits.
- #287: `quotedPrintableEncoded()` and `SMTPServer.checkHeaderFields` search CRLF with `.literal`, so a
  line ending or a header fold directly before a combining mark, U+FE0F or an emoji modifier is found
  (before, such a fold made the header check refuse the value on every send or append).
- #288 (tabmail-ios #447): `Email.headerFields` (To, Cc, Bcc) and `EMLSerializer.appendAddressHeader`
  (every address field) fold the list between addresses through `AddressFormatter.foldedList`, at 78
  octets counted in UTF-8 octets with the field name on the first line; an address is never split, so
  only an address over 998 octets by itself passes RFC 5322's line limit. Groups fold between members
  (`AddressFormatter.listPieces`). Unfolded, each field reads as the old comma-separated list. The app
  reaches this through `IMAPProvider.buildEmail` (SMTP send, Sent APPEND, IMAP draft).
- Gate: tier-1 review, then a Codex round whose correctness finding (the composed-character unfold) was
  already fixed by #287 in the base; its coverage gaps were closed with tests, each proven by a detected
  mutant. Targeted package suites and `swiftlint --strict` pass.
- App and NSE pin `f4191156dd73d84c5266549c4569d428cb97886e` (`project.yml` and the root
  `Package.resolved`).

## 2026-11-12 — upstream `17e85de` and INBOX outside the personal namespace (#782)

- Upstream squash-merged #288 (`3339619`) and #289 (`17e85de`); `git diff upstream/main 9f52083` was
  empty, so the collision check found no new upstream behaviour. Fork `main` reset to upstream
  `17e85de` plus the one commit of [upstream PR #290](https://github.com/Cocoanetics/SwiftMail/pull/290)
  (head `cafc29f`), our only open upstream PR. `pin/ios-main-9f52083` keeps the previous app pin fetchable.
- #290 (tabmail-ios #782): `NamespaceResponse.listingPatterns(for:)` adds an `INBOX` pattern to a full
  listing (`*` / `%`) unless a pattern already covers it (empty prefix `*`, or the `INBOX` root of an
  `INBOX.` prefix), so a server whose personal prefix is e.g. `Mail/` lists INBOX, once, and the app
  gets its inbox folder. The pattern is personal: a refused INBOX LIST fails the call.
- Tests: SwiftMail pattern + connection cases (`IMAPTestServer` gained opt-in `matchesListPatterns`);
  app `IMAPInboxOutsideNamespaceTests` (real `IMAPProvider` + full sync, using `FakeIMAPServer`'s
  `setHierarchy(delimiter:personalNamespacePrefix:)` seam). The `Mail/` cases are red on the old pin.
- App and NSE pin `cafc29fed52ba01a848268ac1036af5342f0d078` (`project.yml` and the root `Package.resolved`).

## 2026-11-17 — logout never reconnects (#951)

- Upstream took the fork-local `61772f0` as #336, so fork `main` was reset to upstream `5d83469` plus one
  deviation, "Never connect or log in just to send LOGOUT, and close every connection" (branch
  `fix/logout-on-closed-connection`, [upstream PR #337](https://github.com/Cocoanetics/SwiftMail/pull/337),
  head `d286942`). Replay it on every sync until upstream merges it. `61772f0` stays fetchable via the
  branch `changedsince-timeout`.
- `logout()` on a closed or ended connection now returns without opening a transport or sending LOGIN
  (`IMAPCommand.reopensClosedConnection`, false for LOGOUT), and it closes every connection even on error.
- Collision check: every app `logout()` call is `try?`, so no caller depends on the old reconnect.
- App and NSE pin `d286942929e361e73215fcc1418d01791f3b2826` (#951, PR #955). The related cancellation
  behaviour (a cancelled in-flight command closes the channel before any LOGOUT) is an accepted
  limitation (#954, `IOS-UI-009`).

## 2026-11-28 — a failed SMTP STARTTLS upgrade keeps its cause

- Fork branch `fix/smtp-starttls-error-detail` on fork `main` `64b294d`: "Report the TLS error when a STARTTLS
  upgrade fails" (`e4f5f9f0`) and the review follow-ups "Record only handshake errors and keep EHLO parameters
  as sent" (`fbfcddf0`) and "Report a close before the STARTTLS handshake as a connection failure"
  (`43d9d191`), "Test that a reset during the STARTTLS handshake beats the later EOF" (`439e3045`), and "Report a socket error
  during a STARTTLS upgrade as a connection failure" (`b2c81d37`), and a test-only follow-up running the pre-handshake socket-error test on a thread-safe test channel (`5f21d262`, the pin). It lands on fork `main` after review, and the same change, rebased on
  `upstream/main`, becomes an upstream PR. Upstream had moved past the pin (#339, #341, #344); that
  resync is separate work and needs its own collision check.
- Cause, measured: after STARTTLS the client sent its EHLO without waiting for the handshake. A failed
  handshake reached the app only as the closed channel under that EHLO (`Command failed: … ChannelError error
  5`), so a below-TLS-1.2 server and a bad certificate read the same and stayed queued as transient
  `.tlsFailed`. `TLSHandshakeErrorRecorder`, added before the TLS handler (whose `handlerAdded` starts the
  handshake at once) and so sitting right after it, keeps the first error the channel reports until
  `TLSUserEvent.handshakeCompleted`, and the failed upgrade reports it. The FIRST error wins: a read reset mid-handshake is followed by NIOSSL's
  "EOF during handshake" when the channel goes inactive, and the reset (transient) must not be replaced by the EOF (a strike). After the handshake nothing is recorded,
  so a server's own reply (a 421 followed by a close without a TLS close notification) stays the result. No
  wait, timeout or reordering is added. A connection that closes after the 220 and before the TLS handler is in
  (`ChannelError.ioOnClosedChannel` while adding it) is reported as `SMTPError.connectionFailed("Connection closed
  before the TLS handshake started")`, so it reads as the connection failure it is, not as a TLS verdict. Any
  socket error the upgrade would report (NIO's `IOError`, kept by the recorder or thrown by the command) becomes
  `SMTPError.connectionFailed("<socket error>")` while its type is known, so a read that timed out or a network
  that went down reads as a connection failure whatever words the system uses.
- Also: errors are kept as themselves in `Command failed: …` and in the channel error log, and EHLO keywords and
  SASL mechanism names are read in any case (other EHLO parameters keep the server's spelling). The transport-mode helpers moved unchanged to `SMTPServer+TransportMode.swift` to keep the
  file under the length limit.
- App side: re-pinned in `project.yml` and the root `Package.resolved`. `AccountManager.isTransientSTARTTLSFailure`
  relies on two pieces of library wording, the reason prefix `STARTTLS upgrade failed: ` and the "SMTP " that
  begins every `SMTPError` rendering. `isTransientTransportText` decides NIOSSL's two host-name check failures (`NIOSSLExtraError.failedToValidateHostname`
  and `.serverHostnameImpossibleToMatch`, whose texts name the host) by their kind first, so a host name holding
  "connection" or "timeout" cannot make them transient. `IMAPProvider.isTLSFloorRefusal` counts the TLS-floor
  token only inside NIOSSL's `handshakeFailed(` rendering, so the same token in a host name (the host-name check
  repeats it) or in a server's reply is not a TLS-floor refusal. The app's end-to-end tests run both through the pinned library, so a
  wording change upstream fails them at the next re-pin. Detail: `IOS-TLS-002`, amendment 2026-11-28.

## 2026-11-29 — fork main is a pure upstream mirror again (`e89c14d`)

- Upstream merged both of our series: the search series (`f34a6da`..`64b294d`) as #339 (`f100f8b`, patch-identical),
  and the STARTTLS error-detail series (`e4f5f9f`..`5f21d26`) as #346 (`d7e1f6b`), with the same source changes plus
  a journal note and a test-only `Int32(SHUT_WR)` cast for Linux. Fork `main` was reset to upstream `e89c14d` with no
  deviation replayed (no open upstream PR of ours). `5f21d26`, the previous pin, stays fetchable through the fork
  branch `fix/smtp-starttls-error-detail`.
- Collision check of the source delta `5f21d26..e89c14d` (#341, #344, #347; #349 is CI only):
  - #341 adds `IMAPServer.init(minimumCommandTimeoutSeconds:)`, default 0, which leaves every wait as before
    (greeting 5 s, AUTHENTICATE 10 s, command and handler timeouts, pipelined fetch, IDLE entry). The app does not
    pass it, so no sync wait changes. Upstream added it for a server answering NAMESPACE in just over 5 s; adopting
    it would be a sync timing change and needs its own decision.
  - #344 reuses one formatter per envelope date format. Top-level dates are unchanged. An embedded message's
    envelope now uses the same parser as the top level (no-time-zone forms, US named zones, month case), so the
    forwarded-message header block (`IMAPFetchMapping.envelope(of:)`) may show a date where it was blank. A date
    that parsed before is unchanged.
  - #347 adds `MailCertificateVerificationPolicy.customRoots` and the types `MailCertificate` and
    `MailCertificateError`. The app never switches over the policy and keeps the defaults (`MailTransportPolicy`),
    and no app type shares those names.
  - The SMTP sources are unchanged, so every text the app's STARTTLS classification reads (`IOS-TLS-002`) is the same.
- App and NSE pin `e89c14d160f2d9e80a17ff0cccc6cf31cc4ca953` (`project.yml` and the root `Package.resolved`).

## 2026-12-23 — pin `6637034` (iPhone 2.0.3)

- iPhone 2.0.3 pins `66370344edd77c097b97261e60f8aa78f676f74a`: the revision 2.0.2 uses (`57a8734`) plus one change of ours. When the envelope is omitted, every repeated address line of the header is read, in order. A fetch with the envelope is unchanged.
- The same change on the current upstream is `db1f7f6`, below.
- Both revisions stay fetchable through the fork's tag `tabmail-ios-pin-27f2a59`, so 2.0.2 and 2.0.3 can still be built.

## 2026-12-25 — pin `db1f7f6`, swift-nio-imap 0.5.0 (#2202)

- Fork main is upstream `24ec871` plus one change of ours, `db1f7f6` (every repeated address line is read when the
  envelope is omitted). Two earlier changes of ours are now upstream's: STATUS replies matched to their mailbox, and
  a refused SMTP connection reported with the server's reply. No SMTP or MIME source differs from the pin before
  (`27f2a59`), which stays fetchable through the fork's tag `tabmail-ios-pin-27f2a59`.
- swift-nio-imap moves from `14ad388` to its 0.5.0 release (`a136f54`), the revision upstream names. What reads
  differently in the app:
  - A body whose literal header's CRLF was split across two network reads no longer starts with a stray line feed.
  - `EXISTS` sent before the server's `+` to IDLE is delivered; it used to end IDLE with a parse error.
  - A refusal text that isn't ASCII but is valid UTF-8 arrives as a refusal with its code. It used to fail the parse,
    which `SyncEngine.isConnectionError` reads as a lost connection.
  - An address without a host is kept as `.invalid` text (shown as `root@`), and the addresses after it are kept too.
- No wait, timeout, trigger or gate in SwiftMail differs between the two pins.
- The new library made the chat pill's `body` pass the compiler's type-check limit: memory 163.

## 2026-12-25 — pin `b88c0b8` (#2241)

- `db1f7f6` plus one change of ours: what the connection still reads from a cancelled command's handler (its replies
  so far, and whether it has completed) goes through the handler's lock. The event loop could write both at the same
  moment, and the app could close by itself. The crash is known from two test runs only; none from a phone.
- No command, wait, timeout or order of work differs from `db1f7f6`. The tag `tabmail-ios-pin-b88c0b8` names the pin.

## 2026-12-26 — pin `0cb6739`

- `b88c0b8` plus one change of ours, for IMAP and SMTP: TLS goes in place in the same step that reads the server's
  acceptance of STARTTLS. That answer is the last thing a server sends in plain text (RFC 3501, 6.2.1; RFC 3207, 4). If
  more came with it, the upgrade fails and the connection is closed. A server that keeps to the RFCs sees no difference.
- The app's own code is unchanged. A send that ends this way costs a strike and is Failed on the third
  (`moreTextBehindTheSTARTTLSAcceptanceEndsFailed`). On IMAP it reads as a failed connect (`isConnectionError`).
- A server that accepts and closes in the same moment always costs a send a strike now; before, it could also read as a
  closed connection, without one. An IMAP connection that closes during the upgrade makes `connect()` fail; the library
  no longer opens another one inside it.
- No wait, timeout or order of commands differs from `b88c0b8`. The tag `tabmail-ios-pin-0cb6739` names the pin.
