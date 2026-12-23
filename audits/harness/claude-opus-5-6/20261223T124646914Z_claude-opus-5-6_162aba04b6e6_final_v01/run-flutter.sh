#!/usr/bin/env bash
# Exports the commit under test (AUDIT_REF, default HEAD) to a temporary folder, adds the authenticator reproductions and runs the ones whose
# name contains $1 (default: all AuditC2 tests). The repository itself is never modified. Needs Flutter and Node.
# With PROOF_MODE=1 it runs the enrollment contract test of the commit against a local mock that requires device proofs instead.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${BIATEC_ROOT:-$(git -C "$HERE" rev-parse --show-toplevel)}"
REF=$(git -C "$ROOT" rev-parse --verify "${AUDIT_REF:-HEAD}^{commit}") || exit 99
W="${AUDIT_WORK:-${TMPDIR:-/tmp}}/biatec-audit-c2-app-${REF:0:12}"
A="$W/apps/biatec_authenticator"
if [ ! -f "$W/.ready" ]; then
  mkdir -p "$W" && git -C "$ROOT" archive "$REF" apps/biatec_authenticator packages/consent-protocol/vectors | tar -x -C "$W" || exit 99
  node "$HERE/dart/patch.cjs" "$A" || exit 99
  # On Windows without Developer Mode pub get resolves everything and then exits 1, because it may not create symlinks for plugins; tests do not need
  # them. The package configuration of this fresh folder is written only after the lockfile was resolved, so its presence is the check.
  (cd "$A" && flutter pub get --enforce-lockfile) >"$W/pub.log" 2>&1
  [ -f "$A/.dart_tool/package_config.json" ] || { tail -5 "$W/pub.log"; echo "flutter pub get failed"; exit 99; }
  touch "$W/.ready"
fi
cp "$HERE/dart/audit_c2_test.dart" "$A/test/" || exit 99
cd "$A" || exit 99
if [ "${PROOF_MODE:-}" = 1 ]; then
  port=${AUDIT_PORT:-18190}
  (cd "$ROOT/packages/consent-protocol/mock-oidc" && exec env HOST=127.0.0.1 PORT=$port MOCK_TEST_HELPERS=1 MOCK_DEVICE_PROOF=1 node src/server.ts) >"$W/mock.log" 2>&1 & mock=$!
  trap 'kill $mock 2>/dev/null' EXIT
  for _ in $(seq 40); do curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.5; done
  flutter test --no-pub --dart-define=MOCK_OIDC_URL="http://127.0.0.1:$port" test/enrollment/mock_oidc_contract_test.dart 2>&1
else
  flutter test --no-pub --reporter json test/audit_c2_test.dart test/enrollment/in_app_login_test.dart test/links/deep_link_test.dart --plain-name "AuditC2 ${1:-}" 2>&1 | node "$HERE/dart/report.cjs"
fi
