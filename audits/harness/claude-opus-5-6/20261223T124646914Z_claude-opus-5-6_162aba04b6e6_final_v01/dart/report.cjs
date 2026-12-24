// Turns `flutter test --reporter json` output into one line per test plus its first error lines.
const names = {}, errs = {};
for (const l of require("node:fs").readFileSync(0, "utf8").split(/\r?\n/)) {
  let e; try { e = JSON.parse(l); } catch { if (l.trim() && !l.startsWith("[")) console.log(l); continue; }
  if (e.type === "testStart") names[e.test.id] = e.test.name;
  if (e.type === "error" || (e.type === "print" && /EXCEPTION|Expected|Actual/.test(e.message))) errs[e.testID] = (errs[e.testID] ?? "") + (e.error ?? e.message) + "\n";
  if (e.type === "testDone" && !e.hidden && /AuditC2/.test(names[e.testID])) {
    console.log(JSON.stringify((e.result === "success" && !e.skipped ? "PASS " : e.skipped ? "SKIP " : "FAIL ") + names[e.testID]));
    if (errs[e.testID]) console.log(errs[e.testID].split("\n").filter((x) => /Expected|Actual/.test(x)).slice(0, 4).join("\n"));
  }
}
