#!/usr/bin/env bash
# TEST-042 (BCHAT-059) Expected: an approved action whose result was lost is not shown as failed. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
widget_case BCHAT-059 'approval_dropped_stream' 'an approved action whose result was lost is not shown as failed'
