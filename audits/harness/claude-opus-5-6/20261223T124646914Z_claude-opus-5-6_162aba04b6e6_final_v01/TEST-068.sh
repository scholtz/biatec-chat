#!/usr/bin/env bash
# TEST-068 (BCHAT-085) Expected: codes return once a fast clock is corrected. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-085 'clock_corrected' 'codes return once a fast clock is corrected'
