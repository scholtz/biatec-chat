#!/usr/bin/env bash
# TEST-046 (BCHAT-063) Expected: a session ended during a refresh leaves no vault entry. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-063 'a_session_ended_during_a_refresh_leaves_no_vault_entry' 'a session ended during a refresh leaves no vault entry'
