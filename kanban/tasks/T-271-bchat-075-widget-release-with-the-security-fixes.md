---
id: T-271
title: "Widget: release with the security fixes (BCHAT-075)"
status: backlog
priority: P2
epic: "Security"
blocked_by: [T-269, T-270]
area: ["packages/chat-widget/package.json", "packages/chat-widget/CHANGELOG.md", "docs/integration-widget.md"]
parallel: yes
conflicts_with: []
issue: "#463"
branch: ""
owner: ""
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-24
---

# T-271 · Widget: release with the security fixes (BCHAT-075)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-075** (#463): The documented npm and CDN version of the widget lacks the security fixes. Effect: Sites that embed 0.1.0 still have BCHAT-025, 026 and 028, and do not follow phone approvals at all.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Version and changelog, then the documented snippets. Do this after the other widget tasks.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **yes**. No other unfinished task that could run at the same time changes the same
files.

## Acceptance criteria

- [ ] BCHAT-075: TEST-058 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → blocked · created from audit cycle 2; taken by scholtz
- 2026-12-24 03:00 · kanban-board · blocked → backlog · blockers done: T-269, T-270
