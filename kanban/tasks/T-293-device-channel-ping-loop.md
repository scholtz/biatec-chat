---
id: T-293
title: "Authenticator: device channel and mock server answer each other's pings endlessly"
status: done
priority: P2
epic: "Consent & authenticator"
blocked_by: []
area: ["apps/biatec_authenticator/lib/channel/**", "apps/biatec_authenticator/test/channel/**", "packages/consent-protocol/mock-oidc/**", "apps/biatec_authenticator/lib/enrollment/**", "apps/biatec_authenticator/test/enrollment/**"]
parallel: no
conflicts_with: [T-284, T-290]
issue: "#521"
branch: "task/T-293"
owner: "worker-T-293"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#authenticator-app-flutter"
created: 2026-12-25
updated: 2026-12-25
---

# T-293 · Authenticator: device channel and mock server answer each other's pings endlessly

## Context

Found in the emulator run of T-290, older than that task. See issue #521. Not an audit finding.

## Goal

An idle connection of the device channel costs next to nothing.

## Scope

- In: the points of issue #521.
- In, left over from the review of #522 (`lib/enrollment/oidc_code_flow.dart`, `auth_client.dart`): tests for each endpoint rule (port, https, user info), the
  path in the issuer comparison, the size limit, and that the HTTP client is closed after a sign-in; a server fault during sign-in has its own text that
  says to try again later.
- Out: other behaviour of the device channel.

## Acceptance criteria

- [ ] A test shows that the number of pings stays bounded, and it fails without the fix.
- [ ] The contract tests against the mock server pass.

## Verification

`flutter test` in `apps/biatec_authenticator`, and the tests of `packages/consent-protocol/mock-oidc`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-25 15:39 · approve · PR #524 merged into main @ 278f5e8 (recorded by kanban-sync)

## Activity log

- 2026-12-25 08:30 · coordinator · (new) → backlog · found during T-290
- 2026-12-25 12:20 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-25 13:43 · coordinator · in-progress → review · PR open, in code review
- 2026-12-25 15:39 · user · review → done · PR #524 merged into main @ 278f5e8 (synced by kanban-sync)
