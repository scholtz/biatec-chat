#!/usr/bin/env bash
# TEST-056 (BCHAT-073) Expected: a sign-out that could not be verified is not announced. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
widget_case BCHAT-073 'signout_unreachable' 'a sign-out that could not be verified is not announced'
