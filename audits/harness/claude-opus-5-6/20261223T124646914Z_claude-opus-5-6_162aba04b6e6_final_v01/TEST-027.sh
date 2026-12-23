#!/usr/bin/env bash
# TEST-027 Authenticator: pinned dependencies, the repository's own source gates, the MASVS matrix check, static analysis and the full test suite. Needs Flutter.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
cd "$ROOT/apps/biatec_authenticator" || exit 1
o=$(flutter pub get --enforce-lockfile 2>&1) || echo "$o" | grep -q "requires symlink support" || fail TEST-027 "the lockfile does not resolve"
o=$(mktemp -d)
flutter analyze --no-pub >"$o/a" 2>&1 & a=$!
flutter test --no-pub >"$o/t" 2>&1 & t=$!
wait $a || { tail -15 "$o/a"; fail TEST-027 "flutter analyze reports problems"; }
wait $t || { grep -E "\[E\]" "$o/t" | head -20; fail TEST-027 "authenticator tests fail"; }
for g in tool/gates.dart tool/matrix_check.dart; do dart run "$g" >"$o/g" 2>&1 || { tail -10 "$o/g"; fail TEST-027 "$g fails"; }; done
pass TEST-027 "$(grep -oE "\+[0-9]+ ~[0-9]+: All tests passed" "$o/t" | tail -1)"
