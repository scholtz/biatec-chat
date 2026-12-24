#!/usr/bin/env bash
# TEST-002 The package suites are green: consent-protocol, its mock OIDC and conformance kit, evidence-verifier, builder sidecar, widget, admin UI, demo.
# Cycle 1 recorded 5 failing widget tests as the baseline (BCHAT-045); since cycle 2 none may fail.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
o=$(mktemp -d); pids=(); names=()
for p in packages/consent-protocol packages/consent-protocol/mock-oidc packages/consent-protocol/conformance packages/evidence-verifier builders/sidecar packages/chat-widget apps/admin apps/demo; do
  n=${p//\//_}; names+=("$p"); d=$p; c=test; case $p in */conformance) d=${p%/conformance}; c=conformance;; esac
  (cd "$ROOT/$d" && pnpm "$c") >"$o/$n" 2>&1 & pids+=($!)
done
bad=0; i=0
for p in "${pids[@]}"; do
  if wait "$p"; then echo "ok   ${names[$i]}"; else bad=1; echo "FAIL ${names[$i]}"; nocolor <"$o/${names[$i]//\//_}" | tail -12; fi
  i=$((i+1))
done
[ $bad = 0 ] || fail TEST-002 "a package suite failed"
pass TEST-002 "all eight package suites are green"
