---
id: T-282
title: "Authenticator: vault recovery, erasure, clock and secret fields (BCHAT-083, BCHAT-084, BCHAT-085, BCHAT-086)"
status: done
priority: P2
epic: "Security"
blocked_by: [T-251]
area: ["apps/biatec_authenticator/lib/codes/**", "apps/biatec_authenticator/lib/totp/**", "apps/biatec_authenticator/lib/privacy/**", "apps/biatec_authenticator/lib/lock/**", "apps/biatec_authenticator/test/**"]
parallel: no
conflicts_with: [T-249, T-279, T-280, T-281, T-284, T-289, T-290, T-292]
issue: "#471"
branch: "task/T-282"
owner: "worker-T-282"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-25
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
- In, left over from earlier reviews in the same code (#513, #518):
  - Erasing everything also removes the Android "Stay connected" choice (`StayConnectedPrefs`).
  - `VaultPlugin.kt` wipes the decrypted array after replying, and a secret that arrives after the prompt's time limit is wiped too.
  - A vault key made on the "biometrics changed" screen, or while the old weak key is still there, is never used as proof that the enrolled set is unchanged.
  - Tests for: device keys are given up when an install without a key of its own goes on without keys; the way on when the key store stays unclear; one damaged record is skipped; the folder sync after the vault file's rename.
  - An unknown Secure Enclave error is not reported as a damaged vault (`VaultPlugin.swift`).
  - The restore preview counts only accounts that will really be added.
  - The "enroll again" banner does not say that fingerprints changed when the user went on without keys.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-249, T-279, T-280, T-281: they change the same files.

## Acceptance criteria

- [ ] BCHAT-083: TEST-066 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-084: TEST-067 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-085: TEST-068 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-086: TEST-069 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The left-over points under Scope are done, or the PR says why not.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-25 07:13 · approve · PR #519 merged into main @ 72feef8 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251
- 2026-12-25 04:18 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-25 05:57 · coordinator · in-progress → review · PR open, in code review
- 2026-12-25 07:13 · user · review → done · PR #519 merged into main @ 72feef8 (synced by kanban-sync)
