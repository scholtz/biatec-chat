#!/usr/bin/env bash
# TEST-040 (BCHAT-057) Expected: a pause set in another request stops signing on an open consent stream. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-057 'a_pause_set_in_another_request_stops_an_open_consent_stream_before_signing' 'a pause set in another request stops signing on an open consent stream'
