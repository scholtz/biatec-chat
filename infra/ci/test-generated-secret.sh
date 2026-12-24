#!/usr/bin/env bash
# Offline test of the step "Sync biatec-chat-generated" of deploy.yml (BCHAT-053): runs the step exactly as committed against a fake kubectl
# (no cluster). Only a real "does not exist" may generate keys. Needs python3 with PyYAML and openssl. Run: bash infra/ci/test-generated-secret.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY_YML="${DEPLOY_YML:-$ROOT/.github/workflows/deploy.yml}"
TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
mkdir "$TMP/bin"
KEYS="postgres-password redis-password builders-internal-secret vault-master-key evidence-master-key"

python3 - "$DEPLOY_YML" > "$TMP/step.sh" <<'PY' || { echo "FAIL: the step was not found in deploy.yml"; exit 1; }
import re, sys, yaml
steps = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["jobs"]["deploy"]["steps"]
run = [s["run"] for s in steps if s.get("name") == "Sync biatec-chat-generated"]
assert len(run) == 1
sys.stdout.reconfigure(newline="\n")
print(re.sub(r"\$\{\{[^}]*\}\}", "Stage", run[0]))
PY

# The cluster secret is the directory $STORE with one file per key (base64, as in the API); no directory: the secret does not exist.
# The messages are those of kubectl 1.31 against an API server.
cat > "$TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
put() { mkdir -p "$STORE"; for a in "$@"; do case "$a" in --from-literal=*) a="${a#--from-literal=}"; printf '%s' "${a#*=}" | base64 | tr -d '\n' > "$STORE/${a%%=*}" ;; esac; done; }
case "$*" in
  "get secret biatec-chat-generated "*)
    # FAKE_GET_ONLY limits the failure to the reads that ask for this key, like one failed call among several.
    if [ -n "${FAKE_GET:-}" ] && [[ "$*" == *"${FAKE_GET_ONLY:-}"* ]]; then
      case "$FAKE_GET" in
        timeout) echo "Unable to connect to the server: net/http: TLS handshake timeout" >&2; exit 1 ;;
        forbidden) echo 'Error from server (Forbidden): secrets "biatec-chat-generated" is forbidden: User "x" cannot get resource "secrets"' >&2; exit 1 ;;
        generic404) echo 'Error from server (NotFound): the server could not find the requested resource (get secrets biatec-chat-generated)' >&2; exit 1 ;;
        namespace) echo 'Error from server (NotFound): namespaces "ns" not found' >&2; exit 1 ;;
        silent) exit 1 ;;
        empty) exit 0 ;;
        garbage) echo '<html>not the API</html>'; exit 0 ;;
        notfound) echo 'Error from server (NotFound): secrets "biatec-chat-generated" not found' >&2; exit 1 ;;
      esac
    fi
    [ -d "$STORE" ] || { echo 'Error from server (NotFound): secrets "biatec-chat-generated" not found' >&2; exit 1; }
    for out in "$@"; do case "$out" in jsonpath=*) break ;; esac; done
    out="${out#jsonpath=}"; out="${out//'{"\n"}'/$'\n'}"; out="${out//'{.metadata.name}'/biatec-chat-generated}"
    for f in "$STORE"/*; do out="${out//"{.data.${f##*/}}"/"$(cat "$f")"}"; done
    # A key that is not in the secret renders as nothing.
    printf '%s' "$out" | sed 's/{\.data\.[^}]*}//g' ;;
  "create secret generic biatec-chat-generated "*--dry-run=client*)
    for a in "$@"; do case "$a" in --from-literal=*) printf '%s\n' "$a" ;; esac; done ;;
  "create secret generic biatec-chat-generated "*)
    [ ! -d "$STORE" ] || { echo 'error: failed to create secret secrets "biatec-chat-generated" already exists' >&2; exit 1; }
    echo create >> "$WRITES"; put "$@" ;;
  "apply "*)
    echo apply >> "$WRITES"; mapfile -t lines; put "${lines[@]}" ;;
  *) echo "unexpected call of the fake kubectl: $1 $2" >&2; exit 64 ;;
esac
STUB
chmod +x "$TMP/bin/kubectl"
# KUBECONFIG: nothing here may reach a real cluster, whatever the machine is logged in to.
export PATH="$TMP/bin:$PATH" NAMESPACE=ns STORE="$TMP/store" WRITES="$TMP/writes" KUBECONFIG="$TMP/no-kubeconfig"
export POSTGRES_PASSWORD= REDIS_PASSWORD= BUILDERS_INTERNAL_SECRET= VAULT_MASTER_KEY= EVIDENCE_MASTER_KEY=
[ "$(command -v kubectl)" = "$TMP/bin/kubectl" ] || { echo "FAIL: the fake kubectl is not first on PATH"; exit 1; }

fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
VAULT="$(openssl rand -base64 32)"; EVIDENCE="$(openssl rand -base64 33)"
no_secret() { rm -rf "${TMP:?}/store"; }
# full_secret [key to leave out]
full_secret() {
  no_secret; mkdir "$STORE"
  local k v
  for k in $KEYS; do
    case "$k" in vault-master-key) v="$VAULT" ;; evidence-master-key) v="$EVIDENCE" ;; *) v="stored-$k" ;; esac
    [ "$k" = "${1:-}" ] || b64 "$v" > "$STORE/$k"
  done
}
snapshot() { [ ! -d "$STORE" ] || (cd "$STORE" && grep -H '' -- *); }
# step [VAR=value...]: runs the step with those variables; sets rc, before, after and leaked, and leaves the log in $TMP/out.
step() {
  : > "$WRITES"; before="$(snapshot)"
  # GitHub runs a step without `shell:` as bash -e; $OPTS adds pipefail, so the step does not depend on which of the two it gets.
  env "$@" bash $OPTS "$TMP/step.sh" > "$TMP/out" 2>&1; rc=$?
  after="$(snapshot)"
  # No value, plain or base64, in the log, except in the ::add-mask:: commands, which the runner does not print.
  leaked=0
  local f v
  for f in "$STORE"/*; do
    [ -s "$f" ] || continue
    for v in "$(cat "$f")" "$(base64 -d < "$f" 2>/dev/null)"; do
      if [ -n "$v" ] && grep -v '^::add-mask::' "$TMP/out" | grep -qF -- "$v"; then leaked=1; fi
    done
  done
}
stopped() { [ $rc -ne 0 ] && [ ! -s "$WRITES" ] && [ "$before" = "$after" ] && [ $leaked -eq 0 ] && grep -q '^::error::' "$TMP/out"; }
passed() { [ $rc -eq 0 ] && [ -s "$WRITES" ] && [ $leaked -eq 0 ]; }
stored() { base64 -d < "$STORE/$1"; }
# The writes of a first deploy: a create, which cannot replace an existing secret, then the apply that every later deploy repeats.
CREATED=$'create\napply'
from() { grep -c ": from $1\$" "$TMP/out"; }

for OPTS in "-e" "-eo pipefail"; do
  echo "--- bash $OPTS"
  no_secret; step
  first="$after"
  check "first deploy: a secret that does not exist is created with generated keys" \
    'passed && [ "$(cat "$WRITES")" = "$CREATED" ] && [ "$(from generated)" = 5 ] && [ "$(stored vault-master-key | base64 -d | wc -c)" -eq 32 ] && [ "$(stored evidence-master-key | base64 -d | wc -c)" -ge 32 ]'
  masked=1; for k in $KEYS; do grep -qxF "::add-mask::$(cat "$STORE/$k")" "$TMP/out" || masked=0; done
  check "the base64 of every value is masked in the log" '[ $masked = 1 ]'
  step
  check "second deploy: the generated keys are kept" 'passed && [ -n "$first" ] && [ "$after" = "$first" ] && [ "$(from cluster)" = 5 ]'

  for mode in timeout forbidden generic404 namespace silent empty garbage; do
    full_secret; step FAKE_GET=$mode
    check "a read that ends in '$mode' stops the deploy and changes nothing" stopped
    no_secret; step FAKE_GET=$mode
    check "the same without a secret in the cluster ('$mode'): nothing is created" stopped
  done
  full_secret; step FAKE_GET=timeout FAKE_GET_ONLY=evidence-master-key
  check "a failed read of the evidence key alone stops the deploy" stopped
  full_secret; step FAKE_GET=notfound
  check "a wrong NotFound cannot replace an existing secret" '[ $rc -ne 0 ] && [ ! -s "$WRITES" ] && [ "$before" = "$after" ] && [ $leaked -eq 0 ]'

  for k in $KEYS; do
    full_secret "$k"; step
    check "a secret without $k stops the deploy and names the key" 'stopped && grep -q "^::error::.*$k" "$TMP/out"'
  done
  full_secret; : > "$STORE/evidence-master-key"; step
  check "an empty key in the secret stops the deploy" stopped
  full_secret; printf '%s' '!not base64!' > "$STORE/evidence-master-key"; step
  check "an unreadable key in the secret stops the deploy" stopped
  full_secret; b64 "$(openssl rand -base64 16)" > "$STORE/vault-master-key"; step
  check "a stored vault key of the wrong length stops the deploy" stopped

  NEW="$(openssl rand -base64 32)"
  full_secret evidence-master-key; step EVIDENCE_MASTER_KEY="$NEW"
  check "a missing key can be supplied as a GitHub secret; the others are kept" \
    'passed && [ "$(stored evidence-master-key)" = "$NEW" ] && [ "$(stored vault-master-key)" = "$VAULT" ] && [ "$(from cluster)" = 4 ]'
  full_secret; step REDIS_PASSWORD=rotated-value
  check "a GitHub secret rotates its value only" \
    'passed && [ "$(stored redis-password)" = rotated-value ] && [ "$(stored evidence-master-key)" = "$EVIDENCE" ] && [ "$(stored vault-master-key)" = "$VAULT" ]'
  no_secret; step VAULT_MASTER_KEY="$NEW"
  check "first deploy with one GitHub secret: that value is used, the others are generated" \
    'passed && [ "$(cat "$WRITES")" = "$CREATED" ] && [ "$(stored vault-master-key)" = "$NEW" ] && [ "$(from generated)" = 4 ]'
  for start in no_secret full_secret; do
    $start; step FAKE_GET=timeout POSTGRES_PASSWORD=pinned-pg REDIS_PASSWORD=pinned-redis BUILDERS_INTERNAL_SECRET=pinned-builders VAULT_MASTER_KEY="$NEW" EVIDENCE_MASTER_KEY="$NEW"
    check "with all five GitHub secrets the cluster secret is not read ($start)" 'passed && [ "$(from "GitHub secret")" = 5 ] && [ "$(stored evidence-master-key)" = "$NEW" ]'
  done
done
exit $fail
