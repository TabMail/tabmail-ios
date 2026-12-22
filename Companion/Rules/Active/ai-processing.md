<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Where the body below reads:

> - Key patterns that MUST be replicated: persistent processing queue, event-driven enqueue, drain loop with watchdog timer, per-message semaphores, global LLM concurrency limit, caching with TTL, first-compute-wins, three-call action voting.

it now reads:

- Key patterns that MUST be replicated: persistent processing queue, event-driven enqueue, drain loop with watchdog timer, per-message semaphores, global LLM concurrency limit, caching, first-compute-wins, three-call action voting.
- **Cache lifetime on iOS (ADR-IOS-114, a recorded exception to TB's TTL):** no TTL. An AI cache entry lives while an email of its own account (the key's account) carries its Message-ID, in any folder; with none, `SyncEngine.runPurgeOrphanedAICache` deletes it after `SyncConfig.aiCacheOrphanGraceDays` (30 days) untouched; deleting or moving a header touches the entry under its old key (v120 triggers), so the grace counts from the email's last movement.

Added on 2026-12-21:

- **Saved reasoning is always sent back to the model.** Every assistant turn sent as chat history carries the reasoning saved with it (`ChatTurn.thinkingContent`, attached as `thinking` in `ChatStore.turnsToMessages`). The app never drops, trims or withholds it from a turn it sends: it is critical to the model's performance in a longer chat. The app changes it in one way only: private values in it are hidden before it is sent, as they are in a stored answer, and all of it is then sent. Any other change it needs before it reaches the model, the backend makes. The Thunderbird add-on follows the same rule (its ADR-036).
<!-- COMPANION-CURRENT-NOTE-END -->
## AI Processing Rules

**MANDATORY: All AI processing (summary, action, reply) must exactly replicate the Thunderbird addon's architecture (ADR-IOS-008).**

- The TB addon's `messageProcessorQueue.js`, `summaryGenerator.js`, `actionGenerator.js`, and `llm.js` are the **authoritative reference implementations**.
- Before implementing or modifying any AI flow, **read the TB reference code first** to ensure 1:1 parity.
- Key patterns that MUST be replicated: persistent processing queue, event-driven enqueue, drain loop with watchdog timer, per-message semaphores, global LLM concurrency limit, caching with TTL, first-compute-wins, three-call action voting.
- Do NOT invent new AI processing patterns. Adapt TB's patterns to Swift/iOS idioms, but preserve the same architecture.

---
