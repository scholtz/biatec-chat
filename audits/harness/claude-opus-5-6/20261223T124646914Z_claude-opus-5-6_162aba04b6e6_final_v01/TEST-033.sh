#!/usr/bin/env bash
# TEST-033 (BCHAT-050) Expected: an answer is cached only under the whole question that produced it. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-050 'an_answer_that_depends_on_a_second_text_block_is_not_cached_under_the_first' 'an answer is cached only under the whole question that produced it'
