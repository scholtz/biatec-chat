#!/usr/bin/env bash
# TEST-062 (BCHAT-079) Expected: reading the history does not write. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-079 'history_read' 'reading the history does not write'
