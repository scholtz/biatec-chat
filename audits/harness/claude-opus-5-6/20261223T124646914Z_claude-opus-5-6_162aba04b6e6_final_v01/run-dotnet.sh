#!/usr/bin/env bash
# Exports the commit under test (AUDIT_REF, default HEAD) to a temporary folder, adds the AuditC2 tests to the backend test project and runs the ones
# whose name matches $1 (default: all). The repository itself is never modified. Needs PostgreSQL and Redis on localhost (docker compose up -d redis postgres).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${BIATEC_ROOT:-$(git -C "$HERE" rev-parse --show-toplevel)}"
REF=$(git -C "$ROOT" rev-parse --verify "${AUDIT_REF:-HEAD}^{commit}") || exit 99
W="${AUDIT_WORK:-${TMPDIR:-/tmp}}/biatec-audit-c2-${REF:0:12}"
if [ ! -f "$W/.ready" ]; then
  mkdir -p "$W" && git -C "$ROOT" archive "$REF" backend packages/consent-protocol | tar -x -C "$W" || exit 99
  # The fixtures are private members of these classes: make them partial, so the audit tests can share them.
  T="$W/backend/Biatec.Chat.Tests"
  sed -i -E 's/^public (sealed )?class (ConsentOrchestratorTests|SpendCapsTests|BudgetTests|VaultTests|AdminDashboardTests|AuthTests|ElevationTests|OrchestrationTests|X402ExecutorPreviewTests|LiquidityTests|SafeCreateBuilderTests)\b/public \1partial class \2/' \
    "$T"/Consent/ConsentOrchestratorTests.cs "$T"/Caps/SpendCapsTests.cs "$T"/Budget/BudgetTests.cs "$T"/Vault/VaultTests.cs "$T"/Admin/AdminDashboardTests.cs "$T"/Auth/AuthTests.cs "$T"/Auth/ElevationTests.cs "$T"/Orchestration/OrchestrationTests.cs "$T"/X402/X402ExecutorTests.cs "$T"/Dex/Liquidity/LiquidityTests.cs "$T"/Safe/Create/SafeCreateTests.cs
  touch "$W/.ready"
fi
cp "$HERE"/dotnet/*.cs "$W/backend/Biatec.Chat.Tests/" || exit 99
dotnet test "$W/backend/Biatec.Chat.Tests/Biatec.Chat.Tests.csproj" --nologo -v q --logger "console;verbosity=normal" --filter "FullyQualifiedName~${1:-AuditC2_}" 2>&1
