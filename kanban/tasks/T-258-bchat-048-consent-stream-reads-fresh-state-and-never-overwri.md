---
id: T-258
title: "Consent stream reads fresh state and never overwrites an ended step (BCHAT-048, BCHAT-057, BCHAT-061, BCHAT-011, BCHAT-038)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Consent/**", "backend/Biatec.Chat.Api/Chat/Confirm/**", "backend/Biatec.Chat.Tests/Consent/**", "backend/Biatec.Chat.Tests/Signing/**"]
parallel: no
conflicts_with: [T-260, T-269]
issue: "#436"
branch: "task/T-258"
owner: "worker-T-258"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-258 · Consent stream reads fresh state and never overwrites an ended step (BCHAT-048, BCHAT-057, BCHAT-061, BCHAT-011, BCHAT-038)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-048** (#436): A second consent follower overwrites a landed action as "expired, nothing was signed". Effect: False final state and false signed evidence; the user is invited to pay again.
- **BCHAT-057** (#445): Pause, analyze-only, x402-off and logout are not seen by an open consent stream before it signs. Effect: An action is signed after the user paused the agent.
- **BCHAT-061** (#449): `slow_down` is honoured for one wait only on a consent stream. Effect: Extra polling of Biatec OIDC.
- **BCHAT-011** (#264, cycle 1): what the retest ledger lists as left.
- **BCHAT-038** (#291, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: One root cause: tracked, stale entities in the stream loop. Conditional updates, evidence only when a row changed, live session and tenant re-read before the claim.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-260, T-269: they change the same files.

## Acceptance criteria

- [ ] BCHAT-048: TEST-031 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-057: TEST-040 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-061: TEST-044 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-011: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] BCHAT-038: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:56 · approve · PR #482 merged into main @ 398be90 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:10 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 15:47 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:56 · user · review → done · PR #482 merged into main @ 398be90 (synced by kanban-sync)
