---
id: T-274
title: "Sidecar image contains only what the sidecar loads (BCHAT-070, BCHAT-044)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["builders/sidecar/**", "docs/security-notes-dependencies.md"]
parallel: no
conflicts_with: [T-277]
issue: "#458"
branch: "task/T-274"
owner: "worker-T-274"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-274 · Sidecar image contains only what the sidecar loads (BCHAT-070, BCHAT-044)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-070** (#458): The sidecar image ships the CLAMM library's documentation tooling, contrary to the dependency note. Effect: Unused vulnerable packages are available inside the pod, and the note is a wrong basis for acceptance.
- **BCHAT-044** (#297, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Bundle or prune, correct the note, use `.npmrc` (ignore-scripts) in the shipped images.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Do not run it at the same time as T-277: both change `docs/cicd.md` and `ci.yml`.

## Acceptance criteria

- [ ] BCHAT-070: TEST-053 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-044: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 17:11 · approve · PR #492 merged into main @ 6bc5871 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:22 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:48 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 17:11 · user · review → done · PR #492 merged into main @ 6bc5871 (synced by kanban-sync)
