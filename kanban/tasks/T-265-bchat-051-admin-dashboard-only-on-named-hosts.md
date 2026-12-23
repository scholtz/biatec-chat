---
id: T-265
title: "Admin dashboard only on named hosts (BCHAT-051)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Admin/**", "backend/Biatec.Chat.Api/Hosting/**", "backend/Biatec.Chat.Tests/Admin/**", "backend/Biatec.Chat.Tests/Hosting/**", "k8s/stage/backend-config.patch.yaml", "k8s/main/backend-config.patch.yaml"]
parallel: no
conflicts_with: [T-276]
issue: "#439"
branch: "task/T-265"
owner: "worker-T-265"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-265 · Admin dashboard only on named hosts (BCHAT-051)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-051** (#439): The platform-wide admin dashboard accepts sign-in on every tenant's host. Effect: A tenant that controls its DNS can capture an admin session and read every tenant's transcripts.

## Goal

The findings above can be retested as fixed.

## Scope

- In: `Admin:Hosts` list, 404 elsewhere, refuse an admin-purpose callback on other hosts. Consider `/onboarding/operator/**` as well.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-276: they change the same files.

## Acceptance criteria

- [ ] BCHAT-051: TEST-034 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:23 · approve · PR #485 merged into main @ 7b1ef85 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:37 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:06 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:23 · user · review → done · PR #485 merged into main @ 7b1ef85 (synced by kanban-sync)
