---
id: T-268
title: "Account switch starts a new conversation (BCHAT-065)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Auth/AuthEndpoints.cs", "backend/Biatec.Chat.Api/Sessions/**", "backend/Biatec.Chat.Tests/Auth/**", "backend/Biatec.Chat.Tests/Sessions/**"]
parallel: no
conflicts_with: [T-267]
issue: "#453"
branch: "task/T-268"
owner: "worker-T-268"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-268 · Account switch starts a new conversation (BCHAT-065)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-065** (#453): Signing in as another account transfers the previous user's conversation and evidence to it. Effect: The first user loses the right to list and erase their own chat.

## Goal

The findings above can be retested as fixed.

## Scope

- In: When the subject differs, the old conversation stays with the first user and their open previews are cancelled.
- In, noticed during T-259 (PR #490): `TokenVault.RefreshAsync` lets a timeout of the token endpoint through as if the caller had cancelled, so a refresh timeout
  during a confirm gives a plain error instead of the "sign-in unavailable" answer. Only a cancellation of the caller's own token may end the request.
- In, noticed during T-267 (PR #498): `Admin/Dashboard/AdminLogin.cs` drops the refresh token it receives without revoking it. Revoke or park it like the other
  sign-ins do, and correct `docs/admin-dashboard.md`.
- In, from the review of PR #490: the filter in `OidcClient.cs` (code exchange and refresh) has the same defect as `TokenVault.RefreshAsync` above.
- In, from the review of PR #498: logout answers 500 and keeps the cookie when PostgreSQL is down (the session lookup is outside the `try`), and a logout request the
  browser aborts midway leaves the cookie, the vault entry and the session until the sweeper runs.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-267: they change the same files.

## Acceptance criteria

- [ ] BCHAT-065: TEST-048 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 01:08 · approve · PR #504 merged into main @ 0f75bca (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 17:59 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 23:07 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 01:08 · user · review → done · PR #504 merged into main @ 0f75bca (synced by kanban-sync)
