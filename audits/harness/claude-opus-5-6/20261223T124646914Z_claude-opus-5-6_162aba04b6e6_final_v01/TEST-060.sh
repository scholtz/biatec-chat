#!/usr/bin/env bash
# TEST-060 (BCHAT-077) Expected: a detail member the card cannot show is refused. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-077 'unknown_member' 'a detail member the card cannot show is refused'
