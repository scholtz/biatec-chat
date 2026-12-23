import { spawnSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, realpathSync } from "node:fs";
import { builtinModules } from "node:module";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const root = fileURLToPath(new URL("..", import.meta.url));
const listed = readFileSync(join(root, "runtime-packages.txt"), "utf8").split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"));

/**
 * Every package `pnpm install --prod --filter builders...` installs, read from the lockfile the image is built from. Not from node_modules:
 * a local install keeps folders of packages that have left the lockfile.
 */
function productionPackages(): string[] {
  const lock = readFileSync(join(root, "../../pnpm-lock.yaml"), "utf8").replaceAll("\r", "");
  const section = (name: string) => new RegExp(`^${name}:\\n([\\s\\S]*?)(?=^\\S|(?![\\s\\S]))`, "m").exec(lock)![1]!;
  const unquote = (s: string) => s.replace(/^'(.*)'$/, "$1");
  // "name: version" lines under dependencies and optionalDependencies (not devDependencies) of one entry.
  const edges = (entry: string) =>
    [...entry.matchAll(/^ {4}(?:dependencies|optionalDependencies):\n((?: {6}.*\n)*)/gm)].flatMap(([, block]) =>
      [...block!.matchAll(/^ {6}(\S+):(?: (\S+)|\n {8}specifier: .*\n {8}version: (\S+))$/gm)].map((m) => `${unquote(m[1]!)}@${unquote(m[2] ?? m[3]!)}`),
    );
  const entries = (text: string) => new Map([...text.matchAll(/^ {2}(\S+):(?: \{\})?\n((?: {4}.*\n|\n)*)/gm)].map((m) => [unquote(m[1]!), m[2]!]));
  const snapshots = entries(section("snapshots"));
  const seen = new Set<string>();
  const queue = edges(entries(section("importers")).get("builders/sidecar")!);
  for (let id = queue.pop(); id !== undefined; id = queue.pop()) {
    if (seen.has(id)) continue;
    seen.add(id);
    const entry = snapshots.get(id);
    if (entry === undefined) throw new Error(`${id} is not in the lockfile's snapshots`);
    queue.push(...edges(entry));
  }
  return [...new Set([...seen].map((id) => id.slice(0, id.indexOf("@", 1))))].sort();
}

/** The folder of each listed package, found the way the sidecar's own code would reach it: along the dependencies. */
function folders(): Map<string, string> {
  const found = new Map<string, string>();
  const queue = [root];
  for (let dir = queue.pop(); dir !== undefined; dir = queue.pop()) {
    // pnpm puts a package's dependencies next to it in the store, the sidecar's own ones in its node_modules.
    const modules = dir === root ? join(root, "node_modules") : dir.slice(0, dir.lastIndexOf("node_modules") + "node_modules".length);
    for (const name of listed) {
      if (found.has(name) || !existsSync(join(modules, name, "package.json"))) continue;
      found.set(name, realpathSync(join(modules, name)));
      queue.push(found.get(name)!);
    }
  }
  return found;
}

/** Packages a published file asks for, by require(), import() or a static import/export. */
function requested(file: string): string[] {
  const code = readFileSync(file, "utf8");
  const names = [...code.matchAll(/(?:\brequire\(|\bimport\(|^\s*import\s|^(?:import|export)\b[^;"']*?\bfrom\s|^\}\s*from\s)\s*["']([^"'\n]+)["']/gm)].map((m) => m[1]!);
  return [...new Set(names)]
    .filter((n) => !n.startsWith(".") && !n.startsWith("node:") && !builtinModules.includes(n))
    .map((n) => n.split("/").slice(0, n.startsWith("@") ? 2 : 1).join("/"));
}

// The image is built from the production dependencies (Dockerfile, stage runtime-deps); infra/ci/check_sidecar_image.py checks the built image.
describe("runtime packages (BCHAT-070)", () => {
  it("installs exactly the listed packages for production", () => {
    expect(productionPackages()).toEqual([...listed].sort());
  });

  it("loads every listed package at start, so nothing on the list is unused", () => {
    // In a plain node process: the package folders in the module graph, ESM through a resolve hook and CommonJS through require.cache.
    const run = spawnSync(process.execPath, ["--input-type=module", "-e", LOADED], { cwd: root, encoding: "utf8", env: { ...process.env, NODE_NO_WARNINGS: "1" } });
    expect(run.stderr).toBe("");
    expect(JSON.parse(run.stdout)).toEqual([...listed].sort());
  }, 30_000);

  // pnpm-workspace.yaml removes dependencies that these packages declare but never load. An update that starts to load one fails here, also
  // when it is loaded late, inside a function.
  it("no listed package asks for one that is not listed", () => {
    const found = folders();
    expect([...found.keys()].sort()).toEqual([...listed].sort());
    const missing: string[] = [];
    for (const [name, dir] of found) {
      const files = readdirSync(dir, { recursive: true, encoding: "utf8" }).filter((f) => /\.[cm]?js$/.test(f) && !/(^|[\\/])node_modules[\\/]/.test(f));
      expect(files.length, name).toBeGreaterThan(0);
      for (const f of files) for (const wanted of requested(join(dir, f))) if (!listed.includes(wanted)) missing.push(`${name}/${f}: ${wanted}`);
    }
    expect(missing).toEqual([]);
  }, 30_000);
});

/** Imports what src/ imports (the entry points of the direct dependencies) and prints the names of the packages that got loaded. */
const LOADED = `
import { createRequire, registerHooks } from "node:module";
const urls = new Set();
registerHooks({ load(url, context, next) { urls.add(url); return next(url, context); } });
const require = createRequire(process.cwd() + "/package.json");
for (const name of ["algosdk", "@algorandfoundation/algokit-utils", "biatec-concentrated-liquidity-amm"]) require(name);
for (const name of ["@hono/node-server", "hono", "hono/body-limit", "algosdk", "algo-safe", "@algorandfoundation/algokit-utils"]) await import(name);
const names = [...urls, ...Object.keys(require.cache)].map((u) => /.*[\\\\/]node_modules[\\\\/]((?:@[^\\\\/]+[\\\\/])?[^\\\\/]+)/.exec(decodeURIComponent(u))?.[1]?.replace("\\\\", "/"));
console.log(JSON.stringify([...new Set(names.filter(Boolean))].sort()));
`;
