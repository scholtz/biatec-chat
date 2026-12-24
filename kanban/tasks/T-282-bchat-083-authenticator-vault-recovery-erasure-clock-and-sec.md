---
id: T-282
title: "Authenticator: vault recovery, erasure, clock and secret fields (BCHAT-083, BCHAT-084, BCHAT-085, BCHAT-086)"
status: backlog
priority: P2
epic: "Security"
blocked_by: [T-251]
area: ["apps/biatec_authenticator/lib/codes/**", "apps/biatec_authenticator/lib/totp/**", "apps/biatec_authenticator/lib/privacy/**", "apps/biatec_authenticator/lib/lock/**", "apps/biatec_authenticator/test/**"]
parallel: no
conflicts_with: [T-249, T-279, T-280, T-281, T-284, T-289, T-290, T-292]
issue: "#471"
branch: ""
owner: ""
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-282 · Authenticator: vault recovery, erasure, clock and secret fields (BCHAT-083, BCHAT-084, BCHAT-085, BCHAT-086)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-083** (#471): A damaged vault, or a biometric change without a backup, has no way out except erasing the app. Effect: The user must erase the app, including the enrolled device keys.
- **BCHAT-084** (#472): "Erase everything" leaves encrypted backup copies, and the privacy inventory omits them. Effect: The erasure promise is not kept.
- **BCHAT-085** (#473): A clock that ran 2 to 30 days ahead hides all time-based codes after it is corrected. Effect: The user has no codes for up to 28 days.
- **BCHAT-086** (#474): Setup-key and backup-passphrase fields allow keyboard learning on Android. Effect: A keyboard may remember a two-factor secret.

## Goal

The findings above can be retested as fixed.

## Scope

- In: the fixes proposed in the report.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-249, T-279, T-280, T-281: they change the same files.

## Acceptance criteria

- [ ] BCHAT-083: TEST-066 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-084: TEST-067 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-085: TEST-068 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-086: TEST-069 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251
