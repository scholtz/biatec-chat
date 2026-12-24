# Biatec Chat security risk register

- **Owner of the register:** Biatec Chat CTO / designated security owner
- **Governed by:** [audits/instructions.md](instructions.md), section 12
- **Last updated:** 2026-12-23 (cycle 2, report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01)
- **Classification:** Internal. No secrets, exploit detail or customer data belong here.

This register is the living list of security risks. Audit reports in [`reports/`](reports/) are
point-in-time; this file is current state. Every audit cycle updates it (instructions section 0,
step 9). Entries seeded before the first audit cycle carry the status **Identified, not yet
audited** and their ratings are provisional.

## How to use

- **ID**: `RISK-###`, assigned sequentially, never reused or renumbered. Closed risks stay listed.
- **Rating**: Likelihood (L) and Impact (I) each 1-5; Rating = L x I, banded as
  Critical 20-25, High 12-19, Medium 6-11, Low 1-5. Ratings proposed by the auditor, confirmed
  by the owner. A rating is "provisional" until an audit cycle has tested the control.
- **Status**: `Identified, not yet audited` | `Open` | `Mitigating` | `Mitigated` |
  `Accepted (expires YYYY-MM-DD)` | `Transferred` | `Closed`.
  An expired acceptance reverts to `Open` at the next cycle.
- **Owner**: a named person. "Unassigned" is allowed only until the next CTO review.
- **Audit refs**: finding IDs (`BCHAT-###`) and test IDs (`TEST-###`) from the reports, plus the
  report filename that last touched the entry.
- **Review date**: when the entry must be re-examined even if nothing changed. Default is the
  next audit cycle and at most six months out.

Add a row to the summary table and a detail block below it. Keep both in ID order.

## Summary

| ID | Title | L | I | Rating | Status | Owner | Review by |
| --- | --- | ---: | ---: | --- | --- | --- | --- |
| RISK-001 | Consent protocol (CIBA, step-up, receipts, device enrollment) exists only against the mock OIDC | 4 | 5 | Critical (20, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-002 | No IdP revocation: a stolen refresh token stays valid at Biatec OIDC for up to 30 days | 3 | 4 | High (12, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-003 | Authenticator: keys not validated on devices; approval key not biometric-bound by default | 3 | 5 | High (15) | Open | Unassigned | 2027-01-22 |
| RISK-004 | Evidence anchoring and export only partially integrated; unanchored windows | 3 | 3 | Medium (9, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-005 | Public `sub` instead of pairwise identifiers: erasure cannot unlink retained receipts | 4 | 2 | Medium (8, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-006 | Pending consent slots, rate limits and pauses are per client across all Biatec sites | 2 | 3 | Medium (6, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-007 | Hostile host page JavaScript can drive the widget below phone-approval thresholds | 4 | 4 | High (16, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-008 | Prompt injection through untrusted content (KB, token metadata, on-chain notes, tool results) | 4 | 3 | High (12, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-009 | Spending caps depend on the backend's own price feed and static test-network valuation | 4 | 4 | High (16) | Open | Unassigned | 2027-01-22 |
| RISK-010 | Real OIDC does not honour `requireConsent`: cap becomes a hard stop; submission refused if OIDC signs without a challenge | 4 | 2 | Medium (8, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-011 | "No active device" is known only from the backend's own enrollment record | 3 | 3 | Medium (9, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-012 | Shared Bedrock quota and Redis outage: fail-open cost or abuse exposure under load | 4 | 3 | High (12) | Open | Unassigned | 2027-01-22 |
| RISK-013 | Supply chain: CI workflows, published widget package and container images lack independent provenance assessment | 2 | 5 | Medium (10, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-014 | Vault master key custody when the KMS provider is configured off in the deployment | 2 | 5 | Medium (10, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-015 | Deprecated shared operator key (`legacy`) still accepted by the admin API | 3 | 4 | High (12, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-016 | Sibling dependencies (Biatec OIDC, MCP, CLAMM, algo-safe, smart contracts) are outside audit scope | 3 | 5 | High (15, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-017 | Bearer tokens are not sender-constrained (DPoP is a roadmap item) | 2 | 4 | Medium (8, provisional) | Open | Unassigned | 2027-01-22 |
| RISK-018 | No independent human review or device/live coverage in an AI-run audit cycle | 5 | 3 | High (15) | Open | Unassigned | 2027-01-22 |
| RISK-019 | Builder output: the liquidity pool, network and validator are taken from the sidecar | 3 | 4 | High (12) | Mitigating | Unassigned | 2027-01-22 |
| RISK-020 | Pause and cancel against a running approval (cancel race fixed) | 2 | 3 | Medium (6) | Mitigating | Unassigned | 2027-01-22 |
| RISK-021 | Anonymous abuse: shared rate-limit bucket behind ingress (session creation fixed) | 3 | 2 | Medium (6) | Mitigating | Unassigned | 2027-01-22 |
| RISK-022 | Mock OIDC exposure (fixed; kept for monitoring) | 1 | 4 | Low (4) | Mitigated | Unassigned | 2027-06-23 |
| RISK-023 | Bitcoin and x402 paths offered but unsupported at confirm | 2 | 2 | Low (4) | Mitigated (Bitcoin and x402 are off by default; Bitcoin input values are now checked on chain) | scholtz | 2027-01-20 |
| RISK-024 | Outcome of a payment misreported to the user and in the evidence | 3 | 4 | High (12) | Open | Unassigned | 2027-01-22 |
| RISK-025 | Platform-wide admin access through tenant hosts, and late revocation | 2 | 4 | Medium (8) | Open | Unassigned | 2027-01-22 |
| RISK-026 | Consent protocol does not cover fees, operation type or all text | 2 | 5 | Medium (10) | Open | Unassigned | 2027-01-22 |
| RISK-027 | A deploy can replace the master keys | 2 | 5 | Medium (10) | Open | Unassigned | 2027-01-22 |
| RISK-028 | The authenticator depends on one pinned key; the certificate ends on 2026-12-25 | 3 | 4 | High (12) | Open | Unassigned | 2026-12-24 |

## Details

### RISK-001 Consent protocol exists only against the mock OIDC

- **Category:** External dependency / assurance gap
- **Description:** CIBA backchannel authentication, `authorization_details`, step-up challenges,
  device enrollment, attestation and receipts (OIDC fallback matrix rows 1-4, 21, 22) run only
  against this repository's mock. Against real Biatec OIDC, above-threshold signing is
  unavailable and the authenticator device screens are disabled behind `CONSENT_SETTINGS_API`.
- **Source:** [docs/required-changes-biatec-oidc.md](../docs/required-changes-biatec-oidc.md),
  [docs/threat-model.md](../docs/threat-model.md) "Controls this product deliberately does not own"
- **Current controls / fallback:** Feature stays disabled against real OIDC; mock-only behavior
  gated by configuration.
- **Treatment:** Audit must verify the gate holds against the real service (instructions 7.7),
  and that mock code cannot be enabled in production builds. Re-rate once Biatec OIDC ships.
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2. Every consent result still comes from the mock. The band label was wrong: 20 is Critical by this register's own scale.
- **Audit refs:** BCHAT-033; TEST-019, TEST-028; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-002 No IdP revocation; stolen refresh token valid up to 30 days

- **Category:** Identity / credential lifetime
- **Description:** Biatec OIDC has no revocation endpoint (rows 14, 18). Logout destroys the vault
  entry and parks the token; a refresh token stolen before logout stays usable at the IdP until
  it ages out (30 days).
- **Source:** [docs/security-notes-logout-and-revocation.md](../docs/security-notes-logout-and-revocation.md)
- **Current controls / fallback:** Vault encryption; retry worker ready to revoke once
  `Oidc:Revocation:Url` is configured.
- **Treatment:** Audit the vault read paths (7.1); measure actual residual lifetime; press
  for row 14 and the 8-hour lifetime in Biatec OIDC.
- **Cycle 2 (2026-12-23):** Two more ways found in which a refresh token is dropped without being parked for revocation.
- **Audit refs:** BCHAT-034, 036 (fixed); BCHAT-063, 064 (open); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-003 Authenticator: keys not validated on devices; approval key not biometric-bound by default

- **Category:** Mobile / cryptography
- **Description:** Authenticator keystore and attestation code has not been exercised on signed
  release builds on physical Android and iOS devices; Dart mocks only.
- **Source:** instructions 7.7; architecture and threat documentation
- **Current controls / fallback:** None beyond code review.
- **Treatment:** M6 device testing with a recorded device matrix (7.3). Until then, every
  consent claim is mock-only.
- **Cycle 2 (2026-12-23):** Re-rated from 20 to 15: the platform folders exist and are hardened, and a two-key mode exists. No device has been tested, and two-key mode is off by default for a real Biatec OIDC.
- **Audit refs:** BCHAT-008, 029 (fixed); BCHAT-007, 009, 030, 031, 032 (partially fixed); BCHAT-055, 076, 078 to 087, 091 (open); TEST-020; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-004 Evidence anchoring and export partially integrated

- **Category:** Evidence integrity
- **Description:** Merkle anchoring and export are partially wired; some windows are unanchored
  and both bundle and verification keys may come from the operator.
- **Source:** instructions 7.6 and 7.7
- **Current controls / fallback:** Signed evidence chain; offline verifier.
- **Treatment:** Verify anchors against an independent chain source; identify unanchored windows;
  test verifier on invalid bundles.
- **Cycle 2 (2026-12-23):** The verifier now says that anchors are not checked on chain. They still are not.
- **Audit refs:** BCHAT-022, 023 (fixed); BCHAT-015 (partially fixed); BCHAT-056 (open); TEST-024; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-005 Public `sub`; erasure cannot unlink retained receipts

- **Category:** Privacy
- **Description:** Pairwise subject identifiers per tenant client are missing (row 15). Retained
  receipts keep a public subject, so deletion is payload deletion, not anonymization.
- **Source:** [docs/required-changes-biatec-oidc.md](../docs/required-changes-biatec-oidc.md) row 15
- **Current controls / fallback:** Documented limitation.
- **Treatment:** Test erasure across stores (7.6); obtain legal advice on retention; press for
  pairwise `sub`.
- **Cycle 2 (2026-12-23):** New: signing in as another account takes over the previous user's chat, so that user can no longer erase it.
- **Audit refs:** BCHAT-013 (fixed); BCHAT-065 (open); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-006 Consent slots and pauses shared across Biatec sites

- **Category:** Availability / abuse
- **Description:** Without origin-aware consent requests (row 17), pending slots, rate limits and
  pauses apply per client for all Biatec sites together. One compromised Biatec site can occupy
  the others' slots.
- **Source:** [docs/threat-model.md](../docs/threat-model.md) fallback table
- **Current controls / fallback:** Backend treats HTTP 429 as "try later".
- **Treatment:** Test slot exhaustion from one origin (7.4, 7.3); press for row 17.
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2.
- **Audit refs:** BCHAT-038 (partially fixed); BCHAT-061 (open); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-007 Hostile host page can drive the widget below approval thresholds

- **Category:** Browser boundary
- **Description:** Shadow DOM and the Confirm button do not isolate the widget from host
  JavaScript. A malicious or compromised host site can act as the user up to the phone-approval
  threshold and spending caps.
- **Source:** instructions 7.1; [docs/integration-widget.md](../docs/integration-widget.md)
- **Current controls / fallback:** Server-side caps, phone approval above threshold, origin
  registration.
- **Treatment:** Quantify what a hostile host can do below thresholds (7.1); confirm caps are
  enforced server-side regardless of widget state.
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2. The widget fixes are not in the documented release, see RISK-013.
- **Audit refs:** BCHAT-025, 026, 027 (fixed); BCHAT-028 (partially fixed); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-008 Prompt injection through untrusted content

- **Category:** AI / untrusted input
- **Description:** KB content, token metadata, on-chain notes, host context and tool results reach
  the model. Injected instructions could attempt unauthorized tool calls or data extraction.
- **Source:** [PRODUCT-DESCRIPTION.md](../PRODUCT-DESCRIPTION.md) security invariants; instructions 7.4
- **Current controls / fallback:** Tier and scope gates enforced server-side; untrusted-data
  delimiters and guardrails as defense in depth.
- **Treatment:** Deterministic forbidden-tool-call fixtures plus a versioned adversarial corpus
  (M5), re-run every cycle because model behavior drifts.
- **Cycle 2 (2026-12-23):** The adversarial corpus asked for in cycle 1 has not been built. The model's behaviour is still unmeasured.
- **Audit refs:** BCHAT-074 (open); TEST-021; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-009 Caps depend on the backend's own valuation

- **Category:** Financial business logic
- **Description:** `valuedEur` is the backend's prediction (row 11); Safe and DEX pool calls are
  unknown and always ask (rows 5, 6); test networks use a static price table (row 7). A wrong or
  stale price can under-count spend against the soft cap.
- **Source:** [docs/required-changes-biatec-oidc.md](../docs/required-changes-biatec-oidc.md)
- **Current controls / fallback:** Unknown application calls treated as above threshold.
- **Treatment:** Boundary, stale-price and unknown-asset tests (7.2); review price-feed trust.
- **Cycle 2 (2026-12-23):** Re-rated from 12 to 16: the backend counts every transfer as 0 EUR, so the soft cap does not trigger at all. The limits in Biatec OIDC still apply.
- **Audit refs:** BCHAT-042 (fixed); BCHAT-058 (open); TEST-018; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-010 `requireConsent` not honoured by real OIDC

- **Category:** Availability / consent enforcement
- **Description:** Against real Biatec OIDC the cap is a hard stop for the rest of the window, and
  if OIDC signs without a challenge after `requireConsent` was sent, the backend refuses to
  submit (`consent_not_enforced`). Correct fail-closed behavior, but it must be verified, and it
  degrades the product until row 3 ships.
- **Source:** [docs/required-changes-biatec-oidc.md](../docs/required-changes-biatec-oidc.md) row 3
- **Current controls / fallback:** `Caps:OidcHonoursRequireConsent` default false.
- **Treatment:** Test that submission is refused, not downgraded (7.2); confirm the flag cannot be
  enabled against real OIDC by mistake.
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2; the stage overlay now sets the flag to false explicitly.
- **Audit refs:** BCHAT-058 (related); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-011 "No active device" known only from the backend's own record

- **Category:** Consent enforcement
- **Description:** The reduced per-client daily cap without an active device (row 10) relies on
  the backend's enrollment record or row 20; where neither exists, it relies on OIDC's step-up.
- **Source:** [docs/required-changes-biatec-oidc.md](../docs/required-changes-biatec-oidc.md) row 10
- **Current controls / fallback:** `Caps:NoDevice` enforcement of the 100 EUR cap.
- **Treatment:** Test missing-device paths at every entry point (7.2).
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2. A user without an active device fails closed when a value is unknown.
- **Audit refs:** none open; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-012 Shared Bedrock quota and Redis outage

- **Category:** Resource abuse / availability
- **Description:** The 50 requests/minute Bedrock limit is shared by the whole team; Redis loss may
  cause rate limits, breakers and pending-slot accounting to fail open.
- **Source:** [AGENTS.md](../AGENTS.md); instructions 7.4
- **Current controls / fallback:** Per-tenant and global breakers, throttling with backoff.
- **Treatment:** Approved Redis-outage and multi-replica scenarios; confirm fail-closed for
  security decisions and bounded cost for availability ones.
- **Cycle 2 (2026-12-23):** Re-rated from 9 to 12: an anonymous visitor can avoid being counted in the model budget, and can plant answers for others.
- **Audit refs:** BCHAT-039, 040 (fixed); BCHAT-050, 052, 066 (open); TEST-022; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-013 Supply chain provenance not independently assessed

- **Category:** Supply chain / delivery
- **Description:** GitHub workflows (`ci`, `deploy`, `deploy-stage`, `promote-production`,
  `publish-widget`), the published widget package and container images have not been traced
  source -> build -> artifact -> deployed digest by an independent party.
- **Source:** [docs/cicd.md](../docs/cicd.md); instructions 6.2 check 15 and 7.5
- **Current controls / fallback:** Repository CI as configured.
- **Treatment:** M7 review, SBOM, pinned actions, workflow permissions and fork handling.
- **Cycle 2 (2026-12-23):** Much improved, but image signatures are not enforced by default, a failed npm publish looks successful, and the documented widget version lacks the security fixes.
- **Audit refs:** BCHAT-017, 045 (fixed); BCHAT-016, 018, 019, 020, 021, 044 (partially fixed); BCHAT-043 (not fixed); BCHAT-070, 075, 088, 089, 090 (open); TEST-023; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-014 Vault master key custody without KMS

- **Category:** Cryptography / key management
- **Description:** The optional KMS provider may be configured off in the actual deployment,
  leaving the vault master key in the deployed secret provider.
- **Source:** instructions 7.5
- **Current controls / fallback:** Kubernetes secrets; encryption at rest.
- **Treatment:** Verify the deployed provider, rotation and access path; do not credit a
  configured-off KMS.
- **Cycle 2 (2026-12-23):** The development key provider is now refused in production. The single evidence master key remains.
- **Audit refs:** BCHAT-012 (fixed); BCHAT-014 (partially fixed, needs a sponsor decision); TEST-025; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-015 Deprecated shared operator key still accepted

- **Category:** Administrative access
- **Description:** Named operator keys exist (row 23), but the shared `Onboarding:OperatorKey` is
  still accepted as the deprecated operator `legacy`, weakening attribution of admin actions.
- **Source:** [docs/admin-api.md](../docs/admin-api.md); [docs/required-changes-biatec-oidc.md](../docs/required-changes-biatec-oidc.md) row 23
- **Current controls / fallback:** Signed admin evidence chain records the operator name.
- **Treatment:** Verify in deployment whether the legacy key is set; plan its removal.
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2: the shared key is still accepted when it is set.
- **Audit refs:** none; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-016 Sibling dependencies outside audit scope

- **Category:** Assurance gap
- **Description:** Biatec OIDC, Biatec MCP, BiatecCLAMM, algo-safe and the smart contracts are
  consumed as published packages and public APIs and are not audited by this engagement.
- **Source:** instructions section 4
- **Current controls / fallback:** Malicious-response testing with local doubles; pinned versions.
- **Treatment:** Record the gap in every report; obtain or commission audits of the dependencies;
  test reachability of known advisories.
- **Cycle 2 (2026-12-23):** No supplier has been audited. New npm advisories came in through the CLAMM library.
- **Audit refs:** BCHAT-046 (partially fixed); TEST-003, TEST-004; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-017 Bearer tokens not sender-constrained

- **Category:** Identity
- **Description:** DPoP is a roadmap item. A bearer token extracted from the vault or in transit
  inside the cluster can be replayed by whoever holds it.
- **Source:** [docs/threat-model.md](../docs/threat-model.md) "Out of scope for version 1"
- **Current controls / fallback:** Tokens never leave the backend; vault encryption; TLS.
- **Treatment:** Track; re-rate once RISK-002 and the OIDC changes land.
- **Cycle 2 (2026-12-23):** Confirmed in cycle 2.
- **Audit refs:** none; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-018 AI-run audit cycle lacks independent review and device/live coverage

- **Category:** Audit process
- **Description:** A cycle run by an AI agent (instructions section 0) has no second human
  assessor, no physical devices and no live-model or staging access unless granted. Its results
  are inputs to a human-reviewed cycle, not a release decision on their own.
- **Source:** instructions section 0
- **Current controls / fallback:** Report metadata marks the cycle as AI-run; limitations listed.
- **Treatment:** Schedule a human-reviewed cycle before any release decision; have a human re-run
  the AI-built harness.
- **Cycle 2 (2026-12-23):** Confirmed by cycle 2, which was again run by an AI. The human-reviewed cycle has not taken place.
- **Audit refs:** TEST-017; limitation L1 of both reports; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-019 Builder output: the liquidity pool, network and validator are taken from the sidecar

- **Category:** Financial integrity / builder boundary
- **Description:** Groups from the sidecar are decoded and checked, and fees are capped. The pool they are checked against, the network and the safe validator still come from the sidecar's own answer, so a compromised sidecar can redirect the confirmed amounts of a liquidity action. The swap verifier has wider gaps but is not wired in.
- **Current controls:** OIDC consent threshold and phone approval; every other builder path verifies fields.
- **Treatment:** `LiquidityGroupVerifier`, fee ceilings, program/validator pinning; disable the capabilities by tenant policy until fixed.
- **Cycle 2 (2026-12-23):** Re-rated from 15 to 12: groups are now decoded and checked and fees are capped. The pool is still chosen by the sidecar. **The review date 2026-11-05 passed without a recorded review.**
- **Audit refs:** BCHAT-001, 003, 010 (partially fixed); BCHAT-047, 067, 068, 069 (open); TEST-030, 050, 051, 052; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Mitigating / Unassigned / 2027-01-22

### RISK-020 Pause and cancel against a running approval (cancel race fixed)

- **Category:** Concurrency
- **Description:** A cancel can no longer race an approved consent. An approval that is being followed on an open stream still does not notice a pause, an analyze-only setting, a switched-off x402 or a logout made in another request.
- **Treatment:** atomic step claim in resume, cancel refuses signed steps, re-run pre-sign gates.
- **Cycle 2 (2026-12-23):** Re-rated from 8 to 6: the race is closed. A pause set in another request is still missed. **The review date 2026-11-21 passed without a recorded review.**
- **Audit refs:** BCHAT-002 (fixed); BCHAT-011 (partially fixed); BCHAT-057 (open); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Mitigating / Unassigned / 2027-01-22

### RISK-021 Anonymous abuse: shared rate-limit bucket behind ingress (session creation fixed)

- **Category:** Availability / resource abuse
- **Description:** Session creation is rate limited and both overlays name trusted proxies. All private addresses are trusted, and visitors who arrive through the DEX host still share one per-address bucket.
- **Treatment:** ForwardedHeaders in every overlay, rate limits on session endpoints, global body limit.
- **Cycle 2 (2026-12-23):** Re-rated from 12 to 6: session creation is limited and proxies are configured. Visitors through the DEX host still share one bucket. **The review date 2026-11-21 passed without a recorded review.**
- **Audit refs:** BCHAT-004, 035 (fixed); BCHAT-005 (partially fixed); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Mitigating / Unassigned / 2027-01-22

### RISK-022 Mock OIDC exposure (fixed; kept for monitoring)

- **Category:** Test double / assurance
- **Description:** The mock used to hand out device tokens without a gate. The helpers are now off by default, the mock listens on the local machine only, and it models polling, pending limits and receipt ownership.
- **Treatment:** gate helpers behind `MOCK_TEST_HELPERS`, bind localhost by default, model the missing rules.
- **Cycle 2 (2026-12-23):** Re-rated from 8 to 4: the helpers are off by default, the mock listens on the local machine only and models the missing rules. **The review date 2026-11-21 passed without a recorded review.**
- **Audit refs:** BCHAT-006, 024 (fixed); TEST-010; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Mitigated / Unassigned / 2027-06-23

### RISK-023 Bitcoin and x402 paths offered but unsupported at confirm

- **Category:** Functional / financial integrity
- **Description:** Bitcoin transfers are no longer offered by default and their input values are checked on chain. `x402.pay` previews can never be confirmed, because the network name is stored in the wrong form.
- **Treatment:** gate Bitcoin out of the schema until a PSBT signing path exists.
- **Cycle 2 (2026-12-23):** Status and owner in this block now match the summary table. x402 has the same kind of defect: its previews can never be confirmed (BCHAT-062). It is off by default and fails closed.
- **Audit refs:** BCHAT-037, 041 (fixed); BCHAT-062 (open); report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Mitigated / scholtz / 2027-01-20

### RISK-024 Outcome of a payment misreported to the user and in the evidence

- **Category:** Financial integrity / evidence
- **Description:** After a dropped connection, or with two followers of one approval, an action that landed can be shown as failed or recorded as "expired, nothing was signed". The user may pay again.
- **Current controls:** A new payment needs its own confirmation; the chain is the truth.
- **Treatment:** Report the stored outcome, never overwrite an ended step, show "unknown" when the outcome is unknown.
- **Audit refs:** BCHAT-048, 059, 060, 073; TEST-031, 042, 043, 056; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-025 Platform-wide admin access through tenant hosts, and late revocation

- **Category:** Administrative access
- **Description:** The dashboard with all tenants' data can be signed into on any tenant's host. Removing an administrator takes effect only when the pods restart.
- **Current controls:** Only Biatec-owned hosts are deployed today; the dashboard is read-only and audited.
- **Treatment:** A list of allowed admin hosts; restart the pods when a secret changes.
- **Audit refs:** BCHAT-051, 054; TEST-034, 037; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-026 Consent protocol does not cover fees, operation type or all text

- **Category:** Consent integrity
- **Description:** What the phone shows and values leaves out the transaction fee and the kind of application call. One text field has no display rules, and unknown members are signed unseen.
- **Current controls:** Fee ceilings in this backend for its own groups; the group hash is signed.
- **Treatment:** Extend the specification, the mock and the app; get the matching change or confirmation from Biatec OIDC.
- **Audit refs:** BCHAT-049, 071, 072, 077; TEST-032, 054, 055, 060; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-027 A deploy can replace the master keys

- **Category:** Operations / key management
- **Description:** Any error while reading the cluster secret is treated as "no key yet", so a new vault or evidence key is generated and applied.
- **Current controls:** Values set as GitHub secrets take precedence; keys are backed up by hand.
- **Treatment:** Generate only when the secret is really absent; check the key at start.
- **Audit refs:** BCHAT-053; TEST-036; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2027-01-22

### RISK-028 The authenticator depends on one pinned key; the certificate ends on 2026-12-25

- **Category:** Availability / operations
- **Description:** The stage build accepts exactly one key and has no backup. If the certificate is renewed with a new key, those builds stop connecting until updated. Production has no pin yet.
- **Current controls:** The procedure for key reuse and backup pins is documented; release builds for phones need two pins.
- **Treatment:** Confirm that the renewal keeps the key; add a backup pin; monitor the expiry.
- **Audit refs:** report section "Executive summary"; no finding, because the server side was not visible; report 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01
- **Status / owner / review:** Open / Unassigned / 2026-12-24

## Change log

| Date | Change | By | Report |
| --- | --- | --- | --- |
| 2026-10-22 | Register created and seeded with 18 entries from documented limitations and the commissioning brief | Ludovit Scholtz (AI-assisted) | none |
| 2026-10-22 | Cycle 1: seeded entries RISK-001 to RISK-017 confirmed in code (status Open); RISK-003 re-rated to Critical 20 (BCHAT-007/008/009); RISK-018 confirmed; added RISK-019 to RISK-023 | Claude Fable 5.1 (AI-run cycle, operator Ludovit Scholtz) | 20261022T084008304Z_claude-fable-5-1_acc0471b1903_final_v01 |
| 2026-12-23 | Cycle 2: all entries reviewed and given audit references; added RISK-024 to RISK-028; re-rated RISK-003, 009, 012, 019, 020, 021, 022; RISK-022 Mitigated; corrected the band of RISK-001 and the RISK-023 block; four review dates (RISK-019 to 022) had passed; nothing accepted or closed | Claude Opus 5.6 (AI-run cycle, operator Ludovit Scholtz) | 20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01 |
