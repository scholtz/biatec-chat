#!/usr/bin/env bash
# TEST-065 (BCHAT-082) Expected: setting the clock back does not defeat the lock delay. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-082 'clock_back' 'setting the clock back does not defeat the lock delay'
