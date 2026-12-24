---
id: T-290
title: "Authenticator: usability defects found in the emulator run"
status: backlog
priority: P2
epic: "Security"
blocked_by: [T-251]
area: ["apps/biatec_authenticator/lib/**"]
parallel: no
conflicts_with: [T-280, T-281, T-282]
issue: "#511"
branch: ""
owner: ""
taken_by: ""
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-24
updated: 2026-12-24
---

# T-290 · Authenticator: usability defects found in the emulator run

## Context

Defects seen in the emulator run that are not caused by PR #430 but touch the same files.

## Goal

The points in the issue are fixed.

## Scope

- In: the points listed in issue #511.
- Out: audit findings of T-279 to T-283, and translations (T-251).

## Acceptance criteria

- [ ] Each point of the issue is fixed, with a widget test where one can show it.
- [ ] The existing tests pass.

## Verification

`flutter test` in `apps/biatec_authenticator`, and a run on an Android emulator against the mock OIDC server.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-24 03:14 · coordinator · (new) → blocked · found in the emulator run of 2026-12-23
- 2026-12-24 19:37 · kanban-board · blocked → backlog · blockers done: T-251
