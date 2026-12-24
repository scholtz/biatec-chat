#!/usr/bin/env bash
# TEST-028 The authenticator's contract tests pass against the repository's own mock OIDC on 127.0.0.1 (a fresh mock per file, side by side).
# CI skips all of them (BCHAT-090). A pass proves nothing about the real Biatec OIDC. Needs Flutter and Node.
# The mock runs with its optional protocol parts on (two keys, JSON groups), as the tests expect; its defaults leave them off.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
o=$(mktemp -d); port=${AUDIT_PORT:-18200}; pids=(); files=()
run() {
  local n; n=$(basename "$1" .dart); local extra=X=1
  case $n in device_proof_test) extra=MOCK_DEVICE_PROOF=1;; *settings*) extra=MOCK_MAX_THRESHOLD_EUR=5000;; esac
  (cd "$ROOT/packages/consent-protocol/mock-oidc" && exec env MOCK_TWO_KEYS=1 MOCK_JSON_GROUPS=1 MOCK_TEST_HELPERS=1 MOCK_MAX_PENDING=1000 HOST=127.0.0.1 PORT="$2" "$extra" node src/server.ts) >"$o/$n.mock" 2>&1 & local mock=$!
  for _ in $(seq 60); do grep -q listening "$o/$n.mock" && break; sleep 0.25; done
  (cd "$ROOT/apps/biatec_authenticator" && flutter test --no-pub --dart-define=MOCK_OIDC_URL="http://127.0.0.1:$2" --dart-define=MOCK_MAX_THRESHOLD_EUR=5000 "$1") >"$o/$n" 2>&1; local rc=$?
  kill $mock 2>/dev/null; return $rc
}
for f in $(cd "$ROOT/apps/biatec_authenticator" && git ls-files 'test/**/mock_oidc*_contract_test.dart' test/security/device_proof_test.dart); do
  port=$((port+1)); files+=("$f"); run "$f" $port & pids+=($!)
  sleep 2 # Flutter launches that start together race in its own start-up ("Could not determine engine revision")
done
bad=0
for i in "${!files[@]}"; do
  n=$(basename "${files[$i]}" .dart)
  if wait "${pids[$i]}" && grep -q "All tests passed" "$o/$n"; then echo "ok   ${files[$i]} $(grep -oE "\+[0-9]+: All tests passed" "$o/$n")"; else bad=1; echo "FAIL ${files[$i]}"; grep -E "\[E\]|Expected|Actual" "$o/$n" | head -6; fi
done
[ $bad = 0 ] || fail TEST-028 "a contract test fails against the mock"
pass TEST-028 "all ${#files[@]} contract test files pass against the local mock"
