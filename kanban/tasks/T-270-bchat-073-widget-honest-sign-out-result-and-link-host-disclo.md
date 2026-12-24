---
id: T-270
title: "Widget: honest sign-out result and link host disclosure (BCHAT-073, BCHAT-074)"
status: done
priority: P2
epic: "Security"
blocked_by: [T-268]
area: ["packages/chat-widget/src/components/**"]
parallel: no
conflicts_with: [T-269, T-288]
issue: "#461"
branch: "task/T-270"
owner: "worker-T-270"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-270 · Widget: honest sign-out result and link host disclosure (BCHAT-073, BCHAT-074)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-073** (#461): A cancelled sign-out whose session check failed reports "Signed out". Effect: A user on a shared device believes the session has ended.
- **BCHAT-074** (#462): The link host disclosure can be bypassed with a suffix domain. Effect: A misleading link text in a model reply.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Signed out only with an Anonymous session in hand; always show the host unless the label is exactly that host.
- In, from T-285 (PR #495): a text in English and Slovak for the answer 409 `agent_changed` (the agent mode was changed elsewhere meanwhile; show the current mode).
- In, from the review of T-269 (PR #499): Activity logs "Rejected on phone" for an action that was cancelled in another tab.
- In, from the review of PR #495: after a 409 the widget reloads the agent state, and a change of the mode sends only the mode. Today a tab with an old state that tries
  "allow prepare" again also sends `paused:false`, which lifts a pause made in another tab.
- In, from the hand-off of T-269 (PR #499): a card with several steps reads "Completed" as a whole although a later step was denied, expired or failed.
  The whole card says completed only when every step is; otherwise it says which part was done.
- In, from the last review of T-268 (PR #504): when the one session read right after a completed sign-in fails, the chat is reset and the card of a payment whose
  outcome is unknown disappears without a word. Repeat the read a few times; if it still fails, reset, but say that the outcome is not known.
- In: the standalone bundle has 383 bytes left of its 110 kB gzip budget (112,640 bytes). Find savings first; raise the budget only when none are left, and say why.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-269: they change the same files.

## Acceptance criteria

- [ ] BCHAT-073: TEST-056 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-074: TEST-057 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] A regression test for each of the other points under Scope.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 03:00 · approve · PR #509 merged into main @ c748c73 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-24 00:37 · coordinator · note · scope: status of a card with several steps; waits for T-268, which changes the same files
- 2026-12-24 00:37 · kanban-board · backlog → blocked · waiting on: T-268
- 2026-12-24 01:08 · kanban-board · blocked → backlog · blockers done: T-268
- 2026-12-24 01:08 · coordinator · note · scope: the finding of the last review of PR #504, bundle size
- 2026-12-24 01:08 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-24 02:35 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 03:00 · user · review → done · PR #509 merged into main @ c748c73 (synced by kanban-sync)
