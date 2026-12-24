#!/usr/bin/env bash
# TEST-045 (BCHAT-062) Expected: an x402 preview can reach signing. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-062 'an_x402_preview_names_the_network_the_way_confirm_requires' 'an x402 preview can reach signing'
