#!/usr/bin/env bash
# TEST-041 (BCHAT-058) Expected: transfers of unknown value count against the soft cap. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-058 'transfers_of_unknown_value_are_not_unlimited_under_the_soft_cap' 'transfers of unknown value count against the soft cap'
