---
id: T-284
title: "Authenticator: keep working when the server certificate is renewed with a new key (RISK-028)"
status: done
priority: P1
epic: "Consent & authenticator"
blocked_by: []
area: ["apps/biatec_authenticator/lib/security/pinning/**", "apps/biatec_authenticator/test/pinning/**", "apps/biatec_authenticator/android/app/src/main/res/xml/**", "docs/AUTHENTICATOR-PINNING.md", "docs/authenticator-provider-setup.md", "PRODUCT-DESCRIPTION.md"]
parallel: no
conflicts_with: [T-249, T-251, T-281, T-282, T-292, T-293]
issue: "#483"
branch: "task/T-284"
owner: "worker-T-284"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#authenticator-app-flutter"
created: 2026-12-23
updated: 2026-12-25
---

# T-284 · Authenticator: keep working when the server certificate is renewed with a new key (RISK-028)

## Context

The user decided on 2026-12-23: certificates are renewed about monthly and may get a new key; the systems must work with renewed certificates.
Today `lib/security/pinning/` pins the leaf key. Stage was renewed on 2026-11-25 with a new key, so builds with the default pin refuse to connect.

## Goal

A certificate renewal, with or without a new key, needs no app release.

## Scope

- In: trust only a small bundled set of issuing authorities (several, so there is a backup) with full chain, host name and validity checks; no
  system or user-installed authorities; the production host; explicit pins for other providers stay possible; specification, threat model, guide.
- Out: changes to the server or its certificate manager.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-249, T-251, T-281, T-282: they change the same files.

## Acceptance criteria

- [ ] Tests against a local TLS server: a renewed certificate with a new key from a trusted authority connects without an app change.
- [ ] A foreign authority, a wrong host name and an expired certificate are refused before a request is sent.
- [ ] The app connects to the present chain of the stage and production hosts (checked with the chain as a fixture).
- [ ] The guide no longer asks for key reuse, and the specification and threat model describe the new rule.

## Verification

`flutter test test/pinning`, `flutter analyze`, and the hardening test.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-25 12:20 · approve · PR #522 merged into main @ c52d856 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:34 · coordinator · (new) → backlog · from the user's decision on certificate renewal; taken by scholtz
- 2026-12-25 10:10 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-25 10:46 · coordinator · in-progress → review · PR open, in code review
- 2026-12-25 12:20 · user · review → done · PR #522 merged into main @ c52d856 (synced by kanban-sync)
