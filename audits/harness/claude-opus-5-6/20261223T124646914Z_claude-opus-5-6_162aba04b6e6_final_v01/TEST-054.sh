#!/usr/bin/env bash
# TEST-054 (BCHAT-071) Expected: a binding message with line breaks or direction controls is refused. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
consent_case BCHAT-071 'text' 'a binding message with line breaks or direction controls is refused'
