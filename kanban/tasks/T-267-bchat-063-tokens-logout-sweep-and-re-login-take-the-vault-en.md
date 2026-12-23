---
id: T-267
title: "Tokens: logout, sweep and re-login take the vault entry atomically (BCHAT-063, BCHAT-064)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Vault/**", "backend/Biatec.Chat.Api/Auth/**", "backend/Biatec.Chat.Api/Sweeper/**", "backend/Biatec.Chat.Tests/Vault/**", "backend/Biatec.Chat.Tests/Auth/**", "backend/Biatec.Chat.Tests/Sweeper/**"]
parallel: no
conflicts_with: [T-268]
issue: "#451"
branch: "task/T-267"
owner: "worker-T-267"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-267 · Tokens: logout, sweep and re-login take the vault entry atomically (BCHAT-063, BCHAT-064)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-063** (#451): Logout or sweep during a token refresh re-creates the vault entry and orphans a live refresh token. Effect: A refresh token outlives sign-out without a revocation record.
- **BCHAT-064** (#452): Signing in again from a signed-in session drops the old refresh token without revoking or parking it. Effect: An untracked refresh token stays valid at the identity provider for up to 30 days.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Locked take-and-delete; refresh must not re-create a deleted entry; revoke or park what was taken.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-268: they change the same files.

## Acceptance criteria

- [ ] BCHAT-063: TEST-046 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-064: TEST-047 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 17:59 · approve · PR #498 merged into main @ 37ab333 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:29 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 17:15 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 17:59 · user · review → done · PR #498 merged into main @ 37ab333 (synced by kanban-sync)
