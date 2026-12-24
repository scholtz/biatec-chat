#!/usr/bin/env bash
# TEST-035 (BCHAT-052) Expected: an aborted model call is charged to the budget. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-052 'a_call_the_client_aborts_is_still_charged_to_the_budget' 'an aborted model call is charged to the budget'
