#!/usr/bin/env bash
# TEST-004 (BCHAT-046) No critical or high advisory in the npm lockfile. Needs network access to the npm registry. Advisories change without a
# code change, so a different list on a re-run is expected; triage it by hand.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
out=$(cd "$ROOT" && pnpm audit --json 2>/dev/null)
echo "$out" | node -e '
const j=JSON.parse(require("fs").readFileSync(0,"utf8")),v=j.metadata.vulnerabilities;
const bad=Object.values(j.advisories).filter(a=>/critical|high/.test(a.severity));
for(const a of bad.sort((x,y)=>x.severity<y.severity?-1:1)) console.log(a.severity,a.module_name,a.github_advisory_id,(a.findings[0]||{}).paths?.[0]?.split(">").slice(0,3).join(">"));
console.log(JSON.stringify(v)); process.exit(bad.length?1:0)' || fail TEST-004 "critical or high npm advisories present"
pass TEST-004 "no critical or high npm advisory"
