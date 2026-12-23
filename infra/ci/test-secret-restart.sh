#!/usr/bin/env bash
# Offline test of the apply step of deploy.yml (BCHAT-054): runs it exactly as committed on copies of the overlays, with the real
# `kubectl kustomize` and yq and a fake cluster. A changed secret must change the pod template of the workloads that read it, and nothing else
# may. Needs kubectl, yq (mikefarah, v4) and python3 with PyYAML. Run: bash infra/ci/test-secret-restart.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY_YML="${DEPLOY_YML:-$ROOT/.github/workflows/deploy.yml}"
TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
mkdir "$TMP/bin" "$TMP/runner"
for t in kubectl yq python3; do command -v "$t" > /dev/null || { echo "FAIL: $t is not installed"; exit 1; }; done

python3 - "$DEPLOY_YML" > "$TMP/step.sh" <<'PY' || { echo "FAIL: the apply step was not found after the steps that write the secrets"; exit 1; }
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["jobs"]["deploy"]["steps"]
at = [i for i, s in enumerate(steps) if s.get("id") == "apply"]
assert len(at) == 1 and "${{" not in steps[at[0]]["run"]
# The versions must be read after the last write, or this deploy would record the ones before it.
assert max(i for i, s in enumerate(steps) if s.get("name", "").startswith("Sync biatec-chat-")) < at[0]
sys.stdout.reconfigure(newline="\n")
print(steps[at[0]]["run"])
PY

# The cluster: $VERSIONS holds "name uid resourceVersion" per secret; what is applied is copied to $APPLIED.
cat > "$TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "kustomize "*) exec "$REAL_KUBECTL" "$@" ;;
  "get secret "*-o=custom-columns=N:.metadata.name,U:.metadata.uid,V:.metadata.resourceVersion)
    shift 2; rc=0
    while [[ "${1:-}" != -* ]]; do
      grep "^$1 " "$VERSIONS" || { echo "Error from server (NotFound): secrets \"$1\" not found" >&2; rc=1; }
      shift
    done
    exit "${FAKE_GET_RC:-$rc}" ;;
  "apply -f "*) cp "$3" "$APPLIED" ;;
  *) echo "unexpected call of the fake kubectl: $*" >&2; exit 64 ;;
esac
STUB
# FAKE_AWK: the awk that filters the mounts fails, as if the runner had run out of memory.
cat > "$TMP/bin/awk" <<'STUB'
#!/usr/bin/env bash
if [ -n "${FAKE_AWK:-}" ] && [[ "$*" == *tolower* ]]; then exit 2; fi
exec "$REAL_AWK" "$@"
STUB
# FAKE_YQ: the read of the digests fails.
cat > "$TMP/bin/yq" <<'STUB'
#!/usr/bin/env bash
if [ -n "${FAKE_YQ:-}" ] && [[ "$*" == *"$FAKE_YQ"* ]]; then exit 1; fi
exec "$REAL_YQ" "$@"
STUB
chmod +x "$TMP/bin/"*
REAL_KUBECTL="$(command -v kubectl)"; REAL_AWK="$(command -v awk)"; REAL_YQ="$(command -v yq)"
export REAL_KUBECTL REAL_AWK REAL_YQ PATH="$TMP/bin:$PATH" KUBECONFIG="$TMP/no-kubeconfig" NAMESPACE=ns TAG=v-test
export VERSIONS="$TMP/versions" APPLIED="$TMP/applied.yaml" RUNNER_TEMP="$TMP/runner" GITHUB_OUTPUT="$TMP/output"
[ "$(command -v kubectl)" = "$TMP/bin/kubectl" ] || { echo "FAIL: the fake kubectl is not first on PATH"; exit 1; }

fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; sed 's/^/    /' "$TMP/out"; fail=1; fi; }
# versions <generated> <secrets> <aws>
versions() { printf '%s\n' "biatec-chat-generated uid-g $1" "biatec-chat-secrets uid-s $2" "biatec-chat-aws uid-a $3" > "$VERSIONS"; }
# deploy [VAR=value...]: runs the step on a fresh copy of the overlays; sets rc, the log is $TMP/out. $EDIT changes the copy first.
deploy() {
  rm -rf "${TMP:?}/work" "$APPLIED" "$RUNNER_TEMP"; mkdir "$TMP/work" "$RUNNER_TEMP"; cp -r "$ROOT/k8s" "$TMP/work/k8s"; : > "$GITHUB_OUTPUT"
  [ -z "${EDIT:-}" ] || (cd "$TMP/work" && eval "$EDIT") || { echo "FAIL: the edit '$EDIT'"; fail=1; }
  (cd "$TMP/work" && env OVERLAY="k8s/$O" "$@" bash $OPTS "$TMP/step.sh") > "$TMP/out" 2>&1; rc=$?
}
# The workloads whose pod template differs between the previous applied file ($TMP/before.yaml) and this one, on one line.
restarted() {
  python3 - "$TMP/before.yaml" "$APPLIED" <<'PY'
import sys, yaml
a, b = ({d["metadata"]["name"]: d["spec"]["template"] for d in yaml.safe_load_all(open(f, encoding="utf-8")) if d and "template" in d.get("spec", {})} for f in sys.argv[1:])
print(" ".join(sorted(n.removeprefix("biatec-chat-") for n in a.keys() | b.keys() if a.get(n) != b.get(n))))
PY
}
keep() { cp "$APPLIED" "$TMP/before.yaml"; }
# Without the annotation the applied file is what kustomize renders: the step must not change anything else.
only_annotated() {
  "$REAL_KUBECTL" kustomize "$TMP/work/k8s/$O" > "$TMP/plain.yaml" && python3 - "$TMP/plain.yaml" "$APPLIED" <<'PY'
import sys, yaml
plain, applied = ([d for d in yaml.safe_load_all(open(f, encoding="utf-8")) if d] for f in sys.argv[1:])
annotated = set()
for d in applied:
    meta = d.get("spec", {}).get("template", {}).get("metadata", {}) if d["kind"] in ("Deployment", "StatefulSet") else {}
    if meta.get("annotations", {}).pop("checksum/secrets", None):
        annotated.add(d["metadata"]["name"])
        if not meta["annotations"]: del meta["annotations"]
def readers(d):
    text = yaml.safe_dump(d.get("spec", {}).get("template", {}))
    return "secretKeyRef" in text or "secretRef" in text or "secretName" in text
expected = {d["metadata"]["name"] for d in plain if readers(d)} - {"biatec-chat-postgres"}
sys.exit(0 if plain == applied and annotated == expected and len(expected) == 3 else 1)
PY
}
stopped() { [ $rc -ne 0 ] && [ ! -e "$APPLIED" ] && grep -q "^::error::.*$1" "$TMP/out"; }

for OPTS in "-e" "-eo pipefail"; do
  for O in stage main; do
    echo "--- bash $OPTS, k8s/$O"
    EDIT=""; versions 10 20 30; deploy
    check "the overlay is applied; the backend, builders and Redis carry the secret versions, Postgres does not, the rest is untouched" '[ $rc -eq 0 ] && only_annotated'
    keep; deploy
    check "the same deploy again restarts nothing" '[ $rc -eq 0 ] && [ -z "$(restarted)" ]'
    versions 10 21 30; deploy
    check "a changed ADMINS or OIDC secret restarts the backend only" '[ $rc -eq 0 ] && [ "$(restarted)" = backend ]'
    versions 10 20 31; deploy
    check "a changed AWS certificate restarts the backend only" '[ $rc -eq 0 ] && [ "$(restarted)" = backend ]'
    versions 11 20 30; deploy
    check "a changed generated secret restarts its readers, never Postgres" '[ $rc -eq 0 ] && [ "$(restarted)" = "backend builders redis" ]'
    versions 10 20 30; sed -i s/uid-s/uid-new/ "$VERSIONS"; deploy
    check "a secret that was deleted and created again restarts the backend, even at the same version" '[ $rc -eq 0 ] && [ "$(restarted)" = backend ]'
    versions 10 20 30; deploy
    check "a secret the deploy cannot read is named in the log" 'grep -q "biatec-chat-backend also reads biatec-chat-evidence-anchor" "$TMP/out"'
  done

  O=main
  # The manifests of another version: other readers, an annotation of their own. The step may not depend on what k8s/ holds today.
  EDIT='yq -i "(select(.kind == \"Deployment\") | .spec.template.metadata.annotations.note) = \"x\"" k8s/base/builders.yaml && yq -i "del(select(.kind == \"Deployment\") | .spec.template.spec.volumes[] | select(.name == \"aws-rolesanywhere\"))" k8s/base/backend.yaml'
  versions 10 20 30; deploy; keep; versions 10 20 31; deploy
  check "manifests that do not read a secret do not restart for it" '[ $rc -eq 0 ] && [ -z "$(restarted)" ] && grep -q "note: x" "$APPLIED"'
  EDIT='yq -i "(select(.kind == \"Deployment\") | .spec.template.spec.containers[0].envFrom) = [{\"secretRef\": {\"name\": \"biatec-chat-secrets\"}}]" k8s/base/builders.yaml'
  versions 10 20 30; deploy; keep; versions 10 21 30; deploy
  check "a secret read as a whole (envFrom) counts too" '[ $rc -eq 0 ] && [ "$(restarted)" = "backend builders" ]'
  EDIT=""

  versions 10 20 30; deploy FAKE_GET_RC=1
  check "a failing read of the versions stops before the apply" 'stopped "versions of the three"'
  sed -i '/^biatec-chat-aws/d' "$VERSIONS"; deploy
  check "a secret that is not there stops before the apply" 'stopped "versions of the three"'
  deploy FAKE_GET_RC=0
  check "an incomplete answer stops before the apply" 'stopped "versions of the three"'
  versions 10 '<none>' 30; deploy
  check "a secret without a version stops before the apply" 'stopped "versions of the three"'
  versions 10 20 30; deploy FAKE_YQ=secretKeyRef
  check "a failing read of the workloads stops before the apply" '[ $rc -ne 0 ] && [ ! -e "$APPLIED" ]'

  O=stage; deploy
  check "the mounted host of stage is read" '[ $rc -eq 0 ] && grep -q "^hosting__mounts__0__host=" "$RUNNER_TEMP/mounts.env"'
  deploy FAKE_AWK=1
  check "a failing awk is not read as no mounts" 'stopped "mounted hosts"'
  deploy FAKE_YQ=digest
  check "a failing read of the digests is not read as no digests" '[ $rc -ne 0 ] && [ ! -e "$APPLIED" ]'
  EDIT='sed -i "/Hosting__Mounts__0__Prefix/d" k8s/stage/backend-config.patch.yaml'; deploy; EDIT=""
  check "an incomplete mount still stops the deploy" 'stopped "needs Host, Prefix and ClientKey"'
  O=main; deploy
  check "an overlay without mounts goes on" '[ $rc -eq 0 ] && [ -e "$RUNNER_TEMP/mounts.env" ] && [ ! -s "$RUNNER_TEMP/mounts.env" ]'
done
exit $fail
