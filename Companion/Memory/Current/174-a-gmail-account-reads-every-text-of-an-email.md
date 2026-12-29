# 174 — A Gmail account reads every text of an email

**Status:** Current (2026-12-27, tabmail-ios #2323). Applies to `EmailText`, `GmailTextPart`, `GmailProvider.extractBodies` and
`GmailAPI.messageFull`.

An email's text can be split into several parts: Apple Mail ends one at every file or picture that stands between the
words and starts the next after it. Until #2323 both Gmail readers stopped at the first one.

**What is shown** is in one place, `EmailText` (#2324), for mail server and Gmail accounts, the app and the notification:

- **Every text in the email's order, a plain one beside a page too** (a mailing list's footer), a thin line between a plain text
  and a page. RFC 2046: the parts of a `multipart/mixed` "are independent and need to be bundled in a particular order"
  (5.1.3); those of a `multipart/alternative` are each "an "alternative" version of the same information" (5.1.4).
- Of an alternative one version is shown: the first page with something to see, or else the first plain text with words.
  **A page with nothing to see doesn't count**: some programs send one beside the words, and the email opened empty. It has
  nothing to see only without words and with nothing but bare layout elements (`HTMLText.showsNothing`): a link, a picture, a
  line, any other element or a reference to a picture counts as something, also when it turns out blank.
- `EmailText.page(of:)` is nil for an email of plain text only: that stays plain text (`EmailText.plain(of:)`), unless an
  email is attached to it. The search text comes from the page when there is one.
- A text sent twice without being marked as versions stands twice (known limit). An uploaded `.eml` file shows the first of
  its own texts only (`EmlParsing.parse`), and so does an attached email that is read on the tap (memory 172): on a mail
  server account one of plain texts only. Outlook answers one body only.
- A draft opens with the last version that has something to see, not the first (`EmailText.lastToShow`, ADR-IOS-091).
- On a mail server account a plain text that is listed as a file isn't in the page beside another text that has
  something to show (memory 175).
- **Words before a whole HTML document:** the page then starts with a doctype of its own, so that `EmailHTMLWrapper.wrapHTML`
  still unwraps the document. Without it the document's `html` and `body` styles would be the app's own.
- Rare differences between the two kinds of account: a file name on every text of the email (Gmail shows all, a mail server
  lists the plain one), an `.eml` file sent as `text/plain` as the only text (Gmail shows its source), a page with a file name beside a text
  without one (shown on a mail server, only a file on Gmail), and two plain versions
  in one alternative without a page (a mail server joins them, Gmail takes the first with words).
- Known limit on Gmail: a plain text with a file name is a file beside any other text, an empty HTML version included, so
  such an email opens empty there.

**What Gmail's readers take** is in `GmailTextPart.texts(_:load:)`, and both use it, the app's and the notification's:

- Never the text: an email it carries (`GmailParse.isMessagePart`, an uploaded `.eml` of type HTML) and a file
  (`GmailParse.isTextFile`).
- A text that can't be loaded or isn't base64 throws: the email stays unread instead of being stored without it. Only the
  notification doesn't load a plain version whose page is shown (`.shown`).
- When Gmail answers the email but has no content for its text (404, 410), or none that can be read, the app sets that
  email aside (`ProviderStructureUnreadable`): it isn't taken for deleted or empty. A pull asks again. Any other failure
  (400, 401, 403, 429, 5xx, no connection) stays a failed read.
- A text of size 0 is empty and isn't loaded: there is nothing to read.
- The texts of an attached email are read and shown like the email's own.
- Gmail readers: UTF-8 first, then the named set (`MessagePart.textContent`); Google doesn't say whether it converts.
  This is the exception to memory 132, where the named set wins.

**Emails stored before** keep the short text until they are read again: by pulling the open email down, or by coming back to
it after its stored text has expired (`SyncConfig.bodyCacheTTLHours`; not in the inbox, nor the newest
`bodyCacheRecentPerFolder` emails of a folder). "Smart Reindex" doesn't read them again: it
resets only emails marked as empty or oversized (`SyncEngine.resetCrawlState`).

**Tests:** `SeveralTextsTests` builds each email once and answers it as Gmail and as a mail server, so the two are compared
and not described twice. `GmailOwnTextTests` has the attached emails and files.
