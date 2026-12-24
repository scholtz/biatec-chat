---
id: T-283
title: "Authenticator for Windows: safe error text and no screen capture (BCHAT-087, BCHAT-091)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["apps/biatec_authenticator/windows/**", ".github/workflows/ci.yml"]
parallel: no
conflicts_with: [T-275, T-277]
issue: "#475"
branch: "task/T-283"
owner: "worker-T-283"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-283 · Authenticator for Windows: safe error text and no screen capture (BCHAT-087, BCHAT-091)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-087** (#475): Windows key-store errors read freed memory for their message. Effect: A garbled message, or a failed enrollment or approval; no route to an unapproved signature.
- **BCHAT-091** (#479): The Windows build does not block screen capture of the secure area. Effect: A recovery code or approval can appear in a recording or a shared screen.

## Goal

The findings above can be retested as fixed.

## Scope

- In: the fixes proposed in the report.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-275, T-277: they change the same files.

## Acceptance criteria

- [ ] BCHAT-087: TEST-070 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-091: TEST-074 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 04:43 · approve · PR #512 merged into main @ 4d93b48 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-24 03:14 · coordinator · blocked → backlog · PR #430 (T-251) changes none of the Windows files, so there is nothing to wait for
- 2026-12-24 03:14 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-24 04:16 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 04:43 · user · review → done · PR #512 merged into main @ 4d93b48 (synced by kanban-sync)
