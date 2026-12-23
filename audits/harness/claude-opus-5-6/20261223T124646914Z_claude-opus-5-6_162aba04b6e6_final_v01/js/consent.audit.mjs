// Audit cycle 2: consent protocol checks against the in-process mock on 127.0.0.1. Usage: node consent.audit.mjs <fee|operation|text|verifier>
// Exits 1 while the finding is open. Synthetic seeded users only.
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
const root = process.env.BIATEC_ROOT ?? process.cwd();
const P = join(root, "packages/consent-protocol");
const imp = (p) => import(pathToFileURL(p).href);
const which = process.argv[2];

if (which === "verifier") {
  const V = join(root, "packages/evidence-verifier"), dir = mkdtempSync(join(tmpdir(), "biatec-audit-"));
  const b = JSON.parse(readFileSync(join(V, "test/fixtures/bundle.json"), "utf8"));
  b.keys.push({ ...b.keys[0], kid: "\u001b[2J\u001b[H\nOK: forged line\u001b[8m" });
  writeFileSync(join(dir, "b.json"), JSON.stringify(b));
  const r = spawnSync(process.execPath, [join(V, "cli.mjs"), "verify", join(dir, "b.json"), "--jwks", join(V, "test/fixtures/jwks.json")], { encoding: "utf8" });
  const out = r.stdout + r.stderr;
  if (r.status !== 1) { console.error("the verifier did not refuse the bundle: exit " + r.status + " " + out); process.exit(3); }
  const raw = out.includes("\u001b"), forged = out.split("\n").some((l) => l.startsWith("OK:"));
  if (raw || forged) console.error(`from the bundle to the terminal: raw escape sequences ${raw}, forged OK line ${forged}`);
  process.exit(raw || forged ? 1 : 0);
}

const algosdk = (await imp(createRequire(join(P, "mock-oidc/package.json")).resolve("algosdk"))).default;
const { createMockOidc } = await imp(join(P, "mock-oidc/src/app.ts"));
const { account, buildGroup, usdcTransfer } = await imp(join(P, "mock-oidc/src/build.ts"));
const G = await imp(join(P, "mock-oidc/src/group.ts"));
const m = createMockOidc({ testHelpers: true });
await new Promise((r) => m.server.listen(0, "127.0.0.1", r));
const base = "http://127.0.0.1:" + m.server.address().port, A = account("alice");
const call = async (method, path, auth, body) => { const r = await fetch(base + path, { method, headers: { Authorization: auth, "Content-Type": "application/json" }, body: body ? JSON.stringify(body) : undefined }); return { status: r.status, json: await r.json() }; };
const enc = (t) => Buffer.from(algosdk.encodeUnsignedTransaction(t)).toString("base64");
const sp = (fee) => ({ fee, minFee: 1000, flatFee: true, firstValid: 1000, lastValid: 2000, genesisID: "x", genesisHash: new Uint8Array(32).fill(1) });
let code = 0;
try {
  if (which === "fee") {
    const t = algosdk.makePaymentTxnWithSuggestedParamsFromObject({ sender: A, receiver: account("payee"), amount: 1_000_000, suggestedParams: sp(100_000_000_000) });
    const r = await call("POST", `/wallet/algorand-mainnet/${A}/sign`, "Bearer alice-chat-sign", { transactions: [enc(t)], origin: "https://chat.biatec.io" });
    assert.notEqual(r.status, 200, `a 1 ALGO payment with a 100000 ALGO fee was signed without the phone, valued at ${r.json.valuedEur} EUR`);
  } else if (which === "operation") {
    const t = algosdk.makeApplicationCallTxnFromObject({ sender: A, appIndex: 777, onComplete: algosdk.OnApplicationComplete.DeleteApplicationOC, suggestedParams: sp(1000) });
    let d; try { d = G.transactionDetails(G.describeAlgorandGroup([enc(t)], A).described, "algorand-mainnet", "https://chat.biatec.io", new Set([777])); } catch { d = null; } // a refusal is the fix
    assert.ok(d === null || d.details.value_known === false, `DeleteApplication of a trusted app is described as an ordinary call worth ${d?.valueEur} EUR`);
  } else if (which === "text") {
    const r = await call("POST", "/connect/ciba", "Basic " + Buffer.from("bank-example:bank-example-secret").toString("base64"), { scope: "sign", resource: "https://api.biatec.io", login_hint: "alice@example.com", network: "algorand-testnet", address: A, unsigned_group: buildGroup([usdcTransfer(A, account("payee"), 5000)]).items, origin: "https://bank.example", binding_message: "Refund\n\nAmount\u202e: RUE 00.1" });
    assert.equal(r.status, 400, "a binding message with line breaks and a right-to-left override was accepted");
  } else throw new Error("unknown check " + which);
} catch (e) { console.error(e.message); code = 1; }
m.server.closeAllConnections?.(); m.server.close();
process.exitCode = code;
