#!/usr/bin/env bash
# TEST-059 (BCHAT-076) Expected: every device call of the enrollment client carries a proof. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
proof_case BCHAT-076 '' 'every device call of the enrollment client carries a proof'
