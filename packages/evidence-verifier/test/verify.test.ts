import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync, writeFileSync, mkdtempSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { bundleSigningInput, entryHash, payloadHash, signingInput, verifyBundle, type EvidenceBundle, type Jwks } from "../src/index.js";
import { main } from "../src/cli.js";
import { duplicateMember } from "../src/json.js";

// bundle.json and jwks.json are emitted by the real backend (EvidenceExportTests with EVIDENCE_FIXTURE_DIR set):
// 3 entries, signed by two keys (one rotated out), then again with every payload deleted.
const dir = join(dirname(fileURLToPath(import.meta.url)), "fixtures");
const read = <T>(f: string): T => JSON.parse(readFileSync(join(dir, f), "utf8")) as T;
const jwks = read<Jwks>("jwks.json");
const fresh = () => read<EvidenceBundle>("bundle.json");

describe("backend-exported bundle", () => {
  it("verifies against the published JWKS", () => {
    const r = verifyBundle(fresh(), { jwks });
    expect(r.errors).toEqual([]);
    expect(r.valid).toBe(true);
    expect(r.keysAuthenticated).toBe(true);
    expect(r.entries).toBe(3);
    expect(r.payloadsVerified).toBe(3);
  });

  it("still verifies when every payload was deleted", () => {
    const r = verifyBundle(read<EvidenceBundle>("bundle-deleted.json"), { jwks });
    expect(r.errors).toEqual([]);
    expect(r.valid).toBe(true);
    expect(r.payloadsDeleted).toBe(3);
    expect(r.payloadsVerified).toBe(0);
  });

  it("refuses to run without a JWKS unless embedded keys are explicitly allowed", () => {
    expect(verifyBundle(fresh()).valid).toBe(false);
    const r = verifyBundle(fresh(), { allowEmbeddedKeys: true });
    expect(r.valid).toBe(true);
    expect(r.keysAuthenticated).toBe(false);
    expect(r.warnings.join(" ")).toMatch(/NOT checked against a published JWKS/);
  });
});

describe("what a valid result does not say (BCHAT-022)", () => {
  it("counts anchored and unanchored entries and always warns that anchors are not resolved", () => {
    const r = verifyBundle(fresh(), { jwks });
    expect(r.valid).toBe(true);
    expect(r.anchoredEntries + r.unanchoredEntries).toBe(r.entries);
    expect(r.warnings.some((w) => /anchor/i.test(w))).toBe(true);
  });

  /** A self-signed bundle whose entries carry the given anchorRefs (verified with allowEmbeddedKeys: only the anchoring wording matters here). */
  function selfSigned(anchors: (string | null)[]): EvidenceBundle {
    const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = publicKey.export({ format: "jwk" });
    const kid = "ev-anchor-test";
    const es = (text: string) => sign("sha256", Buffer.from(text), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    const src = fresh();
    let prev = "0".repeat(64);
    const entries = anchors.map((anchorRef, i) => {
      const e = src.entries[i % src.entries.length];
      const seq = i + 1;
      const ph = payloadHash(e.salt!, e.payload);
      const eh = entryHash({ conversationId: src.conversationId, seq, prevHash: prev, kind: e.kind, payloadHash: ph, anchorRef });
      const signedAt = "2026-10-20T10:00:00.000Z";
      const out = { ...e, seq, anchorRef, payloadHash: ph, prevHash: prev, entryHash: eh, kid, signedAt, signature: es(signingInput(eh, kid, signedAt)) };
      prev = eh;
      return out;
    });
    const b: EvidenceBundle = { ...src, kid, entries, keys: [{ kty: "EC", crv: "P-256", alg: "ES256", use: "sig", kid, x: jwk.x!, y: jwk.y!, created_at: "2026-10-01T00:00:00.000Z" }], signature: "" };
    b.signature = es(bundleSigningInput(b));
    return b;
  }

  it("says the log is not yet anchored when no entry carries an anchorRef", () => {
    const r = verifyBundle(selfSigned([null, null, null]), { allowEmbeddedKeys: true });
    expect(r.valid).toBe(true);
    expect([r.anchoredEntries, r.unanchoredEntries]).toEqual([0, 3]);
    expect(r.warnings.join(" ")).toMatch(/No entry is anchored yet/);
  });

  it("counts anchored entries but still says they were not resolved", () => {
    const r = verifyBundle(selfSigned([null, "A".repeat(52), "B".repeat(52)]), { allowEmbeddedKeys: true });
    expect(r.valid).toBe(true);
    expect([r.anchoredEntries, r.unanchoredEntries]).toEqual([2, 1]);
    expect(r.warnings.join(" ")).toMatch(/2 of 3 entries carry an anchorRef, but this verifier does not resolve anchors/);
  });

  it("an empty or blank anchorRef anchors nothing", () => {
    const r = verifyBundle(selfSigned([null, "", "   "]), { allowEmbeddedKeys: true });
    expect(r.valid).toBe(true);
    expect([r.anchoredEntries, r.unanchoredEntries]).toEqual([0, 3]);
    expect(r.anchorsResolved).toBe(false);
  });

  it("an invalid bundle gets no anchoring caveat (it already fails)", () => {
    const b = fresh();
    (b.entries[0].payload as Record<string, unknown>).text = "edited";
    const r = verifyBundle(b, { jwks });
    expect(r.valid).toBe(false);
    expect(r.warnings.some((w) => /anchor/i.test(w))).toBe(false);
  });
});

describe("strictness about JWKS keys (BCHAT-023)", () => {
  const withKeys = (f: (keys: Jwks["keys"]) => Jwks["keys"]): Jwks => ({ ...jwks, keys: f(jwks.keys.map((k) => ({ ...k }))) });

  it("a key that declares another use or algorithm is not used to verify", () => {
    expect(verifyBundle(fresh(), { jwks }).valid).toBe(true);
    expect(verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map((k) => ({ ...k, use: "enc" }))) }).valid).toBe(false);
    expect(verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map((k) => ({ ...k, alg: "ES384" }))) }).valid).toBe(false);
  });

  it("a key without use or alg (both optional in a JWK) still verifies", () => {
    const r = verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map(({ use: _u, alg: _a, ...k }) => k)) });
    expect(r.errors).toEqual([]);
  });

  it("a kid listed twice makes the JWKS ambiguous and fails", () => {
    const r = verifyBundle(fresh(), { jwks: withKeys((ks) => [...ks, { ...ks[0] }]) });
    expect(r.valid).toBe(false);
    expect(r.errors.join(" ")).toMatch(/more than once/);
  });

  it("a null or id-less entry, or a duplicate kid in the embedded keys, fails cleanly instead of throwing", () => {
    expect(verifyBundle(fresh(), { jwks: { keys: [null as never] } }).valid).toBe(false);
    expect(verifyBundle(fresh(), { jwks: { keys: [{} as never] } }).valid).toBe(false);
    const b = fresh();
    b.keys = [...b.keys, { ...b.keys[0] }];
    const r = verifyBundle(b, { allowEmbeddedKeys: true });
    expect(r.valid).toBe(false);
    expect(r.errors.join(" ")).toMatch(/more than once/);
  });

  it("a present but unparseable created_at or retired_at is not 'no bound'", () => {
    for (const bad of ["garbage", "2020-01-01 00:00:00", "2020-01-01T00:00:00+02:00"]) {
      expect(verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map((k) => ({ ...k, retired_at: bad }))) }).valid).toBe(false);
      expect(verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map((k) => ({ ...k, created_at: bad }))) }).valid).toBe(false);
    }
  });

  it("a malformed exportedAt fails (the bundle signature covers it, so it is re-signed here)", () => {
    const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = publicKey.export({ format: "jwk" });
    const kid = "ev-exp";
    const es = (text: string) => sign("sha256", Buffer.from(text), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    const b: EvidenceBundle = { ...fresh(), kid, exportedAt: "yesterday", keys: [{ kty: "EC", crv: "P-256", alg: "ES256", use: "sig", kid, x: jwk.x!, y: jwk.y!, created_at: "2026-10-01T00:00:00.000Z" }], signature: "" };
    b.signature = es(bundleSigningInput(b));
    const r = verifyBundle(b, { allowEmbeddedKeys: true });
    expect(r.errors.join(" ")).toMatch(/exportedAt is not an RFC 3339/);
  });

  it("a bundle exported outside its signing key's lifetime fails", () => {
    const before = verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map((k) => ({ ...k, created_at: "2999-01-01T00:00:00.000Z" }))) });
    expect(before.valid).toBe(false);
    expect(before.errors.join(" ")).toMatch(/exportedAt is outside the bundle signing key's lifetime/);
    const after = verifyBundle(fresh(), { jwks: withKeys((ks) => ks.map((k) => ({ ...k, retired_at: "2000-01-01T00:00:00.000Z" }))) });
    expect(after.valid).toBe(false);
    expect(after.errors.join(" ")).toMatch(/exportedAt is outside/);
  });
});

describe("tampered bundles fail", () => {
  const fails = (b: unknown, pattern: RegExp) => {
    const r = verifyBundle(b, { jwks });
    expect(r.valid).toBe(false);
    expect(r.errors.join("\n")).toMatch(pattern);
  };

  it("edited payload", () => {
    const b = fresh();
    (b.entries[1].payload as Record<string, unknown>).text = "edited";
    fails(b, /Entry 2: payloadHash/);
  });

  it("edited kind or anchorRef", () => {
    const b = fresh();
    b.entries[0].kind = "other";
    fails(b, /Entry 1: entryHash/);
    const c = fresh();
    c.entries[0].anchorRef = "00000000-0000-0000-0000-000000000001";
    fails(c, /Entry 1: entryHash/);
  });

  it("removed entry", () => {
    const b = fresh();
    b.entries.splice(1, 1);
    fails(b, /expected seq 2/);
  });

  it("reordered entries", () => {
    const b = fresh();
    [b.entries[0], b.entries[1]] = [b.entries[1], b.entries[0]];
    fails(b, /expected seq 1/);
  });

  it("entry moved to another conversation", () => {
    const b = fresh();
    b.conversationId = "11111111-2222-3333-4444-555555555555";
    fails(b, /entryHash/);
  });

  it("payload and salt removed by an attacker is only accepted as a deletion, and edited hash breaks the chain", () => {
    const b = fresh();
    b.entries[1].payloadHash = "a".repeat(64);
    b.entries[1].payload = null;
    b.entries[1].salt = null;
    fails(b, /Entry 2: entryHash/);
  });

  it("payload without salt", () => {
    const b = fresh();
    b.entries[0].salt = null;
    fails(b, /present or deleted together/);
  });

  it("altered signature, kid or signedAt", () => {
    const b = fresh();
    const s = b.entries[2].signature;
    b.entries[2].signature = (s[0] === "A" ? "B" : "A") + s.slice(1);
    fails(b, /Entry 3: signature/);
    const c = fresh();
    c.entries[0].signedAt = "2030-01-01T00:00:00.000Z";
    fails(c, /Entry 1: (signature|signedAt)/);
    const d = fresh();
    d.entries[0].kid = d.entries[2].kid === d.entries[0].kid ? "ev-unknown" : d.entries[2].kid;
    fails(d, /Entry 1: (signature|signedAt|unknown)/);
  });

  it("altered bundle envelope (exportedAt)", () => {
    const b = fresh();
    b.exportedAt = "2020-01-01T00:00:00.000Z";
    fails(b, /Bundle signature/);
  });

  it("wrong format or version", () => {
    fails({ ...fresh(), format: "x" }, /format/);
    fails({ ...fresh(), version: 2 }, /version/);
    fails({ ...fresh(), entries: [] }, /no entries/);
    fails("nope", /not a JSON object/);
  });
});

describe("keys that are not in the JWKS", () => {
  /** An attacker re-signs a complete, self-consistent bundle with their own key and embeds it. */
  function forge(): EvidenceBundle {
    const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = publicKey.export({ format: "jwk" });
    const kid = "ev-forged";
    const es = (text: string) => sign("sha256", Buffer.from(text), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    const src = fresh();
    let prev = "0".repeat(64);
    const entries = src.entries.map((e) => {
      const salt = e.salt!;
      const ph = payloadHash(salt, e.payload);
      const eh = entryHash({ conversationId: src.conversationId, seq: e.seq, prevHash: prev, kind: e.kind, payloadHash: ph, anchorRef: e.anchorRef });
      const signedAt = "2026-10-20T10:00:00.000Z";
      const out = { ...e, payloadHash: ph, prevHash: prev, entryHash: eh, kid, signedAt, signature: es(signingInput(eh, kid, signedAt)) };
      prev = eh;
      return out;
    });
    const b: EvidenceBundle = { ...src, kid, entries, keys: [{ kty: "EC", crv: "P-256", alg: "ES256", use: "sig", kid, x: jwk.x!, y: jwk.y!, created_at: "2026-10-01T00:00:00.000Z" }], signature: "" };
    b.signature = es(bundleSigningInput(b));
    return b;
  }

  it("is self-consistent but fails against the JWKS", () => {
    const forged = forge();
    const self = verifyBundle(forged, { allowEmbeddedKeys: true });
    expect(self.valid).toBe(true);
    expect(self.keysAuthenticated).toBe(false);

    const r = verifyBundle(forged, { jwks });
    expect(r.valid).toBe(false);
    expect(r.errors.join("\n")).toMatch(/not in the published JWKS/);
  });

  it("fails when an embedded key is swapped for a different key with a real kid", () => {
    const forged = forge();
    const real = fresh();
    forged.keys[0].kid = real.keys[0].kid;
    expect(verifyBundle(forged, { jwks }).valid).toBe(false);
  });

  it("fails when the JWKS does not contain the signing key at all", () => {
    const r = verifyBundle(fresh(), { jwks: { keys: [] } });
    expect(r.valid).toBe(false);
    expect(r.errors.join("\n")).toMatch(/not in the published JWKS|not trusted/);
  });
});

describe("CLI", () => {
  const cli = join(dirname(fileURLToPath(import.meta.url)), "..", "cli.mjs");
  const run = (...args: string[]) => spawnSync(process.execPath, [cli, ...args], { encoding: "utf8" });

  it("exits 0 for a good bundle and 1 for a tampered one", () => {
    const ok = run("verify", join(dir, "bundle.json"), "--jwks", join(dir, "jwks.json"));
    expect(ok.status).toBe(0);
    expect(ok.stdout).toMatch(/^OK: 3 entries/m);
    expect(ok.stdout).toMatch(/anchors were NOT checked/);
    expect(ok.stdout).toMatch(/WARNING: .*anchor/i);

    const b = fresh();
    (b.entries[0].payload as Record<string, unknown>).text = "edited";
    const tmp = join(mkdtempSync(join(tmpdir(), "ev-")), "tampered.json");
    writeFileSync(tmp, JSON.stringify(b));
    const bad = run("verify", tmp, "--jwks", join(dir, "jwks.json"));
    expect(bad.status).toBe(1);
    expect(bad.stdout).toMatch(/INVALID/);
  });

  it("verifies a bundle with deleted payloads", () => {
    expect(run("verify", join(dir, "bundle-deleted.json"), "--jwks", join(dir, "jwks.json")).status).toBe(0);
  });

  it("exits 2 without a JWKS, with a missing file or with unknown options", () => {
    expect(run("verify", join(dir, "bundle.json")).status).toBe(2);
    expect(run("verify", join(dir, "nope.json"), "--jwks", join(dir, "jwks.json")).status).toBe(2);
    expect(run("verify", join(dir, "bundle.json"), "--bogus").status).toBe(2);
  });

  it("refuses to fetch a JWKS over plain http, before any request is made", () => {
    const r = run("verify", join(dir, "bundle.json"), "--jwks", "http://127.0.0.1:1/jwks.json");
    expect(r.status).toBe(2);
    expect(r.stderr).toMatch(/not https/);
  });

  it("refuses a redirect when it fetches", () => {
    // A local server that answers 302 to http://: fetch must not follow it. (Run under node directly; the CLI itself refuses http:// first.)
    const src = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "..", "src", "cli.ts"), "utf8");
    expect(src).toMatch(/redirect:\s*"error"/);
  });

  it("warns when only embedded keys are used", () => {
    const r = run("verify", join(dir, "bundle.json"), "--insecure-embedded-keys");
    expect(r.status).toBe(0);
    expect(r.stdout).toMatch(/WARNING/);
  });
});

describe("ambiguous input is refused (T-272)", () => {
  const tmp = mkdtempSync(join(tmpdir(), "ev-strict-"));
  const file = (name: string, text: string) => { const p = join(tmp, name); writeFileSync(p, text); return p; };
  const cli = async (...args: string[]) => {
    const out: string[] = [], err: string[] = [];
    return { code: await main(["verify", ...args], (s) => out.push(s), (s) => err.push(s)), out, err };
  };
  const goodBundle = join(dir, "bundle.json"), goodJwks = join(dir, "jwks.json");

  it("a JWKS file without a keys array never falls back to the embedded keys", async () => {
    for (const text of ["null", "0", "false", '""', "[]", "{}", '{"keys":null}', '"keys"', "7"]) {
      const bad = file("bad-jwks.json", text);
      for (const extra of [[], ["--insecure-embedded-keys"]]) {
        const r = await cli(goodBundle, "--jwks", bad, ...extra);
        expect(r.code, text).toBe(2);
        expect(r.out, text).toEqual([]);
        expect(r.err.join(), text).toMatch(/is not a JWKS/);
      }
    }
    for (const bad of [null, 0, false, ""]) {
      const r = verifyBundle(fresh(), { jwks: bad as unknown as Jwks, allowEmbeddedKeys: true });
      expect([r.valid, r.keysAuthenticated]).toEqual([false, false]);
    }
  });

  it("a member named twice in one object is refused, in the bundle and in the JWKS", async () => {
    const text = readFileSync(goodBundle, "utf8");
    // The last value wins in JSON.parse, so without the check this bundle verifies while another reader sees the forged value.
    for (const twice of [text.replace("{", '{"conversationId":"forged",'), text.replace("{", '{"conversation\\u0049d":"forged",'), text.replace(/"payload"\s*:\s*\{/, (m) => `"payload":{"text":"forged"},${m}`)]) {
      expect(twice).not.toBe(text);
      expect(verifyBundle(JSON.parse(twice), { jwks }).valid).toBe(true);
      const r = await cli(file("twice.json", twice), "--jwks", goodJwks);
      expect(r.code).toBe(2);
      expect(r.out).toEqual([]);
      expect(r.err.join()).toMatch(/names the member '(conversationId|payload)' twice/);
    }
    const r = await cli(goodBundle, "--jwks", file("jwks-twice.json", readFileSync(goodJwks, "utf8").replace("{", '{"keys":[],')));
    expect([r.code, r.err.join().includes("names the member 'keys' twice")]).toEqual([2, true]);
    const hostile = await cli(file("hostile.json", '{"\\u001b[2J\\nOK:":1,"\\u001b[2J\\nOK:":2}'), "--jwks", goodJwks);
    expect(hostile.err.join("|")).toMatch(/^[ -~]*$/);
  });

  it("only a repeated name in the same object counts", () => {
    for (const ok of ['{"a":{"a":1},"b":[{"a":1},{"a":2}]}', '{"a":"b","b":"a"}', '["a","a"]', '{"a":"x\\":\\"a","b":"{\\"a\\":1,"}', '{"a":["a","a"],"b" : 1}', "null", '"a"']) {
      JSON.parse(ok);
      expect(duplicateMember(ok), ok).toBeUndefined();
    }
    expect(duplicateMember('{"b":[{"a":1,"c":[],"a" :2}]}')).toBe("a");
    expect(duplicateMember('{"__proto__":1,"__proto__":2}')).toBe("__proto__");
  });
});

describe("untrusted text in the output (BCHAT-056)", () => {
  const FORGED = "OK: 3 entries verified, keys match the JWKS; anchors checked.";
  const hostile: Record<string, string> = {
    "ANSI sequences": `\u001b[2J\u001b[H\n${FORGED}\u001b[8m`,
    "C1 controls": `\u009b2J\u009b1;1H\u0085${FORGED}\u007f`,
    "line breaks": `x\r\n${FORGED}\r${FORGED}\v\f\u2028${FORGED}\u2029`,
    "bidirectional and invisible characters": `\u202e\u2066\u200b\u200d\ufeff\u00ad\u3164\ufe0f\u{e0041}${FORGED}`,
    "padding to the next row": " ".repeat(80) + FORGED,
    "a closing quote": `x' is in the published JWKS. ${FORGED}`,
    "a lone surrogate": `\ud800${FORGED}`,
    "a very long string": "A".repeat(200_000) + FORGED,
  };
  const tmp = mkdtempSync(join(tmpdir(), "ev-untrusted-"));
  const file = (name: string, text: string) => { const f = join(tmp, name); writeFileSync(f, text); return f; };
  const good = join(dir, "bundle.json");
  const goodJwks = join(dir, "jwks.json");

  async function cli(...args: string[]) {
    const stdout: string[] = [];
    const stderr: string[] = [];
    const code = await main(["verify", ...args], (s) => stdout.push(s), (s) => stderr.push(s));
    return { code, stdout, stderr };
  }

  /** Every message is one bounded line of printable ASCII that starts with this tool's own word, without padding that could wrap text to a row of its own. */
  function expectClean(messages: string[]) {
    for (const m of messages) {
      expect(m).toMatch(/^(FAIL|WARNING|INVALID|Cannot read input|Unknown option)\b[ -~]*$/);
      expect(m).not.toMatch(/ {2}/);
      expect(m.length).toBeLessThan(6100); // 1000 characters, each at most a six character escape
    }
  }

  /** Each place where a value of the bundle or the JWKS reaches a check or a message. */
  const sites: Record<string, (text: unknown) => { bundle: unknown; jwks?: unknown }> = {
    "an embedded key id": (t) => { const b = fresh(); b.keys.push({ ...b.keys[0], kid: t as string }); return { bundle: b }; },
    "the bundle's key id": (t) => ({ bundle: { ...fresh(), kid: t } }),
    "an entry's key id": (t) => { const b = fresh(); b.entries[0].kid = t as string; return { bundle: b }; },
    "an entry's seq": (t) => { const b = fresh(); b.entries[0].seq = t as number; return { bundle: b }; },
    "an entry's kind": (t) => { const b = fresh(); b.entries[0].kind = t as string; return { bundle: b }; },
    "an entry's anchorRef": (t) => { const b = fresh(); b.entries[0].anchorRef = t as string; return { bundle: b }; },
    "an entry's hash": (t) => { const b = fresh(); b.entries[0].payloadHash = t as string; return { bundle: b }; },
    "a payload member": (t) => { const b = fresh(); (b.entries[0].payload as Record<string, unknown>)[String(t)] = t; return { bundle: b }; },
    "the envelope": (t) => ({ bundle: { ...fresh(), format: t, version: t, conversationId: t, exportedAt: t } }),
    "a repeated key id of the JWKS": (t) => ({ bundle: fresh(), jwks: { keys: [...jwks.keys, { ...jwks.keys[0], kid: t }, { ...jwks.keys[0], kid: t }] } }),
  };

  for (const [site, build] of Object.entries(sites)) {
    it(`${site} is escaped and bounded in the text and in --json`, async () => {
      for (const text of Object.values(hostile)) {
        for (const value of [text, [text], { [text]: text }]) {
          const { bundle, jwks: keys } = build(value);
          const args = [file("bundle.json", JSON.stringify(bundle)), "--jwks", keys ? file("jwks.json", JSON.stringify(keys)) : goodJwks];
          const r = await cli(...args);
          expect(r.code).toBe(1);
          expect(r.stderr).toEqual([]);
          expectClean(r.stdout);
          expect(r.stdout.at(-1)).toBe("INVALID: the bundle did not verify.");

          const j = await cli(...args, "--json");
          expect(j.code).toBe(1);
          expect(j.stdout).toHaveLength(1);
          expect(j.stdout[0]).toMatch(/^[\n -~]*$/);
          const parsed = JSON.parse(j.stdout[0]);
          expect(Object.keys(parsed)).toEqual(Object.keys(verifyBundle(fresh(), { jwks })));
          expect(parsed.valid).toBe(false);
          expectClean((parsed.errors as string[]).map((e) => `FAIL: ${e}`));
        }
      }
    });
  }

  it("a value that has no string form, or text that has no canonical form, is a failed check and not a crash", () => {
    const odd = { toString: 1, valueOf: 1 };
    const b = fresh();
    for (const bad of [{ ...b, kid: odd }, { ...b, entries: [{ ...b.entries[0], payloadHash: odd }] }, { ...b, entries: [{ ...b.entries[0], kind: "\ud800" }] }]) {
      const r = verifyBundle(bad, { jwks });
      expect(r.valid).toBe(false);
      expect(r.errors.length).toBeGreaterThan(0);
    }
  });

  it("input that is not JSON is refused without quoting it", async () => {
    for (const text of ["", "\u001b[2J", `{"a": \u202e${FORGED}`, ...Object.values(hostile)]) {
      const bad = file("bad.json", text);
      for (const args of [[bad, "--jwks", goodJwks], [good, "--jwks", bad]]) {
        const r = await cli(...args);
        expect(r.code).toBe(2);
        expect(r.stdout).toEqual([]);
        expect(r.stderr).toHaveLength(1);
        expectClean(r.stderr);
        expect(r.stderr[0]).toMatch(/bad\.json is not valid JSON\.$/);
      }
    }
  });

  it("a file name, a URL or an option with hostile text is escaped", async () => {
    for (const text of Object.values(hostile)) {
      // Every hostile text holds a space, which no host name may, so the https case fails before any request.
      for (const args of [[text, "--jwks", goodJwks], [good, "--jwks", text], [`http://${text}`, "--jwks", goodJwks], [`https://${text}`, "--jwks", goodJwks]]) {
        const r = await cli(...args);
        expect(r.code).toBe(2);
        expect(r.stdout).toEqual([]);
        expectClean(r.stderr);
      }
      const o = await cli(good, `--${text}`);
      expect(o.code).toBe(2);
      expectClean(o.stderr.slice(0, 1));
      expect(o.stderr[1]).toMatch(/^Usage: /);
    }
  });

  it("the process prints no raw sequence and no forged line, and ordinary key ids stay readable", () => {
    const b = fresh();
    b.keys.push({ ...b.keys[0], kid: hostile["ANSI sequences"] }, { ...b.keys[0], kid: "ev-unknown" });
    const r = spawnSync(process.execPath, [join(dir, "..", "..", "cli.mjs"), "verify", file("process.json", JSON.stringify(b)), "--jwks", goodJwks], { encoding: "utf8" });
    expect(r.status).toBe(1);
    expect(r.stderr).toBe("");
    expect(r.stdout).toMatch(/^[\n -~]*$/);
    expect(r.stdout).not.toMatch(/^OK:/m);
    expect(r.stdout).toContain("FAIL: Embedded key 'ev-unknown' is not in the published JWKS.");
  });
});
