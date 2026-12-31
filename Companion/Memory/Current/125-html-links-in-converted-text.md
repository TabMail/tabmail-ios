# HTML links in converted text — issue 100

`EmailFilter.htmlToPlainText` retains visible anchor destinations as `[label](address)`.
This is the shared conversion used by `extractPlainText` for new FTS body writes and by
`EmailReadTool` for cached HTML reads. The existing FTS read path retains the same text
after display-cache eviction. Snippets and outgoing plain-text conversion also use this helper.

The byte scanner reads quoted and unquoted href values, uses SwiftSoup attribute
decoding once, and escapes literal labels and destinations without hiding decoded URL letters.
Whitespace inside link labels becomes spaces. The app and NSE use the same converter and decoder. Inline hidden-content
suppression reads only actual style declarations, ignoring quoted values and comments.
Anchors without a nonempty href remain plain text; empty labels still retain the address.

Owner scope: forward-only conversion. No backfill, cache sweep, historical repair, or
older-client compatibility work. Existing FTS rows change only through ordinary future writes.

Regression coverage: `EmailFilterLinkTests` and
`HTMLLinkIngestionTests.linkAddressesReachAgentAndSearch`, including Markdown destination
round trips and the real fetch/render/persistence/FTS pipeline.

## Snippet link window and the linear unwrapper — issue 162 (PR #163, 2026-09-13)

`EmailFilter.snippetFromPlainText` unwraps `[label](destination)` to `label` for the DISPLAY
snippet only; FTS and agent text keep the full form above. It does so inside a
`snippetLinkScanChars` input window measured in Unicode scalars. At 4,000 scalars an
image-heavy newsletter (dozens of `<a><img></a>` before the first sentence, each converting to a
~180-scalar empty-label link) filled the window with links that unwrap to nothing; the link cut
at the window edge stopped matching and its `[](https://…` prefix became the whole preview,
written durably by `BodyFetchProcessor`, the inbox loader's FTS tier and
`NSEDataBridge.stagedDisplaySnippet` alike.

- Window is now **32,000 scalars** (~180 such links). The 4,000 figure had no measured basis
  once the original per-opener re-walking parser was replaced by a regex.
- **A regex over a wide window is quadratic on unclosed-opener runs**: every `[` in a
  `[](` × 10,000 or `\[` × 16,000 run re-scans the same suffix to the window's end (3.5 s and
  6.8 s measured on a Mac, main actor). Two regex patches were REJECTED in review: a per-group
  length cap turned complete links longer than the cap back into raw Markdown (the bug's mirror
  image, MIS-005 instance 28), and a failure-consuming alternative skipped a valid link whose
  label begins inside a failed destination (`[a](x[b c](y)`).
- `unwrapMarkdownLinks` is now a **linear scanner**: two right-to-left passes precompute where a
  label or destination scan starting at each position closes, and the left-to-right pass decides
  each `[` in O(1). Escape rule: a backslash escapes the next scalar unless it is one of the
  seven ICU line terminators (LF VT FF CR NEL U+2028 U+2029) — review caught a first version that
  admitted VT and FF. Fuzzed identical to the regex on 600,000 random strings; hostile fixtures
  ~2 ms. The regex and label-unescape regex are deleted.
- Regression tests: `EmailFilterTests.snippetSurvivesLongRunOfImageLinks`,
  `snippetLongLinksUnwrapAndUnterminatedLinksStayBounded`,
  `snippetLinkNeverSpansALineTerminator`; writer-level
  `HTMLLinkIngestionTests.imageHeavyNewsletterPreviewsItsFirstSentence` and
  `textPlainLinkSoupPreviewsDeterministically`; loader tier 1
  `tierOneNewsletterSnippetIsTheFirstSentence`; NSE `displaySnippetSurvivesLongRunOfImageLinks`.

## A link's address may hold brackets in pairs (2026-12-31)

`EmailFilter.markdownLinks` ends a web or mail address at the `)` that matches the link's `(`, as CommonMark
does; with no such `)` before a white space, at the first `)`. `HTMLText.finishLink` puts a backslash before every
bracket, so this is for text a person, a plain-text email or the AI wrote: `[x](https://a.example/b(1)/c)`. Every
reader takes the whole address from there: a list row shows the label with nothing left over, an event's notes link
the address (`GraphNotesHTML`), and the filter and its cuts use the same ranges. Accepted, rare:
with an opening bracket that has no partner, text that follows the link without a space up to an outer `)` is read
as part of the address. The pairing is one more pass with its own list, linear. Tests: `LinkAddressBracketsTests`.

## Draft text keeps its spacing (#217, review round 5, 2026-10-22)

- `htmlToPlainText(_:keepingSpacing:)`: the draft path (`ExternalDraftAdoption.editableBody`) passes
  `true`, so a link adds no space around itself (`see [this](https://example.com/a).`), an inline
  formatting tag adds none, each `&nbsp;` is a space and `<pre>` whitespace is kept. Every other
  caller (FTS, agent reads, snippets, the text part of HTML sends) keeps the collapsed default, so
  link labels stay space-separated for search and newsletter `&nbsp;` padding never reaches a snippet.
- The trailing-space drop before a line break must not cut into an open link's label: the space
  written before a label sits at `link.start`, and a block opening the label after a decoded line
  feed (`x&#10;<a href=…><p>…`) finds it last. Dropping it made the output shorter than the label
  start, and an empty label crashed `finishLink` (`Range requires lowerBound <= upperBound`) on a
  received message. Pinned by `EmailFilterLinkTests.blockOpeningALabelKeepsTheLabelWhole`.
- ADR-IOS-091 "Review round 5 corrections" holds the rule set.

## The converter is `HTMLText`, a streaming byte scanner with a small CSS reader (#251, 2026-10-24)

- `EmailFilter.htmlToPlainText` calls `HTMLText.plainText` (`Shared/Parse/HTMLText.swift`) for
  every caller, app and notification extension. The SwiftSoup DOM walk the owner first chose was
  rejected on measurement (NSE memory); option B (owner 2026-10-24) fixed the byte scanner instead.
  SwiftSoup is still used, but only for its entity table (`Entities.getByName`).
- Element facts live in ONE table, `HTMLText.elementKinds` (block, inline, void, raw text). An
  unknown tag is neither block nor inline: it writes a space in both modes. A block or list item
  start ends a `<p>`, `<li>`, `<dd>` or `<dt>` left open, within HTML's scopes. Open elements are capped at `HTMLText.maxOpenElements`.
- CSS (`HTMLTextStyle.swift`) reads only `display: none`, `white-space` and whether the top and
  bottom margins are zero. Precedence: `HTMLText.defaultStyleSheet` < document `<style>` <
  inline `style`, `!important` first. The document sheet (selectors `tag`, `.class`, `tag.class`,
  `#id`, class and id matched exactly; at-rules skipped; a later rule wins, no specificity; every
  `<style>` read before any text, wherever it sits) applies only in `keepingSpacing`, so a
  `@media`-only mobile copy of a newsletter stays hidden in a draft and is still searchable.
- Line model: a margin asks for a blank line, adjacent margins join, and a line holding only
  no-break spaces (`<p>&nbsp;</p>`) joins the margins around it rather than adding its own.
- Spec updated by research (owner 2026-10-24: where research contradicts the spec, the spec changes):
  U+200C/U+200D are kept only directly between two non-ASCII characters. In 1,278 HTML bodies of
  real mail there were 9,033 joiners, all preview filler or digit splitting (`1&zwnj;1:59`).
- Measured on that corpus (kept private, never committed):
  collapsed speed about 0.9x the old scanner, `keepingSpacing` about 0.7x; the old scanner lost
  text after `<3` and after a raw-text end tag written `</style >`, and turned every named entity
  outside its short table into a space. Fixtures in `HTMLTextTests` copy the measured shapes with placeholder text.

## An address the AI copies is read back exact (2026-12-30)

- The AI reads an email's links in `finishLink`'s form, `Name_\(city\)` for `Name_(city)`. Where the address is the
  link's own words the marks are others: `Name\_(city)`, and `&amp;` for `&`. An address the AI writes on its own keeps
  them. `EmailFilter.exactAddresses` undoes both sets, once from left to right, in each run from
  `http://`, `https://` or `mailto:` to white space, where an AI text is read for a bubble or an email:
  `StoredPrivacyValues.shown`, `ReplyResult.withExactAddresses` (`decoded(with:)`, a fresh `AnsweredReply`), the
  inline edit, the closed field's email, the `body` of the chat's three email tools and an email's reminder
  (`Reminder.shownContent`; `reminder_del` matches the model's words with `decodedContent`).
- An email's text leaves as raw characters, so there a Markdown link's words and address are exact too
  (`inMarkdownLinks: true`), each only where `markdownLinks` reads the link back whole with exactly that text
  (`exactLink`): the marks stay in an address with only a closing bracket or a real backslash, and in words that hold
  square brackets. A bubble, a reminder and a banner draw plain characters, no Markdown: a whole link the
  AI writes there stands as written, marks included, which show where its address ends.
- A real `&amp;` in an address survives: it comes as `&amp;amp;` in a link's words and as `&amp\;` in its address.
  Accepted, rare, and no more than these: a backslash before a marked sign, or an `&amp;`, that stands in an email's
  plain text or in a typed draft the AI takes over, or that passes the rule twice, is lost. Such a sign in an edit
  stored exact (below) also makes the stored suggestion read differently from the open card: the card's next edit is
  shown and sent, but not stored.
- The chat draws an answer as Markdown (`MarkdownChatText.splitAtSentinels`): `exactAddressesBesideCode` makes each
  address on its own exact before Apple's parser reads the text (#2437). Code stays as written, and so does a link, whose
  marks the parser reads itself. As before: an address without its scheme (`www.`) keeps its marks, and the History page
  and the short notice at the closed chat show an answer's characters as stored. Lost there, very rarely: Markdown's own
  signs in a bare `mailto:` address, and a lone bracket or a real `&amp;` in a link Apple's parser reads but
  `markdownLinks` doesn't (one with a title, or with a line break in its words).
- Left out: a reply's change command, a few words with no place for an address.
- The writer keeps its escapes (Markdown needs them, the semicolon included). The AI cache keeps a text as the
  AI wrote it (an edit whose request hid nothing is stored as shown, addresses exact), so `replaceSuggestion(with:ifStill:)` compares two texts read the same way. A text only a person
  typed (`userTextMessage`, a typed draft) never goes through it; an edit's answer, which repeats the draft, does.
- The notification extension builds every banner in `NotificationService.banner(for:)`, which applies the rule. It is not
  in `EmailNotificationBuilder.fill`: the app's notices go through that too, and one can hold a knowledge base reminder,
  which is shown as written.
- The Thunderbird add-on follows the same rule (`exactAddresses` there).
- Tests: `ExactAddressTests` (the rule), `ExactAddressInAITextsTests` (each place, from the email's HTML to what
  the mail server receives), `ChatLinkBracketsTests` (the chat).
