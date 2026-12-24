---
id: T-257
title: "npm publish: a failed publish fails the run (BCHAT-089)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: [".github/workflows/publish-widget.yml"]
parallel: yes
conflicts_with: []
issue: "#477"
branch: "task/T-257"
owner: "worker-T-257"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-257 · npm publish: a failed publish fails the run (BCHAT-089)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-089** (#477): A failed npm publish is reported as success, then tagged and released. Effect: A security release looks shipped while embedders stay on the old version.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Fail on any error in the pipeline and confirm the version on npm before tagging.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **yes**. No other unfinished task that could run at the same time changes the same
files.

## Acceptance criteria

- [ ] BCHAT-089: TEST-072 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:14 · approve · PR #486 merged into main @ b6ae575 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:37 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:05 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:14 · user · review → done · PR #486 merged into main @ b6ae575 (synced by kanban-sync)
