---
id: T-275
title: "Dependencies: update vulnerable packages and scan them in CI (BCHAT-046)"
status: done
priority: P3
epic: "Security"
blocked_by: []
area: ["package.json", "pnpm-workspace.yaml", "pnpm-lock.yaml", ".github/workflows/ci.yml"]
parallel: no
conflicts_with: [T-277, T-283]
issue: "#299"
branch: "task/T-275"
owner: "worker-T-275"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-275 · Dependencies: update vulnerable packages and scan them in CI (BCHAT-046)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-046** (#299, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Update hono, @hono/node-server, vue-i18n, vite, ws, parse5 and the overrides; add a CI gate for npm and NuGet with a documented allow-list.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-277, T-283: they change the same files.

## Acceptance criteria

- [ ] BCHAT-046: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 23:26 · approve · PR #501 merged into main @ 4b03b1f (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 17:13 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 17:51 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 23:26 · user · review → done · PR #501 merged into main @ 4b03b1f (synced by kanban-sync)
