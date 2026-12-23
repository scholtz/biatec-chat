import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer, type AddressInfo } from "node:net";
import algosdk from "algosdk";
import { VALIDATOR_APPROVAL_SHA256_HEX } from "algo-safe";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { clammBuilders, clammQueries } from "../src/clamm/index.js";
import { clamm } from "../src/clamm/lib.js";
import { safeBuilders } from "../src/safe/builders.js";
import { x402Builders } from "../src/x402/builders.js";
import { FakeAlgod } from "./safe/fake-algod.js";

/**
 * The built container image answers every request exactly like the source it was built from (BCHAT-070: the image holds only the packages
 * the sidecar loads, so a missing one must show here). Runs against a fake algod, only when SIDECAR_IMAGE names a local image:
 *   docker build -f builders/sidecar/Dockerfile -t sidecar . && SIDECAR_IMAGE=sidecar pnpm --filter builders test image
 */
const image = process.env.SIDECAR_IMAGE;
const SECRET = "image-test-secret-0123456789";
const sender = algosdk.getApplicationAddress(11).toString();
const payTo = algosdk.getApplicationAddress(22).toString();
const pools = JSON.parse(readFileSync(new URL("./fixtures/testnet-pools.json", import.meta.url), "utf8")) as Record<string, string | number>[];
const pool = pools.find((p) => String(p.appId) === "768784928")!;
const docker = (...args: string[]) => {
  const r = spawnSync("docker", args, { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`docker ${args[0]}: ${r.stderr}`);
  return r.stdout.trim();
};
const freePort = () =>
  new Promise<number>((resolve) => {
    const s = createServer().listen(0, "127.0.0.1", () => {
      const { port } = s.address() as AddressInfo;
      s.close(() => resolve(port));
    });
  });

/** The reviewed validator's program, which algo-safe carries but does not export: the base64 literal with the hash it pins. */
function validatorProgram(): string {
  const code = readFileSync(new URL("../node_modules/algo-safe/dist/index.mjs", import.meta.url), "utf8");
  const found = [...code.matchAll(/"([A-Za-z0-9+/]{100,}={0,2})"/g)].map((m) => m[1]!);
  return found.find((b) => createHash("sha256").update(Buffer.from(b, "base64")).digest("hex") === VALIDATOR_APPROVAL_SHA256_HEX)!;
}

describe.skipIf(!image)("container image", () => {
  const fake = new FakeAlgod();
  let container = "";
  let base = "";
  let source: ReturnType<typeof createApp>;

  beforeAll(async () => {
    await fake.start();
    const validator = validatorProgram();
    expect(validator).toBeDefined();
    fake.addSafe({ appId: 778, globals: { name: "Fresh", nextGroupId: 1n, nextProposalId: 1n, groupCount: 0n }, boxes: new Map() });
    const { poolProviderAppId } = clamm.getConfig("testnet-v1.0");
    const box = (p: Record<string, string | number>) => {
      const u64 = (k: string) => algosdk.encodeUint64(BigInt(p[k]!));
      return Buffer.concat([Buffer.from("fc"), ...["appId", "assetA", "assetB", "min", "max", "fee", "lpTokenId"].map(u64), Buffer.from([Number(p.verificationClass)])]).toString("base64");
    };
    const app = (id: number, program = "AQ==") => ({ id, params: { creator: payTo, "approval-program": program, "clear-state-program": "AQ==", "global-state": [] } });
    fake.extra = (path) => {
      if (path === "/v2/applications/4242") return app(4242, validator);
      if (path === `/v2/applications/${poolProviderAppId}/boxes`) return { boxes: pools.map((p) => ({ name: box(p) })) };
      if (pools.some((p) => path === `/v2/applications/${p.appId}`)) return app(Number(path.split("/").pop()));
      // Below the fee of the identity lookup, so the account is class 0; opted in to every asset.
      if (path === `/v2/accounts/${sender}`) {
        return { address: sender, amount: 0, "min-balance": 100000, "amount-without-pending-rewards": 0, "pending-rewards": 0, rewards: 0, round: 1000, status: "Offline",
          "total-apps-opted-in": 0, "total-assets-opted-in": 0, "total-created-apps": 0, "total-created-assets": 0 };
      }
      const asset = new RegExp(`^/v2/accounts/${sender}/assets/(\\d+)$`).exec(path);
      return asset ? { round: 1000, "asset-holding": { amount: 5, "asset-id": Number(asset[1]), "is-frozen": false } } : undefined;
    };
    source = createApp({ port: 0, internalSecret: SECRET, algod: { testnet: fake.url } }, { ...clammBuilders, ...safeBuilders(), ...x402Builders() }, clammQueries);

    const port = await freePort();
    // On Linux the container shares the host's network; Docker Desktop publishes the port and reaches the host by name.
    const linux = process.platform === "linux";
    const algod = linux ? fake.url : fake.url.replace("127.0.0.1", "host.docker.internal");
    container = docker("run", "-d", "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--user", "1000",
      ...(linux ? ["--network", "host"] : ["-p", `127.0.0.1:${port}:${port}`]),
      "-e", `PORT=${port}`, "-e", `BUILDERS_INTERNAL_SECRET=${SECRET}`, "-e", `ALGOD_URL_TESTNET=${algod}`, "-e", "X402_ENABLED=true", image!);
    base = `http://127.0.0.1:${port}`;
    for (let i = 0; ; i++) {
      if (await fetch(`${base}/health`).then((r) => r.ok, () => false)) break;
      if (i === 100) throw new Error(`the image does not answer /health:\n${docker("logs", container)}`);
      await new Promise((r) => setTimeout(r, 200));
    }
  }, 60_000);

  afterAll(async () => {
    if (container) docker("rm", "-f", container);
    await fake.stop();
  });

  const swap = { poolAppId: String(pool.appId), sender };
  it.each<[string, Record<string, unknown>]>([
    ["build/x402", { from: sender, payTo, assetId: 10458941, amount: "250000", resourceUrl: "https://shop.example/premium" }],
    ["build/safe.create", { sender, name: "Treasury", validatorAppId: 4242 }],
    ["build/safe.create", { sender, step: "bootstrap", appId: 778 }],
    ["build/clamm.swap.pool", { ...swap, fromAsset: String(pool.assetA), fromAmount: "1000000", minimumToReceive: "1" }],
    ["build/clamm.liquidity.add", { ...swap, amountA: "1000000", amountB: "2000000" }],
    ["build/clamm.liquidity.remove", { ...swap, lpAmount: "1000" }],
    ["query/clamm.pools.list", { poolAppId: String(pool.appId) }],
  ])("%s gives the same answer as the source", async (route, params) => {
    const request = { method: "POST", headers: { "x-internal-secret": SECRET, "content-type": "application/json" }, body: JSON.stringify({ network: "testnet", params }) };
    const [built, expected] = await Promise.all([fetch(`${base}/v1/${route}`, request), source.request(`/v1/${route}`, request)]);
    const answer = (await expected.json()) as { transactions?: string[] };
    expect(expected.status, JSON.stringify(answer)).toBe(200);
    if (route.startsWith("build/")) expect(answer.transactions!.length).toBeGreaterThan(0);
    expect(built.status).toBe(200);
    expect(await built.json()).toEqual(answer);
  });
});
