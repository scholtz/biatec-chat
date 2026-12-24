---
id: T-288
title: "Erase and mode change are refused when the page shows another session"
status: backlog
priority: P2
epic: "Security"
blocked_by: [T-268]
area: ["backend/Biatec.Chat.Api/Retention/**", "backend/Biatec.Chat.Api/Agent/**", "packages/chat-widget/src/components/chat/**"]
parallel: no
conflicts_with: [T-270]
issue: "#508"
branch: ""
owner: ""
taken_by: ""
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-24
updated: 2026-12-24
---

# T-288 · Erase and mode change are refused when the page shows another session

## Context

Found in the review of PR #504 (BCHAT-065). Tabs share one session cookie. After an account switch another open tab still shows the previous user, and its
requests are answered for the user who is signed in now. The check in the widget (T-268) covers only the tab in which the sign-in ran, and the check and the
action are two requests.

## Goal

An erasure or a mode change made on a page that shows one user never reaches another user's data.

## Scope

- In: `POST /session/erase` and agent mode changes carry the public `sessionId` the page is showing; the backend refuses another one with an error code.
- In: the widget sends it, and on that refusal clears the transcript and says that another account is signed in. Consider the same for sending a message.
- In: a widget that does not send it yet keeps working for a documented time (rolling update).
- In: with a backend older than #509 the widget's fallback for pausing or lowering the agent reads the state and then writes it, so a change from another tab in
  between is overwritten. Remove the fallback once no such backend is deployed.
- Out: synchronising tabs.

## Acceptance criteria

- [ ] Backend tests: matching, different and missing `sessionId`, for both requests.
- [ ] Widget test: a tab opened before the switch cannot erase or change the mode for the new user.
- [ ] The existing session, retention and widget tests pass.

## Verification

`dotnet test backend/Biatec.Chat.Tests --filter "FullyQualifiedName~Session|FullyQualifiedName~Retention"` and `pnpm --filter @biatec/chat-widget test`

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-24 00:20 · coordinator · (new) → backlog · found in the review of PR #504
- 2026-12-24 00:20 · kanban-board · backlog → blocked · waiting on: T-268
- 2026-12-24 01:08 · kanban-board · blocked → backlog · blockers done: T-268
