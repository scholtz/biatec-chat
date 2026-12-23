---
id: T-255
title: "Deploy: restart the pods when a secret changes (BCHAT-054)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: [".github/workflows/deploy.yml", "k8s/base/backend.yaml", "docs/cicd.md"]
parallel: no
conflicts_with: [T-254, T-256, T-276]
issue: "#442"
branch: "task/T-255"
owner: "worker-T-255"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-255 · Deploy: restart the pods when a secret changes (BCHAT-054)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-054** (#442): Redeploying after a secret change does not restart the pods, so a removed administrator keeps access. Effect: A removed administrator or a leaked secret stays valid until the next release or restart.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Put a hash of the secrets in a pod-template annotation at render time. Never print the hash input.
- In, found while working on T-257: `deploy.yml`, reading the mounts with `awk | grep ... || true`: an awk failure reads as "no mounts", so the mount checks are skipped silently.
- Note from T-256: steps added to `deploy.yml` also run when an older version is promoted, so they must not assume files that version lacks;
  `infra/ci/test-promotion.sh` finds steps by name and expects exactly one checkout.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-254, T-256, T-276: they change the same files.

## Acceptance criteria

- [ ] BCHAT-054: TEST-037 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 17:36 · approve · PR #496 merged into main @ 8737c4a (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:43 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 17:17 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 17:36 · user · review → done · PR #496 merged into main @ 8737c4a (synced by kanban-sync)
