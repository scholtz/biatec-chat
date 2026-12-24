---
id: T-280
title: "Authenticator: refuse what the card cannot show, text rules for the binding message (BCHAT-077, BCHAT-079)"
status: done
priority: P2
epic: "Security"
blocked_by: [T-251]
area: ["apps/biatec_authenticator/lib/approvals/**", "apps/biatec_authenticator/test/approvals/**"]
parallel: no
conflicts_with: [T-281, T-282, T-290]
issue: "#465"
branch: "task/T-280"
owner: "worker-T-280"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-280 · Authenticator: refuse what the card cannot show, text rules for the binding message (BCHAT-077, BCHAT-079)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-077** (#465): Members of a wallet approval that the card cannot show are signed. Effect: When the server adds a safety-relevant member, older apps approve it without a warning.
- **BCHAT-079** (#467): Reading the approval history can overwrite a decision that is being saved. Effect: The local record of a decision can disappear; the server's receipt is unaffected.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Exact-member check for wallet objects; history rewrites and adds through one queue; app side of BCHAT-071.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-281, T-282: they change the same files.

## Acceptance criteria

- [ ] BCHAT-077: TEST-060 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-079: TEST-062 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 21:06 · approve · PR #516 merged into main @ e917f1e (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251
- 2026-12-24 19:37 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-24 20:15 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 21:06 · user · review → done · PR #516 merged into main @ e917f1e (synced by kanban-sync)
