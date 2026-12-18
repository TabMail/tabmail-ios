## ADR-IOS-123: The Hidden-Value Filter Is Built on iOS First; the Other Apps Port It Against Shared Vectors

**Status:** Active (2026-12-09). A stated exception to ADR-IOS-008 for this one module.

**Context:** ADR-IOS-008 makes the Thunderbird add-on the reference implementation for AI processing: iOS replicates
its flows. The hidden-value filter replaces sensitive values (codes, links, passwords) with placeholders before a
request leaves the device and restores them in the answer, so the model never sees the value. Its contract (the
placeholder spelling, the tag alphabet, the site a link shows, the characters deleted before detection, the answer
check) must be identical in every app, or a placeholder one app writes could fail to restore in another, or a value
one app hides could pass another. The iOS app is the first to implement it.

**Decision:**
1. iOS is the reference implementation of the filter. `Shared/AI/PrivacyFilter/` (compiled into the app and the
   notification service extension) defines the behaviour; Thunderbird and TabMail Voice port it.
2. The contract is data, not code: `privacy-filter-config.json` (kinds, tag alphabets and length, site characters,
   country second-level forms, deletion ranges) ships byte for byte in every app, and
   `TabMailTests/Fixtures/PrivacyFilter/privacy-filter-vectors.json` records the config's SHA-256 and the expected
   results (deletion, site, placeholder spellings, answer check). Each app runs the same vectors against the same
   config; a port is done when it passes them.
3. A config that is missing or breaks a fixed point of the format is a filter failure, never replaced by built-in
   values: the request is not sent.
4. Where a platform's string model differs, the vectors stay the shared contract and the app's test states how it
   reads a case it cannot represent (on iOS, an unpaired surrogate arrives as U+FFFD and is kept, as the backend
   keeps it).
5. Every other AI flow stays under ADR-IOS-008: the filter sits at the request builders and the restore points and
   does not change what the flows do.

**Rationale:**
- One implementation defines the behaviour and the others port it, so there is one place where a decision is made.
- Shared bytes and vectors make drift between apps a failing test, not a support ticket.
- iOS holds the most request builders (app, extension, chat, dictation), so building there first exercises the
  contract on the widest surface.

**Consequences:**
- A change to the filter's behaviour lands on iOS first, with new vectors; the other apps follow by passing them.
- The config's SHA-256 in the vectors must be updated with any config change, and every app ships the new bytes.
- Thunderbird is not the reference for this module; the filter in another app is checked against iOS and the
  vectors.

**Amendment (2026-12-10) — the single requests.** The summary, the action vote, the knowledge base refine and the
action-rule updates (app and notification extension) send through the filter. Each request makes its own
`PrivacyExchange`, which owns a fresh context and states how the caller reads the answer (text, or JSON by the
caller's own reader); each notification-extension vote makes its own. The builder (`makeCompletionsRequest`,
`BackendNSEClient.sendCompletions`) filters every non-structural string variable of the request in one call, off the
client actor, as its last step, and flags the request (`redacted_placeholders`) only when it carries a placeholder.
The answer is restored as the first step after decoding; a JSON answer is decoded by the caller's reader, its strings
restored, and re-encoded, so a value holding `"` or `\` keeps its characters; one the reader cannot decode reaches the
caller as no answer. A filter failure or an unresolved answer is an error, never an empty answer: the queue retires
that job for the process (AI re-enable asks again), and the extension's summary loop stops. The action-rule update sends the stored summary, which holds real values:
its request also scans the email's body, read from the search index when the update is sent and never stored. The tool loop, dictation
and the reply and compose requests pass no exchange and send nothing filtered until their own change. Trade-off: one
unresolved answer costs the user that email's summary or tag for the process, rather than a model call every backoff.

**Amendment (2026-12-12) — the tool loop.** Every request of the tool loop (agent chat, the reply job, compose edits,
compose text, the BYOK check) sends through the filter, by a `PrivacyToolLoop` the caller makes. A turn's own texts
are filtered once, in the first round, and resent as sent; each later round filters its tool outputs in one call, after
the ID translator and before they are appended, and the chain is checked before a throttle retry or a resume. A
flagged chain's tool calls run with restored arguments or are refused with a fixed result. The answer, its thinking and
the stream's status texts are restored; a restored JSON answer keeps its slashes unescaped, and the known-value search
also matches each value's JSON string form, because a compose edit's history resends that JSON. Chat and compose pill
sessions own one context, dropped when the session starts over and renewed at the bound; the reply job, compose text and
the BYOK check own their own; a compose edit an agent tool starts filters on the calling round's context. A filter
failure throws before any transport call: chat and the compose pill show their own message with no retry or resume,
and the reply job is retired for the process. Trade-off: a turn stopped by the filter loses its answer, while tool
effects already run stand.

**Amendment (2026-12-12) — the tool sites.** `email_search`, `memory_search`, `web_read` and the PDF page hand their
cut and excerpted text to the round's recorder; with none, they throw. A search snippet is an excerpt of its own row
(the email's indexed columns, read by the hit's row and checked to still be that email), and a source past the shared
config's per-source size sends a fixed note instead. `web_read` reads at most `webReadMaximumBytes` raw bytes and sends
at most `webReadMaximumUnits` UTF-16 units, with a note when the page was longer (before: 500,000 characters, read
whole). A PDF page longer than one call's limit is withheld with a note. `email_read` and the reply card's recompute
send an email's indexed body only when its row is checked again after the read (`AIWriteTarget.stillHolds`), else its
stored snippet. Trade-off: one more small read per hit page and per indexed-body read, for sending no text the filter
cannot align with its source.

**Amendment (2026-12-13) — dictation.** The transcription upload and the long-dictation polish send through the
filter. A dictation prepares its inputs once (`DictationCleanup.Prepared`: the window title, the screen and the field
without the cleanup prompt's markers, the dictionary, the vocabulary and the email body read for terms), and each send
filters that copy with its own fresh context, in one call, with the uncut context and the email body as scan-only
texts (the body is never sent). The body is waited for as long as the context terms are (`contextTermsWait`); a
body not read by then leaves that dictation without its cleanup and its context terms, so nothing picked from it is
sent. The `» ` and `‸` markers are placed through the filter's offset map around the
filtered field, and each cleanup field is cut to its limit after filtering, never through a placeholder; the request
is flagged only when what it sends, once cut, carries one. A vocabulary or dictionary entry that the filter changes,
or that equals, holds or is a word of a hidden value, is left out of the upload; the stored dictionary is unchanged.
A `cleaned_text` holding any placeholder counts as no cleanup, so the transcript is pasted; the polish's reply is
restored, and one that cannot be restored fails the polish, so the chunks' cleanups are pasted. A filter failure
throws before the upload. Trade-off: a code the user dictates or keeps in their dictionary gets no spelling help, and
a cleanup that repeats a placeholder is dropped rather than restored.

**Amendment (2026-12-17) — full card numbers.** Full card numbers are a hidden kind, `[CARD_tag]`, with no cue needed.
The rule, all of its numbers in the config's `detection.card`, so Thunderbird and Voice port it from the same bytes:
- **Groups:** runs of digits. Two runs join across a gap of at most 3 separators: spaces, tabs, dashes, a dot, or the
  `|` of a table's cells. The iOS HTML conversion writes a cell as a space, so a number split across cells is one
  number.
- **A card:** 13 to 19 digits that pass the Luhn check, every group holding at least 3 digits. This keeps dates in a row
  (`2026-12-10 2026-12-10`, whose digits pass the checksum) from being a card.
- **Several cards, and other digits beside a card:** every chain of whole groups that is a card counts, from every
  group. Overlapping chains become one placeholder. A card next to other digits (a date's year, an amount, the next
  cell's number) may form a "card" with them, but its own digits are hidden either way.
- **The whole number is hidden**, last four included (master ruling, 2026-12-17). Keeping the last four visible after
  the placeholder let a model drop them, and the answer then restored a 12-digit number as the card; distinct
  placeholders already tell cards apart, and restore brings back the whole number.
- **Not hidden:** a masked number (`**** 1111`, "ending in 1111") has too few digits.

Trade-off: a 13 to 19 digit reference number that happens to pass the checksum (about one in ten) is hidden too, and
restored in the answer. So are neighbouring numbers that join across a short gap: two phone numbers in a signature
(`604.555.0199 | 604.555.0123`) give several chains to check, and roughly two times in five one passes, and then
they are hidden. The shared vectors hold the cases, the table rows included.

**Amendment (2026-12-18) — values stored beside an AI answer.** A value a request hid can stand in the text its answer is
stored as (a summary, the knowledge base), and a later request may send that text under another context. So the text is
stored with the values it holds that its request hid: a list of `{"kind", "value"}` entries (`PrivacyHiddenValue`), the
value exactly as the text holds it, never a placeholder or a tag. A list has one form in every app: sorted by kind
then value, each compared by UTF-16 code units, without duplicates, absent when empty; text that does not read as a
list is no list. `hiddenValues` gives the list for the texts a caller stores, after its own reshaping; a literal is never
listed. A later request seeds the lists of the texts it sends (`seeding`): each value joins the first pass as an
original the request collected, so the second pass hides it wherever it stands whole, a link holding it included, and a
listed link is hidden whole as a detected one is. A seed never fails a request: an entry of a kind the config does not
have or of the literal kind, an empty one, one holding a line break, one shorter than its kind's minimum, a year as a
code, one standing in no sent text, or one a request chain already sent bare is dropped, and the request is sent as it
would be without it. Seeds reach every path: the plain texts, the parts (a cut never splits one), a chain's first and
later rounds, a single exchange, and a tool round, whose calls record the lists of what they return. The shared vectors
gain `hiddenValues`, `seeds`, `hiddenListEncoding` and `hiddenListDecoding`. Trade-off: the stored lists are new
copies of values the stored texts already hold, on the device and, for the knowledge base, in Device Sync; they add
no value that is not already there.
