#!/usr/bin/env bash
# TEST-058 (BCHAT-075) The widget version the documents tell hosts to embed must contain the fixes of BCHAT-025, 026 and 028.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
v=$(ggrep -hoE "chat-widget@[0-9]+\.[0-9]+\.[0-9]+" -- docs/integration-widget.md | head -1 | cut -d@ -f2)
[ -n "$v" ] || fail TEST-058 "no documented version found; review by hand"
git -C "$ROOT" rev-parse -q --verify "chat-widget-v$v^{commit}" >/dev/null || fail TEST-058 "tag chat-widget-v$v is not in this clone; fetch tags"
git -C "$ROOT" show "chat-widget-v$v:packages/chat-widget/src/transport/sse.ts" | grep -q isActionPreview || fail TEST-058 "documented version $v has no preview validation (BCHAT-075 open)"
pass TEST-058 "documented version $v contains the fixes"
