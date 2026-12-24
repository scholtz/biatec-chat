#!/usr/bin/env bash
# TEST-064 (BCHAT-081) Expected: the app lock covers a link screen. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-081 'link_lock' 'the app lock covers a link screen'
