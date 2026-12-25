---
id: T-290
title: "Authenticator: usability defects found in the emulator run"
status: done
priority: P2
epic: "Security"
blocked_by: [T-251]
area: ["apps/biatec_authenticator/lib/**"]
parallel: no
conflicts_with: [T-280, T-281, T-282, T-293]
issue: "#511"
branch: "task/T-290"
owner: "worker-T-290"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-24
updated: 2026-12-25
---

# T-290 · Authenticator: usability defects found in the emulator run

## Context

Defects seen in the emulator run that are not caused by PR #430 but touch the same files.

## Goal

The points in the issue are fixed.

## Scope

- In: the points listed in issue #511.
- In, left over from the reviews of #518 and #519 (small, same app):
  - Repeating "Erase everything" skips the biometric only when there is nothing left to ask with (`phone_eraser.dart`).
  - After the storage wipe, the oldest accepted version is written back also when a later step fails.
  - Tests for: `_GatedKeys` passes `keepLock` on; the wiped state is set only after a successful wipe; on Windows, a lock key that cannot be deleted after the PIN record was.
  - `test/pinning/pinned_http_test.dart` does not need a live host.
  - The app does not crash when a file provider reports a wrong file size (`file_selector_android`), or the PR says why this has to wait for the plugin.
- Out: audit findings of T-279 to T-283, and translations (T-251).

## Acceptance criteria

- [ ] Each point of the issue is fixed, with a widget test where one can show it.
- [ ] The left-over points under Scope are done, or the PR says why not.
- [ ] The existing tests pass.

## Verification

`flutter test` in `apps/biatec_authenticator`, and a run on an Android emulator against the mock OIDC server.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-25 10:09 · approve · PR #520 merged into main @ 4acb556 (recorded by kanban-sync)

## Activity log

- 2026-12-24 03:14 · coordinator · (new) → blocked · found in the emulator run of 2026-12-23
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251
- 2026-12-25 07:13 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-25 09:09 · coordinator · in-progress → review · PR open, in code review
- 2026-12-25 10:09 · user · review → done · PR #520 merged into main @ 4acb556 (synced by kanban-sync)
