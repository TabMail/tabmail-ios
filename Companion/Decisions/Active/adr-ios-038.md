<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Current routing note:** The preserved demo-mode design below names
> `registerAlarmsWithPushWorker` and `TaskEvaluationService.evaluate`. Both symbols were deleted
> with the scheduled-task feature; see ADR-IOS-079. Their guard pattern still applies to any future
> KB-reading background job: demo data must not overwrite real execution state or registrations.

**Amended after this fragment was pinned (moved into this note on 2026-10-24, #288).** Where the text below and the pinned body differ, this text wins:

Added after the line beginning "search UI ("Search All" spanned every account).":

  *Amended 2026-10-23 (tabmail-ios#265, ADR-IOS-094):* the vector leg is
  scoped in SQL before the merge (`searchVecCandidates` joins the KNN
  results to `message_meta` with `demoAccountScopeSQL`, as MemoryIndex does);
  the post-merge filter (by then `contentKeyInDemoScope`) is deleted. A
  date sort's 4,096 candidates otherwise let the other mode's matches by
  meaning fill the limit before the filter dropped them.

Added after the line beginning "memory_read never cross modes (NULL sessionId = legacy real).":

  *Amended 2026-10-20:* `memory_search`'s page cache (`MemorySearchCache`)
  is kept per mode too: the tool reads the mode once and uses that reading
  for both the cache key and `MemoryIndex.search(demoActive:)`, since a
  compose edit runs the tool with no chat turn resetting the cache between
  modes. `DemoModeService.purgeDemoMemory` (demo exit and the orphan wipe)
  empties the cache after purging the demo turns, so none is served again.
  A demo start runs the orphan wipe before it turns demo on (a force-quit's
  launch wipe clears the main database only), and **fails closed**: if
  `MemoryIndex.purgeForSessionPrefix` cannot confirm every demo turn is gone,
  `DemoModeService.activate` leaves demo off and throws (the login screen's
  start error; the user retries). Demo exit and a real sign-up only log the
  failure: real mode never reads `demo:` turns, and the next demo start wipes
  them first.
  *Amended 2026-10-21 (#231, late writers):* a chat write still running from
  a demo that has ended could bring its turn back after the next demo's
  confirmed purge. Two writers, two fixes. (1) Memory self-heal Stage A
  (`ChatStore.historyTurnIdsForSelfHeal`) leaves `demo:` sessions out: demo
  history is discarded at exit, so there is nothing to repair, and a demo turn
  it loaded could be indexed after the wipe. (2) Chat appends carry an
  in-memory **admission** (`DemoModeStore.Admission`): a demo run opens one when
  `isActive` turns on, `DemoModeService.exit` revokes it FIRST (before its
  wipes), and it never reopens (a run counter). The three send paths in
  `DynamicIslandChatButton` capture `chatAdmission` with the session id
  (compose's own user-turn persistence included) and pass it to
  `ChatStore.appendTurn(_:admission:)`; `DemoModeStore.admits` is checked inside
  the chatHistory write transaction and inside `MemoryIndex.indexTurn`'s
  memory.db write transaction, so each write lands before the cleanup that
  deletes it or is refused (`ChatStore.DemoTurnRefused`). A `demo:` turn with
  no admission is refused; any other turn is real history and always admitted.
>
> **2026-11-09, tabmail-ios #495:** the `CalendarBackend` enum named under CalendarProviderDispatch below is deleted; `resolve()` returns the provider and account directly. The demo boundary itself is unchanged.
>
> **2026-11-19, one AI setting for the device (amendment at the end of this file).** Where the pinned body below says
> otherwise, this wins:
> - *Consent gates:* only the age and terms screen keeps a demo key (`demo.hasCompletedConsentGate`). The demo's
>   `AIConsentView` records the device's AI setting and is shown only while the device has no AI choice;
>   `demo.hasSeenAIConsent` and `demo.aiEnabled` are retired. "Production gates run from scratch when the user later
>   signs up" now holds for the AI choice through the clear at a sign-in with no mail account.
> - *AI-disabled demo:* the views gate on the device's AI setting (`DemoModeStore.hidesAIContent` reads
>   `AIService.isAIOff`), not `DemoModeStore.aiEnabled`; the demo Settings page's "Enable AI" and "Turn off AI" record
>   the device's setting.
> - *Persists across exit:* "demo gate flags" means the age and terms flag only.
> - *Debug-menu entry:* `startFromDebugMenu` pre-sets only the age and terms flag and uses the device's AI setting.
> - *Tutorial, scripted, no AI:* the seeded tags and summaries show whatever the device's AI setting; outside the
>   tutorial `completeSetup` opens the subscription gate when the device's AI setting is on.
> - *Consent once (dropped):* the demo-prefixed age and terms gate stands; the AI choice is the device's.

**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Added after the line beginning "short-circuit logic ever changes.":

   *Amendment 2026-12-03 (chat view):* every seeded email holds what the live AI steps would
   store for it, nothing more: an Inbox email from a person has a tag and a full suggestion (body,
   text message and its other reply, `changeCommand`), cached; an Inbox email from a no-reply sender
   has a tag and the filtered sentinel, which is not cached (`AccountManager.storeSuggestion`); any
   other folder has the chat summary only, and a draft nothing (`ActiveAIQueue.chatSummaryAllowed`).
   Pinned per email by `DemoSeedLiveParityTests`.
   *Amended 2026-12-21 (#1734):* a thread's newest email from someone else has a full suggestion in
   any folder but Drafts and Sent, since the chat asks for one there (`ActiveAIQueue.chatReplyWanted`).
   The two such emails (HR in Archive, the Weekly Byte in Newsletters) are seeded with theirs, so
   opening either asks the AI nothing.

Added after the line beginning "switch refuses it too.":

---

**Amendment 2026-11-19: one AI setting for the device.** The demo no longer keeps an AI choice of its own. The AI
setting is the device's: the AI choice and Opt Out of AI, kept in the App Group suite and read by the app for every
AI request, demo or not, and by the notification extension (`AIConsentPolicy`, ADR-IOS-037 amendment). In the demo,
the AI screen is shown only when the device has no AI choice yet, and its answer is the device's
(`AIService.recordAIChoice`, which requeues nothing there); the demo Settings page's AI buttons change the same
setting. `demo.hasSeenAIConsent` and `demo.aiEnabled` are no longer read (values left on devices are unused). The age
and terms screen keeps its demo key, `demo.hasCompletedConsentGate`.

So that an answer given while trying the demo is not applied to the person's own mail without asking again, signing
in to TabMail on a device with no mail account clears the AI choice and Opt Out of AI, the choice first
(`TabMailAuthService.clearAIChoiceIfNoMailAccount`, on the line before each session write: three when written, two since
2026-11-28, when Apple sign-in moved from the web sign-in to Apple's own sheet and the id_token exchange). Mail
accounts are counted with the sidebar's definition (`Account.sidebarRequest(demoActive: false)`: active, not
calendar-only, not the demo's account, so a demo row left by an unfinished cleanup does not count); a count that
cannot be read clears too. The AI screen is then shown after the first account is added, and AI stays off until it is
answered. A real account cannot be added on a device with no mail account before sign-in, so the clear always comes
first. Signing in with mail accounts on the device, updating the app, and refreshing a session keep the answer.
Demo setup opens the subscription gate when the device's AI is on, or in the tutorial. The debug-menu demo and a
tutorial replay write no session and use the device's setting as it is.

---

**Amendment 2026-11-25: one tutorial, in the chat view.** The guided tutorial has one version, the chat view's,
and it runs in the chat view whatever the Chat View setting or Opt Out of AI says (`ChatViewConfig.followingTutorial`
is `tutorialRunning || live`); the today's-view version, its message-view card and its welcome and finish texts are
deleted. It stays scripted with no AI call. Part 2's template request moves from the chat's reply field to the
TabMail panel: the field's hint says to drag it up, the panel opens only at that step, shows the step's card and
the filled-in request "Save this as my template.", and its Send runs `TutorialChatScript` inside
`sendAgentChat(_:script:)` as the inbox chat's prompts do. The reply field holds no words and sends nothing in the
tutorial. Detail, wording and tests: ADR-IOS-114, decision 13, amendment 2026-11-25.

**Amendment 2026-11-25 (later the same day): Send as it is, then Use Suggestion.** After the scripted edit, compose's
practice reply asks first for a tap on Send, saying that Send sends the AI Suggestion as it is. In the tutorial that
tap sends nothing: `ComposeView.trySend`'s accept-and-send branch calls `practiceSendAsIsTapped()` and returns, so no
undo window opens and nothing reaches Sent; the card then turns ("Or make it yours." / "Tap Use Suggestion, change
what you like, then Send."). The two cards are short and plain on purpose: the first says "Looks good? Just tap
Send. Don't worry, this one won't go out." Only after that tap does `MailGesture.useSuggestion` unlock (`allows(...,
sendAsIsTapped:)`), so Use Suggestion and the accept-and-send of ADR-IOS-100 item 4 wait for both the edit and that
tap. Send's ring shows at that tap and again at the last Send; Use Suggestion's ring after it. The compose card's
identity follows both flags (`.id([replyEdited, sendAsIsTapped])`), for the reason given in smoke-test round 3. A run
or part start resets the flag with `replyEdited`. Why: the tutorial shows that Send alone sends the
suggestion as it is, and that Use Suggestion lets the user edit it by hand first.

**Amendment 2026-12-25: a text that names an email's recipients (ios#2220).** The AI screen's "Data sent" line names
the recipients, which are part of what the AI gets for a reply. A person who answered that screen before it did, and has
AI on, is shown one page at the next launch (`AIRecipientsView`): what changed, then the AI screen's two answers.
- `AIConsentPolicy` keeps a third value in the App Group suite, `recipientsTextAnsweredKey`. Either answer on either
  screen sets it; clearing the AI choice removes it. It never turns AI on or off. The demo's "Turn off AI" shows no
  text, so it doesn't set it.
- Due (`asksAboutRecipients`): AI is on and the value is missing. With AI off nothing is shown; once AI is turned on in
  Settings, the page comes at the launch after that. Closing the app without an answer asks again at the next launch,
  and AI goes on meanwhile.
- Until it is answered, a prepared reply and the assistant's forward leave `related_cc` empty (`AIService.originalCc`);
  both began to tell the original email's Cc after this text. The other requests told it before and don't wait.
- `RootView` reads it once per launch and shows it after every gate and the splash, before the new look choice and the
  inbox. The demo and the guided tutorial come before it and never show it. It doesn't open the plan picker.
- An email opened from a notification waits in `PendingDeepLinkStore` as it does for any gate. A `mailto:` link's
  notification has no such store, so the page keeps the link in `PendingMailtoStore` and the inbox opens it when it
  appears.

Tests: `AIRecipientsPageTests`; the kept link in `ChatNewEmailRequestTests.linkKeptForTheList`; the Cc in
`OriginalCcInAIRequestsTests` and `ComposeEditRecipientRolesRequestTests`.
<!-- COMPANION-CURRENT-NOTE-END -->


## ADR-IOS-038: Demo Mode — Custom JWT + Local Mock Provider + Pre-Baked AI Cache

**Status:** Accepted (2026-04-30)

**Decision:** Add a "Try the demo without creating an account" entry on the
login screen that lets a brand-new user explore TabMail with sample data
without creating a Supabase user. Implemented in three layers:

1. **Backend identity:** stateless HS256 demo JWT (`iss: 'tabmail-demo'`)
   minted by new `POST /demo/start` endpoint. Backend's `gatewayHelpers`
   peeks the issuer and short-circuits to a synthesized entitlement with
   `user_id = '00000000-0000-4000-8000-44454d4f0000'` (fixed UUID
   sentinel — hex `4d4f` mnemonic "DE-MO"). All demo cost rolls up to that
   single sentinel row in `usage_events`. A per-token in-memory rate limit
   defends against abuse; a per-IP rate limit on `/demo/start`
   prevents mint flooding. Dual-key HMAC rotation (`PRIMARY` +
   `PREV`) mirrors `INTERNAL_USAGE_SECRET`.

2. **Local mock provider:** `DemoProvider` (EmailProvider) and
   `DemoCalendarProvider` (CalendarProvider) answer entirely from GRDB —
   no network. Demo account is `accountId == "demo-account"`. Demo
   calendar events live in a new `demoCalendarEvent` table (table-prefix
   scoping for clean wipes).

3. **Pre-baked AI cache invariant:** every seeded inbox message
   has `MessageHeader.summaryBlurb`, `actionTag`, and (where applicable)
   `cachedReply` populated by `DemoSeed`, plus a corresponding
   `MessageAICache` row. Opening any seeded message MUST NOT fire an LLM
   round-trip. `AIService.process` carries a hard demo guard that
   returns empty results rather than running the LLM, even if upstream
   short-circuit logic ever changes.

**LLM call accounting:** the user-visible 50-call cap lives
on iOS (`DemoModeStore.callsConsumed` in UserDefaults, persisting per
install). Counter is decremented at three chokepoints — and only there:
`AIChat.sendChatMessage`, `AIInlineEdit.performInlineEdit`, and the
`BackfillAIQueue.enqueueActionRefine` enqueue site driven from
`AccountManagerAI.applyManualTag`. Tool rounds within one agent
turn don't double-count. Refund matrix: `URLError`,
`CancellationError`, 5xx, demo-token 429 refund; 4xx/parse failures don't.

**Consent gates:** demo runs the production `ConsentGateView` and
`AIConsentView` on entry, but writes to demo-prefixed `@AppStorage` keys
(`demo.hasCompletedConsentGate`, `demo.hasSeenAIConsent`,
`demo.aiEnabled`) so production gates run from scratch when the user
later signs up. `AIConsentView` was refactored to remove its internal
`AIService.writeOptOutFlag` call — caller now decides where to persist
the AI choice. `PushConsentView` is skipped in demo (no real push).

**AI-disabled demo:** when the user declines AI on the demo gate,
seeded summaries / action chips / cached replies / chat pill / inline
edit are all rendered as off (the data stays in GRDB, the views just
gate on `DemoModeStore.aiEnabled`). The demo Settings page exposes an
"Enable AI" button that re-runs the AI consent gate without re-seeding.

**Cleanup:** `DemoModeService.exit()` wipes:
- `accountId == "demo-account"` rows from `messageHeader`, `folder`,
  `messageBody`, `messageAICache`, `outboxMessage`, `pendingOperation`,
  `account`.
- `chatTurn WHERE sessionId LIKE 'demo:%'`.
- `demoCalendarEvent` (full table — demo only).
- FTS demo entries via new `SearchIndex.purgeForAccount(_:)`.
- memory.db demo entries via new `MemoryIndex.purgeForSessionPrefix(_:)`.

The 50-call counter, demo gate flags, and TipKit shown-state all
**persist** across exit. Only uninstall resets them.

**Once user signs up (refined 2026-05-01):** the original plan used a
sticky `demo.servedItsPurpose` UserDefault set on first non-demo account
add. **Replaced with a state check**: `TabMailLoginView`'s demo button now
gates on `navigationStore.hasAnyAccount` (a new field on `NavigationStore`
that counts active rows in `account` including `calendarOnly == true`).
Reactive on `.backgroundDataDidChange`, so adding any account hides the
button on the next refresh and removing all accounts (sign-out + wipe)
restores it — no sticky flag, no need to clear UserDefaults to recover.
`connectAccount` still calls `DemoModeService.purgeOrphanedDemoData` to
clean residual demo rows.

**What we explicitly DO NOT do in demo:**
- Push notifications (`PushNotificationService.subscribeAccount` is
  guarded).
- Device Sync (`DeviceSyncService.connect` is guarded).
- Real EKEventStore writes (ICS imports route to `DemoCalendarProvider`
  via guard in `ICSCalendarImporter.presentCalendarImport`).
- Vector embeddings during seeding (FTS-only).
- Proactive reminder notifications (`ProactiveNotifyService` entry points
  are demo-guarded — rescheduling from the demo-scoped reminder list would
  replace the user's pending OS notification schedule and pollute
  `ReachedOutStore` with demo hashes; added 2026-07-02).
- KB refinement (the session-expiry enqueue skips `demo:` sessions — a
  demo chat must never rewrite the user's KB; added 2026-07-02).

**Chat + reminder isolation (added 2026-07-02):**
- **Every demo chat sessionId carries the `demo:` prefix** via
  `DemoModeStore.scopedSessionId(_:)` — `demo:{uuid}` (inbox),
  `demo:msg:{key}` (message detail), `demo:compose:{draftId}` (compose).
  ALL mint AND lookup sites route through the helper (they live in
  `DynamicIslandChatButton`); `DraftStore` compose-turn deletes target both
  the plain and `demo:`-prefixed variants unconditionally. The prefix is
  what makes `DemoSeed.wipe`'s chatTurn/chatHistory range deletes and
  `MemoryIndex.purgeForSessionPrefix("demo:")` actually match — before
  this fix, demo turns were minted UNprefixed, so they were never wiped
  and mixed freely with the user's sessions. Within a demo run, chat
  behaves exactly like the real app (sessions persist, resume, swipe as
  history pages) — they are just namespaced, and all of it is wiped on
  exit. Wipe cost is unchanged at boot: `hasDemoData` still short-circuits
  on one PK lookup, and both range deletes use the `chatTurn_sessionId` /
  `chatHistory_sessionId` indexes (half-open range form, no LIKE scans).
- `ChatStore.inboxSessionScopeSQL(demoActive:)` scopes the session-history
  swipe UI: demo mode lists only `demo:` inbox sessions; normal mode
  excludes all `demo:` sessions. Inbox-session eviction always excludes
  demo sessions (they must not crowd out or count against the user's
  session limit).
- `ChatPillState.shared.removeAllSessions()` runs on demo entry
  (`completeSetup`, behind the seeding splash) and on exit, so in-memory
  pill state (live turns, loaded pages, reminder buffers) never crosses
  the demo/real boundary.
- `ReminderBuilder` is demo-scoped both directions: message reminders
  filter `accountId == "demo-account"` in demo (3 seeded reminders match
  the 3 cards shown on chat expand) / `!=` in normal mode, and KB
  reminders/tasks parse from the demo prompt overlay (below). The account
  filter is an extra AND predicate on the existing reminder query — no new
  table scans. Cache invalidates on entry/exit via the existing
  `.remindersDidChange` posts.

**Tool-boundary isolation (added 2026-07-02, same-day follow-up):** an
audit found essentially the whole agent-tool layer crossed the demo/real
boundary (`ToolContext.db` is the shared pool; `ChatIdTranslator` is one
global map; `registerDemoProviders` leaves real providers registered). The
fix gates at shared chokepoints, not per-tool patches:
- **Nonisolated demo flag** — `DemoModeStore.isDemoActive`
  (`Mutex`-mirrored from `isActive.didSet`) so nonisolated readers
  (PromptStore snapshots, DisabledRemindersStore, Search/Memory indexes,
  tool guards) can branch without a MainActor hop.
- **Prompt overlay** — while demo is active, ALL FOUR PromptStore fields
  (kb / composition / action / templates) read+write `demo.`-prefixed
  UserDefaults keys (`PromptStore.storageKey`), seeded from bundled
  defaults by `enterDemoOverlay()` (called in `completeSetup`) and torn
  down by `exitDemoOverlay()` (called in `exit()` BEFORE `isActive` flips
  false — ordering contract). Demo-time `didSet`s skip NSE mirror, Device
  Sync broadcast/timestamps, and prompt history; `applySync` / `reset*` /
  `loadHistory` / `restoreFromHistory` are demo-guarded. Device Sync is
  `disconnect()`ed on demo entry (an existing coexistence connection could
  push peer state into the overlay) and `forceReconnect()`ed on exit.
  This closes kb_add/kb_del/reminder_add/reminder_del/task_*/template_*
  AND gives demo chat a demo KB (snapshot readers are demo-aware).
- **`DemoToolGuard`** (in DemoSeed.swift) — `accountScope(demoActive:)`
  GRDB predicate + `headerAccessible(_:)` (blocks BOTH directions) +
  `blockedMessage`. Applied in: InboxReadTool (account-scoped queries),
  EmailRead/Open/Reply/Forward/Archive/Delete (post-resolve header guard —
  closes the execute hole where stale global ChatIdTranslator numeric IDs
  let a demo chat act on REAL emails), EmailComposeTool (demo forces the
  demo account; normal mode excludes it — coexistence has TWO isPrimary
  rows), Contact*/ChangeSetting tools (blocked in demo).
- **SearchIndex** — `demoAccountScopeSQL` on the indexed
  `message_meta.accountId` in FTS candidates / FTS-only / date-scan legs;
  vector-only hybrid hits filtered by `headerIdInDemoScope` (headerId =
  `accountId:folderPath:messageId`). Covers email_search AND the inbox
  search UI ("Search All" spanned every account).
- **MemoryIndex** — `demoScopeSQL` (sessionId `demo:` range) on the FTS
  leg, the vec KNN leg (meta join), and `readByTimestamp` — memory_search /
  memory_read never cross modes (NULL sessionId = legacy real).
- **CalendarProviderDispatch** — demo resolves ONLY `DemoCalendarProvider`
  (new `CalendarBackend.demo` case); normal mode skips the demo entry.
  Without this, coexistence calendar_read leaked real events and
  calendar_event_create wrote to the REAL calendar.
- **DisabledRemindersStore** — demo operates on `demo.disabled_reminders_v2`
  (fresh map, no Device Sync broadcast); deleted on exit.
- **BackfillAIQueue** — `dispatchBatch` defers while demo is active (a
  queued real-session KB/action refine would run against the demo overlay
  and authenticate via the demo token); rows drain after exit.
- **DemoSeed.wipe** additions: `chatIdMapping` (demo range) +
  `pendingCalendarOperation` (demo account).
- Boot cost unchanged: everything is either an extra predicate on existing
  queries or gated behind `isDemoActive`; the wipe stays behind the
  `hasDemoData` PK short-circuit with indexed range deletes.

**Post-commit audit findings (2026-07-02, all fixed same day):**
- Fork path (`forkFromMessage`) minted an UNscoped sessionId — wrapped in
  `scopedSessionId` (the invariant: EVERY sessionId mint/lookup routes
  through it; grep for `UUID().uuidString` near chat code when touching).
- `ChatPillState.removeAllSessions()` now CANCELS `activeChatTask` (and
  drops resume checkpoints): a streaming agent loop re-samples the demo
  flag per tool call, so a task surviving the mode flip executes tools on
  the wrong side of the boundary. Teardown (+ Device Sync disconnect)
  moved from `completeSetup` to `start()` so the entry window is closed
  the instant `isActive` flips.
- In-flight refinements that complete DURING demo are dropped at their
  save sites (`KBRefinementService`, `AIPromptLearning`) — else the real
  refined KB/action text would be spliced into the demo overlay (visible
  in a recording). `registerAlarmsWithPushWorker` +
  `TaskEvaluationService.evaluate` are demo-guarded (empty demo KB would
  GC real task execution state / clobber alarm registrations).
- `DisabledRemindersStore` RMW ops capture `activeKeyV2` once (read+write
  same key even if the mode flips mid-operation).
- `DemoSeed.wipe` also deletes `draft` rows (demo compose autosaves).
- `MemoryIndexTests.vecCandidates_demoScope` pins the vec0 KNN
  subquery+JOIN shape (a planner rejection would silently degrade memory
  search to FTS-only in normal mode).
- Separately (same session): `BackendConfig.useDevServers` no longer
  defaults to dev on DEBUG builds once the debug menu is unlocked — ALL
  builds default to prod, dev is toggle-only. The old default silently
  pointed debug builds at dev.tabmail.ai, whose environment auth gate
  blocks `/demo/start` (not in `publicPaths`) → "Could not start demo:
  HTTP 401". Demo mint is prod-only by decision.
- Debug-menu entry (`startFromDebugMenu`) sets
  `DemoModeStore.enteredFromDebugMenu` (in-memory): RootView suppresses
  the DemoBanner for clean demo recordings; "Exit Demo Mode" and
  `resetCallBudget()` (reset the 50-call counter) live in the debug menu
  instead.

**Amendment 2026-10-21 — guided tutorial, scripted, no AI (owner V5):**
- **Guided tutorial on the demo.** `TutorialCoordinator` (Services/Tutorial)
  runs three parts (act on email, reuse a reply, ask anything) on the
  seeded demo inbox through the native screens, advancing only on real
  events: the receipt leaves the demo Inbox, DailyTech's tag changes, a
  local Sent row appears, a confirmed template is persisted, the source
  email opens. Sample messages are named by `DemoSeed.TutorialFixture`
  ids, never by rendered strings. Progress lives in `TutorialProgress`
  (UserDefaults: version, completed parts, discoveries, first-run welcome); an
  unfinished part restarts from its beginning. The full-screen welcome
  is armed only by the fresh-install branch of
  `TabMailApp.prepareSessionStorageForLaunch`; everyone else gets the
  sidebar row. Finish and Skip tutorial both end in
  `DemoModeService.exit()`; the run state is cleared only after it, so
  the plain demo's consent screens never flash in between. Copy says
  "1 of 3", never "lesson" (owner).
- **Scripted, no AI, no consent (owner 2026-10-21).** The tutorial makes
  no AI or backend call and shows no consent screen: the age and terms
  screen and the AI choice stay where they are (sign-in, and the plain
  demo before seeding). `DemoModeStore.isTutorialPractice` (in memory,
  set before the demo activates, cleared on exit) is the switch:
  `BackendClient.currentAuthToken()` returns nil, so no demo token is
  minted (`DemoModeService.start(mintToken: false)`), and the two
  builders that would send without a token (`transcribeDictation`,
  `makeCompletionsRequest`) throw `.unauthorized` before building.
  The seeded, pre-written tags and summaries show whatever the demo AI
  choice (`hidesAIContent`), and `completeSetup` opens the subscription
  gate so the chat pill is not locked.
- **Scripted chat.** The inbox chat's input is filled in and read-only
  (`TutorialChatInputBar`, owner: "in real use you speak or type; here it
  is filled in"); message and draft chats show only the note. Send runs
  `TutorialChatScript` in place of the AI call inside `sendAgentChat`, so
  turns render and persist like an AI reply: the template answer shows
  the real `TemplateCreateTool` card with the practice reply as written
  in compose (`practiceReplyAuthored`), the flight answer cites Jordan's
  seeded email (`[Email](N)` pill), "What can you do?" is a fixed list.
  Dictation is off in the tutorial (`canDictate`), and no tip events are
  donated.
- **No permission prompt during the tutorial.** The launch notification
  request waits while the welcome is pending; RootView asks once the
  welcome is skipped or the tutorial ends. Compose skips Contacts
  access and name lookups while the tutorial runs.
- **Re-tags of demo samples never teach (bug fix).** A demo re-tag used to
  enqueue an `actionRefine` row; drains are deferred while the demo runs,
  so the row drained after exit against the real `user_action` prompt.
  `BackfillAIQueue.enqueueActionRefine` now refuses a demo sample
  (`ActionRefineSnapshot.isDemoSample`). The `enqueueActionRefine`
  chokepoint in the call accounting above therefore no longer consumes a
  demo call. (A drain-time drop for rows queued by older builds was
  considered and deleted the same day: that population is rare and it
  behaves as every shipped build already did.)
- **Demo sends and actions drain (bug fix).** `registerDemoProviders`
  gives the demo account a work queue; the outbox and action drains skip
  accounts without one, so every demo send had stayed queued and never
  reached Sent. `DemoProvider.send` writes nothing: the outbox's
  optimistic Sent header is the one sent copy. `DemoProvider.move` is a
  no-op: the optimistic move already placed the row and the demo has no
  server. It used to re-key the row to a destination-shaped id, which
  nothing followed once moves drained, so Undo of a drained demo archive
  did nothing. Demo rows keep their id for the life of the demo.
- **Tips hidden in the demo** (supersedes "TipKit shown-state persists"
  being visible in demo): `OnboardingTipGate.onboardingComplete` is
  `allOnboardingGatesPassed && !isActive`, so no tip (each shows once) is
  used up on sample mail. The two user-label tips gained the same rule.
- **Signed-in replay and notifications.** The sidebar row starts the
  tutorial next to a live account (banner hidden while the tutorial
  runs, its coach cards carry Skip). A notification tap during the
  tutorial ends it; the pending deep link stays stored and the restored
  inbox's `MailNavigationView` opens the email on appear.
- **Smoke-test round 2 (owner 2026-10-21).** Replay moved from the
  sidebar to the debug menu ("Replay Tutorial"); the sidebar row shows
  progress only and is gone once every part is done. The practice reply
  is sent with no undo hold (`queueSend(holdsForUndo: false)`, stored
  `holdUntil` NULL, so the drain claims it at once and the toast offers
  no Undo); every other send keeps the hold. The coach card is a dark
  translucent HUD in both appearances.
- **Parts found on their own count as done (owner 2026-10-25).** Outside
  the tutorial, doing a part's moves in the real app completes it, as if
  the part had been taken: part 1 needs both an action-tag tap
  (`executeTaggedAction`, inbox and message view) and a tag change from
  the hold menu (`applyManualTag`, both view models), each recorded on
  its own; part 2 a created template (`PromptStore.addTemplate`, the
  funnel for settings, marketplace and chat; Device Sync merges do not
  count); part 3 a message sent in the inbox chat. `TutorialDiscovery`
  in `TutorialProgress` (UserDefaults, version-gated like completion; a
  write after a version bump drops the older version's progress first).
  Ignored while the tutorial runs: its own steps complete their parts.
  The step's target tag and the Chat pill carry a pulsing glow ring
  (`TutorialGlowRing`, owner: "blink or a little bit of glow"; replaced
  by the moving ring below the same day).
- **Smoke-test round 3 (owner 2026-10-25).** Hints move: every hint is
  `TutorialPulseRing`, a steady outline plus a ripple that grows outward
  and fades ("something that's moving is more likely to catch
  attention"). Rings: the step's tag, the Chat pill, the chat Send
  button, the compose Send and Use Suggestion buttons, the email pill
  in the part 3 answer and its Open Email link. No "Finish later" on
  any card (Skip tutorial is always at the top right); part ends show
  See rule / See template and Next. Part 1's retag adds a sample delete
  rule to the demo overlay's `deleteRules` (dropped on exit with the
  overlay) and See rule opens Settings' Action Classification screen
  with that rule ringed and a coach card saying it is a sample. The
  screen shows the rules only: the thresholds (real settings, synced),
  Compact now (an AI call) and Reset are hidden. No AI, nothing
  persisted. Part 2's compose step shows an Edit prompt ("Say I
  can't make it") in the read-only chat input; Send shows the working
  pulse for a short delay (`TutorialChatScript.editDuration`) and swaps
  the suggestion for a scripted decline through the compose's own
  `onDraftUpdate` path; Use Suggestion stays locked until then
  (`MailGesture.useSuggestion`). The template is "Polite decline".
  The compose cover did not re-run its coach card when the edit landed
  (measured with debug logs: the inbox card re-ran, the compose card did
  not, while ComposeView itself redrew), so the compose card's identity
  follows `replyEdited` (`.id`).
- **Smoke-test round 4 (owner 2026-10-25).** Navigation is off while
  the tutorial runs: the inbox's back button (to the folders) is hidden,
  and triage, compose, filter and search in the inbox and compose, reply
  and archive in the message view are disabled and dimmed
  (`tutorialLockedNavigation`). The message view keeps its back button:
  a row tap opens any message, and back is the only way out of one
  without a card. The open inbox chat covers the coach card at full
  height (it was laid out below the card, too short to read in part 3);
  the chat-hosted card is gone, and the chat's rings lead instead:
  Send, the email pill, and the close button when the next move is a
  card button (`highlightsChatClose`: Template saved, and Ask anything
  once "What can you do?" was sent, which is now asked once, like the
  flight question). With the chat closed after the flight question, the
  inbox card says "Check the original" and the Chat pill is ringed. The
  email pill's ring goes while its popover is open, so only Open Email
  is ringed.
- **Smoke-test round 5 (owner 2026-10-25).** The template proposal's
  Create is ringed (`highlightsTemplateCreate`), and so is Done on the
  See rule and See template sheets (`TutorialSheetDoneButton`). The
  scroll to a tag step's row is re-issued whenever the list's geometry
  changes while a step targets a row (`TutorialInboxScroll`): on device,
  a Replay from the debug menu asked for the scroll as the inbox first
  appeared, while the list was still laying out and the coach card was
  settling its height, and the offset stayed 0 (debug log, 2026-10-25).
  A one-shot scroll on appear is not enough; the simulator happened to
  settle in time.
- **Review round c1 (Codex, 2026-10-26).** The scripted compose edit
  belongs to the demo run it began in: `runPracticeReplyEdit` captures
  `DemoModeStore.chatAdmission` before its wait and applies nothing unless
  `DemoModeStore.admits(_:)` still holds after it, so Skip and a new run
  during the wait cannot complete the new run's edit. `start` re-checks,
  after its exit await, that no other demo start holds the demo
  (`startInProgress`, `isActive`) before claiming the run, so a Replay
  during an ordinary demo entry leaves the tutorial off rather than on
  with no demo under it. A chat turn's script-or-model choice moved into
  `TutorialChatScript.response(for:invocation:model:)`.
- **Review round c2 (Codex, 2026-10-26).** The tutorial starts offline,
  so its practice reply must reach Sent with no network: `drainOutbox`
  no longer skips the demo account's rows when offline (its provider is
  local); every other account's rows still wait for the network. Tests
  added for that and for a failed start's rollback and retry.
  `DemoModeService.completeSetup` captures its demo run and stops after
  any suspension once that run has ended: a demo exit during the seeding
  splash (a notification tap ends the tutorial there, also next to a live
  account) let it go on to `enterDemoOverlay` with the demo off, which
  writes the bundled defaults over the real prompts and syncs them. The five
  tutorial hooks that live in SwiftUI views have no committed test; the
  owner accepted that as `IOS-TEST-012` rather than adding a UI test.
- **Review round c3 (Codex, 2026-10-26).** An End that arrives while a
  start is still wiping the last demo's leftovers (before the demo is on)
  withdraws that start: `DemoModeService.exit` marks it, and `activate`
  stops before turning the demo on, so the older start cannot bring back a
  demo the newer End ended. The tutorial's notification-tap handler moved
  from `MailNavigationView` to `RootView`, which stays mounted through the
  seeding splash and the finish page; `MailNavigationView` still leaves the
  pending link alone while the tutorial runs. RootView's splash setup
  captures its demo run too, so a setup stopped by an exit does not mark
  the next run seeded. `OrientationLockModifier`'s geometry error handler is
  `@Sendable`: UIKit reported a refusal on a background queue, where a
  main-actor closure traps. Tests added for each, and for a real message's
  pending Sent copy waiting offline, the flight answer's capsule opening the
  cited email, and no Contacts prompt during the tutorial.
- **Review round c4 (Codex, 2026-10-26).** Correctness and robustness
  clean; coverage only. Three more tutorial hooks in SwiftUI views (Compose's
  Use Suggestion gate, the chat's scripted-edit send, opening Jordan's email
  finishing part 3) have no committed test; the owner extended
  `IOS-TEST-012` to them (eight hooks). The unit-test host now answers every
  notification and Contacts permission request with a silent "denied" for
  the whole test process (`TestPermissionPrompts`): the host's RootView asks
  for notifications when a tutorial run ends, ComposeView asks for Contacts
  when view tests mount it, and either system alert left the scene
  inactive, where the next splash's setup task never started. (The Contacts
  prompt only showed in the first full-suite run on a freshly erased
  simulator; the simulator then records it as denied.) *(Amended 2026-11-12, #786: the
  notification half is replaced. The app skips the notification request in
  the DEBUG unit-test host, `PushPermissionPolicy`, because the swizzle missed
  requests made before the first process-global test installed it;
  `TestPermissionPrompts` now answers Contacts only.)* Found while making that
  fixture reliable: RootView's splash setup task was keyed by
  `demoStore.isActive`. A demo that ends and starts again while the
  splash is still animating out (RootView animates `isActive` with a
  spring) gets the same splash back, with `isActive` true both times, so
  the task never restarted and the new run stayed on the splash. It is
  keyed by the demo run (`demoStore.chatAdmission`) now.
- **Considered and dropped the same day: consent once.** A variant asked
  the age/terms and AI screens before the AI parts and carried the
  outcome to sign-in (`CarriedConsent`). The owner chose a scripted
  tutorial instead; nothing of it shipped, and the demo-prefixed consent
  gates above stand.

**Related:**
- The demo-auth mint/verify/throttle, the admin demo-stats readout, and the
  HMAC secret-rotation tooling all live server-side.
- ADR-IOS-008 (AI processing architecture — demo replicates the
  short-circuit).
- ADR-IOS-018 (PendingOperation queue — DemoProvider stubs the drain
  side; since 2026-10-21 the demo drain runs, see above).

**Amendment 2026-10-26 — first-run welcome survives a force-quit; every tutorial entry is the welcome (owner):**
The pending first-run flag (`TutorialProgress.welcomePending`) is cleared only when the tutorial ends
(Finish or Skip tutorial), not when Start is tapped, so a force-quit mid-tutorial relaunches into the
welcome instead of sign-in. A failed start keeps the welcome up. Every entry point (sign-in "Play tutorial",
sidebar Tutorial row, sidebar "Replay Tutorial" last above Debug once all parts are done, debug "Replay
Tutorial") opens the welcome screen, whose Start begins at part 1; the replay variant shows "Not now" only.
This reverses the 2026-10-21 "replay lives only in the debug menu" decision. Welcome copy: "Welcome to TabMail /
Less time on email", button "Take the tour".

---

**Amendment 2026-10-31 — a demo switch is one operation on the prompt semaphore; a switch in flight drops the work in flight (owner):**
Entering or leaving the demo is a single hold on the prompt store's semaphore (`PromptStore.enterDemo()` /
`leaveDemo()`): inside it the mode flag flips, the overlay is created (entry) or discarded (exit), the
demo's reminder map is deleted at exit, and the change counter moves. The reminder map's flip and counter
move happen together under its leaf lock (`DisabledRemindersStore.switching`), so no transaction sees the
new mode with the old counter. Busy at the semaphore is retried (`switchAttempts`); a switch that still
cannot take the hold leaves the mode unchanged.

Every writer that waits between starting and writing (AI calls, marketplace download, tool confirmations,
reminder builds, the email-snooze fallback) carries the counter it started with, and its write is refused if
the counter moved; a refused write saves nothing and reports "could not save". The disabled-reminders
writers compare the counter inside their lock transaction. Inside one hold the live mode is stable, so reads
and display follow the live mode.

This replaces the earlier mechanism of a required `demo:` argument on every store API, captured-target
checks, `admits(demo:)` guards and the source-scanning `DemoFlagReadSitesTests` allowlist: capturing a mode
at call start across an `await` kept producing a late-read sibling in every review round. Unchanged: the
`demo.`-prefixed overlay keys, and demo writes never touch bullet state, labels, seen or history. Tests pin
the invariant for each multi-step writer: a switch in either direction mid-flight leaves both stores
unchanged and reports failure, and an uninterrupted control saves.

**Amendment 2026-10-31 (round 1 review) — brief operations carry the demo-switch count, not the change counter:**
A brief operation that waits in line (a gesture, a KB or reminder tool, a sync receive) must not carry the
change counter: ordinary commits move it, so an operation queued behind another real edit would be refused,
which breaks "wait in line". The prompt semaphore counts demo switches (`ChangeCounter.switches`, moved only by
`enterDemo`/`leaveDemo` inside their hold). `PromptStore.withPromptStore` / `edit` take the count when called,
or `entered` from a caller that took it earlier (`gesture` before its task, a tool before its first await,
`PromptStore.switchesSeen`), and compare it when the hold is granted; a switch in between refuses the call
(`PromptRefusal.changed`, outcome `.dropped`, "could not save"). The rule lives in that one function, so no
caller carries a check of its own. Multi-step writers keep the change-counter compare (AI staleness). Also
fixed in the same round: the first-launch overdue suppression refuses an empty list across a switch and saves
its done-mark in the suppression's own transaction; the public disabled-reminders readers read in the map
transaction.

**Amendment 2026-10-31 (round 2 review) — an operation starts at the tap; one snapshot pair; absolute waiter deadline:**
(1) *Tap-time sampling.* The count (switch count for brief operations, change counter for multi-step ones) is
taken in the tap, before the `Task` the tap makes, because a switch that does not suspend can finish before
that task's first turn. Census of every view and view-model `Task {`, `.task`, `onChange`, `onSubmit` and
alert-button closure that reaches the prompt store, a template API or the disabled-reminders store: gestures
(`BulletListEditor`, `KnowledgeBaseView`, `ActionRulesView` reset, `CompositionPromptView`, `PromptHistoryView`
restore, `RemindersSettingsView` delete, the tutorial sample rule) already take their count in `gesture`, before
their task, and the tasks only await the result; the template edits and `DisabledRemindersStore.setEnabled`
calls run synchronously in the tap. Two late samplers were found and fixed: the marketplace install
(`installMarketplaceTemplate(id:since:download:)`, the tap passes `store.changeSeen`) and the action-rules
compaction (`compactActionRulesNow(entered:)` through `readBeforeAI(entered:)`, `ActionCompactionMonitor.start`
passes `PromptStore.switchesSeen`). The marketplace tap now calls `PromptStore.beginMarketplaceInstall(id:download:)`, which samples the counter synchronously before it creates the install task; behavioural tests drive both taps (no source-order fence). (2) *One pair.* The reminder build
takes its change counter and the mode together with `DisabledRemindersStore.modeSnapshot()`, under the same lock
`switching` writes them under; the earlier two adjacent loads (mutant m93) are deleted, so a snapshot never pairs
the old mode with the new counter or the reverse. (3) *Absolute deadline.* Each queued waiter carries a
`ContinuousClock` deadline and `grantNext` refuses an expired waiter instead of granting it, so a late timer
cannot turn a waiter that ran out of time into a holder; and `hold` refuses a grant whose lease expired before its body starts (`PromptRefusal.changed`), so a body never runs under an already-expired lease. (4) The template toggle no longer returns early when the
template already has the requested state: the call goes through the same guarded write as every other tool, so a
switch refuses it too.
