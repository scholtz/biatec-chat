---
id: T-289
title: "Authenticator on Android: saved codes open after a lock, sign-in returns to the app"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["apps/biatec_authenticator/lib/totp/vault/**", "apps/biatec_authenticator/android/app/src/main/AndroidManifest.xml"]
parallel: no
conflicts_with: [T-279, T-281, T-282]
issue: "#510"
branch: "task/T-289"
owner: "worker-T-289"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-24
updated: 2026-12-24
---

# T-289 · Authenticator on Android: saved codes open after a lock, sign-in returns to the app

## Context

Two defects on `main` that make the Android app unusable for its main purposes. Found with the mock OIDC server on an Android 14 emulator.
The owner approved the fix on 2026-12-24.

## Goal

The points in the issue are fixed.

## Scope

- In: the points listed in issue #510.
- Out: audit findings of T-279 to T-283, and translations (T-251).

## Acceptance criteria

- [ ] A saved code opens after a restart and after a lock, and a backup can be made and restored.
- [ ] Sign-in returns to the app and completes, and another app still cannot join its task.
- [ ] Regression tests fail without the fix.

## Verification

`flutter test` in `apps/biatec_authenticator`, and a run on an Android emulator against the mock OIDC server.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 18:34 · approve · PR #513 merged into main @ 2949735 (recorded by kanban-sync)

## Activity log

- 2026-12-24 03:14 · coordinator · (new) → backlog · found in the emulator run of 2026-12-23
- 2026-12-24 15:20 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-24 17:07 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 18:34 · user · review → done · PR #513 merged into main @ 2949735 (synced by kanban-sync)
