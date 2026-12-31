<!-- COMPANION-CURRENT-NOTE-BEGIN -->
> **Current routing note (ADR-IOS-114, 2026-11-05):** decision 7 below, "Caching with TTL", is superseded on iOS: there is no TTL; an AI result lives as long as its email is on the device, a documented deviation from TB.
>
> **Trigger-only divergence (owner 2026-11-07, ADR-IOS-114):** with the chat view on, iOS summarizes an email the user sends from the moment it is queued (`SentEmailSummary`), not when its Sent copy is processed as TB does. It is the same summary call on the same final email (`isSentByUser`), written to the same AI cache key (Sent folder plus the email's own Message-ID), which the Sent copy then restores; only the moment it runs differs, so the chat's Sending bubble can show it while the email goes out.
>
> **Widened 2026-11-25 (ADR-IOS-114 decision 10, the text version in hand):** an email sent from a compose card with the body a writer put in it (the chat's field composition, the AI Suggestion, an edit of the card), unchanged, makes no summary call at all: the text version written with that body is stored as its summary (blurb and text message) in the same AI cache entry, at the queue write. Only a body edited by hand, or one written with no text version, is summarized as above. TB has no such path; its Sent copy is always summarized.
>
> **Amended 2026-11-27 (ADR-IOS-114 decision 10, the user's own words kept apart):** the 2026-11-25 widening above no longer holds for new sends. Every such send is summarized again, as TB summarizes its Sent copy; the text version in hand is kept apart from the summary as the user's own words (`userTextMessage`), which only the chat's bubbles show.
>
> **Divergence (2026-12-25, #1247):** a forward the assistant prepares opens with the subject the assistant wrote, always with one "Fwd:" in front (`ThreadUtils.forwardSubject`), as a forward the user makes. TB uses the written subject as it is and adds nothing. Without a written subject, the original's.
>
> **Chat numbers (2026-12-31, #2445):** as in TB, numbers no saved turn names are freed only at the opening, never while a chat can hold them; on iOS the opening is the first use after the app starts (topic 064).
<!-- COMPANION-CURRENT-NOTE-END -->

## ADR-IOS-008: AI Processing Must Replicate TB Addon Architecture

**Context:** The iOS app needs background AI processing (summary, action classification, cached reply generation). Rather than designing a new architecture, we must exactly replicate the Thunderbird addon's proven architecture, adapted to Swift/iOS idioms.

**Decision:**
1. **Exact replication** — All AI processing flows (summary, action, reply) must match the TB addon's architecture 1:1. The TB addon's `messageProcessorQueue.js`, `summaryGenerator.js`, `actionGenerator.js`, and `llm.js` are the authoritative reference implementations.
2. **Persistent processing queue** — Messages awaiting AI processing are stored in a persistent queue (GRDB model) that survives app suspension/termination. Restored on launch.
3. **Event-driven enqueue** — Messages are enqueued for processing on: new mail arrival (post-sync), message moved to inbox, and startup scan of recent untagged inbox messages.
4. **Drain loop with watchdog** — A periodic timer (watchdog) drains the queue in batches. Processing failures trigger a retry timer with backoff. The queue is persisted on app backgrounding.
5. **Per-message semaphores** — Prevent concurrent AI generation for the same message. If a summary is already being generated for message X, other requestors wait for the result.
6. **Global LLM concurrency limit** — A semaphore limits total concurrent backend API calls (prevent overload). Priority/user-initiated requests can bypass the semaphore.
7. **Caching with TTL** — AI results (summary, action) are cached in database fields with generation timestamps. Expired results can be recomputed. Cache is checked before any LLM call.
8. **First-compute-wins** — Before LLM action generation, check IMAP keywords / Gmail labels (per ADR-IOS-004). If found, adopt without LLM.
9. **Three-call action voting** — Action classification makes N parallel calls and takes the mode (most common action), matching TB's voting mechanism.

**Rationale:**
- TB's architecture is battle-tested in production with thousands of users
- Consistent behavior across platforms reduces user confusion
- Persistent queue ensures no messages are missed across app lifecycle events
- Concurrency control prevents backend overload and duplicate work
- Replicating rather than redesigning eliminates architectural risk

**Consequences:**
- iOS AI code must be kept in sync with TB addon changes (same flow, same edge cases)
- When modifying AI flows, always check the TB reference implementation first
- New AI features must be designed for both platforms simultaneously
- Slightly more complex than a naive implementation, but dramatically more reliable

---
