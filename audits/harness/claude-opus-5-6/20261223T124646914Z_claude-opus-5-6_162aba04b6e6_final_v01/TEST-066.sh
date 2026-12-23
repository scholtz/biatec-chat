#!/usr/bin/env bash
# TEST-066 (BCHAT-083) Expected: accounts can be restored after the vault was damaged. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
flutter_case BCHAT-083 'damaged_vault' 'accounts can be restored after the vault was damaged'
