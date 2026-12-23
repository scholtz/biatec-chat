#!/usr/bin/env bash
# TEST-037 (BCHAT-054) A deploy of the same version with a changed secret must restart the pods. Static: looks for a secret hash in the pod template or a restart.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
need k8s/base/backend.yaml 'secretKeyRef: \{name: biatec-chat-secrets, key: admins'
hits=$(ggrep -nEi "checksum/|secret-?hash|secrets?-?(sha|digest)|rollout restart" -- .github/workflows/deploy.yml k8s/base k8s/main k8s/stage | grep -v '^$' || true)
[ -n "$hits" ] || fail TEST-037 "nothing restarts the pods after a secret change (BCHAT-054 open)"
echo "$hits"; pass TEST-037 "a restart mechanism is present; confirm on a cluster"
