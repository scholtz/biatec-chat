// The authenticator's contract tests against the repository's own mock Biatec OIDC, started here on 127.0.0.1 (BCHAT-090). No real Biatec OIDC,
// no secrets. Needs Node 22.18+, Flutter, `pnpm install --filter mock-oidc...` and `flutter pub get`. Run from anywhere:
//   MOCK_OIDC_URL=http://127.0.0.1:8089 node infra/ci/authenticator_contract.mjs
//   MOCK_OIDC_URL=http://127.0.0.1:8089 MOCK_DEVICE_PROOF=1 ENROLLMENT_WITH_PROOF=required node infra/ci/authenticator_contract.mjs
//   node infra/ci/authenticator_contract.mjs --self-test
// Without MOCK_DEVICE_PROOF: every contract test file, except the one that needs a mock in proof mode. With it: that file, and the enrollment. The tests skip themselves when something is missing, so a skipped test, or a file in which none ran, fails here.
import { spawn } from "node:child_process";
import { appendFileSync, closeSync, mkdtempSync, openSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const app = join(root, "apps", "biatec_authenticator");
const PROOF_TEST = "test/security/device_proof_test.dart";
const ENROLLMENT_TEST = "test/enrollment/mock_oidc_contract_test.dart";
// These must exist: a renamed or deleted file must not leave the run unnoticed. Change the list together with the file.
const KNOWN_TESTS = [
  "test/approvals/mock_oidc_approval_contract_test.dart",
  "test/channel/mock_oidc_channel_contract_test.dart",
  "test/enrollment/mock_oidc_activation_contract_test.dart",
  ENROLLMENT_TEST,
  "test/links/mock_oidc_link_contract_test.dart",
  PROOF_TEST,
  "test/settings/mock_oidc_settings_contract_test.dart",
];
// The one failure that is "not yet": BCHAT-076, as the app reports the mock's refusal. The test puts it in the reason of its expectation.
const NOT_YET_SYMPTOM = "Recovery code unavailable (401): device proof: missing";
const MAX_THRESHOLD_EUR = "5000"; // the mock's operator ceiling and the test's expectation of it

/** The files to run, from the test files of the app (path and text): the known ones, and new ones found by their name or by MOCK_OIDC_URL. */
export function select(texts, proof) {
  const missing = KNOWN_TESTS.filter((f) => !texts.has(f));
  if (missing.length) throw new Error(`missing contract test: ${missing.join(", ")} (KNOWN_TESTS in infra/ci/authenticator_contract.mjs)`);
  if (proof) return [PROOF_TEST, ENROLLMENT_TEST];
  // ci_filter_test.dart reads the workflow and only names the variable.
  const found = [...texts].filter(([f, text]) => /\/mock_oidc[^/]*_contract_test\.dart$/.test(f) || (text.includes("MOCK_OIDC_URL") && f !== "test/tool/ci_filter_test.dart"));
  return [...new Set([...KNOWN_TESTS, ...found.map(([f]) => f)])].filter((f) => f !== PROOF_TEST).sort();
}

/** Whether a child process has ended, by itself or by a signal (then exitCode stays null). */
export const ended = (child) => child.exitCode !== null || child.signalCode !== null;

/** What is wrong with a run, from the JSON report of `flutter test`. `notYet`: a file that must run and is expected to fail with NOT_YET_SYMPTOM. */
export function evaluate(report, files, exitCode, notYet) {
  const problems = [];
  const suites = new Map();
  const tests = new Map();
  const messages = [];
  let done = false;
  for (const line of report.split("\n").filter((l) => l.startsWith("{"))) {
    const e = JSON.parse(line);
    if (e.type === "suite") suites.set(e.suite.id, e.suite.path.replaceAll("\\", "/"));
    if (e.type === "testStart") tests.set(e.test.id, e.test.suiteID);
    if (e.type === "done") done = true;
    if (e.type === "error") messages.push({ suite: tests.get(e.testID), text: e.error });
    if (e.type === "testDone" && !e.hidden) tests.set(e.testID, { suite: tests.get(e.testID), result: e.skipped ? "skipped" : e.result });
  }
  if (!done) problems.push("the test run did not finish");
  const results = [...tests.values()].filter((t) => typeof t === "object");
  let expectedFailure = false;
  for (const file of files) {
    const count = (result) => results.filter((t) => t.result === result && suites.get(t.suite)?.endsWith("/" + file)).length;
    const [passed, failed, errors, skipped] = ["success", "failure", "error", "skipped"].map(count);
    console.log(`${file}: ${passed} passed, ${failed + errors} failed, ${skipped} skipped`);
    if (passed + failed + errors === 0) problems.push(`${file}: no test ran`);
    if (skipped) problems.push(`${file}: ${skipped} skipped, all of them must run here`);
    if (file === notYet) {
      const seen = messages.filter((m) => suites.get(m.suite)?.endsWith("/" + file));
      if (failed && !errors && seen.length && seen.every((m) => m.text.includes(NOT_YET_SYMPTOM))) expectedFailure = true;
      else if (failed + errors) problems.push(`${file}: failed for another reason than the known "${NOT_YET_SYMPTOM}"`);
      else if (passed) problems.push(`${file} passes with device proofs now: set ENROLLMENT_WITH_PROOF to "required" in ci.yml`);
    } else if (failed + errors) problems.push(`${file}: ${failed + errors} failed`);
  }
  if (exitCode !== 0 && !expectedFailure && !problems.length) problems.push(`flutter test ended with exit code ${exitCode}`);
  return { problems, expectedFailure };
}

function selfTest() {
  // A result is "success", "skipped", or "failure" and "error", which may carry the message of the test after a colon.
  const report = (...results) =>
    [
      { type: "suite", suite: { id: 0, path: "C:\\app\\test\\a_test.dart" } },
      ...results.flatMap((r, i) => [
        { type: "testStart", test: { id: i, suiteID: 0 } },
        ...(/^(failure|error)/.test(r) ? [{ type: "error", testID: i, error: r }] : []),
        { type: "testDone", testID: i, result: r === "skipped" ? "success" : r.split(":")[0], skipped: r === "skipped", hidden: false },
      ]),
      { type: "done" },
    ].map((e) => JSON.stringify(e)).join("\n");
  const f = "test/a_test.dart";
  const cases = [
    ["all passed", [report("success"), [f], 0], true],
    ["one failed", [report("success", "failure"), [f], 1], false],
    ["one skipped", [report("success", "skipped"), [f], 0], false],
    ["no test", [report(), [f], 0], false],
    ["a file is missing from the run", [report("success"), [f, "test/b_test.dart"], 0], false],
    ["the run was cut off", [report("success").replace('{"type":"done"}', ""), [f], 0], false],
    ["exit code without a failed test", [report("success"), [f], 1], false],
    ["not yet: fails as expected", [report("failure:" + NOT_YET_SYMPTOM), [f], 1, f], true],
    ["not yet: fails for another reason", [report("failure:Expected: <403> Actual: <401>"), [f], 1, f], false],
    ["not yet: a second test fails for another reason", [report("failure:" + NOT_YET_SYMPTOM, "failure:other"), [f], 1, f], false],
    ["the known symptom in a file that must pass", [report("failure:" + NOT_YET_SYMPTOM), [f], 1], false],
    ["not yet: passes now", [report("success"), [f], 0, f], false],
    ["not yet: does not load", [report("error"), [f], 1, f], false],
    ["not yet: was skipped", [report("skipped"), [f], 0, f], false],
  ];
  const wrong = cases.filter(([, args, ok]) => (evaluate(...args).problems.length === 0) !== ok).map(([name]) => name);
  const check = (name, ok) => ok || wrong.push(name);
  const known = new Map(KNOWN_TESTS.map((k) => [k, ""])); // no text: selected by name only
  const refused = (texts) => { try { select(texts, false); return false; } catch { return true; } };
  check("known files are selected by name only", select(known, false).length === KNOWN_TESTS.length - 1);
  for (const k of KNOWN_TESTS) check(`missing known file ${k}`, refused(new Map([...known].filter(([g]) => g !== k))));
  const more = select(new Map([...known, ["test/new/mock_oidc_new_contract_test.dart", ""], ["test/new/x_test.dart", 'fromEnvironment(\n  "MOCK_OIDC_URL")'], ["test/new/y_test.dart", ""], ["test/tool/ci_filter_test.dart", "MOCK_OIDC_URL"]]), false);
  check("new files by name or by variable, no others", more.length === KNOWN_TESTS.length + 1 && more.includes("test/new/mock_oidc_new_contract_test.dart") && more.includes("test/new/x_test.dart"));
  check("mock killed by a signal", ended({ exitCode: null, signalCode: "SIGKILL" }) && ended({ exitCode: 1, signalCode: null }) && !ended({ exitCode: null, signalCode: null }));
  if (wrong.length) throw new Error(`self-test failed: ${wrong.join("; ")}`);
  console.log("self-test ok");
}

const answers = (url) => fetch(`${url}/.well-known/openid-configuration`, { signal: AbortSignal.timeout(2000) }).then((r) => r.ok, () => false);

async function main() {
  const url = process.env.MOCK_OIDC_URL;
  if (!url) throw new Error("set MOCK_OIDC_URL, for example http://127.0.0.1:8089");
  const { hostname, port } = new URL(url);
  if (hostname !== "127.0.0.1" || !port) throw new Error("MOCK_OIDC_URL must be http://127.0.0.1:<port>: the mock is started here");
  const proof = process.env.MOCK_DEVICE_PROOF === "1";
  const enrollment = process.env.ENROLLMENT_WITH_PROOF;
  if (proof && !["not-yet", "required"].includes(enrollment)) throw new Error('ENROLLMENT_WITH_PROOF must be "not-yet" or "required"');

  const paths = readdirSync(join(app, "test"), { recursive: true }).map((f) => "test/" + f.replaceAll("\\", "/")).filter((f) => f.endsWith("_test.dart"));
  const files = select(new Map(paths.map((f) => [f, readFileSync(join(app, f), "utf8")])), proof);

  if (await answers(url)) throw new Error(`something else already answers on ${url}`);
  const tmp = mkdtempSync(join(tmpdir(), "contract-"));
  const log = openSync(join(tmp, "mock.log"), "w");
  const mock = spawn(process.execPath, ["src/server.ts"], {
    cwd: join(root, "packages", "consent-protocol", "mock-oidc"),
    stdio: ["ignore", log, log],
    // Two keys and JSON groups, as the tests expect. One user opens many requests in a run, hence MOCK_MAX_PENDING.
    env: { ...process.env, HOST: hostname, PORT: port, MOCK_TWO_KEYS: "1", MOCK_JSON_GROUPS: "1", MOCK_TEST_HELPERS: "1", MOCK_MAX_PENDING: "1000", MOCK_MAX_THRESHOLD_EUR: MAX_THRESHOLD_EUR },
  });
  const mockGone = new Promise((resolve) => mock.on("close", resolve));
  let ok = false;
  try {
    for (let i = 0; !(await answers(url)); i++) {
      if (ended(mock) || i >= 60) throw new Error("the mock did not start");
      await new Promise((r) => setTimeout(r, 500));
    }
    // One file after the other (-j 1): they share the mock and its seeded users.
    const args = ["test", "--no-pub", "-j", "1", "--reporter", "expanded", "--file-reporter", `json:${join(tmp, "report.json")}`, `--dart-define=MOCK_OIDC_URL=${url}`, `--dart-define=MOCK_MAX_THRESHOLD_EUR=${MAX_THRESHOLD_EUR}`, ...files];
    const exitCode = await new Promise((resolve, reject) => {
      // On Windows flutter is a .bat file, which needs a shell.
      const p = spawn("flutter", args, { cwd: app, stdio: ["ignore", "inherit", "inherit"], shell: process.platform === "win32" });
      p.on("error", reject);
      p.on("close", resolve);
    });
    const { problems, expectedFailure } = evaluate(readFileSync(join(tmp, "report.json"), "utf8"), files, exitCode, proof && enrollment === "not-yet" ? ENROLLMENT_TEST : undefined);
    if (ended(mock)) problems.push("the mock stopped during the tests");
    if (problems.length) throw new Error(problems.join("; "));
    if (expectedFailure) {
      const text = "NOT YET: enrollment with device proofs required still fails, as expected, because the app sends no proof there (BCHAT-076, task T-279).";
      console.log(`::warning title=Authenticator contract tests::${text}`);
      if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, text + "\n");
    }
    ok = true;
  } finally {
    mock.kill();
    await mockGone;
    closeSync(log);
    if (!ok) console.log(`--- log of the mock ---\n${readFileSync(join(tmp, "mock.log"), "utf8")}---`);
    rmSync(tmp, { recursive: true, force: true });
  }
}

try {
  if (process.argv.includes("--self-test")) selfTest();
  else await main();
} catch (e) {
  console.log(`::error title=Authenticator contract tests::${e.message}`);
  process.exitCode = 1;
}
