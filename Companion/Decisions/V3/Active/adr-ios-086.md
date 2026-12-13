## ADR-IOS-086: A Dictation Dictionary: the User's Words, Learned Corrections, and Terms From the Context

**Status:** Active (2026-09-29)

**Context:** Speech-to-text misspells names and uncommon terms ("Xyvora" heard as "Zivora"). The
backend now takes, with each dictation, a list of words to spell as given (`vocabulary`, backend
ADR-025: at most 200, each at most 50 UTF-16 code units and 6 words, no control character or `<` `>`;
one invalid word fails the whole request), passed to the speech model's phrase list, and the
cleanup prompt takes the user's words as `dictionary`. TabMail Voice added a dictionary of the
user's words, typed or learned from their corrections (ADR-DESK-038). Owner, 2026-09-29: ship it to
iOS too, under Settings › Personalization › "Voice dictation dictionary", with no separate consent;
each device keeps its own (no sync); iOS learns from corrections as Voice does. Later the same day:
don't rely on the dictionary alone, but leave half the budget to words picked from the context, "a
dynamic dictionary being constructed on the fly from the captured context": names and uncommon
words of the related email, picked on the device (owner's choices: both apps, 100 + 100 fixed, rules
on the device rather than a model).

**Decision:**

1. `DictationDictionary` keeps the user's words (`{word, learned}`) in UserDefaults on this device,
   with TabMail Voice's rules: a word is trimmed, its spaces (the backend's: Unicode's and
   U+FEFF, found scalar by scalar, since a prepend mark such as U+0600 hides the space after it
   inside one grapheme) collapsed, refused when empty, over
   `dictionaryWordMaxChars` (UTF-16, as the backend counts) or `dictionaryWordMaxWords`, or holding
   a control character or `<` `>`; a word already there in any case is not added twice but takes
   the spelling typed, the user's latest, and a learned one becomes typed. It holds at most `dictionaryMaxEntries` = 100,
   half of the backend's 200, so every word in it is always sent.
2. Each dictation also sends up to `contextTermsMax` = 100 terms picked from what it is about
   (`DictationContextTerms`): the pill's title, the email's sender, subject and snippet (or the
   draft's subject and body), the chat turns and the input, and the email's whole plain-text body,
   read on the device from the search index (`SearchIndex.bodyText`) under the key the content
   stores write it under (`MessageContentStore.capture`, so the read follows the content-key migration). A term is a word with a capital
   letter inside it ("TabMail", "OKR", "iOS"), or at its start where no sentence starts (after `.`
   `!` `?` or at a line's start one does); runs of such words are one term ("Kaelthorne Drake"), a
   run longer than a dictionary word is a heading and counts word by word; everyday words, words
   under `correctionMinWordLength` and addresses (`@`, `://`) are not terms; each term must be a
   valid dictionary word; the most frequent come first, then the earliest; none repeats a
   dictionary word. Only the terms leave the device, not the body.
3. The dictionary is snapshotted when the dictation starts, as its language is (root rule: snapshot
   settings at operation start): the words and the learning switch. The terms are picked in the
   background while the user speaks; the transcription waits at most `contextTermsWait` = 0.2 s for
   them and otherwise goes without.
4. The transcription sends `vocabulary`: the dictionary's words, then the terms (left out when
   there are none). The cleanup gets `dictionary`, the dictionary's words one per line (empty when
   there are none); not the terms, since it reads the screen itself.
5. Learning (on unless switched off): after a dictation lands in the pill's input field,
   `DictationCorrectionWatch` reads that field every `correctionPollInterval` (0.5 s) for
   `correctionWatchDuration` (30 s). An edit that has stayed one interval, or the input as it is
   sent, is compared with the field as the dictation left it by `DictationCorrections`, TabMail
   Voice's `learnedCorrections` ported rule for rule (its approach is OpenWhispr's `correctionLearner`,
   MIT, https://github.com/OpenWhispr/openwhispr, credited in the source; no code copied): only an edit within the dictated text, not a
   rewrite of over `correctionMaxChangedShare` of its words, not a different word
   (`correctionMaxEditShare`), not another form of a lowercase word (only its end changed past
   `correctionMinStemShare` of its start: "report" → "reports", "send" → "sent"; a capitalised name
   or a script without case is exempt), not a short or everyday word, and a change of case only
   inside a word or with a spacing change. The words the last comparison teaches are learned when
   the watch ends (the next dictation, the send, the pill going away, or its duration), so a pause
   in the middle of an edit ("tabmail" on the way to "TabMail") teaches nothing. Every read is
   compared: one that respells something new, or has the dictation back as it was (an undo),
   replaces what an earlier one taught, with what it teaches once it has stayed (or is sent) and with
   nothing before, so a spelling paused on and then changed teaches nothing though the field is
   cleared before the change stays; one that respells nothing (the field cleared, other text, a word
   half retyped) keeps the correction. No Accessibility is
   needed: the field is the app's own.
6. Settings › Personalization › Voice Dictation Dictionary (`DictationDictionaryView`): add a word
   (with the reason when refused), the list with a "Learned" tag and swipe to delete, and "Learn
   from My Corrections".

**Consequences:**

- No separate consent (owner, 2026-09-29). The AI consent already covers the email and screen text
  sent with a dictation; the terms are picked from that same context and are fewer. The dictionary
  stays on the device; the backend stores neither the words nor the terms (root ADR-004, backend
  ADR-025).
- The dictionary is per device, not synced: a word added on the iPhone is not in TabMail Voice.
- The picking is heuristic: a capitalised ordinary word mid-sentence ("Monday", "Paris") is sent
  too, which is harmless, since a phrase list only biases the model toward a spelling; a name at a
  sentence's start alone is missed unless it also appears elsewhere.
- A body not yet indexed just sends the other terms; a body read slower than 0.2 s sends no email
  terms at all (they are picked together), only the dictionary words. Since ADR-IOS-123's dictation amendment
  (2026-12-13) such a dictation also sends no cleanup and no context terms at all: the body is what its requests
  hide values from.
- A lowercase term heard right at its start but wrong at its end ("kubctl" for "kubectl") is not
  learned; the user adds it by hand.
- 200 terms of up to 6 words could exceed AssemblyAI's 1,000-word `keyterms_prompt` total; the
  backend's current model (MAI-Transcribe-2) has no such limit (backend ADR-025 records it for a
  fallback to AssemblyAI).
- The pill's wiring (the email id, the send, the pill going away) and the Settings row are pinned by
  source fences (`ChatPillDictationWiringTests`), as the rest of the pill's dictation wiring is
  (ADR-IOS-085).

**Amendment 2026-10-02 — 150 dictionary words (100 typed at most) and 50 context terms; a full
dictionary keeps learning, dropping the learned word used least recently.** Owner, for TabMail Voice
and then "the iOS app should also have the same" (TabMail Voice's ADR-DESK-038 amendment of the same
date): at the cap, auto-learned words keep updating, the learned word *used* least recently giving
way, by a count of each word's last use rather than a time; 50 of the 200 words sent kept for the
context's terms and 150 for the dictionary, the typed words taking precedence up to 100 (refused past
that, the user asked to remove one), the learned words in the rest, all 150 when none is typed; a
learned word dropped with no notice; Settings listing the typed words, then the learned ones, each
alphabetically. Before, the dictionary and the context had 100 each, and a full dictionary refused
every new word, so learning stopped for good, silently, once 100 words were in.
- Measured first, in TabMail Voice's `Scripts/stt-compare/vocabulary_limit.py` (OpenRouter,
  MAI-Transcribe 2, a spoken made-up name as the canary): 200 terms are taken and 201 refused; 200 real
  English words or 200 Korean names still spell the canary right. Only lists of made-up,
  similar-sounding names lost it early, which no budget fixes; the budget stays the backend's 200.
- `DictationConfig.dictionaryMaxEntries` 150 + `contextTermsMax` 50 = 200; `dictionaryMaxTypedWords`
  100. `DictationDictionary.add` refuses (`full`) a new word, or a learned word typed again, at the
  typed cap; a typed word typed again takes the spelling typed.
- `Entry.lastUsed`, a count (larger is more recent): a word's last use is its adding, its typing or
  learning again, or a dictation whose transcript or cleaned-up text holds it
  (`DictationDictionary.use`, called by `DictationController` once a non-empty transcript of the
  current dictation comes back). A word counts whatever its case, inside a longer word too (a script
  without spaces has no word edge). An entry stored before `lastUsed`, or with an invalid one, reads
  as never used.
- A new word at `dictionaryMaxEntries`, learned or typed (below the typed cap), takes the place of
  the learned word of the smallest `lastUsed` (the earliest of a tie), never one learned in the same
  correction nor one the same correction respells again (`learn` marks those used before adding any).
  A typed word is never dropped.
- `DictationDictionaryView.shown`: the typed words, then the learned ones, each by
  `localizedCompare`; swipe to delete removes the rows as shown. The learning note says learned words
  fill the room the typed ones leave, up to 150, the one used least recently making way.

**Consequences (amendment):**
- A learned word can drop out with no notice but the debug log's, which doesn't name it.
- The dictionary is rewritten in UserDefaults after a dictation that holds one of its words.
- Fewer context terms (50, was 100): the most frequent are kept.

**Amendment 2026-10-02 (later) — the context's terms fill what the dictionary leaves.** Owner: "if the
user dictionaries and the learn dictionary is less than the 150, we should definitely send more than
the 50 bound … we send basically as many phrases or words as possible" (TabMail Voice's ADR-DESK-038
amendment of the same date). `DictationConfig.contextTermsMax` (50) is gone:
`DictationConfig.vocabularyMaxTerms` (200, the backend's limit) less the dictionary's words snapshotted
at the dictation's start is how many terms `DictationContextTerms` may pick, so a dictation sends up
to 200 words whatever the dictionary holds: all 200 from the context with no dictionary, room for at least 50
beside a full one (`dictionaryMaxEntries` stays 150, all of it always sent, first).
- Consequence: an email with many names sends a longer list than before; the measured 200 real words
  or names did not blunt the speech model, and an email with fewer sends just those.

**Amendment 2026-10-07 — the words go out most important first.** Owner: the transcriber behind a
language will keep changing and each takes a different number of words, so the backend cuts the list
to what the model takes, keeping the first ones (backend ADR-025 amendment 2026-10-07; AssemblyAI
takes 100). `DictationDictionary.snapshot` now gives the typed words, then the learned, each most
recently used first (the stored order for a tie); the context's terms follow, most frequent first, as
before. Same order as TabMail Voice (ADR-DESK-038 amendment of the same date). The cleanup's
`dictionary` gets the same order; Settings' list and the stored order are unchanged.

**Amendment 2026-10-29 — only the first 100 words go to the speech models; the rest goes to the AI cleanup alone (owner; same rule as TabMail Voice).** A measurement on 2026-10-28 showed the first speech model catches far fewer of the list's words beyond about 100 (100 words: every test keyword; 150: 87%; 200: 79-87%), and the speech models take a prefix of the list and never reorder, so with the 2026-10-07 order a large dictionary crowded the email's terms out. `DictationVocabulary.list` builds the `vocabulary` in importance order: the typed dictionary words, then the context's terms, then the learned words. The first `speechVocabularyTerms` = 100 are split by reserves, not caps: the terms get at least 30, the learned words at least 20, and the dictionary (typed and learned) at most 70 while the terms fill their 30, so typed words are at most 50 when both lower groups are full; a group with fewer words leaves its room to the others (an empty dictionary sends up to 100 terms, no terms up to 100 dictionary words). With Smart Dictation on, the words that did not fit follow the first 100 (the rest of the dictionary, then the remaining terms), deduplicated, up to the backend's 200; with it off only the first 100 are sent. The cleanup's `dictionary` still carries every dictionary word, whatever its place in `vocabulary`; the stored dictionary and Settings' list are unchanged. `DictationDictionary.Snapshot.typedCount` says how many of its words are typed. iOS keeps learned words (as Voice does), so the typed/learned split applies here as there.

**Amendment 2026-11-05 — the rule that picks the context's terms (decision 2) is now ADR-IOS-101's:** a term is a word with a capital (or in a script without case), no digit, that no spelling dictionary of the preferred languages knows, so a name opening a line or sentence counts; the sentence-start rule and the everyday-word list apply only when no preferred language has a working dictionary. Everything else in decision 2 (runs, frequency, validity, addresses, the 0.2 s wait) stands.

**Amendment 2026-11-05 (b) — the picker's rule changed again (ADR-IOS-101, #398):** a term is a word the shipped word-frequency list sees at Zipf below 35 (each word judged alone, no name runs), or, in a script no list covers, a word with a capital; no `UITextChecker`, no preferred languages, no sentence-start rule or everyday-word list in the picker. The 0.2 s wait, validity, exclusion of the user's own words and the order of the words sent stand.
