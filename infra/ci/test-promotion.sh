#!/usr/bin/env bash
# Offline test of the production promotion (BCHAT-088): runs the steps of promote-production.yml and deploy.yml exactly as committed against
# fake docker, cosign, yq and kubectl (no registry, no cluster) and a real git repository. A promotion must deploy the files of the commit
# its images were built from, and never put an older version on a newer database. Needs python3 with PyYAML. Run: bash infra/ci/test-promotion.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORKFLOWS="${WORKFLOWS:-$ROOT/.github/workflows}"
TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
mkdir "$TMP/bin" "$TMP/steps"

# Which commit's files are deployed is wiring between the workflows, so it is checked on the YAML; the steps are written out to run below.
python3 - "$WORKFLOWS" "$TMP/steps" <<'PY' || { echo "FAIL: the wiring of the workflows"; exit 1; }
import re, sys, yaml
load = lambda f: yaml.safe_load(open(f"{sys.argv[1]}/{f}.yml", encoding="utf-8"))["jobs"]
deploy, promote, stage = load("deploy")["deploy"]["steps"], load("promote-production"), load("deploy-stage")
names = [s.get("name") for s in deploy]
checkouts = [s for s in deploy if s.get("uses", "").startswith("actions/checkout@")]
assert [c.get("with", {}).get("ref") for c in checkouts] == ["${{ inputs.ref }}"], "deploy.yml must check out inputs.ref, once"
assert names.index("Require the promoted commit") < deploy.index(checkouts[0]), "the commit is required before the checkout"
assert deploy[names.index("Require the promoted commit")]["if"] == "inputs.overlay != 'stage'"
assert names.index("Refuse a database newer than the promoted version") < names.index("Sync biatec-chat-generated"), "refuse before the first write"
assert deploy[names.index("Refuse a database newer than the promoted version")]["if"] == "inputs.ref != ''", "stage deploys are not checked"
assert promote["deploy"]["with"]["ref"] == "${{ needs.retag.outputs.commit }}" and promote["deploy"]["needs"] == "retag"
assert promote["retag"]["outputs"]["commit"] == "${{ steps.commit.outputs.commit }}"
main = [s["with"] for s in promote["retag"]["steps"] if s.get("uses", "").startswith("actions/checkout@")]
assert len(main) == 1 and main[0]["ref"] == "main" and main[0]["fetch-depth"] == 0, "the ancestry check needs the whole history of main"
assert "ref" not in stage["deploy"]["with"] and stage["deploy"]["with"]["overlay"] == "stage", "stage deploys its own commit"
def write(steps, name, file):
    run = [s["run"] for s in steps if s.get("name") == name]
    assert len(run) == 1 and "${{" not in run[0], name
    open(f"{sys.argv[2]}/{file}.sh", "w", encoding="utf-8", newline="\n").write(run[0])
write(promote["retag"]["steps"], "Refuse other branches", "branch")
write(promote["retag"]["steps"], "Resolve version", "version")
write(promote["retag"]["steps"], "Resolve the commit of the images", "commit")
write(promote["retag"]["steps"], "Re-tag stage images for production", "retag")
write(deploy, "Require the promoted commit", "require")
write(deploy, "Verify image signatures and pin digests", "verify")
write(deploy, "Refuse a database newer than the promoted version", "database")
PY

# The registry is the directory $REG: tags/<image>:<tag> holds a digest, revision/<digest> and version/<digest> the labels.
cat > "$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2 $3" = "buildx imagetools ${3:-}" ] || exit 64
digest_of() { case "$1" in *@*) echo "${1#*@}" ;; *) cat "$REG/tags/${1//\//_}" 2>/dev/null || { echo "ERROR: $1: not found" >&2; return 1; } ;; esac; }
file() { echo "${1//[:\/]/_}"; }
case "$3" in
  inspect)
    d="$(digest_of "$4")" || exit 1
    case "$6" in
      '{{json .Manifest.Digest}}') [ "$d" = none ] || echo "\"$d\"" ;;
      *image.revision*) cat "$REG/revision_$(file "$d")" 2>/dev/null || echo '<no value>' ;;
      *image.version*) cat "$REG/version_$(file "$d")" ;;
      *) exit 64 ;;
    esac ;;
  create)
    [ "$4 $5" = "--prefer-index=false --tag" ] || exit 64
    echo "$6 <- $7" >> "$WRITES"
    [ -z "${FAKE_CREATE_LOST:-}" ] || exit 0
    d="$(digest_of "$7")" && echo "$d" > "$REG/tags/${6//\//_}" ;;
  *) exit 64 ;;
esac
STUB
cat > "$TMP/bin/cosign" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$WRITES.cosign"; [ -z "${FAKE_UNSIGNED:-}" ]
STUB
cat > "$TMP/bin/yq" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "-r .images[].name") printf '%s\n' scholtz2/biatec-chat-backend scholtz2/biatec-chat-builders ;;
  "-i "*) echo "$NAME $DIGEST" >> "$WRITES" ;;
  "-r "*) : ;;
esac
STUB
# FAKE_PVC: the phase of the claim, or a failure. $DB: the output of psql for the migration list.
cat > "$TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "get pvc data-biatec-chat-postgres-0 "*)
    case "$FAKE_PVC" in
      notfound) echo 'Error from server (NotFound): persistentvolumeclaims "data-biatec-chat-postgres-0" not found' >&2; exit 1 ;;
      generic404) echo 'Error from server (NotFound): the server could not find the requested resource' >&2; exit 1 ;;
      forbidden) echo 'Error from server (Forbidden): persistentvolumeclaims "data-biatec-chat-postgres-0" is forbidden' >&2; exit 1 ;;
      timeout) echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; exit 1 ;;
      *) printf '%s' "$FAKE_PVC" ;;
    esac ;;
  "exec -i statefulset/biatec-chat-postgres "*) cat > /dev/null; cat "$DB"; exit "${FAKE_EXEC:-0}" ;;
  *) echo "unexpected call of the fake kubectl: $*" >&2; exit 64 ;;
esac
STUB
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH" KUBECONFIG="$TMP/no-kubeconfig" REG="$TMP/reg" WRITES="$TMP/writes" DB="$TMP/db" NAMESPACE=ns OVERLAY=k8s/main
export BACKEND_IMAGE=scholtz2/biatec-chat-backend BUILDERS_IMAGE=scholtz2/biatec-chat-builders
[ "$(command -v kubectl)" = "$TMP/bin/kubectl" ] && [ "$(command -v docker)" = "$TMP/bin/docker" ] || { echo "FAIL: the fakes are not first on PATH"; exit 1; }

# main: A (one migration) - B (a second one). SIDE is on a branch only.
REPO="$TMP/repo"; MIGRATIONS=backend/Biatec.Chat.Api/Migrations
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
g() { git -C "$REPO" -c user.name=t -c user.email=t@example.invalid -c core.autocrlf=false "$@"; }
migration() { mkdir -p "$REPO/$MIGRATIONS"; printf '    [DbContext(typeof(X))]\n    [Migration("%s")]\n' "$1" > "$REPO/$MIGRATIONS/$1.Designer.cs"; g add -A; g commit -qm "$1"; g rev-parse HEAD; }
git init -q -b main "$REPO"
A="$(migration 20260101000000_First)"; B="$(migration 20260201000000_Second)"
g checkout -q -b side; SIDE="$(migration 20260301000000_Side)"; g checkout -q main
version_of() { echo "1.2026.01.02-${1::7}"; }
D1="sha256:$(printf '1%.0s' {1..64})"; D2="sha256:$(printf '2%.0s' {1..64})"

fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; sed 's/^/    /' "$TMP/out"; fail=1; fi; }
label() { echo "$3" > "$REG/$1_${2//:/_}"; }
# registry <commit in the tag> [backend's commit label] [builders' commit label]: the two stage images of that version, also as `stage`.
registry() {
  rm -rf "${TMP:?}/reg"; mkdir -p "$REG/tags"
  local v; v="$(version_of "$1")"
  for t in "$v-beta" stage; do echo "$D1" > "$REG/tags/scholtz2_biatec-chat-backend:$t"; echo "$D2" > "$REG/tags/scholtz2_biatec-chat-builders:$t"; done
  label revision "$D1" "${2-$1}"; label revision "$D2" "${3-$1}"; label version "$D1" "$v"
}
tag() { echo "$3" > "$REG/tags/scholtz2_biatec-chat-$1:$2"; }
# step <file> [VAR=value...]: runs it like GitHub does, in the repository; sets rc, the log is $TMP/out.
step() {
  local file="$1"; shift
  (cd "$REPO" && env "$@" bash $OPTS "$TMP/steps/$file.sh") >> "$TMP/out" 2>&1; rc=$?; return $rc
}
fresh() { rm -rf "${TMP:?}/runner"; mkdir "$TMP/runner"; export RUNNER_TEMP="$TMP/runner" GITHUB_OUTPUT="$TMP/runner/output" GITHUB_STEP_SUMMARY="$TMP/runner/summary"; : > "$GITHUB_OUTPUT"; : > "$WRITES"; : > "$WRITES.cosign"; : > "$TMP/out"; }
output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }
# promote <version input> [VAR=value...]: the steps of the retag job in order, until one fails.
promote() {
  local input="$1"; shift; fresh
  step branch GITHUB_REF=refs/heads/main && step version INPUT_VERSION="$input" "$@" && step commit VERSION="$(output version)" "$@" \
    && step retag VERSION="$(output version)" COMMIT="$(output commit)" "$@"
}
error() { [ $rc -ne 0 ] && grep -q "^::error::.*$1" "$TMP/out"; }
not_tagged() { error "$1" && [ ! -s "$WRITES" ] && [ -z "$(output commit)" ]; }
# verify <commit of the promotion, empty on stage> <tag> [VAR=value...]; database <commit> <migrations in the database...>
verify() { local c="$1" t="$2"; shift 2; fresh; step verify PROMOTED_COMMIT="$c" TAG="$t" "IMAGE_SIGNING_REQUIRED=${REQUIRED:-}" "$@"; }
database() { local c="$1"; shift; fresh; printf '%s\n' "$@" "end of list" > "$DB"; g checkout -q "$c"; step database PROMOTED_COMMIT="$c" TAG=v-main "FAKE_PVC=${PVC:-Bound}" "FAKE_EXEC=${EXEC:-0}"; g checkout -q main; }
promoted() { [ $rc -eq 0 ] && [ "$(output commit)" = "$1" ] && [ "$(output tag)" = "$(version_of "$1")-main" ] && [ "$(grep -c -- "-main <- .*@sha256:" "$WRITES")" = 2 ]; }

for OPTS in "-e" "-eo pipefail"; do
  echo "--- bash $OPTS"
  registry "$A"; promote "$(version_of "$A")"
  check "an older version is promoted with its own commit, not the head of main" 'promoted "$A"'
  registry "$B"; promote ""
  check "an empty version promotes what stage runs" 'promoted "$B"'
  rm "$REG/tags/scholtz2_biatec-chat-backend:stage"; promote ""
  check "an empty version without a stage tag stops" '[ $rc -ne 0 ] && [ ! -s "$WRITES" ]'
  registry "$A"; label version "$D1" '<no value>'; promote ""
  check "an empty version with an unlabelled stage image stops" 'not_tagged "not a version"'
  fresh; step branch GITHUB_REF=refs/heads/task/x
  check "a run from another branch stops" 'error "from main"'

  registry "$A"; rm "$REG"/tags/*-beta; promote "$(version_of "$A")"
  check "digests that cannot be read stop the promotion" 'not_tagged "digest of"'
  registry "$A"; tag backend "$(version_of "$A")-beta" none; tag builders "$(version_of "$A")-beta" none; promote "$(version_of "$A")"
  check "empty digests stop the promotion" 'not_tagged "digest of"'
  registry "$A"; promote "$(version_of "$A")" FAKE_CREATE_LOST=1
  check "a re-tag that did not arrive stops the promotion" 'error "-main is"'
  registry "$A" "$A" "$B"; promote "$(version_of "$A")"
  check "an image of another commit stops the promotion" 'not_tagged "not from the commit"'
  registry "$A" "$A" "${A::7}$(printf '0%.0s' {1..33})"; promote "$(version_of "$A")"
  check "images whose commits share only the seven digits stop the promotion" 'not_tagged "different commits"'
  registry "$A" "" ""; promote "$(version_of "$A")"
  check "images without a commit label stop the promotion" 'not_tagged "which commit"'
  registry "$SIDE"; promote "$(version_of "$SIDE")"
  check "a commit that is not on main stops the promotion" 'not_tagged "not on main"'
  registry "$A" "${A::7}$(printf '0%.0s' {1..33})" "${A::7}$(printf '0%.0s' {1..33})"; promote "$(version_of "$A")"
  check "a commit that does not exist stops the promotion" 'not_tagged "not on main"'

  fresh; step require TAG=v-main PROMOTED_COMMIT="$A"
  check "a deploy with a full commit goes on" '[ $rc -eq 0 ]'
  for bad in "" "${A::7}" main; do
    fresh; step require TAG=v-main PROMOTED_COMMIT="$bad"
    check "a production deploy of '${bad:-no commit}' stops" 'error "No full commit"'
  done

  T="$(version_of "$A")"
  for REQUIRED in "" true; do
    registry "$A"; tag backend "$T-main" "$D1"; tag builders "$T-main" "$D2"
    verify "$A" "$T-main"
    check "the images of the promoted commit are pinned, and verified for it (enforced: '$REQUIRED')" \
      '[ $rc -eq 0 ] && [ "$(wc -l < "$WRITES")" -eq 2 ] && [ "$(grep -c -- "--certificate-github-workflow-sha $A" "$WRITES.cosign")" = 2 ]'
    label revision "$D2" "${A::7}$(printf '0%.0s' {1..33})"; verify "$A" "$T-main"
    check "an image of another commit stops the promotion (enforced: '$REQUIRED')" 'error "not from the promoted"'
    rm "$REG/tags/scholtz2_biatec-chat-builders:$T-main"; verify "$A" "$T-main"
    check "an unreadable image stops the promotion (enforced: '$REQUIRED')" 'error "Could not read the manifest"'
  done
  REQUIRED=""
  registry "$A"; verify "" "$T-beta"
  check "stage: the images are pinned as before" '[ $rc -eq 0 ] && [ "$(wc -l < "$WRITES")" -eq 2 ]'
  registry "$A" "$A" "$B"; verify "" "$T-beta"
  check "stage: an image of another commit still only warns while signing is not enforced" '[ $rc -eq 0 ] && grep -q "^::warning::" "$TMP/out" && [ "$(wc -l < "$WRITES")" -eq 1 ]'
  REQUIRED=true verify "" "$T-beta"
  check "stage: and stops when it is" 'error "not from"'
  registry "$A"; verify "" "$T-beta" FAKE_UNSIGNED=1
  check "stage: an unsigned image still only warns while signing is not enforced" '[ $rc -eq 0 ] && [ "$(wc -l < "$WRITES")" -eq 2 ] && ! grep -q "^::notice::All images are signed" "$TMP/out"'
  REQUIRED=true verify "" "$T-beta" FAKE_UNSIGNED=1
  check "stage: an unsigned image stops the deploy when signing is enforced" 'error "no valid signature" && [ ! -s "$WRITES" ]'
  verify "" "$T-beta"
  check "stage: signed images without enforcement ask for the variable" '[ $rc -eq 0 ] && grep -q "^::notice::All images are signed" "$TMP/out"'
  REQUIRED=true verify "" "$T-beta"
  check "stage: signed images with enforcement are pinned, without that notice" '[ $rc -eq 0 ] && [ "$(wc -l < "$WRITES")" -eq 2 ] && ! grep -q "^::notice::" "$TMP/out"'
  REQUIRED=false verify "" "$T-beta"
  check "stage: false is the same as not set" '[ $rc -eq 0 ] && [ "$(wc -l < "$WRITES")" -eq 2 ]'
  for bad in True 1 "true "; do
    REQUIRED="$bad" verify "" "$T-beta"
    check "stage: the value '$bad' stops the deploy instead of not enforcing" 'error "must be exactly true or false" && [ ! -s "$WRITES" ]'
  done

  database "$B" 20260101000000_First
  check "a newer version than the database goes on" '[ $rc -eq 0 ]'
  database "$A" 20260101000000_First
  check "the version the database is at goes on" '[ $rc -eq 0 ]'
  database "$A" 20260101000000_First 20260201000000_Second
  check "an older version than the database stops and names the migration" 'error "20260201000000_Second" && ! grep -q "^::error::.*_First" "$TMP/out"'
  fresh; database "$A"
  check "a database without migrations goes on" '[ $rc -eq 0 ]'
  for p in notfound Pending; do PVC=$p EXEC=1 database "$A"; check "no database yet ($p) goes on" '[ $rc -eq 0 ]'; done
  for p in generic404 forbidden timeout Lost ""; do
    PVC="${p:- }" database "$A" 20260101000000_First; check "a volume claim that reads '$p' stops" 'error "volume claim"'
  done
  EXEC=1; database "$A" 20260101000000_First; unset EXEC
  check "a failing psql stops, even after a complete list" 'error "Could not read which migrations"'
  fresh; echo 20260101000000_First > "$DB"; step database PROMOTED_COMMIT="$A" TAG=v-main FAKE_PVC=Bound
  check "a list that was cut off stops" 'error "Could not read which migrations"'
done
exit $fail
