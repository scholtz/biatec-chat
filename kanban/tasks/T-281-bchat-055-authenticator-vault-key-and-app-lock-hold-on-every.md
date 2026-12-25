---
id: T-281
title: "Authenticator: vault key and app lock hold on every path (BCHAT-055, BCHAT-080, BCHAT-081, BCHAT-082)"
status: done
priority: P1
epic: "Security"
blocked_by: [T-251]
area: ["apps/biatec_authenticator/android/**", "apps/biatec_authenticator/lib/lock/**", "apps/biatec_authenticator/lib/shell/**", "apps/biatec_authenticator/lib/codes/**", "apps/biatec_authenticator/test/**"]
parallel: no
conflicts_with: [T-249, T-279, T-280, T-282, T-284, T-289, T-290, T-292]
issue: "#443"
branch: "task/T-281"
owner: "worker-T-281"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-25
---

# T-281 · Authenticator: vault key and app lock hold on every path (BCHAT-055, BCHAT-080, BCHAT-081, BCHAT-082)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-055** (#443): On Android 9 and 10 the vault's secret key accepts the phone PIN and survives a new fingerprint. Effect: Someone with the phone and its PIN reads every two-factor secret.
- **BCHAT-080** (#468): A biometric change is noticed only when a stored two-factor secret is read. Effect: A newly added finger opens the history and settings; it cannot approve.
- **BCHAT-081** (#469): The link screen and root dialogs stay above the app lock. Effect: A locked app still shows a service and lets a stranger refuse a link.
- **BCHAT-082** (#470): Setting the clock back defeats the background delay and the idle lock. Effect: The app stays open after its lock delay.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Key invalidated by a new biometric on every supported Android version, biometric canary at unlock, lock above the Navigator, elapsed-time clock.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-249, T-279, T-280, T-282: they change the same files.

## Acceptance criteria

- [ ] BCHAT-055: TEST-038 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-080: TEST-063 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-081: TEST-064 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-082: TEST-065 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-25 04:17 · approve · PR #518 merged into main @ 3e1adb6 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251
- 2026-12-24 21:07 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-25 00:04 · coordinator · in-progress → review · PR open, in code review
- 2026-12-25 04:17 · user · review → done · PR #518 merged into main @ 3e1adb6 (synced by kanban-sync)
