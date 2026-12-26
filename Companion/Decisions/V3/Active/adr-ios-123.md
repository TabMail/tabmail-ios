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

**Amendment (2026-12-19) — keyed ids and stored entries.** A placeholder's tag is no longer drawn at random: its id is
the value's keyed id, an HMAC-SHA-256 of the kind and value under the account's privacy key, written in the config's
`id` alphabet and length (the shared vectors' `keyedIds` pin the bits). So one value keeps one id across requests,
devices and apps, and the "tag alphabet" above now means that id alphabet.
- **The key** is 32 random bytes per TabMail account, in the Keychain group the app and the notification extension
  share (this device only, readable after first unlock, never synced through iCloud). The app makes it on first use;
  the extension only reads it, and with none it sends no AI request (`noKey`). Device Sync's `privacy_key` message
  shares it between the account's devices on the authenticated relay (ADR-021): every device ends on the oldest key,
  ties going to the smaller SHA-256. Demo mode, signed in or not, uses a random key for the process that is never
  stored or synced.
- **Stored AI text keeps its ids**, with its own entries (`[{kind, id, value}]`) beside it: nullable `privacyValues`
  columns on `messageAICache`, `messageHeader`, `chatTurn` and `chatHistory` (v121, no index, no backfill), and the
  extension's staging table. A text read back from storage with its entries is an encoded text: a token whose kind and
  id have an entry is sent as it is; any other token-shaped string, in it or in fresh text, is a literal and is hidden
  as `TEXT`. One helper decodes stored text for a screen or an action (`PrivacyStoredText.decode`). The earlier stored
  list of hidden values and its seeding are removed.
  *Chat answers (2026-12-21):* an assistant turn always stores its entry list, `[]` when it has none
  (`ChatTurn.storedValues`), so NULL there means the answer was stored before entries were kept. Such an answer is still
  shown and searchable, and is left out of the chat's resent history and the knowledge base refine, its saved reasoning
  with it (`ChatTurn.isSentToModel`). Every other column keeps NULL for none.
  *Saved chat reasoning (2026-12-21):* `ChatTurn.thinkingContent` is stored the same way, its tokens' entries joined into
  the turn's `privacyValues`, and all of it is sent back with its answer, tokens carried. Reasoning that does not resolve
  is kept and sent too; only its shown form is dropped. A carried token cut off at the very end is removed, as in an
  answer. Reasoning stored before this holds real values and is still
  sent, filtered as new text. A provider's signature is never stored: signed reasoning travels only in a turn's
  `conversation_state`, which goes back as it came.

Trade-off: anyone holding the key and a guessed value can compute its id, so the key is kept like a credential and never
logged; the per-account key keeps two accounts' ids unrelated.

**Amendment (2026-12-19) — random-looking ids and keys.** Random-looking values are a hidden kind, `[ID_id]`, with no cue
needed: payment and customer ids, API keys, UUIDs, commit ids, tracking numbers. The rule, all of its numbers in the
config's `detection.random` (`PrivacyRandomDetector`), so Thunderbird and Voice port it from the same bytes:
- **Runs:** ASCII letters and digits joined by `-`, `_`, `+` or `/`, ending in at most two `=`. A `.`, a space, any
  other character, blocked text and a separator not between two pieces end a run, so a path holding an id is hidden
  as one value and a base64 secret holding `/` is judged whole.
- **Hidden:** a run of at least 16 letters and digits with a piece of at least 8 that holds a letter and a digit and
  changes between them at least twice; or a run with a piece that is exactly a listed prefix (`cus`, `sub`, `pi`, ...),
  then one `_`, then a body of at least 8 holding a letter, and a digit or an upper-case letter after its first.
- **Never read:** links (whose identifier test gains this rule as its third test, so a link part holding such a run
  makes the link private), app structures, placeholders, and email addresses (a narrow local part, found outward
  from each `@`, so the search is linear).
- **Sent text only:** the rule needs no cue, so a value it would take from a scan-only text or a cut or excerpt source
  is found in the sent text itself; those texts' runs add no entry toward the context bound, and a cut or excerpt
  never splits a run. A request whose sent text holds more distinct values than the bound is refused, as every such
  request is.
- **Overlaps:** the longest span wins; on equal spans `ID` ranks below `PASSWORD` and above `PHONE` and `CODE`.

Trade-off: a long name with a timestamp, a product code of mixed letters and digits, and the words of a path holding an
id are hidden too, and restored in the answer; a random value under 16 letters and digits with no listed prefix, and a
key in short groups, stay visible unless a cue finds them.

**Amendment (2026-12-26) — answers that can't be decoded.** A JSON answer the caller's reader cannot decode now reaches
the caller as an empty text, not as no answer (this replaces "reaches the caller as no answer" in the 2026-12-10
amendment). An answer did come, so asking for it again is not a retry of a lost request: the queue ends that job as it
ends one whose answer to an unfiltered request can't be read (ios#2265). A filter failure or an unresolved answer stays
an error. Trade-off: one such answer costs the user that email's summary, tag or reply until the email is opened, AI is
turned on again or the app starts again.
