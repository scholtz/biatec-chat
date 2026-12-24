#!/usr/bin/env bash
# TEST-044 (BCHAT-061) Expected: slow_down stays in force on the same stream. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-061 'slow_down_stays_in_force_on_the_same_consent_stream' 'slow_down stays in force on the same stream'
