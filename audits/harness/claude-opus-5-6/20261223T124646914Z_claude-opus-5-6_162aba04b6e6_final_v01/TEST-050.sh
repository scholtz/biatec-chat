#!/usr/bin/env bash
# TEST-050 (BCHAT-067) Expected: the safe validator pin is checked against the signed bytes. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-067 'the_validator_pin_is_checked_against_the_signed_bytes' 'the safe validator pin is checked against the signed bytes'
