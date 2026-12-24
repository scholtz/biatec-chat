---
id: T-276
title: "Kubernetes: network policies, token mounts and image signature check (BCHAT-005, BCHAT-015, BCHAT-016, BCHAT-018, BCHAT-021)"
status: done
priority: P3
epic: "Security"
blocked_by: []
area: ["k8s/**", ".github/workflows/deploy.yml", "docs/cicd.md"]
parallel: no
conflicts_with: [T-254, T-255, T-256, T-265, T-278, T-285]
issue: "#258"
branch: "task/T-276"
owner: "worker-T-276"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-276 · Kubernetes: network policies, token mounts and image signature check (BCHAT-005, BCHAT-015, BCHAT-016, BCHAT-018, BCHAT-021)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-005** (#258, cycle 1): what the retest ledger lists as left.
- **BCHAT-015** (#268, cycle 1): what the retest ledger lists as left.
- **BCHAT-016** (#269, cycle 1): what the retest ledger lists as left.
- **BCHAT-018** (#271, cycle 1): what the retest ledger lists as left.
- **BCHAT-021** (#274, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Only what the manifests and workflows can do. Do not break stage: a policy that could cut off a needed connection needs the exact peers documented.
- Note from T-256: steps added to `deploy.yml` also run when an older version is promoted, so they must not assume files that version lacks;
  `infra/ci/test-promotion.sh` finds steps by name and expects exactly one checkout.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-254, T-255, T-256, T-265, T-278: they change the same files.

## Acceptance criteria

- [ ] BCHAT-005: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] BCHAT-015: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] BCHAT-016: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] BCHAT-018: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] BCHAT-021: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 01:03 · approve · PR #507 merged into main @ e6a4db8 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 23:21 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-24 00:08 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 01:03 · user · review → done · PR #507 merged into main @ e6a4db8 (synced by kanban-sync)
