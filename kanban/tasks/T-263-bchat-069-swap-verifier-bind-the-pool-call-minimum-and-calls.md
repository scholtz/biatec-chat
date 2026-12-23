---
id: T-263
title: "Swap verifier: bind the pool call, minimum and calls; show the fee (BCHAT-069, BCHAT-003)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Tools/Dex/Swap/**", "backend/Biatec.Chat.Api/Dex/Swap/**", "backend/Biatec.Chat.Tests/Dex/**"]
parallel: no
conflicts_with: [T-261]
issue: "#457"
branch: "task/T-263"
owner: "worker-T-263"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-263 · Swap verifier: bind the pool call, minimum and calls; show the fee (BCHAT-069, BCHAT-003)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-069** (#457): The swap verifier binds neither the pool call, its minimum, nor extra calls (latent). Effect: None today; a swap without protection of the received amount once wired.
- **BCHAT-003** (#256, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Also the rest of BCHAT-003: the swap card shows the fee and the x402 fee gets a unit. The swap tool stays unwired.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-261: they change the same files.

## Acceptance criteria

- [ ] BCHAT-069: TEST-052 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-003: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 17:38 · approve · PR #497 merged into main @ 8ac8a59 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:47 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 17:13 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 17:38 · user · review → done · PR #497 merged into main @ 8ac8a59 (synced by kanban-sync)
