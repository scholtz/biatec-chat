---
id: T-292
title: "Authenticator for Windows: simultaneous or interrupted writes can lose stored data"
status: done
priority: P2
epic: "Security"
blocked_by: [T-280]
area: ["apps/biatec_authenticator/lib/security/**", "apps/biatec_authenticator/pubspec.yaml", "apps/biatec_authenticator/pubspec.lock"]
parallel: no
conflicts_with: [T-281, T-282, T-284]
issue: "#517"
branch: "task/T-292"
owner: "worker-T-292"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-24
updated: 2026-12-25
---

# T-292 · Authenticator for Windows: simultaneous or interrupted writes can lose stored data

## Context

Found by reading the code during T-280; not reproduced yet. The storage plugin for Windows keeps all values in one file and rewrites it at every write. See
issue #517. Not an audit finding.

## Goal

No write, and no interruption of one, loses a value the app stored.

## Scope

- In: the points of issue #517.
- In, left over from the review of #520 (`phone_eraser.dart`, `biometric_policy.dart`): a repeated erase goes on because the app PIN was deleted only when
  the device cannot ask otherwise; tests that it never does so without a successful wipe, and that a successful Windows Hello check ends that state.
- Out: the vault file of the two-factor codes and the Windows key store.

## Acceptance criteria

- [ ] Tests reproduce both cases and fail without the fix.
- [ ] Values stored by the previous version are still readable on every platform.

## Verification

`flutter test` in `apps/biatec_authenticator`, and the Windows workflow.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-25 15:58 · approve · PR #523 merged into main @ 23bdc9f (recorded by kanban-sync)

## Activity log

- 2026-12-24 20:45 · coordinator · (new) → blocked · found during T-280; waiting on: T-280
- 2026-12-24 21:06 · kanban-board · blocked → backlog · blockers done: T-280
- 2026-12-25 12:20 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-25 13:09 · coordinator · in-progress → review · PR open, in code review
- 2026-12-25 15:58 · user · review → done · PR #523 merged into main @ 23bdc9f (synced by kanban-sync)
