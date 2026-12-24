---
id: T-269
title: "Widget: an unknown outcome is never shown as failed or \"nothing was signed\" (BCHAT-059, BCHAT-060)"
status: done
priority: P2
epic: "Security"
blocked_by: []
area: ["packages/chat-widget/src/components/chat/**", "packages/chat-widget/src/i18n/**", "backend/Biatec.Chat.Api/Consent/**"]
parallel: no
conflicts_with: [T-258, T-270]
issue: "#447"
branch: "task/T-269"
owner: "worker-T-269"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-269 · Widget: an unknown outcome is never shown as failed or "nothing was signed" (BCHAT-059, BCHAT-060)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-059** (#447): An approved and submitted action is shown as "Failed" when the consent stream drops. Effect: The user is told to ask again and may pay twice.
- **BCHAT-060** (#448): A confirm call whose outcome is unknown is reported as "Nothing was signed". Effect: The user is told that nothing was signed when it may have been.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Backend returns the stored outcome of a step that moved on; the widget reconciles and has a neutral text (English and Slovak).
- In, found in the reviews of T-258 (PR #482, read its response table) and T-266: after `sign_in_required` or `agent_paused` the card must not offer a
  confirm that answers 409; texts for `action_cancelled` and `action_failed`; an `Approved` consent without a result is "outcome unknown", not failed; reconcile
  after `submitted`; the screen-reader announcer reads the error instead of the text when a reply has both.
- In, from review round 3 of PR #482: an `Approved` consent without a result must never tell the user to ask for a fresh preview, also when the browser clock is
  more than 10 s ahead of the server (the last poll then comes before the server reports `submitted`).
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-258, T-270: they change the same files.

## Acceptance criteria

- [ ] BCHAT-059: TEST-042 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-060: TEST-043 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-24 00:36 · approve · PR #499 merged into main @ 6c5453f (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:57 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 17:36 · coordinator · in-progress → review · PR open, in code review
- 2026-12-24 00:36 · user · review → done · PR #499 merged into main @ 6c5453f (synced by kanban-sync)
