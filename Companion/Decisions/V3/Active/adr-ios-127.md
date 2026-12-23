## ADR-IOS-127: The Assistant Asks Before It Opens a PDF

**Status:** Active (2026-12-23).

**Context:** `attachment_read_pdf` downloaded a PDF as soon as the assistant called it. An attachment is a file of its
own, so opening it is the user's choice, as it is when they tap it in the email.

**Decision:**
1. Every call shows a confirmation card with the file's name and size, and "Open". Nothing is downloaded before the
   tap, on every account type. A call that reads on in the same file asks again and says from which page, because each
   call downloads the file again: nothing is kept between calls (ADR-004).
2. What the phone's own copy can answer is refused before the card: no such file, several PDFs and no name, a file over
   the size limit.
3. When the email's text is no longer on the phone, neither is its attachment list. The card then names the email, and
   the one tap covers loading the text and downloading the PDF.
4. No tap (a decline, Stop, or a request with no chat to ask in) downloads nothing, and the tool's answer tells the
   assistant to say that it has not read the PDF.
5. A card can wait for hours, so the email is looked up again after the tap (a move gives its row a new id). The
   assistant's number for it may name another email by then (the chat history was cleared, or unused numbers were
   freed), so it must still be the email on the card: the same Message-ID and account, or, without a Message-ID, the
   same row. A file with another name than the card's is not opened. A failure after the tap shows on the card.
6. IMAP lists a file's size from BODYSTRUCTURE (`IMAPFetchMapping.listedSize`), which the app used to drop. It counts
   the file as encoded; the listed size is never above the real one, so the size limit never refuses a file that fits.

**Consequences:**
- A long PDF needs one tap per 20 pages.
- An IMAP email whose text was stored before this change lists "Size not known" until its text is loaded again.
- The Thunderbird add-on's tool does not ask: a difference from ADR-IOS-008.
- The attachment list, the attached email's preview and `email_read` show the size for IMAP files too.
- No new query: the same two rows by primary key, read before the card and again after the tap.

**Alternatives rejected:** one tap for the whole conversation (the file is downloaded again on each call, so the card
would no longer say when that happens); keeping the bytes for later calls (ADR-004).

**Related:** ADR-IOS-053 (confirmation cards), ADR-IOS-088 (the PDF reader), memory topic 131.
