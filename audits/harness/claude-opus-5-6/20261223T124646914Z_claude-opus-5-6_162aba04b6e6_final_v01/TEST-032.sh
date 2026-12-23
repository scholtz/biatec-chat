#!/usr/bin/env bash
# TEST-032 (BCHAT-049) Expected: the consent protocol refuses, shows or values an excessive transaction fee. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
consent_case BCHAT-049 'fee' 'the consent protocol refuses, shows or values an excessive transaction fee'
