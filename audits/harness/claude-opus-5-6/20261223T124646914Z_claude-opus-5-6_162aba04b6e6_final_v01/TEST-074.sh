#!/usr/bin/env bash
# TEST-074 (BCHAT-091) The Windows window must be left out of screen captures, or the specification must record the exception. Static.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
need apps/biatec_authenticator/windows/runner/flutter_window.cpp 'OnCreate'
ggrep -qE "SetWindowDisplayAffinity" -- apps/biatec_authenticator/windows apps/biatec_authenticator/lib && pass TEST-074 "capture protection is set; confirm by recording the screen"
fail TEST-074 "no capture protection on Windows (BCHAT-091 open)"
