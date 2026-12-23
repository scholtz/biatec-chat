#!/usr/bin/env bash
# TEST-016 Audit completeness: every tracked file under the security-critical paths has a row in ledger.tsv, except the listed exclusions.
# Meaningful at the audited commit only (AUDIT_REF, default HEAD).
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
git -C "$ROOT" ls-tree -r --name-only "${AUDIT_REF:-HEAD}" -- backend builders packages apps .github scripts k8s infra e2e docker-compose.yml | sort >"${TMPDIR:-/tmp}/audit-files"
tail -n +2 "$HERE/ledger.tsv" | cut -f1 | sort -u >"${TMPDIR:-/tmp}/audit-ledger"
m=$(comm -23 "${TMPDIR:-/tmp}/audit-files" "${TMPDIR:-/tmp}/audit-ledger")
[ -z "$m" ] || { echo "$m" | head -20; fail TEST-016 "files without a ledger row"; }
u=$(tail -n +2 "$HERE/ledger.tsv" | awk -F'\t' '$5!~/^Reviewed/ && $1!~/(\/test\/|Biatec.Chat.Tests\/|Migrations\/|\.css$|\.png$|\.ico$|\.svg$|\/vectors\/|openapi.json$|generated\/|pubspec.lock$)/ {print $1}')
[ -z "$u" ] || { echo "$u"; fail TEST-016 "source files not read in full"; }
pass TEST-016 "$(wc -l <"${TMPDIR:-/tmp}/audit-files") files have a row; every source file outside the documented exclusions was read in full"
