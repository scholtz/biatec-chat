---
id: T-293
title: "Authenticator: device channel and mock server answer each other's pings endlessly"
status: backlog
priority: P2
epic: "Consent & authenticator"
blocked_by: []
area: ["apps/biatec_authenticator/lib/channel/**", "apps/biatec_authenticator/test/channel/**", "packages/consent-protocol/mock-oidc/**"]
parallel: no
conflicts_with: [T-284, T-290, T-292]
issue: "#521"
branch: ""
owner: ""
taken_by: ""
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
- Out: other behaviour of the device channel.

## Acceptance criteria

- [ ] A test shows that the number of pings stays bounded, and it fails without the fix.
- [ ] The contract tests against the mock server pass.

## Verification

`flutter test` in `apps/biatec_authenticator`, and the tests of `packages/consent-protocol/mock-oidc`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-25 08:30 · coordinator · (new) → backlog · found during T-290
