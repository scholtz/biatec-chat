#!/usr/bin/env bash
# TEST-061 (BCHAT-078) Expected: a refused device proof does not delete the enrollment. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-078 'invalid_proof' 'a refused device proof does not delete the enrollment'
