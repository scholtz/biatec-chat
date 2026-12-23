---
id: T-277
title: "CI runs the authenticator contract tests (BCHAT-090)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: [".github/workflows/ci.yml", "docs/cicd.md"]
parallel: no
conflicts_with: [T-274, T-275, T-283]
issue: "#478"
branch: "task/T-277"
owner: "worker-T-277"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-277 · CI runs the authenticator contract tests (BCHAT-090)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-090** (#478): CI never runs the authenticator's contract tests. Effect: Breaks between the app and the protocol go unnoticed (BCHAT-076 is one).

## Goal

The findings above can be retested as fixed.

## Scope

- In: Mock with two keys and JSON groups, and a second run with device proofs once BCHAT-076 is fixed.
- In, the rest of BCHAT-044 (#297, found in the review of PR #492): run the offline `infra/aws/test-scripts.sh` in CI, and run the `e2e` suite there
  against the mock, or write down in `docs/cicd.md` why it stays out.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-274, T-275, T-283: they change the same files.

## Acceptance criteria

- [ ] BCHAT-090: TEST-073 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-044: `infra/aws/test-scripts.sh` runs in CI; `e2e` runs in CI or its absence is explained in `docs/cicd.md`.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 00:14 · approve · PR #506 merged into main @ 362618b (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 23:26 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 23:50 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 00:14 · user · review → done · PR #506 merged into main @ 362618b (synced by kanban-sync)
