---
id: T-294
title: "Authenticator: temporary key errors, technical error texts, and Windows decryption on the main thread"
status: backlog
priority: P3
epic: "Security"
blocked_by: []
area: ["apps/biatec_authenticator/**"]
parallel: no
conflicts_with: [T-249]
issue: "#525"
branch: ""
owner: ""
taken_by: ""
source: "PRODUCT-DESCRIPTION.md#authenticator-app-flutter"
created: 2026-12-25
updated: 2026-12-25
---

# T-294 · Authenticator: temporary key errors, technical error texts, and Windows decryption on the main thread

## Context

Left over from the reviews of PR #523 and PR #524. Not audit findings.

## Goal

The app never tells the user to enroll again because of a short disturbance, never shows a technical error text, and
the Windows app stays usable while Windows decrypts.

## Scope

- In: the points of issue #525.
- Out: changes to when keys or the enrollment are deleted.

## Acceptance criteria

- [ ] The three points of issue #525, each with a test that fails without the fix. The iOS part is built on a Mac or
      stays open and is named in the hand-off.

## Verification

`flutter analyze` and `flutter test` in `apps/biatec_authenticator`; the Android instrumented tests on an emulator.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-25 15:59 · coordinator · (new) → backlog · left over from the reviews of PR #523 and PR #524
