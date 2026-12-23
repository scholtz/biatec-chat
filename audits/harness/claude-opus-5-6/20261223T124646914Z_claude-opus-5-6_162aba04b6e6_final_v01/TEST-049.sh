#!/usr/bin/env bash
# TEST-049 (BCHAT-066) Expected: tools run only after the stop reason tool_use. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-066 'a_tool_call_is_not_run_when_the_model_stopped_for_another_reason' 'tools run only after the stop reason tool_use'
