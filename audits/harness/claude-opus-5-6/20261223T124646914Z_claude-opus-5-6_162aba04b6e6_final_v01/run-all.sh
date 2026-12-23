#!/usr/bin/env bash
# Runs every TEST-###.sh and compares each outcome with expected.tsv (recorded at the audited commit). Exit code: the number of deviations.
# A FAIL that was expected is an open finding, not a broken harness. SKIP="TEST-001 TEST-027" leaves tests out (they are then reported as not run).
cd "$(dirname "$0")" || exit 99
HERE=$PWD; export BIATEC_ROOT="${BIATEC_ROOT:-$(git rev-parse --show-toplevel)}"
export AUDIT_CACHE; AUDIT_CACHE=$(mktemp -d)
source <(sed -n '/^nocolor/p' lib.sh)
# The three reproduction suites run once, side by side; then the light tests; then the full product suites, two at a time.
bash run-dotnet.sh >"$AUDIT_CACHE/d" 2>&1 & bash run-flutter.sh >"$AUDIT_CACHE/f" 2>&1 & bash run-widget.sh >"$AUDIT_CACHE/w" 2>&1 & wait
for s in dotnet:d flutter:f widget:w; do nocolor <"$AUDIT_CACHE/${s#*:}" >"$AUDIT_CACHE/${s%:*}.txt"; done
heavy="TEST-001 TEST-002 TEST-027 TEST-028"; dev=0; total=0; O=$AUDIT_CACHE/out; mkdir "$O"
one() { bash "$1.sh" >"$O/$1" 2>&1; }
skip() { case " ${SKIP:-} " in *" $1 "*) return 0;; esac; return 1; }
for t in TEST-*.sh; do t=${t%.sh}; case " $heavy " in *" $t "*) continue;; esac; skip "$t" || one "$t" & while [ "$(jobs -rp | wc -l)" -ge 6 ]; do sleep 0.2; done; done; wait
for pair in "TEST-001 TEST-002" "TEST-027 TEST-028"; do for t in $pair; do skip "$t" || one "$t" & done; wait; done
while IFS=$'\t' read -r t want finding; do
  total=$((total+1)); [ -f "$O/$t" ] || { echo "not run  $t"; continue; }
  got=$(grep -oE "^(PASS|FAIL) $t" "$O/$t" | tail -1 | cut -d' ' -f1)
  if grep -q "did not run" "$O/$t"; then got=BROKEN; fi
  mark="  "; [ "$got" = "$want" ] || { mark="!!"; dev=$((dev+1)); }
  echo "$mark ${got:-NONE} (expected $want) $(grep -E "^(PASS|FAIL) $t" "$O/$t" | tail -1 | cut -d' ' -f2-)"
  [ "$mark" = "!!" ] && sed 's/^/       /' "$O/$t" | tail -12
done <expected.tsv
echo "---"; echo "harness: $total tests, $dev deviation(s) from expected.tsv; details in $O"
exit $dev
