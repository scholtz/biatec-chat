#!/usr/bin/env bash
# TEST-053 (BCHAT-070) The runtime image of the sidecar must not contain the whole dependency store. Static.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
need builders/sidecar/Dockerfile
ggrep -nE "COPY --from=build /repo/node_modules" -- builders/sidecar/Dockerfile && { echo; fail TEST-053 "the image copies every dependency, documentation tools included (BCHAT-070 open)"; }
pass TEST-053 "the image no longer copies the whole store; list its contents to confirm"
