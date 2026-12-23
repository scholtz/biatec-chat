#!/usr/bin/env bash
# TEST-057 (BCHAT-074) Expected: a link whose label names another host shows its real host. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
widget_case BCHAT-074 'link_host' 'a link whose label names another host shows its real host'
