#!/usr/bin/env python3
"""Fails when a Dockerfile installs npm packages without the repository's .npmrc, which turns install scripts off (BCHAT-044).

    python infra/ci/check_dockerfile_installs.py             # every Dockerfile of the repository
    python infra/ci/check_dockerfile_installs.py --self-test

The stage that installs, or the stage it is built FROM, must COPY .npmrc before the install.
"""
import os
import re
import sys

from check_dockerfile_pins import ROOT, dockerfiles

FROM = re.compile(r"^\s*FROM\s+(?:--platform=\S+\s+)?(\S+)(?:\s+AS\s+(\S+))?", re.IGNORECASE)
COPY = re.compile(r"^\s*(?:COPY|ADD)\s+(?!.*--from=).*(?:^|\s)(?:\./)?\.npmrc\s", re.IGNORECASE)
INSTALL = re.compile(r"\b(?:pnpm|npm|yarn)\b[^&|;]*?\s(?:install|i|ci|add|deploy)\b")
SCRIPTS_ON = re.compile(r"ignore[-_]scripts[= ]+[\"']?false", re.IGNORECASE)


def check_text(text, name):
    errors, stages, covered, installs = [], {}, False, 0
    alias = None
    lines = [line for line in text.splitlines() if not line.lstrip().startswith("#")]
    for line in re.sub(r"\\\n\s*", " ", "\n".join(lines)).splitlines():
        m = FROM.match(line)
        if m:
            covered = stages.get(m.group(1).lower(), False)
            alias = (m.group(2) or "").lower()
        elif COPY.match(line):
            covered = True
        elif re.match(r"\s*RUN\s", line, re.IGNORECASE) and INSTALL.search(line):
            installs += 1
            if not covered:
                errors.append(f"{name}: '{line.strip()}' runs without the repository's .npmrc (COPY it first)")
        if SCRIPTS_ON.search(line):
            errors.append(f"{name}: '{line.strip()}' turns install scripts on")
        if alias:
            stages[alias] = covered
    return errors, installs


def self_test():
    ok = ("FROM n AS a\nCOPY package.json .npmrc ./\nRUN pnpm install --frozen-lockfile\n",
          "FROM n AS a\nCOPY package.json \\\n  .npmrc ./\nFROM a AS b\nRUN pnpm install --prod\n",
          "FROM n\nRUN pnpm --filter x build\n", "FROM n\nRUN apt-get install -y curl\n")
    bad = ("FROM n\nCOPY package.json ./\nRUN pnpm install\n", "FROM n\nRUN pnpm install\nCOPY .npmrc ./\n", "FROM n\nRUN npm ci\n",
           "FROM n\n# COPY .npmrc ./\nRUN npm ci\n", "FROM n AS a\nCOPY .npmrc ./\nFROM n AS b\nRUN corepack enable && pnpm --filter x install\n",
           "FROM n\nCOPY .npmrc ./\nRUN pnpm install --ignore-scripts=false\n", "FROM n\nCOPY .npmrc ./\nENV npm_config_ignore_scripts=false\n")
    for text in ok:
        assert not check_text(text, "ok")[0], f"must pass: {text!r}"
    for text in bad:
        assert check_text(text, "bad")[0], f"not caught: {text!r}"
    print("self-test passed")
    return 0


def main():
    if "--self-test" in sys.argv:
        return self_test()
    errors, installs = [], 0
    with open(os.path.join(ROOT, ".npmrc"), encoding="utf-8") as f:
        if not re.search(r"^ignore-scripts=true$", f.read(), re.MULTILINE):
            errors.append(".npmrc does not set ignore-scripts=true")
    for name in dockerfiles():
        with open(os.path.join(ROOT, name), encoding="utf-8") as f:
            found, n = check_text(f.read(), name)
        errors += found
        installs += n
    if not installs:
        errors.append("no npm install found in any Dockerfile: the check no longer recognises them")
    for e in errors:
        print(f"ERROR: {e}")
    if not errors:
        print(f"{installs} npm installs in Dockerfiles, all with the repository's .npmrc")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
