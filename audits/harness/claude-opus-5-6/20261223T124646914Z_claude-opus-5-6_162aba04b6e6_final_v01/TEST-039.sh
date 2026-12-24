#!/usr/bin/env bash
# TEST-039 (BCHAT-056) Expected: the evidence verifier escapes strings from an untrusted bundle. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
consent_case BCHAT-056 'verifier' 'the evidence verifier escapes strings from an untrusted bundle'
