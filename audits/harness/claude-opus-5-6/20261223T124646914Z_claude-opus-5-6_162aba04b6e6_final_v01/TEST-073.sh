#!/usr/bin/env bash
# TEST-073 (BCHAT-090) CI must run the authenticator contract tests against the mock, once with device proofs required.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
m=0
for v in MOCK_OIDC_URL MOCK_DEVICE_PROOF; do ggrep -qE "$v" -- .github/workflows || { echo "no workflow sets $v"; m=1; }; done
[ $m = 0 ] || fail TEST-073 "the contract tests are always skipped in CI (BCHAT-090 open)"
pass TEST-073 "CI sets both variables"
