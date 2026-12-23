#!/usr/bin/env bash
# TEST-003 (BCHAT-046) No known advisory in the .NET packages, transitive ones included. Needs network access to the NuGet feed.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
out=$(cd "$ROOT" && dotnet list backend/Biatec.Chat.slnx package --vulnerable --include-transitive 2>&1) || { echo "$out" | tail -5; fail TEST-003 "the query itself failed"; }
echo "$out" | grep -E "^\s+>" | sort -u | grep . && fail TEST-003 ".NET advisories present"
pass TEST-003 "no .NET advisory reported"
