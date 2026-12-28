## ADR-IOS-074: A Forward's Attachment Carry Has One Snapshot Boundary

**Date:** 2026-08-08

**Status:** Active.

**Context.** A fresh forward starts one concurrent fetch per original attachment and returns to the
editor immediately. The Photos picker also resolves selected items asynchronously. Send, explicit
Save and agent autosave previously captured the live attachment array independently. Any producer
could therefore persist the prefix that happened to have arrived; the autosave first-save branch
persisted no attachment directory at all. Photos, Files and Camera conversion failures were also
silently ignored, even though the user had explicitly selected those items. Reopening a deterministic
forward draft did not rerun the carry, so missing intention became indistinguishable from an
attachment-less forward. The related audit also found that agent edits and Save/Send/Close/Discard
could overtake one another across suspensions. The forward-carry defect was IOS-COMPOSE-001 and
existed in shipped v1.6.38; the broader ingress and disposition census closed the same defect class.

**Decision.**

1. `ComposeAttachmentCarryGate` is the single completion authority for asynchronous attachment
   preparation: original-forward fetches and Photos-picker loads join it before their first
   suspension. Files and Camera are synchronous, but any conversion/read failure marks the same
   unacknowledged-failure state. Send, explicit Save and agent autosave remain the exhaustive
   attachment snapshot-producer census and all consult it.
2. A producer waits until every outstanding preparation settles before reading the attachment array. Send is replaced
   by a visible “Preparing attachments…” state while work is outstanding, and compose-agent admission
   is disabled at the same boundary. Alternate action entries keep an async defense-in-depth wait.
3. A failed member marks the settled batch incomplete. All three producers refuse until one complete,
   source-aware failure census is acknowledged, so a failure that lands during an already-waiting
   action cannot dismiss, send or autosave a partial set. Forward failures retain their discard,
   reopen and retry guidance; a selected Photos/Files/Camera item instead tells the user to reselect
   or attach it another way. Acknowledgement is the user decision boundary.
4. Agent autosave reads the live post-boundary attachment binding and copy-on-write stages that exact
   set. Both first-save and update branches adopt the staging directory only on an applied generation;
   a losing/throwing generation deletes only its own staging directory, while an applied generation
   deletes only the superseded directory.
5. `ComposeAgentSendFence` is the shared exclusive-disposition boundary between a running inline-agent
   edit and Save, Send, Close or Discard. Save and Send claim it before attachment settlement; Send
   also sets `isSending` before that suspension, while Save sets `isSavingDraft`. Close and Discard
   refuse either admitted operation and claim the same fence before their own suspending work. Failed
   or completed non-send dispositions release admission; an outbox-admitted Send retains ownership
   through dismissal.
6. Close treats outstanding preparation or an unacknowledged attachment failure as authored content
   and an unsaved change even before a chip is realized. It prompts Save/Discard/Cancel instead of
   taking an unchanged or empty dismissal path. Close does not itself await the provider: Save joins
   the completion boundary, Discard explicitly drops the work and Cancel keeps the compose open.
7. The boundary does not widen message identity, provider address, body fetch or attachment fetch
   authority. IOS-BODY-001 through IOS-BODY-005 remain accepted/forward-fix-only as registered.
8. No wait is without an end the user can choose (2026-12-24, #2125): a photo fetched from iCloud, or a
   forwarded email's attachment, may never land. Save waits `ChatViewConfig.newEmailPhotoWaitSeconds`,
   then ends its attempt and asks: "Save without them" or "Stay". In place of Send, "Preparing
   attachments…" becomes a button after the same time and asks: "Remove them" (nothing is sent, Send is
   back) or "Keep waiting". The question (`ComposeLoadingQuestion`) names forwarded files. What the user
   leaves out settles in the gate at once (`leaveOutLoading`) and does not join the email when it lands.
   If everything lands first, the question closes by itself and the Save goes on once it has left the
   screen: a Save can fail at once, and its alert over a closing one closes the card. If something fails
   first, the question stays and the failure is reported once it is answered: an alert that replaced the
   open one closed the whole card. Nothing is left out
   without a tap. Agent autosave still waits until everything settles.
9. Each photo picked is attached once (2026-12-24, #2178). The system's picker opens with its selection ticked and
   hands all of it over again, so compose and a new email's chat clear the selection as they take it, before the
   photos load. Each pick loads by itself: a photo that never lands holds up no other pick, and a photo that is
   there at once may join before one picked earlier.
10. A new email's chat opens no compose card while a photo picked there still loads (2026-12-24, #2181): the
   card takes the attachments as it opens, so it left the photo out without a word. The written card, the
   field's or the agent's, waits in the router (`ChatNewThreadModel.holdsCard`; not as a
   covered host, which would stop dictation), and after `ChatViewConfig.newEmailPhotoWaitSeconds` the chat asks compose's Send question. "Remove
   them" opens it without them, "Keep waiting" once they are in, and Stop ends the wait with no card. A photo
   that failed is shown before the card opens. The card also waits while Back saves or asks, a refused save is up, or
   the chat closes (`backComesFirst`), and in the one update in which the photo picker is closed and its selection not
   yet counted (`photoPickerItems`); and the question, and "Couldn't add", wait until the chat's own sheet or
   picker has closed (an alert raised under the sheet closed it and never showed).
11. **Leaving the app saves a set that is still loading (2026-12-26, #2290).** `ComposeLeaveSave` writes the words and
   the files that are in at once, since iOS may end the app in the background, and again once the rest has settled. It
   is the one save that does not wait for the gate, and it says nothing about a file that failed: the user did not ask
   for it, compose stays open with the gate as it was, and Save, Send and Close still wait, ask and refuse as above.
   It also saves while Save waits for the gate, because Save gives up after a few seconds and asks, and nobody sees that
   question once the user has left. Once Save writes, leaving saves nothing beside it.
   An app that ends in between leaves a draft without that file (IOS-DRAFT-028), so a forward saved this way can reopen
   without all its attachments, unlike one the agent's edit saved.
12. **Compose taken away saves too (2026-12-27, #2326).** A tapped notification opens its email at once, which takes an
   open reply or forward with the screen under it. Whenever compose goes before Save, Send, Discard or Close has settled
   the email (`ComposeLeaveSave.isDecided`), `ComposeLeaveSave.close` saves it as leaving the app does: the words and the
   files that are in at once, the rest once it has settled. A compose that is gone writes nothing any more, neither a
   late file nor the result of an AI edit, once the email was opened again or its draft is gone. That is one rule, asked
   inside the write (`DraftStore.admitSave`, `goneSince`): only an opened compose changes a draft's words, so it keeps
   newer words, a Send and a Discard, and no row in the old compose's generation refuses the saves of the new one. A file
   that joined a draft open again would also be in it unseen. A Save or Send still running then goes on; if it fails, the
   email is saved after it, under the same rule. Reply opened again waits until the words are in (`ComposeLeaveSave.closed`): a wait for the
   database only, which ends also when the save fails. An attachment's preview over compose, shown through UIKit, makes
   SwiftUI report compose as gone as well. The words are saved then too, since covered and gone can't be told apart
   reliably there, and compose, which comes back, keeps its mark as open, so no upload starts. Alerts, sheets, pickers
   and the camera's cover don't do this (measured on iOS 27.2). Holding the tap until compose is closed, as a mail link does
   (#2287), was turned down: the tap would seem to do nothing.

**Rationale.** Completeness cannot be inferred from the current array length because the original
expected set lives in asynchronous work, not in the draft row. One explicit completion authority
lets every durable or outbound snapshot share the same fact while preserving the established
bounded-concurrent fetch behavior.

**Consequences.**

- A user cannot silently send or save an in-flight prefix, and an autosaved forward reopens with its
  completed attachment set.
- A selected Photos, Files or Camera item cannot disappear without an on-screen failure; an admitted
  terminal action cannot race a running agent edit or another Save/Send disposition.
- Closing while attachment preparation is unsettled cannot silently discard the selected intention,
  and a slow or hung provider does not remove the user's explicit Discard/Cancel escape paths.
- Autosave can wait for the slowest provider fetch (including its existing timeout ceiling), and so can
  Save when the user chooses to stay. This is visible/retained work, not a dropped intention.
- An acknowledged fetch failure can still lead to a deliberately incomplete draft if the user ignores
  the warning and retries without replacing the file; that outcome is no longer silent.
- Copy-on-write attachment staging now also covers agent autosave, increasing bounded temporary disk
  usage during an in-flight save but preserving the live directory across failures and CAS losses.

**Tests / evidence.** Red checkpoint `4a1f45073` fails all three producer gates, early completion and
autosave first-save adoption; `cb338d1d8`, `b325c368d`, `a41298e8b` and `bb75ecf06` pin the related
ingress, disposition and pending-Close defects. Implementations `ec9682dec`, `f7bc2315c` and
`967e5b3c5` pass the focused compose, generation and write-tier gates (36 tests in the final focused
receipt at `Test-TabMail-2026.08.08_11-15-11--0700.xcresult`). `ComposeAttachmentCarryTests` pins
wait/ready/failure directions, all-members completion, Photos admission, synchronous failure
surfacing and disposition ordering; the existing draft attachment fail-closed/COW suites remain green.

**Relates:** ADR-IOS-019 (durable Outbox), ADR-IOS-072 (unreadable user content fails closed),
IOS-COMPOSE-001, never-drop-user-intention.
