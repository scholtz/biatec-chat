#!/usr/bin/env bash
# TEST-001 The backend test suite is green (baseline reproduction). Needs PostgreSQL and Redis on localhost (docker compose up -d redis postgres).
# Takes 4 to 5 minutes: xUnit already runs the classes in parallel, and splitting the suite over four processes was measured to save nothing.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
out=$(cd "$ROOT/backend" && dotnet test Biatec.Chat.Tests/Biatec.Chat.Tests.csproj --nologo -v q 2>&1); rc=$?
sum=$(echo "$out" | grep -oE "Failed: +[0-9]+, Passed: +[0-9]+, Skipped: +[0-9]+" | tail -1)
[ $rc -eq 0 ] && [ -n "$sum" ] || { echo "$out" | grep -E "^ *Failed |Error Message|error " -A2 | head -30; fail TEST-001 "${sum:-the suite did not run}"; }
pass TEST-001 "$sum"
