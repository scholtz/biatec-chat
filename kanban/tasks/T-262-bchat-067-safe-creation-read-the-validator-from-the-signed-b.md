---
id: T-262
title: "Safe creation: read the validator from the signed bytes (BCHAT-067, BCHAT-010)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Tools/Safe/Create/**", "backend/Biatec.Chat.Tests/Safe/Create/**"]
parallel: yes
conflicts_with: []
issue: "#455"
branch: "task/T-262"
owner: "worker-T-262"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-262 · Safe creation: read the validator from the signed bytes (BCHAT-067, BCHAT-010)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-067** (#455): The safe validator pin is compared with the sidecar's description, not with the signed bytes. Effect: An operator's pin gives false assurance.
- **BCHAT-010** (#263, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Decode the argument, use it for the pin and the card, refuse a mismatch.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **yes**. No other unfinished task that could run at the same time changes the same
files.

## Acceptance criteria

- [ ] BCHAT-067: TEST-050 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-010: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:14 · approve · PR #487 merged into main @ 2ddd2ba (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:42 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:04 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:14 · user · review → done · PR #487 merged into main @ 2ddd2ba (synced by kanban-sync)
