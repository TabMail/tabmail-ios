<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Amended after this fragment was pinned (moved into this note on 2026-10-24, #288).** Where the text below and the pinned body differ, this text wins:

Added after the line beginning "- **DisabledReminders**: per-hash CRDT merge (newer `ts` wins per hash…":

- **actionConfig** (compaction thresholds, 2026-10-05): LWW by `actionConfig_updated_at` via `DeviceSyncService.acceptedActionConfig`; applied straight to the `PromptStore.actionCompactThreshold[Chars]Key` UserDefaults (no echo — the only local-edit hook is the `ActionRulesView` slider setter, demo-guarded); decoded with `try?` so a malformed config never drops the rest of the `prompt_state`; excluded from `SyncField.promptFields` and prompt history. Wire shape matches TB `user_prompts:action_config`.
- **actionConfig defaults/migration** (2026-10-05): every reader goes through `ActionCompactConfig.local()` → `ActionCompactConfig.resolve` — defaults 200 / 32,000, range `PromptStore.actionCompactThreshold[Chars]Range` (100–500 / 16,000–80,000); a stored value equal to the legacy default 100 / 16,000 with no or epoch-zero `device_sync_ts:actionConfig` (never edited) reads as the new default; all values clamped. Nothing is rewritten at launch. `ActionRulesView` shows the resolved values and a slider edit persists BOTH resolved values before the broadcast stamps the timestamp (after which values are literal). Matches TB `actionCompactConfig.js` and backend floors (ADR-019 amendment).
- **Relay host** (2026-12-14): the relay is `sync.tabmail.ai`, and `sync.tabmail.dev` under Use Dev Servers; `sync-dev.tabmail.ai` in the body below is retired (ADR-IOS-124).
<!-- COMPANION-CURRENT-NOTE-END -->

### Device Prompt Sync & AI Cache Probe
- `DeviceSyncService` — always-on WebSocket to Cloudflare DO relay (`sync-dev.tabmail.ai`)
- Auto-connect in `RootView.task`, reconnect in `.active`, disconnect in `.background`
- **Text fields (composition, action, kb)**: State-based delta merge with **peer-received base** as common ancestor. Steps: (1) epoch-zero → skip, (2) stale → skip, (3) first sync (no peer base) → LWW, (4) fast-forward (no local changes) → accept incoming, (5) both changed → 3-way bullet merge using `peer_base` as ancestor. **Critical**: `peer_base = incoming` (what peer sent), NOT merged result. Peer base stored in UserDefaults (`device_peer_base:*` / `device_peer_base_ts:*` keys). One-time migration from old `syncBase*` keys.
- **Templates**: per-template CRDT merge by id (newer `updatedAt` wins per template)
- **DisabledReminders**: per-hash CRDT merge (newer `ts` wins per hash)
- **Epoch-zero protection**: defaults and resets get epoch-zero timestamps — never overwrite customized content
- **Virgin device detection**: all timestamps epoch-zero → skip broadcast, probe peers instead
- `isSyncApplying` flag prevents echo loops when applying incoming sync
- 500ms debounce on outgoing broadcasts to prevent flooding during typing
- **AI cache probe**: before LLM, ask connected peers for cached results via `probeAICache(keys:)` (2s timeout, always probes)
- Probe key = RFC 2822 Message-ID header without angle brackets (device-independent, matches TB's `headerMessageId`)
- `rfc822MessageId` field on `MessageHeader` — populated from IMAP ENVELOPE or Gmail `Message-Id` header
- TB IDB keys: `summary:<accountId>:<folderPath>:<cleanHeaderMessageId>` — iOS probe handler searches by `rfc822MessageId.contains(key)`
- Date encoding: `.iso8601` for cross-platform template sync (TB sends ISO strings, not timestamps)
- Backend SSE: `BackendClient.extractSSEFinalData()` parses `event: final` from `text/event-stream` responses
