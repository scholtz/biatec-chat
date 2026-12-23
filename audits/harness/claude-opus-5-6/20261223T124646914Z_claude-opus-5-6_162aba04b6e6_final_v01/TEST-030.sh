#!/usr/bin/env bash
# TEST-030 (BCHAT-047) Expected: a liquidity preview is refused when the sidecar answers with another pool. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-047 'a_pool_other_than_the_one_the_user_named_is_never_previewed' 'a liquidity preview is refused when the sidecar answers with another pool'
