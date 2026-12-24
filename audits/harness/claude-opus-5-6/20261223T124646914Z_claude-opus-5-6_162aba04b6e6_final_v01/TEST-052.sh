#!/usr/bin/env bash
# TEST-052 (BCHAT-069) Expected: a swap group that calls an unrelated application is refused. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-069 'a_swap_group_that_also_calls_an_unrelated_application_is_refused' 'a swap group that calls an unrelated application is refused'
