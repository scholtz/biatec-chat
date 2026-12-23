#!/usr/bin/env bash
# TEST-043 (BCHAT-060) Expected: a lost confirm response is not reported as "nothing was signed". Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
widget_case BCHAT-060 'confirm_unknown_outcome' 'a lost confirm response is not reported as "nothing was signed"'
