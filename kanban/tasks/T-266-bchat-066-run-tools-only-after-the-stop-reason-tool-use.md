---
id: T-266
title: "Run tools only after the stop reason tool_use (BCHAT-066)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Orchestration/**", "backend/Biatec.Chat.Tests/Orchestration/**"]
parallel: yes
conflicts_with: []
issue: "#454"
branch: "task/T-266"
owner: "worker-T-266"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-266 · Run tools only after the stop reason tool_use (BCHAT-066)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-066** (#454): Tools run after a stop reason other than `tool_use`. Effect: A truncated answer can still create a preview; signing still needs the user.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Otherwise store the text without tool calls and end the turn with a clear message.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **yes**. No other unfinished task that could run at the same time changes the same
files.

## Acceptance criteria

- [ ] BCHAT-066: TEST-049 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:32 · approve · PR #489 merged into main @ 62de946 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:48 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:22 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:32 · user · review → done · PR #489 merged into main @ 62de946 (synced by kanban-sync)
