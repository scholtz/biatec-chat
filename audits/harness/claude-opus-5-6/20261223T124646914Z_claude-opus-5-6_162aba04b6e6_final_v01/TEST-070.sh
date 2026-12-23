#!/usr/bin/env bash
# TEST-070 (BCHAT-087) KeyError must own its message, because the Windows runner is built with _HAS_EXCEPTIONS=0. Static.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
d=apps/biatec_authenticator/windows
need $d/runner/keystore.h 'class KeyError'
ggrep -qE "_HAS_EXCEPTIONS=0" -- $d/CMakeLists.txt || pass TEST-070 "the define is gone"
sed -n '/class KeyError/,/^};/p' "$ROOT/$d/runner/keystore.h" | grep -q "what()" && pass TEST-070 "KeyError overrides what()"
fail TEST-070 "KeyError keeps a pointer to a temporary message (BCHAT-087 open)"
