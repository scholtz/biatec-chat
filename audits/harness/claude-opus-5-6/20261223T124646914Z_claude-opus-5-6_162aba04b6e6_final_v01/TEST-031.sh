#!/usr/bin/env bash
# TEST-031 (BCHAT-048) Expected: a second consent follower never overwrites a landed action as expired. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-048 'a_losing_follower_never_overwrites_a_landed_action_as_expired' 'a second consent follower never overwrites a landed action as expired'
