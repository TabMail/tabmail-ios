<!-- preserved-block-begin -->
# Audit, Review, and Agent-Supervision Rules — full routed text (A1–A13)

**Status:** Current. Routed out of `CLAUDE.md` (working tree, 2026-08-05 companion-compact pass),
source lines 165–224, byte-for-byte — nothing below is reworded, merged, or truncated. `CLAUDE.md`
keeps one index line per rule id; where the index and this file differ, **this file wins**.
`../CLAUDE.md` inside the moved text means the monorepo-root `CLAUDE.md`, exactly as it did when
this text lived in `tabmail-ios/CLAUDE.md`.

---

## Audit, Review, and Agent-Supervision Rules

**A1. SEARCH THE PREVIOUS RELEASE FIRST. AUTHOR ONLY IF ITS ARCHITECTURE IS INAPPLICABLE OR NONEXISTENT.** For ANY fix, the first move is `git show <release-tag>:<path>` on the code that **owns** the problem. Authoring is the FALLBACK, not the default. The order is:

1. Find how the shipped release handled this problem. It is proven-adequate — smoke-tested by the owner and real users. That is empirical evidence no on-paper reasoning outranks.
2. If it handled it and the approach still applies ⇒ **restore that behaviour**, keeping any genuine improvement added on top. State explicitly what you kept and why.
3. Author something new ONLY if the shipped architecture is genuinely **inapplicable** (the surrounding design changed such that it cannot work) or **nonexistent** (the shipped release never did this). **Say which, in the plan.**

   **This supersedes the trigger of rule A2**, which fires only after a design has already spiralled — too late. In one session A1 went four for four, and every miss was expensive: a durable compare-and-swap, an outcome enum and a restructured send hold were designed for an Undo-Send defect *the shipped release does not have*; a Gmail draft-resource-id route was built that the shipped app never needed and that is still in the tree, unchanged, simply never reached; a read-state restoration was reported as "no undo path ever did this" because HEAD was searched instead of the release, when the release does it via a full-row save with a comment saying so; and a notification-action principle was re-derived when the shipped enum's own documentation states it outright.

   **The tell that you skipped this step:** you are designing a mechanism, weighing trade-offs, and the design keeps growing. Stop and run the `git show`. A fix grounded in shipped behaviour needs no trade-off analysis, because the trade-off was already decided by a release that worked.

   **Applies to plan files too:** every fix plan opens with a "SHIPPED BEHAVIOUR" section quoting the release with file and symbol, before any proposal. A plan without one is not ready to vet.

   **AND THE VET MUST BE TOLD TO CHECK IT INDEPENDENTLY.** Every vet prompt must include: *"Does this solution already exist in the previous release? Check `git show <release-tag>:<path>` yourself. Is the plan's account of shipped behaviour TRUE, is it quoting the function that actually owns the problem, and did the release solve this in a way the plan has not considered?"* An unchecked "SHIPPED BEHAVIOUR" section is an assertion by the author, which is exactly what adversarial review exists to test — and it caught one.

   - **Corollary 1 — quote the function that OWNS the problem**, not an adjacent one that merely mentions the same field. Grounding in the wrong shipped line is worse than not grounding at all, because it carries false authority.
   - **Corollary 2 — quote the SEQUENCE; do not paraphrase the intent.** Both grounding errors made while already following this rule were summaries that read as faithful and were not: "shipped cancelled first" was written when the real property was **unconditionality, not ordering**. A one-line summary of shipped behaviour is a hypothesis; the numbered order of operations is the evidence. Write the steps.
   - **Corollary 3 — the shipped release is a floor, not a ceiling.** Confirm what shipped actually GUARANTEED before citing it as authority; one cited function returned no confirmation, swallowed errors and logged success after a refusal. Restore the property shipped genuinely had; do not inherit its weaknesses or credit it with strengths it lacked.

**A2. WHEN A DESIGN SPIRALS, GO READ THE LAST SHIPPED RELEASE.** If a plan/spec needs repeated adversarial rounds — 3+ vet rounds still returning blockers, or each fix creating the next problem — **both models must stop and independently compare against the previous release tag**, and the vet prompt must say so. A design much more complicated than the shipped code carries a burden of proof: *what defect in the shipped behaviour justifies the complexity?* If nobody can name one, the complexity is speculative. Real case: an undo/drafts redesign consumed 15 vet rounds and escalated to a SQLite C-API enforcement substrate before anyone checked the release — where the mechanism at issue **did not exist at all** and the shipped path simply retired and recreated. State the release-behaviour comparison in the plan itself so the burden of proof is visible to every later reader.

**A3. SPOT COMPENSATING-MECHANISM DEVIATIONS EARLY — BEFORE WRITING THE CODE, NOT AFTER 10K LINES.** **The tell:** a mechanism whose PURPOSE is to restore, re-derive, or undo state that a **sibling path** destroyed eagerly. Every edge case of the destruction becomes an edge case of the restoration. **Ask BEFORE building:** *"what would this cost if the sibling simply didn't do that yet?"* If the honest answer is "this mechanism would not need to exist", the deviation is **the sibling's timing**, not the missing mechanism — fix the timing. The case that produced this rule grew a reservation CAS, a state pair, a derived identity, a five-field snapshot with new columns, tombstones and resource-ownership activation — roughly 10k lines and eight review rounds — to reconstruct a draft the send path had deleted while the send was merely *queued*. **When two halves of one operation disagree about timing, that disagreement IS the bug.** A3 fires at design time; A2 fires after you have already paid.

**A4. THE DIFF REVIEW MUST RUN ON THE EXACT COMMIT CANDIDATE — re-run it after every fix round.** A fix for review findings routinely grows the diff beyond what was reviewed, and the new surface is *unreviewed*. Real case: round 1 reviewed 7 files / +1045; fixing its 3 blockers grew it to 10 files / +1731 **including a brand-new schema migration the gate had never seen**. **Rule:** after each red-first logical round is green, create its own separate signed local commit so unrelated rounds cannot accumulate into an unreviewable pile; review that exact commit/range before counting a clean round. If review produces a fix, commit the fix separately, compare the new range against what the reviewer actually read, and re-run the gate. **Fix rounds are where NEW risk enters, not where risk is only removed.**

**A5. COMMIT BODIES NEED EXECUTIVE SUMMARIES — and one signed commit per green logical round.** The executive-summary requirement itself is the global `../CLAUDE.md` Git & Commit rule 5 (outcome, user-visible or invariant impact, verification performed, accepted limitations/follow-ups); it is not restated here. What is iOS-specific and additional: **exact-diff review runs against those isolated commits or ranges, never against a mixed working-tree pile** (that is A4's mechanism), and history compaction must preserve each logical unit's summary rather than replacing it with a subject-only squash commit.

**A6. DATABASE-PERFORMANCE AUDIT LENS (mandatory).** Every plan, exact-diff review, and full-range review that changes a database **query, transaction, schema, or index** must enumerate this lens and compare against both the parent and the shipped base: mechanically census changed query count and placement; prove bounded cardinality, index coverage with `EXPLAIN QUERY PLAN` **on the current schema**, and realistic row-count sensitivity; inspect N+1/full-scan/hot-path risk; account for async reader/writer transaction hold time and QoS/UI contention; and explicitly justify every migration or index addition. **A round is not CLEAN with a candidate-attributable unjustified hot-path scan, extra per-row query, longer blocking write, or measurable regression.** The round that introduced this lens caught an account-index history scan and an unnecessarily global `ANALYZE` before either reached a commit.

**A7. ASK "INSTANCE OR CLASS?" AND ENUMERATE THE CLASS MECHANICALLY** before fixing a named site. A defect confirmed at one call site is a lead, not a scope. Every audit-found bug also gets a test that proves the violated **system property** red on pre-fix behaviour (global Testing rule 12).

**A8. HARD CAP: at most FIVE plan-vet rounds before implementation.** One round = one frozen plan candidate submitted for independent review; parallel reviewers on that same exact candidate count as **one** round, not several. After the fifth round returns, freeze the plan permanently: fold every confirmed concrete finding into the implementation checklist, then implement with red-first invariant tests. Do not create a sixth plan version or request another plan-only vet. Resolve later uncertainty against actual code, failing tests, the shipped-release sequence, and exact-diff review — where findings are concrete and executable rather than another hypothetical-plan loop.

**A9. ROLE AND DELEGATION ROUTING LIVES ONLY AT THE ROOT.** Follow [`../../../../Companion/Rules/Active/model-tier-and-agent-role-routing.md`](../../../../Companion/Rules/Active/model-tier-and-agent-role-routing.md) for every session. Nothing in this subtree selects the main-loop owner, model, effort, implementer, executor, reviewer, or whether to delegate.

   **The iOS-only constraint:** signing configuration stays local and must never be exposed to an external reviewer. Builds run in an authorized checkout. A worker without access to that environment cannot claim a build or test result.

   The root routing decides any delegated implementer's tier. Independently of tier, a method-level `-only-testing` filter that selects ZERO tests is a **FALSE GREEN** and cannot satisfy red-proof or verification.

   **Supervising means verifying, not trusting.** Read the landed code, not just the agent's report.

**A10. SUPERSEDED FOR AGENT ROUTING.** The root routing owns whether and how work is delegated. The durable iOS evidence is only that one historical child grew from 192k → 932k tokens and wedged; use that observation when applying the root delegation-cost test.

**A11. STALL DISCIPLINE — check agents every turn, and make agents check themselves.** Subagent stalls have been the single largest time sink in this repo's long sessions (three in one session; one went 76 minutes unnoticed). **Coordinator side — verify liveness EVERY turn while work is in flight**; do not wait for a completion notification to discover a stall. Check the transcript's mtime (silence beyond ~10 min with no build running = wedged), whether a build process is actually running, and the last completed build marker. An agent that is ACTIVE but making no tool calls is **wedged, not finished**. On any suspected stall: run the inversion sweep immediately (a mid-red-proof stall strands deliberately-sabotaged code that COMPILES), establish the tree's build state yourself rather than assuming, and nudge with an explicit poll-your-marker instruction. **Agent side — every implementation brief MUST include a self-stall clause:** never end your turn waiting for a build notification; poll your marker file in successive calls; if two consecutive polls show no progress, report that explicitly instead of going silent; and before ending any turn, state what is DONE / IN PROGRESS / NOT STARTED. A partial honest report is far more useful than silence.


**A12. WHEN REPEATED ATTEMPTS AREN'T CONVERGING, ASK THE REVIEWER TO AUTHOR THE ARTIFACT — THEN THE COORDINATOR VERIFIES IT.** The default is the opposite: the reviewer gives **findings**, and the coordinator **re-authors**. That friction is a FEATURE, not a cost — re-authoring forces the coordinator to re-think the problem instead of transcribing a conclusion, which is where recognising that an enumerated fix needs to become a closure invariant, settling "either/or" design choices, and spotting a defect pattern recurring across layers actually happens. Patch mode short-circuits exactly that, making the coordinator an applier rather than the owner of the design. Always-patch was tried and reversed the same day.

   **Trigger for the swap:** the same artifact has taken ~3+ gate rounds without converging **and** each round's findings are landing on the re-authoring rather than on the underlying design. Symptom: the verdicts keep changing shape (too big → underspecified → wrong premise) instead of shrinking. **Then swap, then swap back.**

   **Audit-FIX work is the standing exception.** For a CONFIRMED finding with a file:line and a failing scenario there is no abstraction worth preserving, translation loss is a measured cost. **The verification burden moves; it does not disappear:** the author may emit a complete unified diff plus tests; the main session verifies every named symbol and premise, applies or repairs the patch directly, builds, red-proofs, and runs the required suite; and a fresh-context reviewer still reviews the result. Authoring or applying a patch never makes the active session its own reviewer.

**A13. NEVER point an external reviewer at secret-bearing files** — `Secrets.xcconfig`, `*.env*`, `*.dev.vars*`, private keys. This is the PRIME DIRECTIVE in the global `../CLAUDE.md` and it overrides every rule above. `tabmail-ios` is a **public** repo, so app-source egress for review is acceptable; the signing config is not app source.

<!-- POST-EXTRACTION AMENDMENT — everything below this marker was added after this file was
     extracted, and is NOT part of the `source_lines 165-224` provenance claim in
     `Companion/Process/amendments-manifest.tsv`. At extraction the file's raw sha256 was
     94f7ee2f9c04979d1bb77d879d69fde5410027a9ff88359618597a42f17a7837; the manifest's hash is
     re-pinned on amendment (that manifest hashes RAW file bytes — verified against `git show HEAD:`
     — unlike `Companion/{Memory,Decisions}/manifest.tsv`, which hash a STRIPPED body and must
     NEVER be re-pinned).
     ⚠️ This block closed with "Everything ABOVE the marker is still byte-identical to the
     extraction" until 2026-08-20. That absolute was FALSE, and the invariant that actually holds
     is narrower: EVERY LINE ORIGINATING IN THE EXTRACTION (revision 115eb85d2, the raw sha256
     above) is byte-identical, wherever in this file it now sits — and nothing more is claimed.
     Post-extraction amendments may be inserted ABOVE this marker as well as below it, so the
     marker's POSITION does not partition extracted content from added content: it marks where the
     appended RULES begin, not the boundary of the provenance claim. Establish any individual
     line's origin by diffing against `git show 115eb85d2:<this file>`, never by which side of the
     marker it falls on. Stated as an invariant on purpose — it stays true as further amendments
     land, above or below, without needing to be restated.
     Sole exception: the extraction's role-assignment blockquote under the section heading (pointing
     at the retired root § "Common Cross-Model Workflow") was reworded on 2026-09-07 and removed at
     the owner's direction on 2026-09-25. Reviewer and role routing live in the root
     `tabmail-review` skill and `model-tier-and-agent-role-routing.md`; the original text stays in
     `git show 115eb85d2:<this file>`. -->

**A14. A REVIEWER THAT REFUSES DID NOT REVIEW — the leg is ABSENT.** A policy refusal is not a finding and not a clean pass: never report it as a security finding, never count the leg as clean, never let it close the gate.

- **Detect it from the output, not the exit status:** a reviewer can exit 0 after refusing, and can refuse after doing real work. Check the report for its `REVIEWED_HEAD:` line and one `ANGLE:` block per assigned angle before reading it as a verdict; a report without them is absent. Have the reviewer return its full report as its final message.
- **Response — reframe once, then wait.** Re-run a single time with defensive framing: a review of the project's own public repository, asking correctness questions about untrusted (network-sourced) input, describing any input class that breaks a stated guarantee without constructing payloads. If it refuses again, the round waits; it is never closed by a refusal. Do not rewrite the review scope to appease it: a scope narrowed to clear a refusal no longer reviews what the gate is buying.
- **Gate mechanics are not defined here.** Run the `tabmail-review` skill; model, effort, role and delegation route through the root [`model-tier-and-agent-role-routing.md`](../../../../Companion/Rules/Active/model-tier-and-agent-role-routing.md). One clean round closes the gate (2026-09-01: the two-consecutive-clean-rounds arithmetic is retired for every model; do not reinstate it).
- **Quota exhaustion is not a refusal and not a verdict:** the round waits for, or moves to, an account with budget.
- **Two lessons from the old detection recipe, for any check:** a rule that keys on a literal string must anchor the match or search a corpus the rule cannot enter (writing the rule down puts the string into what it searches); and a procedure that reports its own success is a claim, not a measurement: verify the artifact exists before writing "this worked" into a recipe.
- **Judge findings on mechanism, never on a severity label.** A reviewer's severity classifications are not reliable (one train returned 8/8 "BLOCKING", 0 of which held), and a reviewer may report the held side of a two-sided invariant as a defect.

The Codex-specific detection and recovery text this rule held until 2026-12-10 is archived in [`../../Archive/Process/codex-review-rules-removed-2026-12-10.md`](../../Archive/Process/codex-review-rules-removed-2026-12-10.md).
<!-- preserved-block-end -->

Note (2026-12-10): `Companion/Process/amendments-manifest.tsv` now pins only the text between the preserved-block
markers above, so the "re-pinned on amendment" sentence inside them no longer applies: an amendment goes below this
file's end marker and needs no re-pin.
