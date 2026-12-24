#!/usr/bin/env bash
# TEST-072 (BCHAT-089) A failed npm publish must fail the job. Runs the committed step against a stub npm that always fails.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
d=$(mktemp -d); mkdir "$d/artifacts"; : >"$d/artifacts/x.tgz"
printf '#!/usr/bin/env bash\necho "npm error code E401" >&2\nexit 1\n' >"$d/npm"; chmod +x "$d/npm"
step publish-widget.yml "Publish" >"$d/step.sh"; [ -s "$d/step.sh" ] || fail TEST-072 "the publish step was renamed; review BCHAT-089 by hand"
(cd "$d" && PATH="$d:$PATH" PACKAGE=@synthetic/pkg VERSION=9.9.9 DIST_TAG=latest FIRST_PUBLISH=false NODE_AUTH_TOKEN= RUNNER_TEMP="$d" GITHUB_STEP_SUMMARY="$d/summary" bash -e "$d/step.sh" >"$d/out" 2>&1); rc=$?
if [ $rc -eq 0 ]; then cat "$d/summary"; fail TEST-072 "npm failed and the step reported success (BCHAT-089 open)"; fi
pass TEST-072 "a failed publish fails the step (exit $rc)"
