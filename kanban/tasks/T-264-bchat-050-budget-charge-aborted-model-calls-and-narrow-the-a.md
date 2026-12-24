---
id: T-264
title: "Budget: charge aborted model calls and narrow the answer cache (BCHAT-050, BCHAT-052)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Budget/**", "backend/Biatec.Chat.Tests/Budget/**"]
parallel: yes
conflicts_with: []
issue: "#438"
branch: "task/T-264"
owner: "worker-T-264"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-264 · Budget: charge aborted model calls and narrow the answer cache (BCHAT-050, BCHAT-052)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-050** (#438): An anonymous visitor can poison the answers other visitors get while the budget breaker is open. Effect: False or phishing text shown to other visitors in the trusted widget.
- **BCHAT-052** (#440): Aborted model calls are never charged to the budget, so they bypass the spend cap. Effect: Anonymous visitors can cause model cost without ever opening the breaker.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Reserve an estimate and settle it; charge in a finally. Cache only a single clean question without host context, keyed on the whole model input.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **yes**. No other unfinished task that could run at the same time changes the same
files.

## Acceptance criteria

- [ ] BCHAT-050: TEST-033 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-052: TEST-035 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:04 · approve · PR #480 merged into main @ 0b49c67 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:10 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 15:42 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:04 · user · review → done · PR #480 merged into main @ 0b49c67 (synced by kanban-sync)
