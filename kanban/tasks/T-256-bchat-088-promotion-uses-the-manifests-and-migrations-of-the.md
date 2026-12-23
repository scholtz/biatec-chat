---
id: T-256
title: "Promotion uses the manifests and migrations of the promoted commit (BCHAT-088)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: [".github/workflows/deploy.yml", ".github/workflows/promote-production.yml"]
parallel: no
conflicts_with: [T-254, T-255, T-276]
issue: "#476"
branch: "task/T-256"
owner: "worker-T-256"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-256 · Promotion uses the manifests and migrations of the promoted commit (BCHAT-088)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-088** (#476): Promotion applies manifests and migrations from the dispatched ref, not from the promoted version. Effect: An unverified migration or configuration reaches production.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Resolve the full commit from the image revision label, check that it is on `main`, check out that commit.
- In, found while working on T-257: `promote-production.yml` compares two digest lookups and passes when both fail; require a non-empty digest.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-254, T-255, T-276: they change the same files.

## Acceptance criteria

- [ ] BCHAT-088: TEST-071 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:42 · approve · PR #491 merged into main @ e218305 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:14 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:36 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:42 · user · review → done · PR #491 merged into main @ e218305 (synced by kanban-sync)
