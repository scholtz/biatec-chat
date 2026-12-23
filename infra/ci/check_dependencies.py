#!/usr/bin/env python3
"""Fails when a locked npm or NuGet dependency has a known advisory (BCHAT-046).

    python infra/ci/check_dependencies.py             # npm (pnpm-lock.yaml, development packages included) and NuGet (backend, transitive)
    python infra/ci/check_dependencies.py --npm       # one of the two; also --nuget
    python infra/ci/check_dependencies.py --self-test

Advisories of moderate severity and above fail, low ones are printed. An advisory that cannot be fixed yet goes on
infra/ci/dependency-allowlist.json with a reason and an expiry date (docs/security-notes-dependencies.md); an expired entry fails.
Exit code 1: an advisory or a bad allow-list. Exit code 2: the scan did not run (registry unreachable), so nothing is known either way.
"""
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ALLOWLIST = os.path.join(ROOT, "infra", "ci", "dependency-allowlist.json")
SOLUTION = "backend/Biatec.Chat.slnx"
FIELDS = {"ecosystem", "advisory", "package", "reason", "expires"}
MAX_DAYS = 180
GHSA = re.compile(r"GHSA(?:-[0-9a-z]{4}){3}")
WAITS = (5, 20)  # seconds between the attempts


class NotScanned(Exception):
    """The registry gave no answer, or one that is not an audit result."""


def parse_npm(text):
    """(ecosystem, package, advisory, severity, detail) of each advisory in the output of `pnpm audit --json`."""
    data = parse_json(text)
    if "error" in data:
        raise NotScanned(f"{data['error'].get('code')}: {data['error'].get('message')}" if isinstance(data["error"], dict) else data["error"])
    if not isinstance(data.get("advisories"), dict) or not data.get("metadata", {}).get("totalDependencies"):
        raise NotScanned("the answer is not an audit result: no advisories field, or no dependencies were checked")
    found = []
    for a in data["advisories"].values():
        paths = [p for f in a.get("findings", []) for p in f.get("paths", [])]
        detail = f"{a.get('title')}; vulnerable {a.get('vulnerable_versions')}, patched {a.get('patched_versions')}; {', '.join(paths[:3])}"
        found.append(("npm", a["module_name"], a.get("github_advisory_id") or a.get("url") or str(a["id"]), a["severity"].lower(), detail))
    return found


def parse_nuget(text, expected):
    """The same for `dotnet list package --vulnerable --format json`. `expected` is how many projects the solution has."""
    data = parse_json(text)
    if data.get("problems"):
        raise NotScanned("; ".join(str(p.get("text", p)) for p in data["problems"]))
    projects = data.get("projects") or []
    if not expected or len(projects) != expected:
        raise NotScanned(f"{len(projects)} projects were checked, {SOLUTION} has {expected}")
    found = {}
    for project in projects:
        name = os.path.basename(project["path"].replace("\\", "/"))
        for framework in project.get("frameworks", []):
            for p in framework.get("topLevelPackages", []) + framework.get("transitivePackages", []):
                for v in p.get("vulnerabilities", []):
                    url = v.get("advisoryurl", "")
                    m = GHSA.search(url)
                    key = ("nuget", p["id"], m.group(0) if m else url, v["severity"].lower())
                    found.setdefault(key, []).append(f"{p.get('resolvedVersion')} in {name}")
    return [(*key, ", ".join(where)) for key, where in found.items()]


def parse_json(text):
    try:
        data = json.loads(text)
    except ValueError:
        data = None
    if not isinstance(data, dict):
        raise NotScanned(f"no JSON in the answer: {text.strip()[:500] or '(empty)'}")
    return data


def check_allowlist(entries, today):
    errors, seen = [], set()
    for e in entries:
        if not isinstance(e, dict) or set(e) != FIELDS or not all(isinstance(v, str) and v.strip() for v in e.values()):
            errors.append(f"allow-list: an entry needs exactly the fields {', '.join(sorted(FIELDS))}, none empty: {json.dumps(e)}")
            continue
        name = f"allow-list: {e['advisory']} ({e['ecosystem']} {e['package']})"
        if e["ecosystem"] not in ("npm", "nuget"):
            errors.append(f"{name}: ecosystem must be npm or nuget")
        if not GHSA.fullmatch(e["advisory"]):
            errors.append(f"{name}: advisory must be a GHSA ID")
        key = (e["ecosystem"], e["package"], e["advisory"])
        if key in seen:
            errors.append(f"{name}: listed twice")
        seen.add(key)
        try:
            expires = datetime.datetime.strptime(e["expires"], "%Y-%m-%d").date()
        except ValueError:
            errors.append(f"{name}: expires must be a date, YYYY-MM-DD")
            continue
        if expires < today:
            errors.append(f"{name}: expired on {expires}. Update the package, or review the reason and set a new date")
        elif (expires - today).days > MAX_DAYS:
            errors.append(f"{name}: expires more than {MAX_DAYS} days from now")
    return errors


def judge(found, entries, scanned):
    """Splits the advisories into errors and notes. `entries` have passed check_allowlist, or its errors are reported next to these."""
    errors, notes, used = [], [], set()
    allowed = {(e["ecosystem"], e["package"], e["advisory"]): e for e in entries if isinstance(e, dict) and set(e) == FIELDS}
    for ecosystem, package, advisory, severity, detail in sorted(found):
        line = f"{severity} {ecosystem} {package} {advisory}: {detail}"
        key = (ecosystem, package, advisory)
        if key in allowed:
            used.add(key)
            notes.append(f"allowed until {allowed[key]['expires']}: {line}")
        elif severity == "low":
            notes.append(f"does not fail the check: {line}")
        else:
            errors.append(line)
    for key in allowed:
        if key not in used and key[0] in scanned:
            notes.append(f"::warning::allow-list: {key[2]} ({key[0]} {key[1]}) matches nothing any more, remove it")
    return errors, notes


def run(*command):
    exe = shutil.which(command[0])
    if not exe:
        sys.exit(f"{command[0]} is required")
    # with_retries does the retrying: pnpm would add more than a minute to every attempt with its own.
    env = {**os.environ, "npm_config_fetch_retries": "0"}
    # The exit code says little: pnpm gives 1 for an advisory and for no answer, dotnet 0 for an advisory. The output decides.
    try:
        return subprocess.run([exe, *command[1:]], cwd=ROOT, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=300)
    except subprocess.TimeoutExpired:
        raise NotScanned(f"{' '.join(command)} gave no answer in 5 minutes")


def scan_npm():
    r = run("pnpm", "audit", "--json")
    return parse_npm(r.stdout or r.stderr)


def scan_nuget():
    r = run("dotnet", "restore", SOLUTION)
    if r.returncode:
        raise NotScanned(f"dotnet restore failed: {(r.stdout + r.stderr).strip()[-500:]}")
    r = run("dotnet", "list", SOLUTION, "package", "--vulnerable", "--include-transitive", "--format", "json")
    if r.returncode:
        raise NotScanned((r.stderr + r.stdout).strip()[:500])
    with open(os.path.join(ROOT, SOLUTION), encoding="utf-8") as f:
        return parse_nuget(r.stdout, len(re.findall(r"<Project\s", f.read())))


def with_retries(scan, waits=WAITS):
    for wait in (*waits, None):
        try:
            return scan()
        except NotScanned as e:
            if wait is None:
                raise
            print(f"no answer, trying again in {wait} s: {e}", flush=True)
            time.sleep(wait)


def check(scans, entries, today, waits=WAITS):
    """Prints the outcome and returns the exit code."""
    errors, not_scanned, found, scanned = check_allowlist(entries, today), [], [], []
    for name, scan in scans.items():
        try:
            found += with_retries(scan, waits)
            scanned.append(name)
        except NotScanned as e:
            not_scanned.append((name, " ".join(str(e).split())))
    more, notes = judge(found, entries, scanned)
    errors += more
    for note in notes:
        print(note)
    for e in errors:
        print(f"::error::{e}")
    for name, why in not_scanned:
        print(f"::error::The {name} dependencies were NOT scanned: the registry gave no usable answer after {len(waits) + 1} attempts. "
              f"This is not a finding and says nothing about the change; run the job again. Answer: {why}")
    if more:
        print("Update the package, or see 'When the check fails' in docs/security-notes-dependencies.md")
    if not errors and not not_scanned:
        print(f"no advisory that fails the check: {', '.join(scanned)}")
    return 1 if errors else 2 if not_scanned else 0


def self_test():
    import contextlib
    import io

    today = datetime.date(2026, 12, 23)
    ghsa = "GHSA-aaaa-bbbb-cccc"

    def npm(severity=None):
        advisory = {"id": 1, "module_name": "p", "github_advisory_id": ghsa, "severity": severity, "title": "t", "findings": [{"paths": ["a>p"]}]}
        return json.dumps({"advisories": {"1": advisory} if severity else {}, "metadata": {"totalDependencies": 3}})

    def nuget(severity=None, projects=2, **more):
        package = {"id": "p", "resolvedVersion": "1.0.0", "vulnerabilities": [{"severity": severity, "advisoryurl": f"https://github.com/advisories/{ghsa}"}]}
        one = {"path": "C:\\r\\A.csproj", **({"frameworks": [{"framework": "net10.0", "transitivePackages": [package]}]} if severity else {})}
        return json.dumps({"projects": [one] * projects, **more})

    def entry(**change):
        return {"ecosystem": "npm", "advisory": ghsa, "package": "p", "reason": "r", "expires": "2027-01-31", **change}

    def outcome(npm_text, nuget_text, *entries):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check({"npm": lambda: parse_npm(npm_text), "nuget": lambda: parse_nuget(nuget_text, 2)}, entries, today, waits=(0,))
        return code, out.getvalue()

    unreachable = json.dumps({"error": {"code": "ENOTFOUND", "message": "request failed"}})
    cases = (
        ("clean", 0, "no advisory", npm(), nuget()),
        ("low", 0, "does not fail", npm("low"), nuget("Low")),
        ("npm moderate", 1, ghsa, npm("moderate"), nuget()),
        ("npm critical", 1, ghsa, npm("critical"), nuget()),
        ("nuget moderate, transitive", 1, "1.0.0 in A.csproj", npm(), nuget("Moderate")),
        ("allowed", 0, "allowed until 2027-01-31", npm("high"), nuget(), entry()),
        ("allowed, last day", 0, "allowed until", npm("high"), nuget(), entry(expires="2026-12-23")),
        ("allowed for npm only", 1, "nuget p", npm("high"), nuget("High"), entry()),
        ("another package", 1, "matches nothing", npm("high"), nuget(), entry(package="q")),
        ("another advisory", 1, "matches nothing", npm("high"), nuget(), entry(advisory="GHSA-aaaa-bbbb-dddd")),
        ("expired", 1, "expired on 2026-12-22", npm("high"), nuget(), entry(expires="2026-12-22")),
        ("expired and unused", 1, "expired on", npm(), nuget(), entry(expires="2026-12-22")),
        ("too long", 1, "more than 180 days", npm("high"), nuget(), entry(expires="2028-01-01")),
        ("no date", 1, "YYYY-MM-DD", npm("high"), nuget(), entry(expires="never")),
        ("no reason", 1, "none empty", npm("high"), nuget(), entry(reason=" ")),
        ("missing field", 1, "exactly the fields", npm("high"), nuget(), {k: v for k, v in entry().items() if k != "expires"}),
        ("twice", 1, "listed twice", npm("high"), nuget(), entry(), entry()),
        ("npm unreachable", 2, "npm dependencies were NOT scanned", unreachable, nuget()),
        ("npm unreachable, nuget advisory", 1, "npm dependencies were NOT scanned", unreachable, nuget("High")),
        ("npm garbage", 2, "NOT scanned", "<html>502</html>", nuget()),
        ("npm empty", 2, "NOT scanned", "", nuget()),
        ("npm nothing checked", 2, "NOT scanned", json.dumps({"advisories": {}, "metadata": {"totalDependencies": 0}}), nuget()),
        ("nuget problem", 2, "nuget dependencies were NOT scanned", npm(), nuget(problems=[{"level": "error", "text": "no source"}])),
        ("nuget project missing", 2, "1 projects were checked", npm(), nuget(projects=1)),
        ("unused entry of an unscanned registry", 2, "NOT scanned", unreachable, nuget(), entry()),
    )
    for name, code, text, *args in cases:
        got, out = outcome(*args)
        assert got == code and text in out, f"{name}: expected {code} with '{text}', got {got}:\n{out}"
    assert "matches nothing" not in outcome(unreachable, nuget(), entry())[1]
    answers = iter((unreachable, npm()))
    with contextlib.redirect_stdout(io.StringIO()):
        assert check({"npm": lambda: parse_npm(next(answers))}, [], today, waits=(0,)) == 0, "a second attempt must count"
    print("self-test passed")
    return 0


def main():
    if "--self-test" in sys.argv:
        return self_test()
    scans = {"npm": scan_npm, "nuget": scan_nuget}
    wanted = [name for name in scans if f"--{name}" in sys.argv]
    with open(ALLOWLIST, encoding="utf-8") as f:
        entries = json.load(f)["entries"]
    return check({name: scans[name] for name in wanted or scans}, entries, datetime.date.today())


if __name__ == "__main__":
    sys.exit(main())
