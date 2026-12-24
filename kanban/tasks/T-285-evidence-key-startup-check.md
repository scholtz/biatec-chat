---
id: T-285
title: "Backend: report at start when the evidence key does not match the stored public key (BCHAT-053)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Evidence/Keys/**", "backend/Biatec.Chat.Tests/Evidence/**", "k8s/README.md"]
parallel: no
conflicts_with: [T-276]
issue: "#441"
branch: "task/T-285"
owner: "worker-T-285"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-285 · Backend: report at start when the evidence key does not match the stored public key (BCHAT-053)

## Context

Second half of the fix that audit cycle 2 proposes for BCHAT-053. T-254 (PR #481) stops the deploy from replacing the master keys. If a key changes by
another route, `DbEvidenceKeyStore` still signs under the old key id and the new evidence fails verification without anybody noticing.

## Goal

A mismatch between the derived and the stored public key of the active evidence key is noticed at start, not at the next verification.

## Scope

- In: compare at start; on a mismatch log a critical error and do not sign evidence under that key id; `k8s/README.md`, "Secrets", which describes an earlier design.
- Out: key rotation, KMS custody (BCHAT-014).

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-276: they change the same files.

## Acceptance criteria

- [ ] Test: a changed master key is reported at start, and no evidence entry is signed under the old key id.
- [ ] Test: an unchanged key and a first start behave as before.

## Verification

`dotnet test backend --filter Evidence`

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 23:20 · approve · PR #495 merged into main @ a8c8d9f (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:49 · coordinator · (new) → backlog · proposed by the worker and the reviewer of T-254; taken by scholtz
- 2026-12-23 16:38 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 17:44 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 23:20 · user · review → done · PR #495 merged into main @ a8c8d9f (synced by kanban-sync)
