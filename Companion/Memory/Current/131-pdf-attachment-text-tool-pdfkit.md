# `attachment_read_pdf`: PDF attachment text for the chat agent (pdf.js; PDFKit until 2026-10-04)

> **Current shape (2026-10-04, ADR-IOS-088): the tool reads PDFs with the bundled pdf.js in a hidden
> web view, as the Thunderbird add-on does.** `PDFStreamBudget` and `PDFPageGlyphCounter` are
> deleted, and IOS-AI-009 and IOS-AI-010 are resolved. Everything after "History" below is the
> PDFKit design, kept because its measurements explain why PDFKit was dropped. The filename keeps
> "pdfkit" so existing links stay valid.

## Current shape

- **It asks first (2026-12-23, ADR-IOS-127):** nothing is downloaded, and no evicted body is loaded, before the user
  taps Open on the card. The add-on's tool does not ask. In tests, a call without an accepting sink (`ToolInvocation`)
  is a decline, so `AttachmentReadPdfToolTests` answers the card through `AnsweringSink`.

- `TabMail/Vendor/pdfjs/`: pdfjs-dist 6.3.289 legacy build, `cmaps/` and `LICENSE`, byte-identical
  to the add-on's `chat/libs/pdfjs/` and to the npm tarball (SHA-256 checked 2026-10-04). A folder
  reference in `project.yml`, excluded from the `TabMail` source glob, so `cmaps/` stays a
  directory in the bundle (`pdfjs/cmaps/…`). Upgrade both apps together; the
  `tabmail-vulnerability-scan` skill checks the version against GHSA and OSV.
- `TabMail/Resources/pdf-text-host.html` and `pdf-text-host.mjs`: the page. The `.mjs` is a port of
  the add-on's `chat/modules/pdfText.js` (`extractPdfText`, `readPages`, the page text join, the
  surrogate-safe cut); keep the two in step. Its one entry point is
  the exported `extractPdfText(range, limits)`, which never rejects.
  - **Two WebKit differences from the add-on (measured 2026-10-04, iOS 26.5 simulator):**
    `didFinish` fires before a module script's imports have loaded (`pdf.min.mjs` was requested
    after it), so a `<script type="module">` that sets a global is not ready when the host calls
    in; the host instead runs `await import("./pdf-text-host.mjs")` inside `callAsyncJavaScript`,
    which waits for the module graph. And pdf.js 6.3.289's `getTextContent()` iterates a
    `ReadableStream` with `for await`, which this WebKit cannot do ("undefined is not a
    function"; the legacy build does not polyfill it), so `textContentOf` reads
    `page.streamTextContent()` with a reader. A third dependency: the page's origin is the tuple
    origin `tabmail-pdf://local` (measured; the URL standard gives a custom scheme an opaque
    origin), which is what lets pdf.js start a real `Worker` it can terminate at the deadline
    rather than a blob wrapper or a main-thread fake worker. Check all three on every pdf.js upgrade.
- `PDFTextHost` (`@MainActor`): one `WKWebView` per call, `WKWebsiteDataStore.nonPersistent()`,
  scheme `tabmail-pdf://local/` serving `/host.html`, `/pdf-text-host.mjs`, `/pdfjs/…` (a path that
  leaves the directory is refused) and the PDF bytes at `/document`, which the page fetches. It
  calls the entry point with `callAsyncJavaScript` once the page finishes loading, maps the
  result object (`outcome(from:)`; any other shape is `.failed`), and releases the web view. The
  call's completion handler holds neither the web view nor the host, so releasing it deallocates
  the web view (and ends its WebContent process) even while the page is still working. Until
  2026-10-04 a `Task` held the web view across the call, so after a cancel or a backstop timeout
  it lived on until the page answered (measured 9.36 s), or forever if the page never did.
  - `webViewWebContentProcessDidTerminate` (pdf.js ran WebContent out of memory) → `.failed`, and
    the tool says "the PDF could not be read", TB's wording for its own `FAILED`.
  - pdf.js stops itself at `parseTimeout` by terminating its worker. If the page has not answered
    `hostTeardownGrace` (5 s) later, the host releases the web view and returns `.timeout`. A
    cancelled caller gets `.failed` at once, and the web view is released at the same moment.
  - Navigation to anything but the host page is cancelled. `PDFTextHost.contentSecurityPolicy`
    allows script, worker and fetch from `tabmail-pdf:` only and no eval. It is sent as a response
    header on every scheme response, not a `<meta>`, because a worker takes its policy from its own
    script's response: a page `<meta>` left the pdf.js worker, where the PDF is parsed, with none.
- `PDFTextExtractor` keeps the types (`Limits` is now just pages, characters and timeout) and
  `hasPdfSignature`; `extract` calls `PDFTextHost.extract`. Outcomes: `ok`, `encrypted`,
  `malformed`, `failed`, `timeout`, `pastEnd`; `tooLarge` is gone.
  `AttachmentReadPdfTool.message(for:startPage:)` holds the error text for each.

## pdf.js compared with PDFKit (measured 2026-10-04)

On PDFs that CoreGraphics writes (macOS `CGContext` PDF, the same writer as `UIGraphicsPDFRenderer`):

- **CJK without `/ToUnicode`:** Hiragino and Apple SD Gothic Neo subsets carry no map; pdf.js
  recovers their text as PDFKit does. This was the reason a CGPDFScanner extractor was dropped in
  the PDFKit design, and it does not apply to pdf.js.
- **Where pdf.js trusts a map PDFKit repairs:** PingFang's `/ToUnicode` maps `日` and `文` to the
  Kangxi radicals U+2F47 and U+2F42, which pdf.js returns; one system-font Cyrillic `к` came out as
  `ĸ` (U+0138); after Korean text, Latin text in a Helvetica fallback subset lost `Ü` and `ö`.
  Plain Latin, Greek, Cyrillic, Hebrew and Arabic in Helvetica, Times, Arial, Georgia, SF, Menlo
  and Avenir match PDFKit (pdf.js orders right-to-left runs differently within a line).
- A page tree that names itself (`/Kids [2 0 R]` on the `/Pages` node) opens with one page that
  fails to load: the page is `unreadable`, the call still succeeds. The tests use it as their
  unreadable-page fixture.
- Text in a fixture must stay on the page: pdf.js drops text past the page edge (add-on memory
  topic 039).

## Tests

`PDFTextExtractorTests` (end to end through the web view, including a valid PDF with a 78 MB
lossless image that must be read, the IOS-AI-010 case), `PDFTextHostTests` (process termination,
cancellation before and during a read with the web view deallocated, the backstop against a
page whose main thread is wedged, the sandbox boundaries probed from inside the page: memory-only
store, containment, no other scheme, no eval, the worker's policy header, navigation refused;
result mapping) and `AttachmentReadPdfToolTests`. Each call
starts a web view, so these suites are slower than pure unit tests. The isolation test reads a
`/ToUnicode` map that maps "A" to "Z" after 200 MB of padding (about 200 KB compressed): the
text "Zlpha" proves pdf.js inflated all of it, and the app's own `phys_footprint`, sampled every
20 ms, must stay within 64 MB. Two-sided: the same file through in-process PDFKit grew the app by
383 MB (measured 2026-10-04). A map of zero bytes is no bomb test: pdf.js skips NULs as
whitespace and returned in about 2 s, so a deadline-based assertion was vacuous.

## History: the PDFKit design (2026-10-03, replaced by ADR-IOS-088)

Added 2026-10-03 for tabmail-ios#189, mirroring tabmail-thunderbird#112. The backend offers the
schema from `common/attachment_read_pdf-v1.9.0.json`, so only 1.9.0+ clients see it; the TB and iOS
1.9.0 bumps ship with the tool.

⚠️ **The version the backend sees is `TABMAIL_PROTOCOL_VERSION`, not `MARKETING_VERSION`.** The
`X-Client-Version` header is `BackendClient.clientVersion`, read from Info.plist
`TabMailProtocolVersion`, which is `TABMAIL_PROTOCOL_VERSION` in `project.yml`. Bumping only the
marketing version leaves the tool invisible. `AttachmentReadPdfToolTests.advertisesToolVersion`
pins this.

## Shape

- `TabMail/Services/AI/Tools/AttachmentReadPdfTool.swift`: the tool. Arguments, limits, output
  lines and error strings are copied from TB's `chat/tools/attachment_read_pdf.js`. Change them
  in both places or the model sees two different tools under one name. The one intended
  difference is the unresolved-id error, which follows `EmailReadTool`'s "message not found" (and, since
  2026-12-23, the card, ADR-IOS-127).
- `TabMail/Services/AI/Tools/PDFTextExtractor.swift` ports TB's `chat/modules/pdfText.js`
  onto PDFKit:
  - it uses only `PDFDocument(data:)` and `PDFPage.string`;
  - nothing is rendered, and no scripts or form actions run;
  - output is counted in UTF-16 units, as JavaScript `length` counts them;
  - a cut never splits a surrogate pair.

## Invariants

- **Attachments come from the `MessageBody` row**, which is an evictable cache. When the row is
  missing, the tool calls `AccountManager.fetchBody(for:)`, the guarded body funnel, and reads
  the header and body again. It never fabricates an attachment list.
- **The bytes come from `AccountManager.fetchAttachment`**, which applies the C3
  pending-move address guard (`IOS-BODY-005`).
- **Nothing is stored (ADR-004).** The tool does not read or write `BodyAssetStore`; bytes and
  text exist only for the call.
- **Only top-level attachments are offered** (`parentEmlSection == nil`); parts of an attached
  `.eml` are not.
- **Parsing runs in its own task (`withTimeout`).** One deadline (20 s) is checked before the
  document opens, inside both memory checks, and between pages; `withTimeout` resumes the caller
  at the deadline even when PDFKit is stuck inside one call. The abandoned task then stops at its
  next page boundary, because PDFKit cannot be interrupted.

## Memory bounds: Apple's PDF stack has none

Measured 2026-10-03 on macOS 26 (peak RSS via `/usr/bin/time -l`). On iOS each of these is a
jetsam kill, not a catchable error:

- **`PDFPage.string` lays out every glyph first**, at about 430 bytes per character with no
  limit. A 31 KB PDF drawing 3.6M characters on one page reached **1.55 GB**.
- **CoreGraphics inflates some streams whole, with no output cap, and keeps them.** A 1 MB PDF
  whose font `/ToUnicode` CMap inflates to 1 GB took `page.string` to **2.66 GB**; ten 70 MB
  maps on one page reached 1.56 GB.
  - `CGPDFStreamCopyData` behaves the same, and CoreGraphics repairs a false `/Length` (a stream
    declaring 100 bytes still inflated 1 GB).
  - Flate content streams are the exception: `CGPDFScanner` decodes them incrementally (9 MB on
    a 1 GB flate bomb). A content stream or form under an image codec (CCITT) is decoded whole:
    a 100 KB file reached 845 MB (round-4 review).
  - `CGPDFScanner` cannot read a CMap: `CGPDFOperatorTableSetCallback` refuses non-operator
    keywords such as `endbfchar`, and the scan clears the operand stack when it ends.

So two checks run before PDFKit sees anything:

- `PDFStreamBudget` is a pypdf-style decompression cap, the standard fix (pypdf
  CVE-2025-55197, 75 MB per stream; PDFium caps at 1 GiB).
  - It finds every `N G obj` in the raw bytes and lexes each object's dictionary separately, up
    to the next header, so the walk stays linear and a fake `endstream` cannot hide a later
    object. A dictionary still open at the next header is refused: an unclosed string, or a
    header inside a string or comment, means the walk cannot tell which object the following
    bytes belong to (a 9-byte `/X (9 0 obj)` decoy once hid a 300 MB `/ToUnicode` map, 1.19 GB
    RSS).
  - A final linear sweep refuses any `stream` keyword after `>>` (or first on its line after a
    line holding a `%`, which may start a comment) that no counted object claimed. A `%` earlier
    on the keyword's own line does not count: refusing it rejected valid files whose title or
    text reads "12% … stream" (round-4 review), such as one whose header is glued
    to the previous byte (`x4 0 obj`): CoreGraphics reaches it through the xref, the walk does not.
  - After `stream`, CoreGraphics skips whatever else is on the line (spaces, a comment, any
    token) and the data starts after its end of line (CR LF, LF or CR); a second EOL is data.
    Measured 2026-10-03; the walk does the same.
  - It reads the top-level `/Filter`, resolving `#xx` name escapes.
  - It undoes ASCII85/ASCIIHex layers, which Illustrator writes as `[/ASCII85Decode /FlateDecode]`.
  - It counts Flate, LZW and RunLength output with counting-only decoders, each fed the rest of
    the file and stopping where its data ends, so `/Length` is never trusted.
  - Caps: 75 MB per stream and 256 MB in total (the total is needed because CoreGraphics keeps
    decoded maps). A refused file is `.tooLarge`: "the PDF is too large or complex to read
    safely", an iOS-only message (TB's pdf.js has no such cap).
  - **Known false refusal (IOS-AI-010, owner-accepted 2026-10-03):** image streams count too,
    though `page.string` never decodes them, so valid PDFs with large lossless (Flate) images are
    refused. Skipping `/Subtype /Image` alone is unsafe: CoreGraphics still decodes a
    `/ToUnicode` map labelled as an image (923 MB).
  - It refuses two expanding filters in one chain, an expanding filter behind an image codec, and
    an indirect `/Filter` or `/Filter` array entry (CoreGraphics follows `[5 0 R]`). With
    duplicate `/Filter` keys CoreGraphics uses the last, as the walk does.
  - **Known gap:** streams in owner-password-encrypted PDFs are ciphertext and count as nothing.
    Closing it needs RC4/AES; the owner chose the cap without decryption on 2026-10-03.
- `PDFPageGlyphCounter` adds up the bytes of strings drawn by `Tj`, `'`, `"` and `TJ`, including
  every invocation of a form, using `CGPDFScanner`. It decodes no fonts and stops at the cap
  (200,000 bytes, about 86 MB in PDFKit). A page over the cap, or nesting forms deeper than 4, is
  left out as `unreadable` without calling `page.string`.
  - Every invocation counts, because PDFKit lays out every one: an earlier 2,000-invocation cap
    stopped counting silently, and 10,000 invocations of a 100-character form (1 KB of PDF) took
    PDFKit to 329 MB. A fail-closed invocation cap is no answer either: a real page in the
    460-PDF sample drew forms 89,744 times, and 9 of its 5,973 pages passed 2,000. One million
    invocations of an empty form take the counter 2.7 s at 7 MB, so the deadline bounds the work.
  - Depth 4 never tripped on the sample, and it stops a self-drawing form.
  - **Form names resolve as PDFKit resolves them (round-6 review, 2026-10-03).** Measured with
    PDFKit's own `page.string` as the oracle: a form with `/Resources` uses only those (a name
    missing there draws nothing); a form without `/Resources` uses the resources of the stream
    that drew it (the outer form's, else the page's, including resources inherited through the
    page tree), and an `/XObject` key in the form's own stream dictionary is ignored. The counter
    had looked names up in the form's stream dictionary when it had no `/Resources`, so a
    sub-form named only in the page's resources was never counted: a 33 KB file drove PDFKit
    to 3.64 GB. It now keeps, per nesting level, the stream whose resources apply. Census of the
    class "text PDFKit lays out that the counter never sees": a Type 3 glyph procedure's own
    `Tj`, a tiling pattern's content, an annotation appearance, a FreeText annotation and a
    text field's value put nothing in `page.string` (measured), so page content and forms are
    the only text paths.
  - **Fonts (round-3 review, 2026-10-03).** It also follows every font the page selects (`Tf`, or
    an `ExtGState` `/Font`) through CoreGraphics' dictionaries, decoding nothing, and leaves the
    page out when the font reaches a stream whose filters `PDFStreamBudget.counts` rejects
    (CCITT, JBIG2, DCT, JPX, `/Crypt`, an unknown name, a `/Filter` that is not names). The
    pre-check leaves image codecs uncounted, and CoreGraphics decodes such a stream whole when a
    font reaches it: a 5 KB CCITT `/ToUnicode` map decoding to 40 MB took `page.string` to
    212 MB, and a variant with more code words pegged a core for about 400 s (the review's
    measurement), which the deadline cannot stop. Measured roles that decode: `/ToUnicode`,
    `/FontFile2` (83 MB), a stream `/Encoding` CMap, `/CIDToGIDMap`, a Type 3 font's resources,
    and a font set by `gs`. Not decoded: a font in the resources that no operator selects, an
    annotation's appearance, and an image a Type 3 glyph draws, so an image entry of an
    `/XObject` dictionary is not followed (in any other role it is checked, as labels lie). Each
    dictionary is followed once per role (a font dictionary that is also an `/XObject`
    dictionary is still checked as a font), and a font reaching deeper than 16 objects is left
    out. On the 460-PDF sample (11,267 pages) no page was left out.
  - **Every stream the page reaches (round-4 review, 2026-10-03), replacing the font check.**
    The round-4 review found the same CCITT bypass outside fonts: as page `/Contents` or a form
    (845 MB from a 100 KB file), and as an `ICCBased` or `Indexed` colour space a `cs` or an
    inline image's `/CS` selects. Following operators one role at a time kept missing roles, so
    the counter now walks, before scanning, every object reachable from the page's `/Contents`,
    `/Group` and nearest `/Resources` (inherited through `/Parent`), and leaves the page out
    when any stream has filters `PDFStreamBudget.counts` rejects. The one stream skipped is an
    entry of an `/XObject` dictionary with `/Subtype /Image` (an image drawn by `Do` is not
    decoded to read text, measured; Type 3 glyph images included). It deliberately also refuses
    roles CoreGraphics was measured not to decode when reading text (a font no operator
    selects, stroke colour spaces, shading functions, `/Properties`): following the invariant
    rather than the measured list is what stops the next missed role. Each dictionary is walked
    once per role, and a page reaching deeper than 64 objects is left out (16 falsely refused
    3 of 400 Xcode icon PDFs, which nest soft-mask groups). On the 460-PDF sample (11,267
    pages) no page was left out, and every CCITT probe that decodes was.
  Both `CGPDFContentStreamCreate…` results must be released (`CGPDFContentStreamRelease`; not
  CF-bridged, so ARC does not), or each page and form leaks about 170 B.

A basic CGPDFScanner text extractor was prototyped and dropped. Apple's own PDF writer omits
`/ToUnicode` for some CID fonts (CJK fallback fonts in `UIGraphicsPDFRenderer` output), and only
PDFKit recovers that text, from the embedded font program. The extractor also still needed
`CGPDFStreamCopyData` for every CMap.

Validation: 400 PDFs shipped with macOS and Xcode, and 60 large real-world PDFs (up to 4,053
pages and 69 MB), all passed both checks in at most 0.5 s, before and after the round-2 fixes.
That sample has no large lossless images, so it did not show the IOS-AI-010 false refusal.
The font check (round-3 fix) and the page stream check that replaced it (round-4 fix) left out
none of its 11,267 pages.
- **Encrypted PDFs:** `isLocked` is true only when a user password is needed. An owner-only PDF
  opens and is read, which matches pdf.js.

## Tests

`TabMailTests/Tools/PDFTextExtractorTests.swift`, `AttachmentReadPdfToolTests.swift`,
`PDFStreamBudgetTests.swift` and `PDFPageGlyphCounterTests.swift` build every PDF in memory (`TabMailTests/Helpers/PDFFixtures.swift`, `UIGraphicsPDFRenderer`, with
passwords set through `kCGPDFContextUserPassword` and `kCGPDFContextOwnerPassword`; raw objects
through `PDFFixtures.raw`/`streamObject`). No real document is committed. The bomb tests use
small caps, so each case is a few KB. They are two-sided: the same generated document without
the bomb must still read under the same caps.

The demo boundary (`DemoToolGuard.headerAccessible`) is tested in normal mode only, with a header
whose `accountId` is `DemoSeed.demoAccountId`, on the first read and after a body load: toggling
the global `DemoModeStore` would race other suites. The bypass tests in `PDFStreamBudgetTests`
use CoreGraphics' own decode (`CGPDFStreamCopyData`) as the oracle; keep the `CGPDFPage` alive
while reading its dictionary, which does not retain it.
