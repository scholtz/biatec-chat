---
id: T-259
title: "x402.pay previews can be confirmed (BCHAT-062)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/X402/**", "backend/Biatec.Chat.Tests/X402/**"]
parallel: no
conflicts_with: [T-260]
issue: "#450"
branch: "task/T-259"
owner: "worker-T-259"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-259 · x402.pay previews can be confirmed (BCHAT-062)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-062** (#450): `x402.pay` previews can never be confirmed. Effect: The feature does not work when enabled; no funds at risk.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Store the network name the confirm step expects; let the tests use the preview of the executor.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-260: they change the same files.

## Acceptance criteria

- [ ] BCHAT-062: TEST-045 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 17:20 · approve · PR #490 merged into main @ a440940 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:04 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:38 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 17:20 · user · review → done · PR #490 merged into main @ a440940 (synced by kanban-sync)
