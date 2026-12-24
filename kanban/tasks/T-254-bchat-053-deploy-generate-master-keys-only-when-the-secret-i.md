---
id: T-254
title: "Deploy: generate master keys only when the secret is really absent (BCHAT-053)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: [".github/workflows/deploy.yml", "infra/ci/**"]
parallel: no
conflicts_with: [T-255, T-256, T-276]
issue: "#441"
branch: "task/T-254"
owner: "worker-T-254"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-254 · Deploy: generate master keys only when the secret is really absent (BCHAT-053)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-053** (#441): A failed read of the cluster secret makes the deploy replace the master keys. Effect: New evidence fails verification, users are signed out, the old evidence key is lost unless backed up.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Generate only on NotFound; any other error stops the deploy. Test the committed step against a stub `kubectl`.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-255, T-256, T-276: they change the same files.

## Acceptance criteria

- [ ] BCHAT-053: TEST-036 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 15:49 · approve · PR #481 merged into main @ 89e87b1 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:10 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 15:37 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 15:49 · user · review → done · PR #481 merged into main @ 89e87b1 (synced by kanban-sync)
