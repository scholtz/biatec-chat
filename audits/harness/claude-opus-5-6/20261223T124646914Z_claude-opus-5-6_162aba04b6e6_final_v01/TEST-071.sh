#!/usr/bin/env bash
# TEST-071 (BCHAT-088) The deploy must take manifests and migrations from the promoted commit. Static: the checkout of deploy.yml names a ref.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
need .github/workflows/deploy.yml 'actions/checkout@'
grep -A6 "actions/checkout@" "$ROOT/.github/workflows/deploy.yml" | grep -qE "^\s+ref:" || fail TEST-071 "deploy.yml checks out the dispatched ref, not the promoted version (BCHAT-088 open)"
pass TEST-071 "deploy.yml checks out an explicit ref"
