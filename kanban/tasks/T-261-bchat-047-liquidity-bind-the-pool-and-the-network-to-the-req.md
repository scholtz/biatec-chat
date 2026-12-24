---
id: T-261
title: "Liquidity: bind the pool and the network to the request and the chain (BCHAT-047, BCHAT-068, BCHAT-001)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Dex/Liquidity/**", "backend/Biatec.Chat.Tools/Dex/Liquidity/**", "backend/Biatec.Chat.Tools/Safe/Proposals/**", "backend/Biatec.Chat.Tools/X402/**", "backend/Biatec.Chat.Tests/Dex/**", "backend/Biatec.Chat.Tests/Safe/Proposals/**"]
parallel: no
conflicts_with: [T-260, T-263]
issue: "#435"
branch: "task/T-261"
owner: "worker-T-261"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-261 · Liquidity: bind the pool and the network to the request and the chain (BCHAT-047, BCHAT-068, BCHAT-001)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-047** (#435): Liquidity groups are verified against a pool that the sidecar itself chooses. Effect: The confirmed amounts of a deposit or withdrawal go to an attacker's application.
- **BCHAT-068** (#456): Liquidity, safe-proposal and x402 groups are not checked against the requested network. Effect: Bytes for another network reach a preview.
- **BCHAT-001** (#254, cycle 1): what the retest ledger lists as left.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Compare the pool id in both callers, confirm the pool through the own algod, one shared genesis id and hash check for every builder path.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-260, T-263: they change the same files.

## Acceptance criteria

- [ ] BCHAT-047: TEST-030 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-068: TEST-051 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-001: the part listed as left in the retest ledger is fixed, or the hand-off says why this repository cannot fix it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 16:46 · approve · PR #484 merged into main @ 51e261b (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 15:10 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 15:48 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 16:46 · user · review → done · PR #484 merged into main @ 51e261b (synced by kanban-sync)
