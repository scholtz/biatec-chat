---
id: T-273
title: "Evidence verifier: escape bundle strings in the output (BCHAT-056)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["packages/evidence-verifier/**"]
parallel: no
conflicts_with: [T-272]
issue: "#444"
branch: "task/T-273"
owner: "worker-T-273"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-273 · Evidence verifier: escape bundle strings in the output (BCHAT-056)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-056** (#444): The evidence verifier prints strings from an untrusted bundle to the terminal unescaped. Effect: A person reading the terminal can be shown a forged "OK" line; the exit code stays correct.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Escape and bound every string from the bundle.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-272: they change the same files.

## Acceptance criteria

- [ ] BCHAT-056: TEST-039 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:29 · approve · PR #488 merged into main @ 3aa834a (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:48 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:10 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:29 · user · review → done · PR #488 merged into main @ 3aa834a (synced by kanban-sync)
