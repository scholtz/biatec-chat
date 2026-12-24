---
id: T-278
title: "DEX ingress: TLS block and verified hop to chat (BCHAT-043)"
status: done
priority: P3
epic: "Security"
blocked_by: []
area: ["k8s/stage/dex-beta-ingress.yaml", "k8s/stage/dex-beta-ingress-test/**", "docs/integration-biatec-clamm.md"]
parallel: no
conflicts_with: [T-276]
issue: "#296"
branch: "task/T-278"
owner: "worker-T-278"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-278 · DEX ingress: TLS block and verified hop to chat (BCHAT-043)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-043** (#296, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: See issue #296 for the original finding.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-276: they change the same files.

## Acceptance criteria

- [ ] BCHAT-043: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 23:21 · approve · PR #503 merged into main @ 369824e (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 17:38 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 18:14 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 23:21 · user · review → done · PR #503 merged into main @ 369824e (synced by kanban-sync)
