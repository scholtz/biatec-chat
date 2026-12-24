// Prints the `run: |` block of the workflow step with the given name, de-indented. Usage: node step.cjs <workflow.yml> <step name>
const L = require("node:fs").readFileSync(process.argv[2], "utf8").split(/\r?\n/);
const i = L.findIndex((l) => l.trim() === `- name: ${process.argv[3]}`);
if (i < 0) { console.error("step not found"); process.exit(3); }
const r = L.findIndex((l, n) => n > i && /^\s*run: \|\s*$/.test(l));
const pad = L[r + 1].match(/^ */)[0].length, out = [];
for (let n = r + 1; n < L.length && (L[n].trim() === "" || L[n].match(/^ */)[0].length >= pad); n++) out.push(L[n].slice(pad));
console.log(out.join("\n"));
