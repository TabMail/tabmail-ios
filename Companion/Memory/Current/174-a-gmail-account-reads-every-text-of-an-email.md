# 174 — A Gmail account reads every text of an email

**Status:** Current (2026-12-27, tabmail-ios #2323). Applies to `GmailTextPart`, `GmailProvider.extractBodies` and
`GmailAPI.messageFull`.

An email's text can be split into several parts: Apple Mail ends one at every file or picture that stands between the
words and starts the next after it. Until #2323 both Gmail readers stopped at the first one.

**The rule** is in one place, `GmailTextPart.ownText(_:load:)`, and both readers use it, the app's and the notification's:

- All parts of the type (HTML and plain each for itself), in their order, joined with nothing between them, as
  `IMAPFetchMapping` does. `BodyRenderer` then shows the HTML when there is any. So a plain text after an HTML page isn't
  shown, on every kind of account alike (#2324).
- **An HTML version with nothing to see doesn't count** when the plain one has words (`EmailFilter.isEmptyPage`, #2324):
  some programs send such a page, and the email opened empty. Asked where a page wins over a plain text: `BodyRenderer.render`,
  `EmailFilter.extractPlainText` (search), and in the readers for an email beside attached ones and for an attached email's
  own text. So mail server and Gmail accounts, the notification, search and the AI follow it; Outlook answers one body only, and
  the draft readers still take the HTML version. It has nothing to see only without words and
  with nothing but bare layout elements (`HTMLText.showsNothing`): a link, a picture, a line, any other element or a
  reference to a picture counts as something, also when it turns out blank.
- Of the branches of a `multipart/alternative` the first one with words, as before #2323. A mail server account joins two
  branches of the same type.
- Never the text: an email it carries (`GmailParse.isMessagePart`, an uploaded `.eml` of type HTML) and a file
  (`GmailParse.isTextFile`).
- A text that can't be loaded or isn't base64 throws: the email stays unread instead of being stored without it. Only the
  notification does without the plain version when it has the HTML.
- When Gmail answers the email but has no content for its text (404, 410), or none that can be read, the app sets that
  email aside (`ProviderStructureUnreadable`): it isn't taken for deleted or empty. A pull asks again. Any other failure
  (400, 401, 403, 429, 5xx, no connection) stays a failed read.
- A text of size 0 is empty and isn't loaded: there is nothing to read.
- A text of an attached email is read like one of the email's own (`text(load:)`: size 0, character set, not readable).
  But only the first one with words is taken, HTML before plain: what follows a file inside an attached email isn't shown.
- Gmail readers: UTF-8 first, then the named set (`MessagePart.textContent`); Google doesn't say whether it converts.
  This is the exception to memory 132, where the named set wins.

**Emails stored before** keep the short text until they are read again: by pulling the open email down, or by coming back to
it after its stored text has expired (`SyncConfig.bodyCacheTTLHours`; not in the inbox). "Smart Reindex" doesn't read them again: it
resets only emails marked as empty or oversized (`SyncEngine.resetCrawlState`).

**Tests:** `SeveralTextsTests` builds each email once and answers it as Gmail and as a mail server, so the two are compared
and not described twice. `GmailOwnTextTests` has the attached emails and files.
