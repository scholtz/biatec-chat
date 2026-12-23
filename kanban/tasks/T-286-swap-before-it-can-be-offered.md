---
id: T-286
title: "Swap: what is needed before dex.swap can be offered"
status: backlog
priority: P3
epic: "Security"
blocked_by: [T-263]
area: ["backend/Biatec.Chat.Tools/Dex/Swap/**", "backend/Biatec.Chat.Tests/Dex/Swap/**"]
parallel: yes
conflicts_with: []
issue: "#500"
branch: ""
owner: ""
taken_by: ""
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-286 · Swap: what is needed before dex.swap can be offered

## Context

`dex.swap` exists in the backend but is not offered as a tool. T-263 (PR #497) and its review list what is missing. Nothing here is reachable by users today.

## Goal

A swap can be previewed and confirmed with correct amounts, through a pool or through Biatec Router.

## Scope

- In: a check that reads a call to the Biatec Router contract, including its minimum (until then every router swap is refused).
- In: the Biatec MCP client. `createSwapTransaction` takes `receiveMinimum` and returns `UnsignedTransactions` and `BestProvider`; the chat sends `slippage` and
  reads `transactions` and `quote`.
- In: the estimate uses the pool's 9-decimal base scale; today it mixes in raw asset units, so the minimum is wrong when the decimals of the two assets differ.
- In: a validity window that starts in the future is refused, in the liquidity check too.
- In: the router's quote is compared with an independent price; `AddSwapExecutor` registers what `AddLiquidityBuilder` provides.
- Out: offering the tool to the model.

## Acceptance criteria

- [ ] Each point above has a regression test, among them a pool whose assets have 8 and 6 decimals.
- [ ] The existing swap and liquidity tests pass.

## Verification

`dotnet test backend/Biatec.Chat.Tests --filter "FullyQualifiedName~Dex"`

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-23 17:40 · coordinator · (new) → backlog · found in T-263 and the review of PR #497
- 2026-12-23 17:28 · kanban-board · backlog → blocked · waiting on: T-263
- 2026-12-23 17:38 · kanban-board · blocked → backlog · blockers done: T-263
