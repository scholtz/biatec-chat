# Harness: cycle 2, commit 162aba04b6e6

Re-runnable checks for [the cycle 2 report](../../../reports/20261223T124646914Z_claude-opus-5-6_162aba04b6e6_final_v01.md). Built by an AI-run cycle; a human assessor must still re-run it.

## Run

```bash
git checkout 162aba04b6e63819ace5d99ed1c4492d750d2ef5     # the audited commit; use a later commit to retest
pnpm install --frozen-lockfile && pnpm -r build
docker compose up -d redis postgres
bash run-all.sh                                            # everything, about 8 minutes
SKIP="TEST-001 TEST-002 TEST-027 TEST-028" bash run-all.sh # without the full product suites, about 1 minute
bash TEST-030.sh                                           # one test
```

If this folder is not inside the checkout under test, set `BIATEC_ROOT` to that checkout.

Needs: .NET SDK 10 or later, Node 22 or later, pnpm 10, Flutter (stable, Dart 3.13 or later), Docker, Git Bash or Linux. TEST-003 and TEST-004 need the
package registries. Everything else runs on this machine, against local doubles. Nothing contacts Biatec OIDC, a chain, a cluster or a model.

## Reading the result

`run-all.sh` compares each outcome with `expected.tsv` and exits with the number of deviations. `!!` marks a deviation. In `expected.tsv`:

- **FAIL is an open finding.** The test states the secure behaviour and fails while the finding is open. When it turns to PASS, retest the finding.
- **PASS that turns to FAIL is a regression** and a new finding.
- "The reproduction did not run" is reported as `BROKEN` and says nothing about the finding.

Tests that say "Static" read source text. They show that something changed, not that the fix works; the message names the check that is still needed.
TEST-004 depends on today's advisories.

## What is here

| File | Content |
| --- | --- |
| `TEST-001` to `TEST-016` | Baseline suites, advisories, invariants (001 to 015 carried forward from cycle 1), ledger completeness |
| `TEST-027`, `TEST-028` | Authenticator suite; its contract tests against the local mock |
| `TEST-030` to `TEST-074` | One reproduction for each finding BCHAT-047 to BCHAT-091 (test number = finding number - 17) |
| `run-dotnet.sh`, `dotnet/` | The 16 backend reproductions. They run on an exported copy of the commit, never in the checkout |
| `run-flutter.sh`, `dart/` | The authenticator reproductions, also on an exported copy |
| `run-widget.sh`, `js/` | Widget, consent protocol, verifier and workflow-step reproductions |
| `ledger.tsv` | Code-review ledger: every file, its reviewer, the checks applied and the result |
| `changed-files.txt`, `infra-diff.md` | Differences from the cycle 1 commit |
| `results.txt` | Output of the full run recorded in the report |

TEST-017 to TEST-026 have no script: they need `staging`, `device` or `live` access. TEST-029 was not assigned. There is no adversarial corpus for the
model (instructions 7.4): no live model was authorised, and none has been built yet (RISK-008).

The exported copies go to `$TMPDIR/biatec-audit-c2*` and can be deleted. TEST-028 and TEST-059 start the mock OIDC on ports 18190 and 18201 to 18207 of
127.0.0.1 and stop it again.
