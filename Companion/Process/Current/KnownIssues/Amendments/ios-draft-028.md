# IOS-DRAFT-028

- Register classification: `accepted`
- New post-freeze record (2026-12-26, #2290) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-26, #2290).** Leaving the app saves an unfinished email to Drafts, so that iOS ending
the app in the background loses no words (ADR-IOS-074 decision 11). Two things follow when iOS does end it:

1. **A file that was still loading is missing.** The words and the files already there are saved at once. If the app ends
   before a picked photo or a forwarded attachment has arrived, the draft lacks it and doesn't say so. Files that arrive
   after the user has left are saved together once the slowest is in, so the draft lacks all of them when
   the app ends before that.
2. **Two drafts from one new email in the chat view.** With the card the assistant wrote open over the typed words, both
   save on leaving, as each has its own draft. After the app ended, Drafts holds the typed words and the written email.

## Amendment, 2026-12-27 (#2326): the same when compose is taken away

A tapped notification that opens another email takes an open reply or forward away, and what was written is saved the
same way (ADR-IOS-074 decision 12). Four things follow:

1. **A file that lands late joins the draft only until the email is opened again.** From then on it is left out, and so
   is an AI edit that ends only then; neither is announced. The user sees that the file isn't there. **A forward opened
   again before its files had loaded lacks them, also when it is sent from there:** the draft stores the files it has,
   not the ones still to come, and against the original a file the user removed looks the same. Only a forward with
   nothing typed, which left no draft, loads them again.
2. **Two drafts from one new email in the chat view**, as above, when its chat and the written card both go.
3. **A save that fails is not reported.** The screen is gone, so on a full disk the words are lost, as after leaving the
   app when iOS then ends it.
4. **A Save that waits for a photo can still save after its email was opened again.** Save waits at most 3 seconds. If
   compose is taken away, the email is opened again and the photo lands, all within them, and nothing had been saved
   before, the opened email can't be saved from there and says so. By reading only.

## Recoverability

But for a failed save, no words are lost. The photo is still in the photo library, and the forwarded email still has its attachment. The draft
that isn't wanted can be deleted.

## Subsystem and search terms

`ComposeLeaveSave`; `OnLeavingTheApp`; app ended in the background; draft without its photo; missing attachment; two
drafts; `ComposeAttachmentCarryGate`; compose taken away; tapped notification; `ComposeLeaveSave.close`; #2290; #2326

## Related

ADR-IOS-074, ADR-IOS-096, ADR-IOS-126
