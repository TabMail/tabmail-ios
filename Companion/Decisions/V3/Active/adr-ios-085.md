## ADR-IOS-085: Chat-Pill Dictation Uses TabMail Voice's Backend Speech-to-Text and Cleanup

**Status:** Active (2026-09-26; amended 2026-09-29: the cleanup runs in the transcription request)

**Context:** The chat pill dictated with Apple's on-device `SFSpeechRecognizer`
(`SpeechRecognizer.swift`): live partial transcripts streamed into the input field while the
user spoke. TabMail Voice (the macOS app, `tabmail-voice`) replaced Apple's recogniser with the
backend's `POST /dictation/transcribe` (OpenRouter speech-to-text, TabMail Voice ADR-DESK-005)
followed by a language-model cleanup that fixes misheard names and terms using what is on screen
(`system_prompt_dictate_cleanup`, ADR-DESK-008). Owner, 2026-09-26: the iOS app should use the
same dictation, "a one-for-one copy" of the Voice app: the mic button is off without an internet
connection, a waveform shows in the input field while dictating, the text is appended to the end
of the input when it comes back, and the contextual cleanup runs.

**Decision:**

1. `Services/Dictation/` holds the flow, copied from TabMail Voice and kept in step with it:
   `AudioRecorder` (16 kHz mono Int16), `WAVEncoder`, `LevelEnvelope` and the waveform numbers
   are copies (only the license header and the logger call differ); `DictationController` is Voice's state machine without the
   push-to-talk arming (the mic button toggles: tap to listen, tap again to transcribe);
   `DictationCleanup` builds the same prompt variables.
2. Transcription goes through `BackendClient.transcribeDictation` (the app's auth token,
   `X-Client-Type: ios`), and the cleanup rides in the same request (amendment 2026-09-29 below):
   the recording carries `cleanup`, the prompt's variables (`DictationCleanup.filtered`, through the hidden-value
   filter: ADR-IOS-123's dictation amendment), and the
   backend answers `cleaned_text` beside the transcript. ~~The cleanup through
   `sendCompletionsDirect` with tools and web search off. The backend already serves the prompt to
   iOS clients, so it needs no change.~~ (2026-09-26 to 2026-09-29.)
3. The "screen" the cleanup reads is the chat pill, captured when the dictation starts: what the
   pill is about (the email's sender, subject and snippet, or the draft's subject and body), the
   latest chat turns, and the input field as a `» ` line with the caret `‸` at its end. Only
   the last `contextMaxScreenChars` = 500 characters, ending at the caret, are sent, and the
   cleanup gets 1.5 s (owner, 2026-09-28, as TabMail Voice's a78baba: the cleanup is a light pass
   and more context slows it; was 20,000 characters and 3 s). Since 2026-09-29 the backend
   enforces the 1.5 s (its `cleanup.timeoutMs`); the app's `cleanupTimeout` is gone.
4. `DictationController.start` refuses to start without AI access (a TabMail session and an
   active subscription, the gate that shows the pill's input bar; TabMail Voice likewise refuses
   when signed out or without consent), when opted out of AI (`AIService.optOutAllAIKey`, set by
   Settings' "Opt Out of AI" and by declining AI consent, as every AI call honours), and offline
   (`NetworkMonitor`). This covers the auto-start paths (auto-dictation
   on expand, and after each agent turn), which would otherwise record with no visible waveform.
   The pill turns the mic button off (`mic.slash`, disabled) while offline or opted out, and
   auto-start then does nothing; a recording already in progress can still be stopped.
5. `MicrophoneCapture` activates the audio session per dictation and deactivates it on every exit
   (iOS memory 086); all session and engine work is on one serial queue, which also orders a
   stop after the start it races.
6. `SpeechRecognizer` and the speech-recognition permission string are removed.
7. Each recording carries its language (added 2026-09-26, after backend ADR-024 made the backend
   pick the speech-to-text model by it: Korean and 11 others go to a model that covers them).
   TabMail Voice sends the keyboard's language (ADR-DESK-019); the pill hides the keyboard while
   dictating, so iOS uses a Settings choice instead (`DictationLanguage`, TabMail Settings →
   Dictation Language, the backend's 30 languages by name). Automatic, the default, is the
   iPhone's first preferred language reduced to its two-letter code; none is sent without one.
   The controller reads it once when the dictation starts, so a change mid-dictation applies from
   the next one. `DictationLanguageTip` on the mic, after the first dictation lands, says where
   to change it (owner, 2026-09-26: a tooltip pointing to a Settings menu). The language is not
   shown while dictating (decision 8; it was first shown as Voice does, a small `KO` circle left
   of the waveform).
8. While dictating, the input field stays where it is with its text dimmed to a faint hint
   (`DictationConfig.dimmedInputOpacity`), and TabMail Voice's waveform is laid over it
   (`DictationPillView`): following the voice while listening, rippling at rest while the words
   are transcribed. A tap on it does nothing (decision 9). Nothing else is shown: no pill shape, warm-up
   swirl or spinning circle, no language, and no message when a dictation fails; the field just
   comes back (owner, 2026-09-28, after trying the first build on a device: "we don't want this
   to be complicated"). The first build copied Voice's overlay whole: a waveform pill that
   replaced the field, the language badge, and error messages in the pill for 3 s.
   The waveform is drawn in the app's accent colour (owner, 2026-09-28; Voice's blue → purple
   brand gradient looked wrong in the pill). It lies flat while the dictation waits for speech
   (decision 10).
9. While listening, the send button stays send: tapping it finishes the dictation, then sends
   the input once the text is appended. A dictation that brings back nothing just ends; nothing
   is sent, and the pending send never carries over to a later dictation. The mic button
   finishes without sending. A tap on the waveform does nothing (2026-12-12: it used to finish
   without sending, and a Send tap that landed just left of the button lost the send that
   way). While the words are transcribed the send
   button is TabMail Voice's thinking spinner (`DictationSpinner`: a faint track with a blue →
   purple arc circling it, Voice's numbers; owner, 2026-09-28: loading feedback, "our own
   spinner, like the TabMail Voice spinner"); a send tapped earlier goes out when the text
   lands. History, all 2026-09-28: first a send button that finished and sent;
   then a stop button that only finished ("stop only"), with the spinner; after trying it on a
   device the owner found stop-then-send clunky and returned to finish-and-send, keeping the
   spinner.
10. A dictation records only once speech is heard (owner, 2026-09-28: someone saying nothing,
   or background noise alone, shouldn't use up the recording time). Until then it waits
   silently, with no time limit: the mic is on, the waveform flat, and only the latest
   `speechPreRollDuration` (2 s) of audio is held, so the first word isn't clipped. Speech is
   told from noise by Apple's on-device sound classifier (`SoundClassifierSpeechDetector`,
   SoundAnalysis `version1`, the speech/whispering/shout classes, confidence ≥ 0.5 over ~1 s
   windows), not by loudness: TabMail Voice's ADR-DESK-005 found no level threshold that keeps
   quiet speech and drops a room's noise. `maxRecordingDuration` counts from speech, the held
   moment included. Stopping before speech was heard asks the classifier about its last window
   (a word said just before the tap) and otherwise ends quietly, sending nothing. TabMail Voice
   has no such wait: a held key already says someone is speaking, while the pill's mic is also
   started automatically (on expand, after each agent turn).

**Consequences:**

- Audio leaves the device. The backend stores and logs neither audio nor text (root ADR-004;
  backend ADR-022); the microphone permission string says so, and the AI consent screen lists
  voice recordings among the data sent. The consent screen's "Zero retention" and "Not used
  for training" claims hold for recordings: OpenRouter applies no per-request zero-retention
  filter to transcription, but the owner confirmed on 2026-09-25 that zero retention is enforced
  across the whole OpenRouter account, and the configured model's one endpoint is on the public
  ZDR list (backend ADR-022). Users who consented before this change see no new notice in the
  app: the change is already announced (owner, 2026-09-27). The App Store privacy label gains no
  "Audio Data" entry (owner, 2026-09-27): Apple counts data as collected only when it is kept
  longer than it takes to serve the request, and the recording is transcribed and dropped, with
  zero retention at every provider. Storing or logging recordings anywhere would change that.
- The language picks a model; each model still detects what is spoken within the languages it
  covers (backend ADR-024), so English said with Korean chosen is still written as English. A
  language outside the backend's list goes to its default model, as with no language. The
  backend's list is copied into `DictationConfig.dictationLanguages`; a new pair there needs the
  same line here to appear in Settings. Deploy order: backend ADR-024 before an iOS build that
  sends `language` (the previous backend forwarded it to AssemblyAI, which lacks Korean and the
  other paired languages). Met: dev and prod were deployed from a backend `main` containing
  ADR-024 on 2026-09-27.
- In demo mode, dictation's transcription and cleanup calls do not count against the demo's
  50-call budget (ADR-IOS-038); the backend's per-token demo rate limit still applies.
  Accepted by the owner (2026-09-27): the calls are small.
- The auto-dictation preference (auto-start on expand, the first-run "Auto-Enable Dictation"
  prompt, restart after each agent turn) is kept as it was; each auto-start now waits for
  speech, then records for backend transcription. A dictation nobody speaks into waits with no
  time limit (owner, 2026-09-28, over a 60 s limit): the microphone stays on and the screen
  awake until someone speaks, the mic or stop is tapped, or the pill closes.
- Speech detection is only as good as the classifier. Measured 2026-09-28 on synthetic
  speech: speech 20 dB quieter than normal inside noise scored ≥ 0.91, white noise ≤ 0.20 and
  mains hum ≤ 0.03. Someone else talking nearby (a TV, a conversation) is speech to it and
  starts the recording; crowd "babble" doesn't. Unverified on a device's real microphone.
- No live transcript while speaking: the text arrives in one piece after the tap (upload +
  model time, plus up to the backend's 1.5 s cleanup deadline). Accepted by the owner
  (2026-09-27).
- Dictation needs a TabMail sign-in and an active subscription; it counts toward usage like
  every AI request. A failure (subscription, rate limit, too long, no speech, microphone denied)
  shows nothing (decision 8); the reason is in the debug log only.
- A failed cleanup never costs the dictation: the transcript is appended as heard. A failed
  transcription loses that recording (as in Voice; no retry queue).
- Recording stops and is sent at `maxRecordingDuration`, 120 seconds from speech (decision 10): the most audio the
  default transcription model takes (AssemblyAI's Sync API, backend ADR-022); the model for the
  other languages (backend ADR-024) takes longer, so 120 s is the stricter limit. Voice's 5 minutes is a bug
  (owner, 2026-09-27), to be fixed there separately; until then the two apps differ here.
  *(Superseded 2026-10-03 by ADR-IOS-087: a dictation runs up to 10 minutes, sent in chunks each within
  the 120 s the model takes; see the amendment at the end.)*
- Collapsing the pill ends the recording and still appends its text; the pill disappearing
  discards it.
- Untested by owner decision (2026-09-27, stage-2 review TC2/TC3): the real
  `MicrophoneCapture` session, engine and permission path runs only on a device (the tests use a
  fake capture, as TabMail Voice's do; a seam for it would be production code for tests only), and
  the pill's own wiring (text appended to the input, collapse finishes, leaving cancels, send
  finishes the dictation and then sends, a spinner while transcribing) is pinned by source fences (`ChatPillDictationWiringTests`) rather than hosted-view tests,
  which would need the controller injected into the chat pill view. The same fences pin the
  Settings language menu's row tags and the language tip's rules, one-time display, retirement on
  a choice and donation after a completed dictation: TipKit's datastore is configured by the app
  that hosts the tests and cannot be reset after that, so a tip's lifecycle cannot be run twice
  in one process (no TabMail tip has a behavioural test). What the menu stores, the language on
  the backend request, and the waveform's VoiceOver label are tested behaviourally, as is the
  real classifier: it hears a synthesised sentence and not white noise or mains hum.
- The dictation code logs lengths, durations and error types only, never the transcript or the
  audio. (Until 2026-09-29 the existing `#if DEBUG` short-reply log in `BackendClient`'s
  completions decoding printed a short cleaned dictation in debug builds, as it does any short
  completion; the cleanup no longer goes through that decoding.)

**Amendment 2026-09-29 — the cleanup runs in the transcription request (backend ADR-027).**
Owner, 2026-09-29: the transcription and its cleanup are one backend call on every client ("iOS
should change to a single call as well"), and the backend enforces the cleanup deadline. Each
dictation paid a second gateway pass (JWT, entitlement, quota, throttle) and a second round trip
for the cleanup.

- `transcribeDictation(wav:language:vocabulary:cleanup:)` sends `cleanup` (`app_name` "TabMail",
  `web_host` and `terminal_program` empty, `window_title`, `screen_text`, `dictionary`) and returns
  `DictationTranscription { text, cleanedText }`. A `cleaned_text` that isn't a string is an
  invalid response.
- The controller trims `text` (empty: nothing appended, as before), then appends
  `DictationCleanup.pasted`: the cleaned text, trimmed, or the transcript as heard when
  `cleaned_text` is `""` (the backend's cleanup failed, was refused, or ran past its deadline) or
  missing.
- `DictationCleanup.cleanUp`, the completions request and `DictationConfig.cleanupTimeout` /
  `cleanupPrompt` are removed. `transcriptionRequestTimeout` (45 s) now covers the cleanup too.
- Deploy order: backend ADR-027 first. An older backend ignores `cleanup` and answers no
  `cleaned_text`, so this build then appends the transcript uncleaned; it never fails the
  dictation. Released builds keep working against the new backend, which answers them exactly as
  before.
- Every field is cut to the backend's per-field limit (`DictationConfig.cleanupFieldMaxUTF16`,
  20,000 UTF-16 code units, its `cleanup.maxFieldChars`), between characters: the title keeps its
  start, the screen text its end, at the caret. Over the limit the backend refuses the whole
  request, the transcription included, and the title is the email's subject, which its sender
  chooses: an uncut one could make every dictation in that email's chat fail silently. The cut
  bounds the cleanup model's input only.
- The screen and dictionary now go with the audio even when the transcript comes back empty (the
  backend then runs no cleanup), where before they were sent only with a non-empty transcript.
  They were already sent to the same backend for every dictation that produced text.
- Tests: `BackendClientDictationTests` (the `cleanup` body, `cleaned_text` as sent, `""`, missing
  and non-string), `DictationCleanupTests` (variables, each within the limit, cut between characters, what is pasted), and
  `DictationControllerTests` (the variables go with the upload; `""`, blank and missing
  `cleaned_text` append the transcript; the production factory sends `cleanup`).

**Amendment 2026-09-29 — the recording uploads as FLAC, not WAV (TabMail Voice ADR-DESK-039).**
Owner, 2026-09-29: dictation took two to three seconds from the end of speech to the text, and the
raw WAV upload was one of the measured steps; the fix applies to iOS as well as Voice.

- `FLACEncoder.encode(pcm16Mono:sampleRate:)` replaces `WAVEncoder` (removed): lossless FLAC
  (RFC 9639), one frame per `DictationConfig.flacBlockSize` (4,096) samples, each frame's subframe the
  smallest of constant, verbatim and the fixed predictors of order 0–4 with partitioned Rice
  residuals (`flacMaxPartitionOrder` 6). It is Voice's encoder, choice for choice, so the same
  recording encodes to the same bytes on both; the request sends `format: "flac"`, which the backend
  already accepted. Speech encodes to about half of WAV's size.
- iOS encodes once when the recording finishes, where Voice encodes each frame as the audio
  arrives. On iOS the recorder trims its pre-roll until speech is heard and `append` runs on the
  capture callback under the recorder's lock, so encoding while recording would add work there for
  a few milliseconds' gain. Measured on a Mac (the golden signal, 7 s): 3 ms optimised, 26 ms in a
  debug build, against about 90 ms of upload saved per 7 s. The per-sample loops use unsafe buffers,
  `while` loops and non-copyable helpers because debug builds took 250 ms per 7 s without them.
- The upload's size limit is unchanged: FLAC's worst case (verbatim frames) is PCM plus a few bytes
  per frame, so `noRecordingOutlastsWhatTheModelTranscribes`' PCM bound still holds.
- Tests: `FLACEncoderTests` round-trips speech-like audio, silence, loud noise, a full-scale square
  wave, one sample, a block and a block and one through `FLACTestDecoder` (an independent decoder
  checking every CRC) and through Core Audio's own FLAC decoder, and pins the SHA-256 of the stream
  the reference `flac` decoder accepted, the hash Voice's `test/flac.test.ts` pins.
  `DictationControllerTests` and `BackendClientDictationTests` decode the upload instead of reading
  a WAV header.

**Amendment 2026-09-29 — warm-up at the tap, and a server error tried again (TabMail Voice ADR-DESK-039).**
Owner, 2026-09-29: "also the warmup and retry there as well".

- Warm-up: when a dictation starts listening, `BackendClient.warmUpDictation` sends `GET /whoami`
  (`DictationConfig.warmUpPath`) over `llmSession`, the session the transcription uses, with the
  signed-in session's token. The connection is then open, the token fetched (refreshed if due) and
  the backend's sign-in and entitlement caches warm by the time the recording is sent. It is best
  effort and never waited for; its answer is not read; signed out, nothing is sent. A dictation that
  does not start (offline, no AI access, opted out of AI) sends none. On a new account the request
  can start the signup trial, as any authenticated request can; such a user has already asked to
  dictate with AI.
- Retry: a transcription that failed on the server's side, a 5xx other than a 504 or a connection
  that dropped or could not be made (`DictationController.isServerError`), is sent again, the same recording, after
  500 ms and then 1.5 s (`transcriptionRetryDelays`). Meanwhile the waveform gives way to
  "Server error, retrying…" (`DictationPillView.retryingMessage`, Voice's wording), the one note
  this pill shows, until a retry answers; any other failure still ends silently. Not retried: a
  timeout (the request may still be running on the server), the backend's own 504 (it already
  waited 30 s for the speech model; retrying would hold the field for 1.5 minutes), 4xx refusals (401, 402, 403, 429, 400) and an unreadable answer.
  A dictation cancelled while it waits, or whose server error arrives after a cancel, sends nothing
  more. A retry after an answer lost in transit can count one dictation twice against the quota.
- The release tail stays 300 ms: the owner asked for the warm-up and the retry on iOS.
- Tests: `DictationControllerTests` (each 5xx and a dropped or failed connection retried with the
  same upload and the note shown only while it retries, gone when the text is appended; three
  failures end quietly; each delay waited; refusals, a timeout and a 504 sent once; a cancel during the wait, or before a server error
  arrives, sends nothing more; the warm-up sent once when listening starts and before the upload,
  none for a dictation that does not start, and one that never answers holds nothing up;
  `isServerError` table), `BackendClientDictationAuthTests` (the warm-up goes over the
  transcription's session with the token; signed out, nothing).

**Amendment 2026-09-29 — the recording is peak-normalised before upload (owner).** As TabMail
Voice's ADR-DESK-040: `AudioRecorder.finish` scales the whole recording by one gain so its loudest
sample sits at `DictationConfig.normalizedPeakDecibels` (−3 dBFS), boosting by at most
`maxNormalizationGainDecibels` (30 dB) and never cutting (`AudioRecorder.normalizePeak`). Measured
2026-09-29 (`tabmail-voice/Scripts/stt-compare`, 10 recordings peaking at −22 to −29 dBFS, 3 runs
each, word error rate after the Whisper English normaliser): MAI-Transcribe-2 made 9.5 % errors at
−3 dBFS against 11.0 % as recorded; a Whisper Large V3 host that dropped quiet speech went from 79 %
to 19 %. The FLAC was already encoded after the recording ends, so this adds no stage, only the
scaling pass. `Recording.peakLevel` stays the level as captured; the debug log adds the gain. One loud
click sets the gain, so a recording with a click louder than the speech is boosted less.
- Tests: `DictationAudioRecorderTests` (a quiet recording's loudest sample at −3 dBFS, the FLAC the
  same samples; near-silence boosted by at most 30 dB; a louder tone and digital silence unchanged;
  both signs scaled by one gain), `DictationControllerTests` › the upload's loudest sample at −3 dBFS.

**Amendment 2026-10-02 — the waveform always moves; only the recording waits for speech (owner).**
Owner, after using it: the waveform lying flat until speech is heard "feels like the app is stuck";
"the waveform should always be moving. The suppression of the non-speech at the beginning should
just happen under the hood." Decisions 8 and 10 no longer hold the waveform flat:
`DictationController.updateLevel` feeds `level` from the microphone's first real sound (above
`silenceDecibels`, so a device's start-up digital silence still shows nothing), speech or not, as
TabMail Voice's waveform does; `DictationPillView` draws `Waveform(level:)` with its idle ripple from
the start. What decision 10 decides is unchanged: the recording, its cap and the upload still wait for
the sound classifier to hear speech, and a dictation that never hears any sends nothing.
- The waveform now moves with a room's noise before anyone speaks; `LevelEnvelope` adapts to that
  noise as it does on TabMail Voice, so a steady hum settles rather than holding the bars high.
- Tests: `DictationControllerTests.theWaveformMovesBeforeSpeechIsHeard` (start-up silence then a
  steady room leaves `level` 0, so the silence never sets the floor; a rising room noise moves it with
  no speech heard), and the pill's source fence (no flat state; the pill reads `hasHeardSpeech` only
  for the waveform's colour, below).

**Amendment 2026-10-02 (later) — purple says it is listening, and retrying (owner).** "When it actually
starts to listen, the waveform color could turn from blue to a little bit more purple, our theme
color", for TabMail Voice and iOS alike; and while a server error is tried again, "the circle that
rotates turns a little bit purple". On iOS "listening" is the sound classifier hearing speech
(decision 10): the bars are the app's accent blue while the dictation waits for it and ease
(`waveformColourTransition`, 0.4 s) to `waveformVoicedColour`, the TabMail icon's purple, once
`hasHeardSpeech` (`DictationPillView.waveformColour`). While `isRetrying`, `DictationSpinner`'s track
and arc move `thinkingRetryColourShift` (0.3) along the blue → purple gradient
(`DictationSpinner.colours`); iOS shows its retry note at once, so the shift goes with it. TabMail
Voice's ADR-DESK-006 and ADR-DESK-039 amendments of the same date do the same (its "voice" is a
loudness cue, having no wait for speech).
*(Later, owner 2026-10-02: the purple was replaced, first by a muted crimson ("more red and more
professional … not just pure red"), which was "a little bit too red"; from a page of candidates the
owner chose "the gray to iOS system blue". The bars are now a washed-out grey-blue,
`waveformWaitingColour` #9DB3C9, while the dictation waits for speech, and ease to a vivid iOS system
blue, `waveformVoicedColour` #0A84FF, once it is heard, on iOS and TabMail Voice alike. Nothing else
changes; the spinner keeps its shift toward purple while retrying.)*
- Tests: `DictationControllerTests.theWaveformTakesItsRecordingColourOnSpeechAndTheSpinnerPurpleWhileRetrying`, and the
  pill's and the send slot's source fences (`Waveform(level:colour:)` from `hasHeardSpeech`,
  `DictationSpinner(isRetrying: dictation.isRetrying)`).

**Amendment 2026-10-02 (latest) — the retry note waits 2 s; the purple says it first (owner).** "The
iOS app should also behave similarly. The purple circle should indicate there is an issue. And a
two-second delay until it shows the server message." As TabMail Voice's ADR-DESK-039: at the first
server error `isRetrying` turns the spinner toward purple at once, and "Server error, retrying…" takes
the waveform's place only once the retries have gone on for `transcriptionRetryNoticeDelay` (2 s) since
that error (`DictationController.showsRetryNote`, read by the pill and its VoiceOver label). A retry that
answers sooner shows no note; a dictation that answers, fails or is cancelled clears both. This replaces
the "iOS shows its retry note at once" of the amendment above and the "Meanwhile the waveform gives way
to" of the retry decision: with the 500 ms and 1.5 s retry delays, the note comes up only if the
retries are still going 2 s after the first error, typically while waiting to send the second retry.
- Tests: `DictationControllerTests.theRetryNoteWaitsItsNoticeDelaySinceTheFirstFailure`,
  `theRetryNoteCountsFromTheFirstFailureNotTheLatest`, `aRetryAnsweringBeforeTheNoticeDelayShowsNoNote`, `itReadsTheRetryingNoteWhileItRetries` (VoiceOver
  reads "Transcribing" until the note shows), and the pill's source fence (`showsRetryNote`, never
  `isRetrying`).

**Amendment 2026-10-03 — the retry is fuchsia, faded in; dictation's colours in `Palette` (owner).**
The spinner's shift toward purple while retrying was too close to blue to notice; from a page of
candidates the owner chose fuchsia, to fade in "just like the voice" (the waveform's 0.4 s ease), with
"the transition time … a variable configured globally", and asked for a palette file on iOS and TabMail
Voice "similarly to Thunderbird, so that we can actually adjust the colors easily from the palette".
iOS already had one, `Theme/Palette.swift` (modelled on Thunderbird's `palette.data.json`); dictation's
colours move into it: `brandBlue`/`brandPurple` (the spinner's gradient), `waveformWaiting`/
`waveformVoiced` (were `DictationConfig.waveformWaitingColour`/`waveformVoicedColour`), and
`retryArcStart` #C026D3 → `retryArcEnd` #E0399E. `DictationConfig.colourTransition` (0.4 s, renamed
from `waveformColourTransition`) is how long every dictation colour change eases. While `isRetrying`,
`DictationSpinner` fades from its brand layer to its retry layer (track in the start colour), two layers
circling together whose opacities ease over `colourTransition`, and back when a retry answers;
`thinkingRetryColourShift` is gone. As TabMail Voice's ADR-DESK-048 (its new `src/core/palette.ts`).
- Tests: `DictationControllerTests.theWaveformTakesItsRecordingColourOnSpeechAndTheSpinnerTheRetryColoursWhileRetrying`
  (the retry's colours by hex, unlike the resting ones), and the pill's source fence (both layers'
  opacity eased over `colourTransition`, as the waveform's colour).

**Amendment 2026-10-03 — long dictations (owner; ADR-IOS-087).** `maxRecordingDuration` is 10 minutes.
A dictation longer than one upload is cut into chunks as it is recorded, each sent at once with its own
cleanup and retried while the user speaks; the text is the chunks' in order up to the first that gave
up. No upload is longer than the 120 s the model takes. Failures stay silent (decision 8).

**Amendment 2026-10-03 — more and longer retries (owner).** *"We definitely need more retries …
lengthen them, and we should not lose the end."* Measured the same day, the speech model's provider
refused about one try in three as rate limited, in bursts of seconds; two tries 2 s apart could not
outlast one. `transcriptionRetryDelays` is now 0.5, 1.5, 3, 5, 10, 10, 15 and 15 s, about a minute in
all, as TabMail Voice's (ADR-DESK-039 amendment); the retry note still shows from 2 s and cancel ends it
at once. A recording's 504 is still not retried; a long dictation's chunk retries it (ADR-IOS-087).
*(Later the same day: the backend now retries the speech model's own 429 for its 30 s window (10 s since
2026-10-04) and then answers 429 `transcription_rate_limited`, where it answered 502 (backend ADR-022). `DictationError` reads
that code as `.failed(status: 429)`, a failure of the speech model, not the account's limit (the
account's 429s stay `.rateLimited`). Like a 504, the backend already waited, so a recording does not
try it again; a long dictation's chunk does (`DictationController.backendWaited`, ADR-IOS-087), as
TabMail Voice.)*
*(2026-10-04, owner: "retry should not have changed". That made a recording stop retrying what it had
always retried: the speech model's rate limit, answered as a 502 until the backend began retrying it
itself. A recording tries that 429 again as it did the 502 (`isServerError`); only its 504 is still
not retried (`backendTimedOut`, formerly `backendWaited`). A long dictation's chunk retries both, as
before. As TabMail Voice.)*

**Amendment 2026-10-29 — Opted out of AI: the mic dictates with Apple's on-device speech recognition (owner: "on the phone only").** The chat pill's mic no longer goes disabled for a user who opted out of AI. `PillDictationMode` picks the path: not opted out is the backend dictation above, unchanged; opted out is `OnDeviceSpeechRecognizer` (`SFSpeechRecognizer`, `requiresOnDeviceRecognition = true`, so the audio never leaves the phone; partial results appended to the input as spoken), which sends nothing to the backend (no transcription, no cleanup; `DictationController` still refuses when opted out) and needs no connection. Language: the Settings dictation language, or the iPhone's own on Automatic; where that language has no on-device model the mic is off and the input's placeholder says so. The speech-recognition and microphone permissions are asked only when an opted-out user taps the mic (the pill's auto-start never starts it). Opt Out of AI does not change the Smart Dictation setting; the setting is simply not used while opted out. `NSSpeechRecognitionUsageDescription` is back in Info.plist (it was removed with the first backend dictation, 2026-09-26). Limit: the recognizer's start/stop is not unit-tested beyond its request (no injection seam; the owner rule is no production complication for test convenience), so a real iPhone check is on the smoke list. A denied or restricted speech-recognition or microphone permission turns the mic off with a placeholder note naming the Settings access it needs (`OnDeviceReadiness`); a permission not yet asked does not block, since it is asked at the first tap. The statuses are read again when the app becomes active and when a start begins or ends, so the mic returns after the user grants access in Settings.

**Amendment 2026-10-29 (post-merge review) — `OnDeviceSpeechRecognizer` reuses `MicrophoneCapture`; its lifecycle is now unit-tested (supersedes the "not unit-tested" limit above).** The recognizer no longer owns an `AVAudioEngine` or the audio session: it takes an `AudioCapturing` (the backend dictation's `MicrophoneCapture`), whose serial queue orders a stop after the start it follows and releases the session on every stop, so repeated stops, a failed start and a stale setup cannot leave the session active or deactivate a newer recording. The recognizer keeps a main-actor generation that every callback (result, end, capture completion) checks before it changes anything, so an older recording's late result or completion never touches a newer one. The recognition and the permission request are injectable (`SpeechRecognition`, `RecognitionStarter`), which makes the lifecycle testable with fakes (`OnDeviceSpeechRecognizerTests`). Going to the background stops the recognizer. The input placeholder gives the readiness note precedence in the compose bar too (`PillDictationMode.placeholder`). A real iPhone speech/microphone check stays on the smoke list. **Second post-merge review (same day):** a tap that outlives its stop (the capture queue removes it a moment later) read one shared mutable "latest handler", so a stopped recording's audio could feed the recording started after it, for the backend dictation as much as the on-device one. `MicrophoneCapture` now opens one `CaptureRoute` per start (`CaptureRoutes`); the tap delivers only through its own route, and a stop or a newer start cancels the older one (`CaptureRoutesTests`; `OnDeviceSpeechRecognizerTests` carry tagged audio through the real routes). Fixed at the capture, which owns its taps; no UI state is involved.

**Amendment 2026-10-29 — Smart Dictation is ON by default (owner): the AI cleanup fixes most typos, which is simpler than other guards. `SmartDictation.defaultValue` is true; a user who switched it off keeps it off, since `@AppStorage` and `SmartDictation.isOn` fall back to the default only when nothing is stored. As TabMail Voice. The paragraph below records the original off-by-default decision.**

**Amendment 2026-10-05 — Smart Dictation, a Settings toggle, off by default (owner).** The backend
cleanup costs about a second per dictation (measured 0.4–1.8 s on Groq, 2026-10-05). Owner: "default
off, but an option to have that cleanup on", a toggle in TabMail Settings just below Dictation Language,
"allow AI to clean up your dictations", with a warning about the delay; the same in TabMail Voice
(ADR-DESK-008 amendment). `SmartDictation` (UserDefaults `smartDictation`, default false) is read once
when the dictation starts, with the language (the settings snapshot rule). Off, the recording carries
no `cleanup`, so the backend runs none, and the transcript is appended as heard; a long dictation's
chunks carry none either and it is not polished (ADR-IOS-087). On, everything is as before. Released
builds keep sending the cleanup; the backend had it switched off (`cleanup.enabled` false, backend
ADR-027 amendment, 2026-10-05) and turns it back on once clients with this toggle ship.
- Tests: `DictationControllerTests.withSmartDictationOffTheTranscriptIsAppendedAsHeardWithNoCleanupSent`,
  `smartDictationIsReadWhenTheDictationStarts`, `smartDictationIsOffUntilTurnedOn`, and
  `DictationLongDictationTests.withSmartDictationOffALongDictationIsPastedAsHeardAndNotPolished`.

**Amendment 2026-10-08 — one 10 s deadline from the tap to stop (owner; TabMail Voice ADR-DESK-039
amendment 2026-10-08).** Owner, 2026-10-08: the apps and the backend kept trying for minutes;
"nobody waits for dictation more than 10" seconds.

- `DictationConfig.transcriptionDeadline` (10 s) is the dictation's whole wait for its text, counted
  from `finish()`: the context-terms wait, the request, every retry and its waits, a long
  dictation's chunks still out at the release (`DictationChunkUploads.release(by:)`) and its polish
  (which gets the smaller of `chunkPolishTimeout` and what is left). Past it the request or wait in
  progress is cancelled (`withTimeout`) and the dictation ends quietly as any failure does
  (ADR-IOS-085: no failure messages); a long dictation pastes the chunks that came in (ADR-IOS-087).
- `transcriptionRetryDelays` is cut to 0.5, 1.5 and 3 s (what fits). `transcriptionRequestTimeout`
  stays 45 s on purpose: after the tap to stop the deadline ends the wait anyway, and before it a
  long dictation's chunk may take longer than 10 s while the user goes on; a URL timeout is not
  retried, so a 10 s one would give that chunk up for good (found in the TabMail Voice review).
  Supersedes the 2026-10-03 "about a minute" of
  retries. The backend answers inside the 10 s: 8 s for the speech model, 429 retries for its first
  6 s, then the 1.5 s cleanup (backend ADR-022 amendment 2026-10-08).
- Tests: `DictationControllerTests.aTranscriptionGivesUpAtItsDeadlineHoweverManyRetriesAreLeft`,
  `aRequestUnansweredAtTheDeadlineIsCancelled`, `theRetriesFitInTheDeadlineAndAChunkRequestMayOutlastIt`;
  `DictationLongDictationTests.aChunkNotInByTheDeadlineGivesUpAndTheChunksBeforeItArePasted`,
  `aChunkFailingOnEveryTryGivesUpAtTheDeadline`, `theChunksShareOneDeadline`, `chunksInTheLastOutOfTimeNoPolishIsSent`,
  `thePolishStopsAtTheDictationsDeadline`.

**Amendment 2026-10-31 — Opted out of AI: the pill's auto-start dictates on-device when no permission prompt is needed (owner smoke on a real iPhone; supersedes "the pill's auto-start never starts it" of the 2026-10-29 amendment).** Found on a real iPhone: with Opt Out of AI on, the mic worked when tapped, but opening the chat pill never started it, even with Auto-Enable Dictation on and both permissions already granted. *Scope and reason:* the 2026-10-29 rule existed so that a permission prompt never appears unasked, and it was stricter than that purpose (it stopped every auto-start, prompt or not). Auto-start (`startDictation(auto: true)`: on expand, after each agent turn) now follows the mic tap's path whenever neither permission would prompt: `OnDeviceSpeechRecognizer.start(locale:auto:)` runs only when speech recognition is `.authorized` and the microphone is `.granted` (`permissionsAlreadyGranted`). If either is still not determined, an auto-start does nothing (no capture, no request); a denied or restricted one already turns the mic off (`OnDeviceReadiness`). A tap is unchanged: it is the one place a permission is asked. The decision sits in the recognizer, which owns the permission request, with an injectable `permissionsGranted` seam beside `requestPermissions`; the pill only passes `auto`. A permission granted in Settings is read fresh at each start, so no state goes stale.
- Tests: `OnDeviceSpeechRecognizerTests` (`anAutoStartRunsLikeATapWhenBothPermissionsAreGranted`, `anAutoStartDoesNothingWhenAPermissionStillNeedsAPrompt`, `aTapStillStartsWhenAPermissionIsUndetermined`, `onlyBothPermissionsAuthorizedNeedNoPrompt`) and the pill's source fence in `PillDictationModeTests`.

**Amendment 2026-12-05 — In the chat view, Auto-Enable Dictation listens on the user's drag-open and after an answer (ios#1746, owner; supersedes ios#933's rule for the chat view).**
Found in the owner's phone smoke of the chat view: with Auto-Enable Dictation on, dragging the
chat's reply field open into the TabMail panel did not start dictation. Until then the one rule both
automatic starts ask, `DynamicIslandChat.autoListens`, said "never in the chat view's reply field"
(ios#933: "neither when the chat panel is dragged open nor after an answer"). Owner, 2026-12-05:
"if I drag it open, it should turn on my dictation as well", and "yes, dictation should start again
after an answer just like the other pill".
- The rule is now `autoListens(autoDictation:inChat:chatListens:)`: the preference on, and outside the
  chat view always, inside it only where the chat listens.
  - **On open:** the chat listens only when the user opened the panel. That means a drag up let go
    at the open distance (`ChatFieldDrag.opening`, used by both chats), or the drag's VoiceOver
    equivalent "Show TabMail chat". The chat marks such an open (`panelOpenedByUser`, passed as
    `ChatReplyField.listensOnOpen`) and clears the mark however the panel closes (an
    `onChange(of: chatExpanded)` on the screen's own chain, not inside the pill's subtree). It
    clears on close rather than setting the mark at every opening because one opening comes from
    inside the pill (a confirmation card raising the panel), which the screen cannot mark.
  - **What does not listen on open:** a drag that springs back or is cut off opens nothing. Other
    openings (an answer raising the panel, the inbox agent toast's tap) start nothing on open, and
    neither does the tutorial's drag-up step, which asks for the drag, not speech.
  - **After the agent's turn:** the chat listens when the answer came back with the panel open, as
    the inbox's pill does (owner 2026-12-05: "only when answer is back while open"). An answer that
    came with the panel closed and raised it starts nothing, the same as in the inbox's pill, where
    an answer that arrives collapsed never starts. This holds whichever of the two `onChange`
    handlers (open, turn end) SwiftUI runs first: the answer path marks the turn
    (`turnEndStartsNothing`) before it raises the panel, and the turn's end reads and clears it. A
    turn in the panel (a send, a resume) also starts with it cleared, so no earlier turn's mark can
    silence its answer (ios#1752).
  - **The closed field's compose** (the field's Send writing the user's email) is not an answer in
    the panel: its end starts nothing, even if the user opened the panel while it ran. The same
    flag marks it.
  - **The tutorial's part-2 panel prompt** is an answer in the open panel, so dictation starts after
    it, as the inbox tutorial's chat already does. Only the drag-up step is excluded.
  - **Timing and guards:** both starts keep their timing and guards. They start 800 ms after the
    open or the turn, and are cancelled when the panel collapses. They never start while the panel's
    input has the keyboard, so typing never gets the mic over it.
  - **Settings snapshot:** the preference is read when the open or the turn's end happens. That is
    the operation's start.
- Nothing starts while something covers the chat (`composeHostCovered`: the reply's compose card
  or any sheet). After the agent's turn, the pill's own cover checks (ADR-IOS-030 amendment
  2026-12-05, #1747, every pill) refuse when the turn ends and when the delayed start fires. A
  card or sheet coming up during the 800 ms wait also cancels a waiting start: this is what keeps
  the start on open (the drag-open's in the chat), which checks no cover when it fires, from
  starting under it. (Chat-only at first; every pill since #1752.)
  (First written with a chat-only check at the turn's end, which #1747's check for every pill made
  redundant when the two met on `feature/chat-view`.)
  A dictation already listening also ends when a card or sheet comes up, in every pill (ADR-IOS-030
  amendment, #1752).
- Tests:
  - `ChatDragOpenDictationRuleTests`: the drag's let-go (spring-back, cut off, open, tutorial),
    and both chat views' and the pill's wiring.
  - `ChatDragOpenDictationHostedTests`: a real chat and a fake backend. Opened the drag's way with
    the preference on, it starts once; off, it starts nothing; the agent toast's opening starts
    nothing, also after an earlier drag-open closed; an answer in the open panel starts again; an
    answer that comes with the panel closed raises it and starts nothing.
  - `ChatAnswerDictationHostedTests`: the chat's pill on an email. An answer in the open panel
    starts again with the preference on; nothing with it off, under a card at the turn's end, or
    with a card coming up during the wait. Opened by the drag it starts once (a control), and a
    card coming up during the drag-open's wait cancels that start.
  - `ChatReplyFieldTests.autoListens`, `autoListenWiring`.
  - The starts are observed through the DEBUG seam `DynamicIslandChat._autoStartHook`, so no
    microphone opens in tests.
