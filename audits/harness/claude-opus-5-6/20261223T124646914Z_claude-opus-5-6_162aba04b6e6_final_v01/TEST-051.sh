#!/usr/bin/env bash
# TEST-051 (BCHAT-068) Expected: a liquidity group for another network is refused. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-068 'a_liquidity_group_built_for_another_network_is_never_previewed' 'a liquidity group for another network is refused'
