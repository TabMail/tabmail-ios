<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Amendment, 2026-12-31: a saved text names no item by its number (#2452).** `kb_add` and `reminder_add` refuse a
> text that points to an email, event, contact or template by the chat's number or an ID
> (`KBPatchApplier.itemReferenceError`), before the card and before anything is saved. The number belongs to the chat;
> later it can stand for another item. The refusal says what to write instead and repeats nothing of the text; its words
> are Thunderbird's (`chat/modules/kbEntry.js`). The notes the app writes itself from a finished chat get each link as
> the item's name alone (`MarkdownChatText.itemLinksAsNames`, in `KBRefineSnapshot.Turn.from`). Texts saved before stay
> as they are.
>
> **Amendment, 2026-12-23: the assistant asks before it saves a fact.** `contacts_add`, `kb_add`, `kb_del` and
> `change_setting` turning web search on now confirm on this card too, on every account; seventeen tools call the gate.
> What goes into the user's contacts or knowledge base is what the user has seen.
> - **The card shows all of what is saved:** a contact's every field, read from the contact about to be saved; a
>   knowledge base entry whole, in a text row, decoded. No row of a contact or a text is cut to one line.
> - **`kb_del` shows the entry it found, not the model's words for it,** and removes exactly that line. If the line
>   changed while the card was up, nothing is removed. The same for a contact edited while its edit card was up.
> - **An entry is one line, stored as the card shows it** (`KBPatchApplier.entryLine`, `reminder_add` too): each line
>   break is a space, and characters nobody sees are dropped, also inside a hidden value, which stays hidden and is
>   kept as shown under an id of its own. A contact's fields are saved the same way. Entries stored before stay as they
>   are.
> - **The web search card says where the switch applies:** in every request, so also when replies are prepared and emails
>   are written, not only in the chat.
> - **No card when nothing would change:** an entry already there, or web search already on.
> - **Reminders have no card.** The app itself writes one line in the chat with the exact text and date saved, removed
>   or turned off (`AgentUISink.deliverNotice`, `ChatMessage.Role.notice`), never as markdown. Like a card, the line
>   is live state and is not stored with the chat.
> - One of these changes, or a contact edit, that was accepted and could not be made says so on its card
>   (`failureReason`). A card whose turn was stopped is answered as cancelled and takes no tap after.
>
> **Amendment, 2026-12-24: a card never says done when it wasn't.** `contacts_delete` and the five template tools set
> `failureReason` too when the accepted action was not done. `template_share` sets it only when nothing can have been
> stored (not signed in, no connection made, or the marketplace refused with a 4xx). After a lost answer or a 5xx it
> isn't known, and the card says that (`outcome`, `TemplateShareTool.notKnown`). The request is not repeated: the
> marketplace gives a template that came from another author a new id each time, so a repeat could add a second one.
> `email_archive` and `email_delete` count what the mail queue answered for each email (`EmailDeleteTool.tell`): there now
> (queued, or there before: `RoleMoveAdmission.alreadyThereIds`), refused, or not known (`pendingIds`). Unless all are
> there, the card says how many are what, under "Not archived", "Archived 2 of 3 emails" or "Archive not confirmed"
> (`ResponseState.heading`). The assistant is told the same: an email that was there before is in `already_there_ids`, not
> in `failed_ids`, and doesn't make `success` false. An email in the folder whose Undo still waits for the first move to
> finish goes back to the inbox, so it isn't counted as there: the card says it was not moved. Known limit: an Undo whose
> write hasn't run yet, or is just running, isn't seen, so a card accepted in that moment still says archived or deleted.
> The email then goes back to the inbox, and archiving or deleting it again settles it.
>
> Where the note below counts thirteen tools, or lists `contacts_add`, `kb_add`, `kb_del` and `change_setting` as asking
> nothing, this amendment wins.
>
> **⚠️ CURRENT ROUTING NOTE (2026-08-07) — the `Currently applies to:` line below is STALE. It names
> FOUR tools; the real set is THIRTEEN.** The body is preserved unedited because its bytes are pinned by
> `Companion/Decisions/manifest.tsv` and reconstruct `v1.6.38:DECISIONS.md`; read this note in its
> place. The correction was first written *inside* the body on 2026-08-06 (`7c143daa5`) and is moved
> here unchanged — that inline edit is what broke `ruby Scripts/compact_companion_docs.rb verify` for
> a day (`MIS-IOS-009`, recurrence 3).
>
> **Applies to every tool that calls the gate — re-derived by that property 2026-08-06 (round-15
> FIX-9), not by editing names into a list.** The predicate is `rg -l 'awaitConfirmation'` over
> `TabMail/Services/AI/Tools/`, mapped to each type's `let name = "…"`. **Thirteen tools:**
>
> - mail — `email_archive`, `email_delete`
> - contacts — `contacts_edit`, `contacts_delete`
> - calendar — `calendar_event_create`, `calendar_event_edit`, `calendar_event_delete`
> - templates — `template_create`, `template_edit`, `template_delete`, `template_share`,
>   `template_download`
> - attachments — `attachment_read_pdf` (2026-12-23, ADR-IOS-127)
>
> ⚠️ **This list said four — `email_archive`, `email_delete`, `contacts_edit`, `contacts_delete` —
> until 2026-08-06, and the calendar and template families had been confirming for a long time.** The
> staleness predates the v3 range. Re-derive the property; do not append to the names, because a list
> maintained by appending is stale from the first tool added without touching this file (`MIS-031`).
>
> ⚠️ **THE NEGATIVE CASE, so this is not misread as "every mutating tool confirms" — it is not.**
> `contacts_add`, `task_add`/`task_edit`/`task_del`, `reminder_add`/`reminder_del`, `kb_add`/`kb_del`,
> `template_toggle`, `change_setting` and the compose family (`email_compose`, `email_reply`,
> `email_forward`) all mutate and **do not** call this gate. That is a product decision about which
> actions are destructive or irreversible enough to interrupt the user for, and this ADR does not
> adjudicate it — it defines the pattern a tool MUST follow **once** it needs confirmation. If you are
> here to decide whether a NEW tool should confirm, this list is evidence of practice, not a rule.
<!-- COMPANION-CURRENT-NOTE-END -->

## ADR-IOS-024: Destructive Tool Confirmation with ToolDeclinedError

**Context:** Agent tools that perform destructive or irreversible actions (archive, delete, edit contacts) must get explicit user confirmation before executing. The tool suspends via `withCheckedContinuation` while a confirmation card is shown in the chat UI. If the user declines, the tool must signal failure to the LLM with `ok: false` so the LLM knows the action was NOT performed and can adjust its behavior (e.g., re-read the inbox to verify correct targets).

**Decision:**

1. Tool calls `AgentToolRouter.ActionConfirmation.awaitConfirmation()` which suspends via `withCheckedContinuation`
2. `DynamicIslandChatButton` observes `pendingAction` and appends a confirmation card to the chat
3. On accept: continuation resumes with `true`, tool executes the action and returns success JSON
4. On decline: continuation resumes with `false`, tool throws `ToolDeclinedError(output:)` with structured JSON containing `cancelled: true` and a guidance message for the LLM
5. `ToolRegistry.execute()` catches `ToolDeclinedError` specifically and returns `ToolExecutionResult(output:, ok: false)` — distinct from generic errors which also return `ok: false` but with a different error message
6. Cancellation safety: `withTaskCancellationHandler` + `ContinuationGuard` (NSLock-based single-resume guard) prevents double-resume crashes when both task cancellation and user response fire

**All tools requiring user confirmation MUST follow this exact pattern.**

Currently applies to: `email_archive`, `email_delete`, `contacts_edit`, `contacts_delete`.

**Consequences:**
- LLM receives structured feedback on decline — can retry with correct targets
- `ToolDeclinedError` is distinct from generic tool errors — allows different UX handling if needed
- Confirmation cards become non-interactive after response (prevents double-tapping)
- Task cancellation (Stop button) safely resumes pending confirmations as declined

**SUPERSEDED (delivery mechanism) by ADR-IOS-053:** Step 2 above (a global `pendingAction` slot observed by `DynamicIslandChatButton` via `.onChange`) caused a cross-view delivery race that hung calendar/confirmation tools. Delivery now goes through an owned, explicit, invocation-scoped `AgentUISink` into the invoking session's model, rendered level-triggered. The `ToolDeclinedError` contract (steps 3–6) and Stop-cancel safety are unchanged.

---
