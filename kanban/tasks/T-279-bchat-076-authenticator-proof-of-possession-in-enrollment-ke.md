---
id: T-279
title: "Authenticator: proof of possession in enrollment, keys removed only on an explicit signal (BCHAT-076, BCHAT-078, BCHAT-030)"
status: done
priority: P2
epic: "Security"
blocked_by: [T-251, T-277]
area: ["apps/biatec_authenticator/lib/enrollment/**", "apps/biatec_authenticator/test/enrollment/**", ".github/workflows/ci.yml"]
parallel: no
conflicts_with: [T-249, T-281, T-282, T-289]
issue: "#464"
branch: "task/T-279"
owner: "worker-T-279"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-279 · Authenticator: proof of possession in enrollment, keys removed only on an explicit signal (BCHAT-076, BCHAT-078, BCHAT-030)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-076** (#464): The enrollment client sends the device token without the proof of possession. Effect: Recovery codes stop working once Biatec OIDC enforces proofs, or a copied token stays enough to read one.
- **BCHAT-078** (#466): Any 401, 403 or 404 makes a waiting device delete its keys and enrollment. Effect: A lost enrollment and a false "cancelled" message.
- **BCHAT-030** (#283, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Contract test in proof mode.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-249, T-281, T-282: they change the same files.

## Acceptance criteria

- [ ] BCHAT-076: TEST-059 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-078: TEST-061 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-030: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The enrollment contract test passes with device proofs required: its client gets a proof signer, and `ENROLLMENT_WITH_PROOF`
      in the CI job `authenticator-contract` (added by T-277) is changed from `not-yet` to `required`.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 20:44 · approve · PR #515 merged into main @ 6c88a88 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-23 23:58 · coordinator · note · added the CI switch of T-277 to the acceptance criteria; also blocked by T-277
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251, T-277
- 2026-12-24 19:37 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-24 20:11 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 20:44 · user · review → done · PR #515 merged into main @ 6c88a88 (synced by kanban-sync)
