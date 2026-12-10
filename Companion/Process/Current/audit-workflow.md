# Audit and review workflow (iOS)

**Status:** Current (rewritten 2026-12-10). The earlier cross-model workflow, where one model coordinated and
implemented while another only reviewed, is retired; its text, with the case studies cited below, is in
[`../../Archive/Process/audit-workflow-cross-model-2026-07-27.md`](../../Archive/Process/audit-workflow-cross-model-2026-07-27.md).

1. **Reviews run through the `tabmail-review` skill**
   ([`../../../../.claude/skills/tabmail-review/SKILL.md`](../../../../.claude/skills/tabmail-review/SKILL.md)).
   - Each round is one fresh-context reviewer. It carries every assigned angle and emits one countable `ANGLE:`
     block per angle; the root routing rule chooses its model and effort, and the skill applies it.
   - One clean round closes the gate; there is no second-model stage.
   - The reviewer only reads; the code it sees already compiles and passes its targeted tests. Red-first proofs and
     mutations run once, after the review is clean.
   - A refusal is an absent leg: retry once with defensive framing, then wait. Quota exhaustion is not a verdict:
     the round waits for, or moves to, an account with budget.
2. **Model, effort, role and delegation are owned only by the root**
   [`model-tier-and-agent-role-routing.md`](../../../../Companion/Rules/Active/model-tier-and-agent-role-routing.md).
   No rule in this file selects an actor, model, effort or implementer.
3. **iOS constraints.**
   - Never expose signing configuration, or any other secret-bearing file, to a reviewer (the root prime
     directive). `tabmail-ios` is public, so app source may be read for review.
   - Builds run in an authorized checkout.
   - The one exact benign App Intents diagnostic is counted and reported; there is no other warning exception.
   - A method-level `-only-testing` filter that selects zero tests is a false green: it never satisfies a red-proof
     or a verification.
4. **Review the exact candidate.** A fix for review findings grows the diff past what was reviewed; once it added a
   schema migration the gate had never seen. Commit each red-first logical round separately and review that exact
   commit or range. Commit a fix separately, compare the new range with what the reviewer read, and re-run the
   angles the fix moved, as the skill decides. The skill closes some fixes with no new round: a coverage-only
   round's test fixes, a compile fix that changes no logic, and a comment-only change (whose public text is still
   checked).
5. **Commit bodies carry an executive summary:** the outcome, the user-visible or invariant impact, the verification,
   and any accepted limitation or follow-up. When compacting local history, keep that per logical unit. DCO sign-off
   and cryptographic signing remain mandatory.
6. **Database-performance lens (mandatory).** Every plan and review that changes a query, transaction, schema or
   index compares against the parent and `v1.6.38`. It must:
   - census the changed queries and where they run;
   - prove bounded cardinality and index coverage (`EXPLAIN QUERY PLAN` on the current schema), and the
     sensitivity to realistic row counts;
   - inspect N+1, full-scan and hot-path risk;
   - account for reader and writer transaction hold time, and for QoS or UI contention;
   - justify every migration or index.
   A round is not clean with a candidate-attributable unjustified hot-path scan, an extra per-row query, a longer
   blocking write, or a measurable regression.
7. **Plans.** Every implementation plan is reviewed before source code is written. There are at most five plan-review
   rounds; after the fifth, freeze the plan, fold every confirmed finding into the checklist, and implement with
   red-first invariant tests. Later uncertainty is resolved against the code, failing tests, the shipped release and
   the exact-diff review.
8. **Findings, not patches, by default.** Ask a reviewer for findings, failing scenarios and recommendations. The
   author then re-authors the artifact: restating forces the author to re-think the design instead of transcribing
   a conclusion. When the same artifact has taken about three rounds without converging, and the findings keep
   changing shape instead of shrinking, ask the reviewer to author the artifact once. Verify every symbol and premise
   it cites before using it, then go back to findings.
9. **Search the previous release first.** For any fix, the first step is `git show <release-tag>:<path>` on the code
   that owns the problem:
   - If the release handled the problem and the approach still applies, restore that behaviour.
   - Author something new only when the shipped architecture is inapplicable or does not exist, and say which.
   - Quote the owning function's sequence of steps, not a summary.
   - Treat the release as a floor, not a ceiling: credit it only with the guarantees it really had.
   - Every plan opens with its shipped-behaviour section, and every plan review is asked to check that section
     against the release independently.
10. **Spot compensating mechanisms before building them.** A mechanism whose purpose is to restore state that a
    sibling path destroyed early is a compensating mechanism. Ask what it would cost if the sibling simply did not
    do that yet. When two halves of one operation disagree about timing, that disagreement is the bug.
