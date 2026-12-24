#!/usr/bin/env bash
# Shared helpers for the audit harness. Source this file; do not run it.
# ROOT is the repository under test: BIATEC_ROOT if set, else the git checkout that contains this folder.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${BIATEC_ROOT:-$(git -C "$HERE" rev-parse --show-toplevel 2>/dev/null)}"
TEST_ID="${TEST_ID:-$(basename "$0" .sh)}"
export BIATEC_ROOT="$ROOT"
pass() { echo "PASS $1: $2"; exit 0; }
fail() { echo "FAIL $1: $2"; exit 1; }
git -C "$ROOT" rev-parse --verify HEAD >/dev/null 2>&1 || fail "$TEST_ID" "ROOT=$ROOT is not a git checkout; set BIATEC_ROOT"
# ggrep: git grep that tells "no match" (1) from an error (abort). Usage: ggrep <args...>
ggrep() { local out rc; out=$(git -C "$ROOT" grep "$@" 2>&1); rc=$?; [ $rc -le 1 ] || { echo "$out" >&2; exit 97; }; printf "%s" "$out"; return $rc; }
nocolor() { sed 's/\x1b\[[0-9;]*m//g'; }
# need: aborts a static check whose subject no longer exists, so that a moved file is never read as "fixed". Usage: need <path> [pattern]
need() {
  [ -f "$ROOT/$1" ] || fail "$TEST_ID" "$1 no longer exists: review the finding by hand"
  [ -z "${2:-}" ] || grep -qE -- "$2" "$ROOT/$1" || fail "$TEST_ID" "$1 no longer contains /$2/: the code moved, review the finding by hand"
}
# The reproductions live in three suites. suite <dotnet|flutter|widget> <selector> prints the suite's output: from AUDIT_CACHE when run-all.sh already ran
# the whole suite there, else by running only the selected test.
suite() {
  if [ -n "${AUDIT_CACHE:-}" ] && [ -f "$AUDIT_CACHE/$1.txt" ]; then cat "$AUDIT_CACHE/$1.txt"; return; fi
  case $1 in
    dotnet) bash "$HERE/run-dotnet.sh" "$2";;
    flutter) bash "$HERE/run-flutter.sh" "$2";;
    widget) bash "$HERE/run-widget.sh" "$2";;
  esac | nocolor
}
# verdict <finding> <meaning> <output> <pattern of a pass> <pattern of a failure>: neither pattern means the reproduction did not run, which says nothing.
verdict() {
  if echo "$3" | grep -qE "$5"; then echo "$3" | grep -E "$5" -A14 | grep -E "Expected|Actual|AssertionError|Assert\.|^expected" | head -4; fail "$TEST_ID" "$2: does not hold ($1 open)"; fi
  if echo "$3" | grep -qE "$4"; then pass "$TEST_ID" "$2 ($1 closed)"; fi
  echo "$3" | tail -8; fail "$TEST_ID" "the reproduction did not run; this says nothing about $1"
}
dotnet_case() { verdict "$1" "$3" "$(suite dotnet "$2")" "^ *Passed .*AuditC2_$2 " "^ *Failed .*AuditC2_$2 "; }
flutter_case() { verdict "$1" "$3" "$(suite flutter "$2")" "\"PASS AuditC2 $2" "\"FAIL AuditC2 $2"; }
widget_case() { verdict "$1" "$3" "$(suite widget "$2")" "✓ .*$2:" "(×|FAIL) .*$2:"; }
consent_case() {
  local out rc; out=$(node "$HERE/js/consent.audit.mjs" "$2" 2>&1); rc=$?
  [ $rc -eq 0 ] && pass "$TEST_ID" "$3 ($1 closed)"
  echo "$out" | grep . | head -3
  [ $rc -eq 1 ] || fail "$TEST_ID" "the reproduction did not run (exit $rc); this says nothing about $1"
  fail "$TEST_ID" "$3: does not hold ($1 open)"
}
proof_case() { local out; out=$(PROOF_MODE=1 bash "$HERE/run-flutter.sh" 2>&1); verdict "$1" "$3" "$out" "\+1: All tests passed" "\-1: Some tests failed"; }
# step <workflow> <step name>: prints the shell text of one workflow step, exactly as committed.
step() { node "$HERE/js/step.cjs" "$ROOT/.github/workflows/$1" "$2"; }
