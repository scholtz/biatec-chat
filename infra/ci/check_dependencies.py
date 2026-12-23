#!/usr/bin/env python3
"""Fails when a locked npm or NuGet dependency has a known advisory (BCHAT-046).

    python infra/ci/check_dependencies.py             # npm (pnpm-lock.yaml, development packages included) and NuGet (backend, transitive)
    python infra/ci/check_dependencies.py --npm       # one of the two; also --nuget
    python infra/ci/check_dependencies.py --unreachable-warns   # the stage deploy: an unreachable registry is a warning, nothing else is
    python infra/ci/check_dependencies.py --self-test

Advisories of moderate severity and above fail, low ones are printed. An advisory that cannot be fixed yet goes on
infra/ci/dependency-allowlist.json with a reason and an expiry date (docs/security-notes-dependencies.md); an expired entry fails.
Exit code 1: an advisory, a bad allow-list, or pnpm's own ignore list (auditConfig). Exit code 2: a registry could not be reached, so nothing
is known either way. Exit code 3: there was an answer, but not a usable one.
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
NETWORK = re.compile(r"\b(?:ENOTFOUND|EAI_AGAIN|ECONNREFUSED|ECONNRESET|ECONNABORTED|EHOSTUNREACH|ENETUNREACH|EPIPE|ETIMEDOUT|ESOCKETTIMEDOUT|ERR_SOCKET_TIMEOUT)\b"
                     r"|network timeout at")
ALL_PACKAGES = ("--production=false", "--dev=false", "--optional=true", "--config.only=all")
OUTAGE = r"(?:408|429|5\d\d)\b"  # HTTP statuses of a registry that is down or overloaded
# How .NET words a network failure, on Windows and on Linux.
DOTNET_NETWORK = re.compile(r"No such host|Name or service not known|Temporary failure in name resolution|Resource temporarily unavailable|actively refused"
                            r"|Connection refused|timed out|HttpClient\.Timeout|connected party did not properly respond|No route to host|unreachable (?:host|network)"
                            r"|Network is unreachable|Connection reset|forcibly closed", re.IGNORECASE)


class NotScanned(Exception):
    """The answer is not an audit result."""


class Unreachable(NotScanned):
    """No answer from the registry. Only what is recognised as an outage counts: the stage deploy goes on after it."""


def npm_failure(code, message):
    outage = NETWORK.search(f"{code} {message}") or re.search(rf"audit endpoint .* responded with {OUTAGE}", message)
    return (Unreachable if outage else NotScanned)(f"{code}: {message}")


def nuget_failure(text):
    """dotnet has no error code for it: a remote source failed, and the text says that the network or the server was down. A certificate
    error, a status such as 401 or 404, or an answer that is not a NuGet index is not an outage."""
    statuses = re.findall(r"does not indicate success: (\d+)", text)
    outage = (re.search(r"Unable to load the service index|Failed to retrieve information about .* from remote source", text)
              and (statuses or DOTNET_NETWORK.search(text)) and all(re.match(OUTAGE, s) for s in statuses)
              and not re.search(r"\bSSL\b|certificate", text, re.IGNORECASE)
              and set(re.findall(r"error (NU\d+)", text)) <= {"NU1301"})
    return (Unreachable if outage else NotScanned)(text.strip()[-800:])


def check_audit_config(workspace, package):
    """pnpm leaves the advisories that auditConfig ignores out of its answer, with no reason and no date."""
    found = []
    if any(re.search(r"\bauditConfig\b", line) for line in workspace.splitlines() if not line.lstrip().startswith("#")):
        found.append("pnpm-workspace.yaml")
    if "auditConfig" in (json.loads(package).get("pnpm") or {}):
        found.append("package.json")
    return [f"{name} sets auditConfig, which hides advisories from this check. Remove it and use infra/ci/dependency-allowlist.json" for name in found]


def parse_npm(text):
    """(ecosystem, package, advisory, severity, detail) of each advisory in the output of `pnpm audit --json`."""
    data = parse_json(text)
    if "error" in data:
        error = data["error"] if isinstance(data["error"], dict) else {"message": data["error"]}
        raise npm_failure(error.get("code"), str(error.get("message")))
    if not isinstance(data.get("advisories"), dict) or not data.get("metadata", {}).get("totalDependencies"):
        raise NotScanned("the answer is not an audit result: no advisories field, or no dependencies were checked")
    counts = data["metadata"].get("vulnerabilities")
    if not isinstance(counts, dict):
        raise NotScanned("the answer has no count of the advisories")
    if sum(counts.values()) > len(data["advisories"]):
        raise NotScanned(f"the answer counts {sum(counts.values())} advisories but lists {len(data['advisories'])}: some are hidden, by pnpm's auditConfig for example")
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
        raise nuget_failure("; ".join(str(p.get("text", p)) for p in data["problems"]))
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
    env = {**os.environ, "npm_config_fetch_retries": "0", "DOTNET_CLI_UI_LANGUAGE": "en"}
    # The exit code says little: pnpm gives 1 for an advisory and for no answer, dotnet 0 for an advisory. The output decides.
    try:
        return subprocess.run([exe, *command[1:]], cwd=ROOT, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=300)
    except subprocess.TimeoutExpired:
        raise Unreachable(f"{' '.join(command)} gave no answer in 5 minutes")


def scan_npm(run=run):
    # Explicit, because these settings in .npmrc or pnpm-workspace.yaml leave packages out, together with their advisories and the counts.
    # `only` has no flag that works, just --config.only; a value other than prod and dev means everything.
    r = run("pnpm", "audit", "--json", *ALL_PACKAGES)
    return parse_npm(r.stdout or r.stderr)


def scan_nuget(run=run):
    restore = run("dotnet", "restore", SOLUTION)
    try:
        if restore.returncode:
            raise nuget_failure(f"dotnet restore failed: {restore.stdout}{restore.stderr}")
        r = run("dotnet", "list", SOLUTION, "package", "--vulnerable", "--include-transitive", "--format", "json")
        if r.returncode:
            raise nuget_failure(r.stderr + r.stdout)
        with open(os.path.join(ROOT, SOLUTION), encoding="utf-8") as f:
            return parse_nuget(r.stdout, len(re.findall(r"<Project\s", f.read())))
    except Unreachable as e:
        # NuGet was lost only after it had named an advisory of moderate severity or above: that must not pass as an outage.
        known = sorted({line.strip() for line in (restore.stdout + restore.stderr).splitlines() if re.search(r"\bNU190[234]\b", line)})
        if known:
            raise NotScanned(f"dotnet restore reported advisories before NuGet became unreachable: {'; '.join(known)}") from e
        raise


def with_retries(scan, waits=WAITS):
    unusable = None  # an attempt that got further than the network counts more than an outage in a later one
    for wait in (*waits, None):
        try:
            return scan()
        except NotScanned as e:
            if not isinstance(e, Unreachable):
                unusable = e
            if wait is None:
                raise unusable or e
            print(f"no usable answer, trying again in {wait} s: {e}", flush=True)
            time.sleep(wait)


def check(scans, entries, today, waits=WAITS, config_errors=(), unreachable_warns=False):
    """Prints the outcome and returns the exit code."""
    errors, not_scanned, found, scanned = [*config_errors, *check_allowlist(entries, today)], [], [], []
    for name, scan in scans.items():
        try:
            found += with_retries(scan, waits)
            scanned.append(name)
        except NotScanned as e:
            not_scanned.append((name, isinstance(e, Unreachable), " ".join(str(e).split())))
    more, notes = judge(found, entries, scanned)
    errors += more
    for note in notes:
        print(note)
    for e in errors:
        print(f"::error::{e}")
    code = 1 if errors else 0
    for name, unreachable, why in not_scanned:
        attempts = f"after {len(waits) + 1} attempts"
        if not unreachable:
            code = code or 3
            print(f"::error::The {name} dependencies were NOT scanned: no usable answer {attempts}. Answer: {why}")
            continue
        text = f"The {name} dependencies were NOT scanned: the registry could not be reached {attempts}. This is not a finding and says nothing about the change"
        if unreachable_warns:
            print(f"::warning::{text}. Answer: {why}")
            summarize(f"**Warning.** {text}. The deploy goes on; run the workflow `dependency-scan` when the registry is back.")
        else:
            code = code or 2
            print(f"::error::{text}; run the job again. Answer: {why}")
    if more:
        print("Update the package, or see 'When the check fails' in docs/security-notes-dependencies.md")
    if not errors and not not_scanned:
        print(f"no advisory that fails the check: {', '.join(scanned)}")
    return code


def summarize(text):
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n\n")


def self_test():
    import contextlib
    import io

    today = datetime.date(2026, 12, 23)
    ghsa = "GHSA-aaaa-bbbb-cccc"

    def npm(severity=None, hidden=0):
        advisory = {"id": 1, "module_name": "p", "github_advisory_id": ghsa, "severity": severity, "title": "t", "findings": [{"paths": ["a>p"]}]}
        return json.dumps({"advisories": {"1": advisory} if severity else {}, "metadata": {"totalDependencies": 3, "vulnerabilities": {"low": 0, "high": bool(severity) + hidden}}})

    def nuget(severity=None, projects=2, **more):
        package = {"id": "p", "resolvedVersion": "1.0.0", "vulnerabilities": [{"severity": severity, "advisoryurl": f"https://github.com/advisories/{ghsa}"}]}
        one = {"path": "C:\\r\\A.csproj", **({"frameworks": [{"framework": "net10.0", "transitivePackages": [package]}]} if severity else {})}
        return json.dumps({"projects": [one] * projects, **more})

    def entry(**change):
        return {"ecosystem": "npm", "advisory": ghsa, "package": "p", "reason": "r", "expires": "2027-01-31", **change}

    def outcome(npm_text, nuget_text, *entries, **options):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check({"npm": lambda: parse_npm(npm_text), "nuget": lambda: parse_nuget(nuget_text, 2)}, entries, today, waits=(0,), **options)
        return code, out.getvalue()

    def npm_error(code, message="request failed"):
        return json.dumps({"error": {"code": code, "message": message}})

    def bad_response(status):
        return npm_error("ERR_PNPM_AUDIT_BAD_RESPONSE", f"The audit endpoint (at https://r/-/npm/v1/security/audits) responded with {status}: x")

    unreachable = npm_error("ENOTFOUND")
    no_index = "Unable to load the service index for source https://api.nuget.org/v3/index.json"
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
        ("npm down", 2, "could not be reached", bad_response(503), nuget()),
        ("npm endpoint retired", 3, "no usable answer", bad_response(410), nuget()),
        ("npm certificate", 3, "no usable answer", npm_error("CERT_HAS_EXPIRED"), nuget()),
        ("npm garbage", 3, "NOT scanned", "<html>502</html>", nuget()),
        ("npm empty", 3, "NOT scanned", "", nuget()),
        ("npm hides an advisory", 3, "counts 1 advisories but lists 0", npm(hidden=1), nuget()),
        ("npm hides one of two", 3, "counts 2 advisories but lists 1", npm("low", hidden=1), nuget()),
        ("npm without a count", 3, "no count", json.dumps({"advisories": {}, "metadata": {"totalDependencies": 3}}), nuget()),
        ("npm nothing checked", 3, "NOT scanned", json.dumps({"advisories": {}, "metadata": {"totalDependencies": 0}}), nuget()),
        ("nuget problem", 3, "nuget dependencies were NOT scanned", npm(), nuget(problems=[{"level": "error", "text": "no source"}])),
        ("nuget unreachable", 2, "could not be reached", npm(), nuget(problems=[{"text": f"{no_index}. No such host is known."}])),
        ("nuget project missing", 3, "1 projects were checked", npm(), nuget(projects=1)),
        ("unused entry of an unscanned registry", 2, "NOT scanned", unreachable, nuget(), entry()),
    )
    for name, code, text, *args in cases:
        got, out = outcome(*args)
        assert got == code and text in out, f"{name}: expected {code} with '{text}', got {got}:\n{out}"
        # In the stage deploy only an unreachable registry turns into a warning; every other outcome is the same.
        got, out = outcome(*args, unreachable_warns=True)
        assert got == (0 if code == 2 else code), f"{name}, --unreachable-warns: got {got}:\n{out}"
        assert code != 2 or ("::warning::The" in out and "::error::" not in out and "no advisory" not in out), f"{name}, --unreachable-warns:\n{out}"
    for text, expected in ((f"error NU1301: {no_index}. Name or service not known (api.nuget.org:443)", Unreachable),
                           (f"{no_index}. Resource temporarily unavailable (api.nuget.org:443)", Unreachable),
                           (f"{no_index}. Connection refused (127.0.0.1:9)", Unreachable),
                           (f"{no_index}. The HTTP request to 'GET https://api.nuget.org/v3/index.json' has timed out after 100000ms.", Unreachable),
                           (f"{no_index}.", NotScanned),
                           (f"{no_index}. The content at 'https://api.nuget.org/v3/index.json' is not a valid JSON object.", NotScanned),
                           (f"{no_index}. The source does not have the 'version' property.", NotScanned),
                           (f"{no_index}. Response status code does not indicate success: 503 (Service Unavailable).", Unreachable),
                           (f"{no_index}. Response status code does not indicate success: 401 (Unauthorized).", NotScanned),
                           (f"{no_index}. The SSL connection could not be established. Connection reset by peer", NotScanned),
                           (f"error NU1301: {no_index}. Connection refused. error NU1101: Unable to find package X.", NotScanned),
                           ("error NU1301: The local source '/x' doesn't exist.", NotScanned), ("error MSB1009: Project file does not exist.", NotScanned)):
        assert type(nuget_failure(text)) is expected, f"{text}: expected {expected.__name__}"
    for workspace, package, count in (("packages:\n  - a\n# auditConfig: no\n", "{}", 0), ("auditConfig:\n  ignoreGhsas: [GHSA-a]\n", "{}", 1),
                                      ('"auditConfig": {ignoreCves: [a]}\n', "{}", 1), ("", '{"pnpm": {"auditConfig": {"ignoreCves": ["a"]}}}', 1),
                                      ("auditConfig:\n", '{"pnpm": {"auditConfig": {}}}', 2), ("", '{"pnpm": {"overrides": {}}}', 0)):
        errors = check_audit_config(workspace, package)
        assert len(errors) == count, f"auditConfig: {workspace!r} {package!r}: {errors}"
        assert outcome(npm(), nuget(), config_errors=errors, unreachable_warns=True)[0] == bool(count)
    assert "matches nothing" not in outcome(unreachable, nuget(), entry())[1]

    def result(code=0, stdout="", stderr=""):
        return subprocess.CompletedProcess([], code, stdout, stderr)

    def nuget_kind(*results):
        """What one scan, or one per attempt, ends in when the dotnet commands give these results."""
        answers = iter(results)
        with contextlib.redirect_stdout(io.StringIO()):
            try:
                with_retries(lambda: scan_nuget(lambda *_: next(answers)), waits=(0,))
            except NotScanned as e:
                return type(e)

    down = result(1, stderr=f"error: {no_index}. Connection refused")
    for number, expected in ((1901, Unreachable), (1902, NotScanned), (1903, NotScanned), (1904, NotScanned)):
        named = f"A.csproj : warning NU{number}: Package 'p' 1.0.0 has a known vulnerability"
        assert nuget_kind(result(stdout=named), down, result(stdout=named), down) is expected, f"NU{number}, then unreachable"
        assert nuget_kind(*[result(1, f"{named}\nerror NU1301: {no_index}. Connection refused")] * 2) is expected, f"NU{number} in a failed restore"
        assert nuget_kind(result(stdout=named), down, down) is expected, f"NU{number} in the first attempt only"
    commands = []
    scan_npm(lambda *command: commands.append(command) or result(stdout=npm()))
    assert {"--production=false", "--dev=false", "--optional=true", "--config.only=all"} <= set(commands[0]), "a setting could leave packages out"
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
    with open(os.path.join(ROOT, "pnpm-workspace.yaml"), encoding="utf-8") as workspace, open(os.path.join(ROOT, "package.json"), encoding="utf-8") as package:
        config_errors = check_audit_config(workspace.read(), package.read())
    return check({name: scans[name] for name in wanted or scans}, entries, datetime.date.today(), config_errors=config_errors,
                 unreachable_warns="--unreachable-warns" in sys.argv)


if __name__ == "__main__":
    sys.exit(main())
