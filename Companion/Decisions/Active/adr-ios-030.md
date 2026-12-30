<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Current routing note:** **2026-11-21: the routing half is done (ADR-IOS-053 Phase 2, see its current note).** `pendingCompose` and `dispatchNextIfIdle` no longer exist. Requests carry `ComposeOrigin`, and the asking screen's pill takes them with `takeCompose(for:)` when `composeOffer` moves. The FIFO, `presentationCount`, `awaitingAppear`, the stale-skip (now a drop on take) and the `composePresentationDidBegin/End` hooks described below are unchanged. Where the body says the hosting views observe `pendingCompose`, read: the asking pill takes its own request.

**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "---":

**Amendment (2026-12-05, tabmail-ios #1747): the pill starts no dictation after an answer while its host's sheet or cover is up.**
- *Problem:* an answer that opens a compose card left the pill expanded behind the full-screen cover; a covered view stays mounted, so the after-answer restart (`DynamicIslandChat`'s `onChange(of: isWorking)`) started the microphone 800 ms later behind the card whenever Auto-Enable Dictation was on.
- *Decision:* the restart refuses while `composeHostCovered` (each host's own presentation state, which already gates `takeCompose(for:)`) is true: when the turn ends it reads the property, and when the delayed start fires it reads `hostCoveredNow`, the same value kept as `@State` by `onChange(of: composeHostCovered, initial: true)`, because the task's copy of the view would keep the property's value from when the task was made. It also covers the host's other sheets (Move). The compose card's own pill is never covered by itself.
- *Considered and not taken:* collapsing the pill when the card opens, and the router's presentation count; with the asking screen's own pill taking its request on this branch, the host's covered state is the per-pill fact.
- *Behaviour:* unchanged except that the microphone stays off; nothing restarts dictation when the card closes.
- *Tests:* `ChatPillAutoRestartGuardTests` (source pins: both checks need the pill expanded and refuse while covered; the delayed check reads the live state).

**Amendment (2026-12-05, tabmail-ios #1752): a dictation already listening ends when its host's sheet or cover comes up, in every pill.**
- *Problem:* the #1747 checks stop an automatic start, but nothing ended a dictation already recording when `composeHostCovered` became true: one started by a tap (or the chat's drag-open) kept listening under the compose card or a sheet.
- *Decision:* `DynamicIslandChat`'s `onChange(of: composeHostCovered)` ends a live dictation when the cover comes up, through the pill's existing stop path, the one used when the field takes focus (`finishDictation(by:)`, which logs the control and calls `dictation.finish()`; `speech.stop()`): its words still land in the input. Every pill (the inbox's, the email screen's, the chat view's). The same handler first cancels a waiting automatic start, in every pill: the start on open (and the Auto-Enable alert's start) checks no cover when its 800 ms wait ends, so a cover rising during the wait would otherwise get a microphone under it (first chat-only, ADR-IOS-085). The compose card's own pill is never covered by itself. Main has the same defect and takes the fix with the chat view's squash.
- *Considered and not taken:* discarding the words, and a separate cover watcher.
- *Tests:* `PillCoverStopsDictationTests` (hosted, the chat's pill and the email screen's pill on an email with a test database): the mic's tap starts a dictation, the cover ends it. The pill's dictation is made by the DEBUG-only `DynamicIslandChat._makeDictation`, a real `DictationController` whose microphone access is answered (refused) only when the test ends, so no microphone opens. On the email screen's pill, a cover rising during the on-open start's wait gives no start; the control without a cover starts once. Source pin of the handler in `ChatDragOpenDictationRuleTests`.

---

**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "**PARTIALLY SUPERSEDED (routing) by ADR-IOS-053:** the InboxView/MessageDetailVi":

**Amendment (2026-11-27, tabmail-ios #1521): the request carries the account it is signed as.**

- *Problem:* the AI-written body was signed by `EmailComposeTool.runComposeEdit` with the primary account's name (the edit request's `user_name`). The email went out from another account in two cases:
  - a reply or forward, which is sent from the email's own account;
  - a new email whose card the email screen presented, because it opened the card with the open email's account (the observer race above decides which view presents).
- *Decision:* `runComposeEdit` takes the sending account (`sender:`) and does no account lookup of its own.
  - A reply or forward passes the email's own account: the reply tool takes it from its existing account list, the forward tool reads it by primary key. The card sends from `replyTo`'s account, the same one.
  - A new email: the tool reads the account once (`EmailComposeTool.sendingAccount`), signs with it, and carries it on `ComposeRequest.account`. Asked on an email's screen, it is that email's account (if active); in the inbox, the primary account, else the oldest account; in demo, the demo account either way (ADR-IOS-038). Both views open a new email's card with `req.account`, so the account no longer depends on which view wins the race, and neither view reads an account of its own for this card (the inbox's primary had no demo filter; the email screen's was a synchronous read on the main thread).
  - The tool's one read is the sidebar's own account request (`Account.sidebarRequest`: active mail accounts, oldest first, the demo account alone in demo and never otherwise), and the account is picked from that list in memory. So a new email never goes from a calendar-only account, which has no mail to send with, even when it is the primary account.
  - The email screen's chat tells the tool which email is open: `ToolInvocation.openEmailAccountId` (ADR-IOS-053's per-call value), set from the chat view's `message` by its one `toolInvocation` builder, nil in the inbox and for non-interactive callers. Every completion call of the chat (a fresh turn, a resumed turn, a compose edit) passes that invocation.
  - Product decision (2026-11-27): from the open email's account on its screen, from the primary account in the inbox, rather than always the primary account.
  - *Considered and not taken:* sending the sending account's address in the edit request as well as its name. The reference client (Thunderbird) sends only the name (`user_name`), and the backend prompt has no address variable.
- *Accepted limitation:* if the user changes From in the card after the body was written, the sign-off keeps the first account's name. The text is on screen and editable.
- *Tests:* `ComposeEditSenderAccountTests`, `AssistantChatOpenEmailAccountWiringTests`, `AssistantComposeCardAccountWiringTests`.

**Merge note (2026-11-28, main merged into the chat view branch): the #1521 decision holds, on the chat view's carrier.** The names the amendment above uses do not exist on that branch: there is no `ComposeRequest.account`, no `ToolInvocation.openEmailAccountId` and no `toolInvocation` builder.

- The open email's account is the turn's `ComposeOrigin.fromAccountId` (ADR-IOS-053 amendment 2). The pill builds it from its host's `composeFromAccountId` as each turn starts. The email screen binds the account of the email its chat is about (the highlighted email, else the screen's own), the email main's chat read the account from; the inbox binds none.
- `email_compose` passes it to `EmailComposeTool.sendingAccount` and stamps the account it signed the body as on the request's origin. So `ComposeRequest.fromAccountId` is that account on every screen, the inbox included, and a new email asked in the inbox depends on it (`ComposeRequest.accountIds`).
- Each screen checks the account with `AgentToolRouter.canOpen` as it takes the card, and opens it through the one presenter (`ComposeRequest.composeView(account:)`) with the account looked up by that id. A reply or forward never reads it.
- *Tests:* the same three suites, re-pinned on these seams and run from the classic screens (the inbox's chat and the email screen's) with the chat view setting off.
---

**Amendment (2026-12-09, tabmail-ios #1861): a presenter's hold does not block the chat it presents; every other hold still refuses.**
- *Problem:* a new email's chat cover (`ChatNewEmailCoverView`, a link or a contact pill) and a draft's presenter (`DraftComposePresenter`, whose content may be a reopened new email's chat) begin a compose presentation so another screen's agent compose waits behind them (ADR-IOS-114, review ruling 2026-11-22). But the chat they present is itself a screen asking for a card: the field's Send queues a request with origin `.chat`, and `takeCompose(for:)` refused every take while `presentationCount > 0`, so that chat's card never opened until the cover closed (owner device, 2026-12-09: `take refused screen=chat presented=1`). The list's compose button pushes its new email, takes no hold, and was not affected; the screen tests hosted the chat bare, outside its cover.
- *Decision:* such a presenter begins its hold with an id (`composePresentationDidBegin(presenter:)`, through `ChatPresenterComposeHold`) and puts that id in its content's environment (`\.composeHoldPresenters`, outermost first). A pill inside names those ids in its `ComposeHost.presenters`, and `takeCompose(for:)` leaves their holds (`presenterHolds`) out of the count. Every other hold still refuses: a compose window's (anonymous), another presenter's, and a presenter the host is not inside. The card the chat opens is a compose window, so while it is up nothing is taken, that chat's next request included. `isComposeUp` still counts the presenter, so no screen takes a link while it is up.
- *Offer:* `composePresentationDidEnd` moves `composeOffer` when only presenters' holds are left (zero included), so a presented chat takes its next request once its card closes.
- *Considered and not taken:* naming the hold by the chat's session key (the chat changes its key after a send, and to the sent email's thread); dropping the presenter's hold and relying on each screen's own covered state (a screen out of the cover's sight, e.g. the iPad list beside a chat that presented it, could then present a card while the cover is up).
- *Tests:* `AgentToolRouterComposeQueueTests` (the presented chat takes its own; the list's, a screen in another presenter and the same chat outside it wait; the card holds everything; the offer when only the presenter is left; nested presenters), `ChatNewThreadScreenTests.linkCoverChatOpensItsCard` (hosted in the cover itself) and `reopenedDraftChatOpensItsCard` (the Drafts list's cover and a pushed open); source pin in `ChatNewEmailRequestTests`.
**Amendment (2026-12-27, tabmail-ios #1189, #1182): a card waits while anything is presented over its screen, whoever presented it.**
- *Problem:* a card waited only for the sheets and covers its screen opens itself, not for what a child or UIKit presents over it (a file's preview, a bubble's list or notice, a share sheet, a question, a tip). A card presented while such a thing opens is refused by UIKit, and SwiftUI then shows no sheet or cover on that screen until the app starts again. With the thing fully open, the card replaced it, or was refused too (a file's preview). Shown in the running app and in a page of plain SwiftUI.
- *Decision:* `takeCompose(for:screenIsClear:)` asks the pill's own screen last, when a request would be handed out. `PresentedOverScreen` asks UIKit what is presented over the screen's controller, by it or by a controller it is inside, one that is just closing included. Something there: the request keeps its place in the queue. An unseen view in that presentation's container offers the queue again (`offerQueuedCompose`) when it leaves its window; the pill then asks again, so it waits as well for whatever followed. The queue is offered again at most once per frame (`NextFrameOffer`): SwiftUI drops a change that comes several times within one frame, and the dropped one could be the last. No polling, and no list of doors to keep.
- *A second asker (2026-12-30, #2410):* the open chat asks in the same way, with a `PresentedOverScreen` of its own, before it marks a new email read (`isInSight`; a tip and the import page don't count there, and the page isn't closed for it) and is told of the end by the same view and frame offer (`goneCount`). ADR-IOS-114, decision on the landing.
- *A file's preview says so itself:* UIKit names a preview as presented only once it really starts to come up, up to about a second after the call. `AttachmentQuickLook.isShowing` holds from the call until the preview has ended, and its end offers the queue. UIKit alone keeps the preview's controller now, so a preview it refuses frees the slot.
- *The calendar's import page makes way:* it stays presented, unseen, after its question is done, usually until the email or the app is left, and iOS tells the app nothing when the question ends (views, controllers, Safari's delegate and notifications were recorded). It counts like anything else, but when a card could open and the page alone is in the way, the check closes it (`ICSCalendarImporter.makeWay`), and the card opens once it has gone. That holds while the page is coming up or going too: the card is offered when it has gone. What is open over the page is waited for first. The page is known by the importer's delegate, one object for every import page that lasts as long as the app runs, so a page the importer has let go of is found too. Its class would not do: the page iOS shows for a sign-in (`ASWebAuthenticationSession`) is a Safari page as well, and a sign-in whose page the app closes had not answered 20 seconds later (measured on iOS 27.2). When the app is left with something open over the page, both stay.
- *The holds of #1861 stay:* they are other screens' holds, and a chat's own cover is not presented over the chat.
- *Considered and not taken:* each view reporting its own sheets (a list that is wrong as soon as one is added); presenting the card through UIKit (a list opened just after it then removes it); asking again on a timer; leaving the import page out of the check (a sheet that replaces the page, or a page on its way up, was then stepped past, and the card handed out too early).
- *Known limits:* a share sheet in the moment before UIKit begins to present it, and something opened within about 0.2 seconds after a card was taken; and a card closes the calendar's question if that is still on screen (`KNOWN_ISSUES.md`, 2026-12-27).
- *Tests:* `CardWaitsForWhatIsOpenTests` (each kind as it opens, while open and as it closes; what follows it; the screen left; a stopped request; the queue's own card; a refused preview; one offer per frame; the import page as it comes up, while it is there and as it goes, what is open over it and its clean-up; the page over a presented chat and over another import page; a sign-in's page; two screens at once; everything gone before the frame), `AgentToolRouterComposeQueueTests`.
<!-- COMPANION-CURRENT-NOTE-END -->

## ADR-IOS-030: Agent Compose Tool FIFO Queue

**Context:** Agent tools `email_compose`, `email_reply`, and `email_forward` set `AgentToolRouter.pendingCompose`, which `InboxView` and `MessageDetailView` observe via `onChange` and present as a `fullScreenCover`. There was no coordination with already-presented compose windows:

- If the user had a compose window open (manually, or from a prior agent call), a new agent compose request was silently dropped — SwiftUI cannot stack two `fullScreenCover`s from the same source view, and the local `@State` set during `onChange` is not re-evaluated when the prior cover dismisses.
- If two agent tools fired back-to-back, the second overwrote the first in the single-slot router state and was lost before any view captured it.
- The LLM still received `"Opening compose window..."` as the tool result, so the model thought the operation succeeded — confidently wrong, no retry, no user-visible failure.

**Decision:** Compose tool requests go through an in-memory FIFO queue on `AgentToolRouter`. Only one `ComposeView` is presented at a time. **A manually-opened compose window counts as the head of the queue** — agent requests wait until it dismisses, then play one after another with no gaps.

**Mechanism:**

1. Tools call `AgentToolRouter.shared.enqueueCompose(request)` (synchronous, fire-and-forget). The request is appended to `composeQueue`. Tools' return strings are unchanged — the LLM gets the same response it always did.
2. `dispatchNextIfIdle()` runs synchronously after enqueue. The dispatch guard checks four conditions: `awaitingAppear == false`, `pendingCompose == nil`, `presentationCount == 0`, and `!composeQueue.isEmpty`. If all are satisfied, it pops the front of the queue, sets `awaitingAppear = true`, and assigns the request to `pendingCompose`.
3. The existing `onChange(of: pendingCompose?.id)` in `InboxView`/`MessageDetailView` captures the request into local `@State` and presents the cover via the existing `.fullScreenCover(item:)` plumbing.
4. `ComposeView.onAppear` calls `composePresentationDidBegin()` which increments `presentationCount` AND clears `awaitingAppear`. `ComposeView.onDisappear` calls `composePresentationDidEnd()` which decrements (clamped at 0) and dispatches the next queued request if count returns to 0.
5. Because the lifecycle hook lives **inside `ComposeView` itself**, it fires for **every** presentation path automatically — manual compose toolbar button, contact compose, reply, replyAll, forward, agent compose, agent draft re-open via `DraftComposePresenter`. No per-cover-site instrumentation, no risk of forgetting one. (`DraftComposePresenter` also has the same hook on its body root — see "Loading wrapper race" below.)

**The `awaitingAppear` flag closes the dispatch race.**

Without it, there is a brief window between "router sets `pendingCompose = A`" and "the new `ComposeView`'s `onAppear` fires `composePresentationDidBegin`" during which:
- The view's `onChange` handler has already captured `A` into local `@State` and synchronously nilled `pendingCompose` (the original pre-queue housekeeping pattern, preserved in this change).
- The `fullScreenCover` is mid-presentation but `composePresentationDidBegin` hasn't yet fired.
- `pendingCompose == nil` AND `presentationCount == 0` are both true.

If a second `enqueueCompose(B)` arrived in this window, the dispatch guard would falsely succeed, set `pendingCompose = B`, and the view's `onChange` would fire again — replacing the in-flight `agentCompose` `@State` value from A to B mid-presentation. SwiftUI's `fullScreenCover(item:)` does not gracefully transition between two non-nil identifiable values (per Apple docs and observed behavior on iOS 18+), so A would be silently dropped.

`awaitingAppear` is set to `true` at dispatch time and cleared in `composePresentationDidBegin`. The dispatch guard tests it. A second `enqueueCompose` during the race window finds `awaitingAppear == true` and queues instead. The window is microseconds in normal SwiftUI runloops, but the race is real when two LLM tool calls return in the same runloop tick.

**Loading wrapper race (DraftComposePresenter).**

`DraftComposePresenter` is a wrapper that loads a draft from GRDB before rendering `ComposeView`. It is presented in two places: (a) `InboxView`'s `showAgentDraft` cover, set by tapping an agent toast; (b) `ComposeToolbarButton`'s `showDraft` cover, set when re-opening an in-progress agent draft. During the brief loading state (synchronous GRDB read, microseconds), `ComposeView` has not yet rendered, so the queue's `presentationCount` is still 0. Without a hook on `DraftComposePresenter` itself, a queued agent compose could try to present from the same source view during this window — and SwiftUI would silently drop the second cover.

Fix: `DraftComposePresenter` carries the same `composePresentationDidBegin/End` hook on its body root. When the cover presents, count increments immediately even before the inner `ComposeView` loads. When the cover dismisses, both `ComposeView.onDisappear` and `DraftComposePresenter.onDisappear` fire (inner first), decrementing the count from 2 → 1 → 0, with the dispatch trigger firing on the second decrement. `ServerDraftComposeLoader` (a navigation destination, not a cover) doesn't need this hook because it's not a `fullScreenCover` and an agent compose can present on top of it without conflict.

**Lifecycle hooks are safe against ComposeView's internal modals.**

ComposeView contains `.alert`, `.popover`, `.photosPicker`, `.fileImporter`, and a `.fullScreenCover` for the camera. Confirmed via Apple Developer Forums (thread 655338) that a parent view's `onAppear`/`onDisappear` do **not** fire when the parent itself presents any of these. The parent stays in the view hierarchy; only the inner presentation is layered on top. So `presentationCount` does not drift when the user opens the camera or picks a photo from inside `ComposeView`.

**In-memory only.** App kill loses the queue. Agent compose requests are session-scoped UI intent, not durable user actions like outbox sends (ADR-IOS-019) or pending operations (ADR-IOS-018). Persistence would add complexity for negligible benefit — if the app dies, the agent task that produced the request is also gone.

**Stop button is not relevant.** The user cannot tap Stop while a compose `fullScreenCover` is presented (the inbox/chat surface is hidden behind it). The queue therefore needs no cancellation semantics — by the time the user could possibly cancel, the compose window has already appeared and the request has already left the queue.

**Consequences:**

- Multiple back-to-back agent compose requests are presented in order, each waiting for the previous to dismiss. The user may be "bombarded" with compose confirmations — accepted as the lesser evil compared to silently losing requests.
- A manually-opened compose window blocks queued agent compose requests until the user dismisses it. The agent waits patiently. When the user closes their compose, the queued agent compose appears immediately.
- The InboxView/MessageDetailView observer race (both views observe `pendingCompose`; whichever wins captures and nils the slot) is unchanged — the queue layer is orthogonal to which view presents. Whichever view wins each dispatch round presents that round's request.
- If neither `InboxView` nor `MessageDetailView` is alive when the queue dispatches (e.g., user is deep in Settings), `pendingCompose` stays set and the queue stalls. Acceptable — these are the only views that observe, and at least one is always alive when an agent runs from a chat surface.
- The queue has no priority and no deduplication. If the agent fires three "compose to alice@x.com" requests in a row, the user sees three compose windows in sequence. By design — we can't second-guess the agent's intent.

**Out of scope (deliberately):**

- Persistence across app kill.
- A user-visible queue indicator (e.g. "2 more compose drafts pending"). Easy follow-up if needed.
- Queueing of `ActionConfirmation` (archive/delete/calendar prompts) — separate single-slot system, separate concern.
- Coordinating with non-`ComposeView` UI surfaces.
- Telling the LLM that a request is queued vs. dispatched. Tool return string is unchanged.

**Files:**

- `TabMail/Services/AI/AgentToolRouter.swift` — `composeQueue`, `presentationCount`, `awaitingAppear`, `enqueueCompose`, `composePresentationDidBegin/End`, `dispatchNextIfIdle`. New private fields are `@ObservationIgnored` so they don't create observation dependencies.
- `TabMail/Services/AI/Tools/EmailComposeTool.swift`, `EmailReplyTool.swift`, `EmailForwardTool.swift` — call `enqueueCompose` instead of writing `pendingCompose` directly
- `TabMail/Views/Compose/ComposeView.swift` — `onAppear`/`onDisappear` lifecycle hooks on the body root
- `TabMail/Views/Compose/DraftComposePresenter.swift` — same hooks on its body root, to close the loading-window race before the inner `ComposeView` renders

**PARTIALLY SUPERSEDED (routing) by ADR-IOS-053:** the InboxView/MessageDetailView `pendingCompose` observer race noted in the Consequences is slated to be fixed (Phase 2) by re-homing compose routing to the owned `AgentUISink`. The cover-serialization FIFO (`composeQueue`/`presentationCount`/`awaitingAppear`) is retained — it solves the distinct "SwiftUI can't stack two fullScreenCovers" constraint, which owned routing does not address.

---
