---
id: T-272
title: "Consent protocol: fee limit, text rules and operation types (BCHAT-049, BCHAT-071, BCHAT-072)"
status: done
priority: P1
epic: "Security"
blocked_by: []
area: ["packages/consent-protocol/**", "docs/required-changes-biatec-oidc.md", "packages/evidence-verifier/**"]
parallel: no
conflicts_with: [T-273]
issue: "#437"
branch: "task/T-272"
owner: "worker-T-272"
taken_by: "scholtz"
source: "PRODUCT-DESCRIPTION.md#threat-model-highlights"
created: 2026-12-23
updated: 2026-12-23
---

# T-272 · Consent protocol: fee limit, text rules and operation types (BCHAT-049, BCHAT-071, BCHAT-072)

## Context

Findings of audit cycle 2, with location, root cause and proposed fix in the
[report](../../audits/reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md) (section with the finding's ID; retest ledger for cycle 1 findings):

- **BCHAT-049** (#437): The consent protocol neither shows, values, limits nor refuses the transaction fee. Effect: A linked client can burn the user's ALGO balance as a fee without the phone.
- **BCHAT-071** (#459): `binding_message` has no text rules, so a client's text can distort the approval card. Effect: A linked client can imitate extra rows on the card.
- **BCHAT-072** (#460): The card does not tell an ordinary application call from an update, delete, close-out or clear. Effect: A linked client can delete or replace a contract the user administers and trusted.

## Goal

The findings above can be retested as fixed.

## Scope

- In: Specification, schemas, mock, vectors and the required-changes document. The app side of BCHAT-071 goes to the authenticator tasks.
- In, found in the review of T-273: the verifier falls back to embedded keys when the `--jwks` file holds only `null` or `0`; duplicate JSON members in a bundle are accepted, the last one wins; `scripts/rp-demo.mjs` prints server strings unescaped.
- Out: other findings. A finding is closed by a retest, not by this task.

## Parallel work

Parallel work possible: **no**. Don't run it at the same time as T-273: they change the same files.

## Acceptance criteria

- [ ] BCHAT-049: TEST-032 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-071: TEST-054 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] BCHAT-072: TEST-055 of the cycle 2 harness passes, and a regression test in the product's own suite covers it.
- [ ] The existing test suites of the changed parts pass.

## Verification

The product's tests for the changed parts, and the harness tests named above:
`BIATEC_ROOT=<checkout> bash audits/harness/claude-opus-5-6/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01/TEST-###.sh`.

## Hand-off

Filled in by the agent when it moves the task to `review`.

## Review

- 2026-12-23 17:20 · approve · PR #493 merged into main @ d3feb83 (recorded by kanban-sync)

## Activity log

- 2026-12-23 15:10 · coordinator · (new) → backlog · created from audit cycle 2; taken by scholtz
- 2026-12-23 16:29 · coordinator · backlog → in-progress · dispatched to worker
- 2026-12-23 16:49 · coordinator · in-progress → review · PR open, in code review
- 2026-12-23 17:20 · user · review → done · PR #493 merged into main @ d3feb83 (synced by kanban-sync)
