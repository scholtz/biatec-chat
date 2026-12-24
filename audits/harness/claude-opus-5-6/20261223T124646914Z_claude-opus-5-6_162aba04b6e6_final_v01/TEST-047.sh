#!/usr/bin/env bash
# TEST-047 (BCHAT-064) Expected: signing in again revokes or parks the previous refresh token. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-064 'signing_in_again_revokes_or_parks_the_previous_refresh_token' 'signing in again revokes or parks the previous refresh token'
