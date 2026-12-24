---
id: T-291
title: "Session profile: an elevation at the wrong moment leaves the old scopes in the cache"
status: backlog
priority: P3
epic: "Security"
blocked_by: []
area: ["backend/Biatec.Chat.Api/Sessions/**"]
parallel: yes
conflicts_with: []
issue: "#514"
branch: ""
owner: ""
taken_by: ""
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-24
updated: 2026-12-24
---

# T-291 · Session profile: an elevation at the wrong moment leaves the old scopes in the cache

## Context

Found through an occasional CI failure on PR #430; the race is described in issue #514. Not an audit finding.

## Goal

After an elevation `GET /session` never shows the scopes from before it.

## Scope

- In: the points of issue #514.
- Out: other caches.

## Acceptance criteria

- [ ] A test that forces the order fails without the fix.
- [ ] `SessionProfileTests` pass 50 times in a row.

## Verification

`dotnet test backend/Biatec.Chat.Tests --filter "FullyQualifiedName~SessionProfile"`

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-24 19:37 · coordinator · (new) → backlog · found through a CI failure on PR #430
