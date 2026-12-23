// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join, resolve } from "node:path";

// BCHAT-089: a failed `npm publish` must fail the run, and only a version that npm serves may be tagged and released. These tests run the
// committed steps of publish-widget.yml the way GitHub does (`bash -e`, no pipefail) with stub npm, gh and git commands; nothing reaches
// npm or GitHub.
// A step starts many processes, which is slow on Windows.
vi.setConfig({ testTimeout: 30_000 });

const lines = readFileSync(resolve(__dirname, "../../../.github/workflows/publish-widget.yml"), "utf8").split(/\r?\n/);
const indent = (l: string) => l.length - l.trimStart().length;

/** The `run: |` script of the step with this name. */
function step(name: string): string {
  const start = lines.findIndex((l) => l.trim() === `- name: ${name}`);
  expect(start, `step "${name}"`).toBeGreaterThan(-1);
  const run = lines.findIndex((l, n) => n > start && l.trim() === "run: |");
  const pad = indent(lines[run + 1]);
  const out: string[] = [];
  for (let n = run + 1; n < lines.length && (lines[n].trim() === "" || indent(lines[n]) >= pad); n++) out.push(lines[n].slice(pad));
  return out.join("\n");
}

/** The lines of one job. */
function job(name: string): string {
  const start = lines.indexOf(`  ${name}:`);
  const end = lines.findIndex((l, n) => n > start && /^ {2}[a-z]\w*:$/.test(l));
  return lines.slice(start, end < 0 ? undefined : end).join("\n");
}

// On Windows a bare `bash` can be the WSL launcher; use the one of Git.
const bash = process.platform === "win32" ? resolve(process.env.ProgramFiles ?? "C:/Program Files", "Git/usr/bin/bash.exe") : "bash";
const unixPath = process.platform === "win32" ? resolve(process.env.ProgramFiles ?? "C:/Program Files", "Git/usr/bin") + delimiter : "";

const PACKAGE = "@synthetic/pkg";
const TARBALL = "synthetic tarball";
const INTEGRITY = `sha512-${createHash("sha512").update(TARBALL).digest("base64")}`;

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "publish-widget-"));
  for (const d of ["bin", "artifacts", "packages/chat-widget"]) mkdirSync(join(dir, d), { recursive: true });
  writeFileSync(join(dir, "artifacts/pkg.tgz"), TARBALL);
  writeFileSync(join(dir, "packages/chat-widget/package.json"), JSON.stringify({ version: "9.9.9" }));
  writeFileSync(join(dir, "CHANGELOG.md"), "## 9.9.9\n\n- Something.\n");
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

/** A stub command: logs its arguments to calls.log, then runs `body`. `count` holds how often it was called. */
function stub(name: string, body: string) {
  const script = `#!/usr/bin/env bash
echo "${name} $*" >> "$RUNNER_TEMP/calls.log"
count=$(grep -c "^${name} " "$RUNNER_TEMP/calls.log")
${body}
`;
  writeFileSync(join(dir, "bin", name), script, { mode: 0o755 });
}

function run(name: string, env: Record<string, string> = {}) {
  writeFileSync(join(dir, "step.sh"), step(name));
  const temp = dir.replace(/\\/g, "/");
  const { status, stdout, stderr } = spawnSync(bash, ["-e", "step.sh"], {
    cwd: dir,
    encoding: "utf8",
    env: {
      ...process.env,
      PATH: join(dir, "bin") + delimiter + unixPath + process.env.PATH,
      RUNNER_TEMP: temp,
      GITHUB_STEP_SUMMARY: `${temp}/summary.md`,
      GITHUB_OUTPUT: `${temp}/output.txt`,
      GITHUB_REPOSITORY: "synthetic/repo",
      PACKAGE,
      VERSION: "9.9.9",
      CHANGELOG: "CHANGELOG.md",
      CHANGELOG_AWK: '/^## / { if (found) exit; if ($2 == v) { found = 1; next } } found { print }',
      ...env,
    },
  });
  const read = (f: string) => (existsSync(join(dir, f)) ? readFileSync(join(dir, f), "utf8") : "");
  return { status, out: stdout + stderr, calls: read("calls.log"), summary: read("summary.md"), output: read("output.txt") };
}

describe("Publish", () => {
  const env = { DIST_TAG: "latest", FIRST_PUBLISH: "false", NODE_AUTH_TOKEN: "" };
  const npm = (publish: string, view = "exit 1") => stub("npm", `if [ "$1" = view ]; then ${view}; fi\n${publish}`);

  it("fails when npm publish fails, with the npm output and the hint", () => {
    npm('echo "npm error code E401" >&2; exit 1');
    const r = run("Publish", env);
    expect(r.status).toBe(1);
    expect(r.out).toContain("npm error code E401");
    expect(r.out).toContain("::error::npm publish of @synthetic/pkg@9.9.9 failed");
    expect(r.summary).toBe("");
  });

  it("succeeds when npm publish succeeds", () => {
    npm('echo "+ @synthetic/pkg@9.9.9"');
    const r = run("Publish", env);
    expect(r.status, r.out).toBe(0);
    expect(r.out).toContain("+ @synthetic/pkg@9.9.9");
    expect(r.summary).toContain("Published @synthetic/pkg@9.9.9");
  });

  it("accepts a version another run published in the meantime", () => {
    npm('echo "npm error 403 You cannot publish over the previously published versions: 9.9.9." >&2; exit 1');
    const r = run("Publish", env);
    expect(r.status, r.out).toBe(0);
    expect(r.out).toContain("published by another run");
    expect(r.summary).toBe("");
  });

  it("does not publish a version that is on npm (a rerun after a publish)", () => {
    npm("exit 1", "echo 9.9.9; exit 0");
    const r = run("Publish", env);
    expect(r.status, r.out).toBe(0);
    expect(r.calls).not.toContain("npm publish");
  });
});

describe("Confirm the version on npm", () => {
  const env = { CONFIRM_ATTEMPTS: "3", CONFIRM_DELAY: "0" };

  it("passes when npm serves this run's tarball", () => {
    stub("npm", `echo "${INTEGRITY}"`);
    const r = run("Confirm the version on npm", env);
    expect(r.status, r.out).toBe(0);
    expect(r.calls.match(/^npm /gm)).toHaveLength(1);
  });

  it("waits for a version that becomes visible late", () => {
    stub("npm", `if [ "$count" -lt 3 ]; then echo "npm error code E404" >&2; exit 1; fi\necho "${INTEGRITY}"`);
    expect(run("Confirm the version on npm", env).status).toBe(0);
  });

  it.each([
    ["E404", 'echo "npm error code E404" >&2; exit 1'],
    ["a registry error", 'echo "npm error code E503" >&2; exit 1'],
    ["an empty answer", "exit 0"],
  ])("fails when the version never appears: %s", (_name, body) => {
    stub("npm", body);
    const r = run("Confirm the version on npm", env);
    expect(r.status).toBe(1);
    expect(r.out).toContain("nothing is tagged or released");
    expect(r.calls.match(/^npm /gm)).toHaveLength(3);
  });

  it("fails at once when npm has other contents under this version", () => {
    stub("npm", 'echo "sha512-other"');
    const r = run("Confirm the version on npm", env);
    expect(r.status).toBe(1);
    expect(r.out).toContain("differs from the tarball this run packed");
    expect(r.calls.match(/^npm /gm)).toHaveLength(1);
  });
});

describe("the release job", () => {
  it("runs only after a successful publish job and confirms npm before it tags", () => {
    const text = job("release");
    expect(text).toMatch(/^ {4}needs: \[check, publish\]$/m);
    // A job-level `if` (always(), !cancelled()) or a tolerated failure would let it tag after a failed publish.
    expect(text).not.toMatch(/^ {4}if:/m);
    expect(text + job("publish")).not.toContain("continue-on-error");
    const confirm = text.indexOf("- name: Confirm the version on npm");
    expect(confirm).toBeGreaterThan(-1);
    expect(text.indexOf("- name: Tag and GitHub release")).toBeGreaterThan(confirm);
    // Every write to GitHub is in the step after the check.
    expect(text.slice(0, confirm)).not.toMatch(/\bgh (api|release)\b/);
  });

  // The stub keeps the tag and the release as files, like GitHub would. `race`: another run creates them just before this one does.
  const gh = (race = false, broken = false) => {
    stub("tar", 'echo "standalone"');
    stub(
      "gh",
      `cd "$RUNNER_TEMP"
case "$1 $2 $*" in
  "api "*git/refs*) ${broken ? "exit 1" : ":"}; ${race ? "touch tag" : ":"}; [ ! -e tag ] || { echo "Reference already exists" >&2; exit 1; }; touch tag;;
  "api "*git/ref/tags*) [ -e tag ];;
  "release view "*--json*) cat release;;
  "release view "*) [ -e release ];;
  "release create "*) ${race ? "touch release" : ":"}; [ ! -e release ] || { echo "already exists" >&2; exit 1; }; cp notes.md release;;
  "release edit "*) cp existing-notes.md release;;
  *) exit 9;;
esac`,
    );
  };
  const env = { PRERELEASE: "false", SHA: "0123456789012345678901234567890123456789" };
  const release = () => readFileSync(join(dir, "release"), "utf8");

  it("creates the tag and the release", () => {
    gh();
    const r = run("Tag and GitHub release", env);
    expect(r.status, r.out).toBe(0);
    expect(r.calls).toContain("ref=refs/tags/chat-widget-v9.9.9 -f sha=0123456789");
    expect(release()).toContain("- Something.");
    expect(release()).toContain("Subresource Integrity");
  });

  it("finishes a release that was tagged but not created, and keeps a complete one", () => {
    gh();
    writeFileSync(join(dir, "tag"), "");
    expect(run("Tag and GitHub release", env).status).toBe(0);
    const first = release();
    const again = run("Tag and GitHub release", env);
    expect(again.status, again.out).toBe(0);
    expect(release()).toBe(first);
    expect(again.calls).not.toMatch(/git\/refs|release edit/);
  });

  it("adds the hash to an existing release without one, once", () => {
    gh();
    writeFileSync(join(dir, "tag"), "");
    writeFileSync(join(dir, "release"), "Old notes.\n");
    run("Tag and GitHub release", env);
    expect(run("Tag and GitHub release", env).status).toBe(0);
    expect(release()).toContain("Old notes.");
    expect(release().match(/Subresource Integrity/g)).toHaveLength(1);
  });

  it("accepts a tag and a release another run created at the same time", () => {
    gh(true);
    const r = run("Tag and GitHub release", env);
    expect(r.status, r.out).toBe(0);
  });

  it("fails when the tag cannot be created", () => {
    gh(false, true);
    const r = run("Tag and GitHub release", env);
    expect(r.status).toBe(1);
    expect(r.calls).not.toContain("release create");
  });
});

describe("Decide", () => {
  const name = "Decide (version, changed?, on npm?, newer?, publish?)";
  const manual = { EVENT: "workflow_dispatch", REF_TYPE: "branch", REF_NAME: "main", DRY_RUN: "false", BEFORE: "", PR_BASE: "", BASE_REF: "" };
  const push = { ...manual, EVENT: "push", DRY_RUN: "", BEFORE: "1".repeat(40) };
  const setup = (o: { versions: string[]; released?: boolean; before?: string }) => {
    stub("npm", `echo '${JSON.stringify(o.versions)}'`);
    stub("gh", o.released ? "exit 0" : "exit 1");
    stub("git", `if [ "$1" = show ]; then echo '{"version":"${o.before ?? "9.9.8"}"}'; fi`);
  };

  it.each([
    ["a new version pushed to main is published", push, { versions: ["9.9.8"] }, true],
    ["a version on npm with its release is left alone", manual, { versions: ["9.9.9"], released: true }, false],
    ["a manual run finishes a version that was published but not released", manual, { versions: ["9.9.9"] }, true],
    ["so does a full rerun of the push that bumped it", { ...push, RUN_ATTEMPT: "2" }, { versions: ["9.9.9"] }, true],
    ["a first run of a push does not (a revert to an old version)", { ...push, RUN_ATTEMPT: "1" }, { versions: ["9.9.9"] }, false],
    ["nor does a rerun of a push that did not change the version", { ...push, RUN_ATTEMPT: "2" }, { versions: ["9.9.9"], before: "9.9.9" }, false],
    ["a dry run publishes nothing", { ...manual, DRY_RUN: "true" }, { versions: ["9.9.9"] }, false],
  ])("%s", (_name, env, state, publish) => {
    setup(state);
    const r = run(name, env);
    expect(r.status, r.out).toBe(0);
    expect(r.output).toContain(`publish=${publish}\n`);
  });

  it("fails when npm cannot be read", () => {
    setup({ versions: [] });
    stub("npm", 'echo "npm error code E503" >&2; exit 1');
    expect(run(name, push).status).toBe(1);
  });
});
