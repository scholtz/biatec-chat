---
id: T-260
title: "Tenant soft cap counts the value of transfers, liquidity and x402 (BCHAT-058)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Tools/Caps/**", "backend/Biatec.Chat.Tools/Wallet/Transfer/**", "backend/Biatec.Chat.Api/Chat/Confirm/**", "backend/Biatec.Chat.Api/Dex/Liquidity/**", "backend/Biatec.Chat.Api/X402/**", "backend/Biatec.Chat.Tests/Caps/**"]
parallel: no
conflicts_with: [T-258, T-259, T-261]
issue: "#446"
branch: "task/T-260"
owner: "worker-T-260"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-260 · Tenant soft cap counts the value of transfers, liquidity and x402 (BCHAT-058)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-058** (#446): The tenant soft cap counts 0 EUR for every transfer, liquidity and x402 action. Effect: The 1500 EUR per hour cap never triggers; the threat model lists it as implemented.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Value previews when they are built with the existing price source. For a value that stays unknown follow the specification; do not turn it silently into 0.
- In, from the review of PR #490: `ConfirmService.SubmitAsync` reads the vault after the step is stored as Submitted. If that read throws, nothing was sent, but the step
  stays Submitted until its last valid round has passed and the confirm answers 500. Read the vault before Submitted is stored.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-258, T-259, T-261: they change the same files.

## Acceptance criteria

- [ ] BCHAT-058: TEST-041 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 23:35 · approve · PR #502 merged into main @ 44a1a9d (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 17:20 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 18:01 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 23:35 · user · review → done · PR #502 merged into main @ 44a1a9d (synced by kanban-sync)
