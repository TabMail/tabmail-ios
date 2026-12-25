# 170 — A failed server search is said, never shown as "No Results"

**Status:** Current (2026-12-25, tabmail-ios #1030 and #523). Applies to `SearchView` and `ServerSearchOutcome`; the
search itself is topic 016.

- With no results at all the page says "Couldn't search sam@example.com". With results from elsewhere the list stays
  and gets a last line, "Couldn't search sam@example.com on the server." An IMAP account is searched folder by folder
  and counts as failed when one folder did.
- "Only emails on this iPhone were searched." is said only when it is true: no server answered, and the local search
  ran to its end. That is why the local passes throw instead of answering with no hits.
- A failure is an error or the 10 s per-account timeout, and the timeout arrives as a `CancellationError`. A search the
  user replaced or closed is told apart by the caller's own task being cancelled; it says nothing.
- One Gmail hit that can't be read is skipped: `GmailProvider.search` reads its hits with `fetchMessageDetails`, the
  change reader's function, but all at once, so that the later ones don't wait behind a running sync. When none could be
  read and one of them isn't just gone (404, 410), the search fails: the folder list keeps such an email
  named and reads it again later, a search has no later. A lost connection or a refused sign-in always fails it.
