---
id: T-287
title: "Evidence: the final outcome of every submitted action is recorded"
status: backlog
priority: P2
epic: "Security"
blocked_by: [T-268, T-269]
area: ["backend/Biatec.Chat.Api/Chat/Confirm/**", "backend/Biatec.Chat.Core/Previews/**", "backend/Biatec.Chat.Api/Evidence/**", "packages/chat-protocol/**"]
parallel: yes
conflicts_with: []
issue: "#505"
branch: ""
owner: ""
taken_by: ""
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-287 · Evidence: the final outcome of every submitted action is recorded

## Context

Found in the reviews of PR #482, #499 and #504. The specification (Evidence Record) asks for every submitted transaction ID, confirmation round and final on-chain
status. Today the final status is written only by the confirm request that is still running, or by `/reconcile` of the same session.

## Goal

The evidence of a submitted action ends with its result, also after a logout, an expired session or an account switch.

## Scope

- In: a background job that looks up submitted steps on chain and records landed or expired, once, on one replica at a time.
- In: a landing is recorded once, also when two requests see it at the same time (`MarkStepLandedAsync` is unconditional today).
- In: the end marker of an ended conversation is written.
- In: `packages/chat-protocol/openapi.json` is regenerated, and CI fails when it drifts from the backend.
- Out: signing or submitting anything.

## Acceptance criteria

- [ ] A test for each point above; for the job also a node that does not answer and a step past its last valid round.
- [ ] The existing evidence, confirm and consent tests pass.

## Verification

`dotnet test backend/Biatec.Chat.Tests --filter "FullyQualifiedName~Evidence|FullyQualifiedName~Signing|FullyQualifiedName~Consent"`

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-23 23:40 · coordinator · (new) → backlog · found in the reviews of PR #482, #499 and #504
- 2026-12-23 23:20 · kanban-board · backlog → blocked · waiting on: T-268, T-269
- 2026-12-24 01:08 · kanban-board · blocked → backlog · blockers done: T-268, T-269
