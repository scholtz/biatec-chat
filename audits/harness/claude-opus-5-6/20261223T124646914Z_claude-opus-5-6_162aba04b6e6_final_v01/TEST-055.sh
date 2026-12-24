#!/usr/bin/env bash
# TEST-055 (BCHAT-072) Expected: deleting a trusted application is not valued as an ordinary call. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
consent_case BCHAT-072 'operation' 'deleting a trusted application is not valued as an ordinary call'
