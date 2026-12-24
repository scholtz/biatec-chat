#!/usr/bin/env bash
# TEST-048 (BCHAT-065) Expected: another account does not take over the conversation. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-065 'signing_in_as_another_account_does_not_hand_over_the_previous_users_conversation' 'another account does not take over the conversation'
