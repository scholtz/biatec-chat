// Runs widget.audit.ts against the widget sources of the checkout in BIATEC_ROOT, without writing to that checkout.
import { createRequire } from "node:module";
import { pathToFileURL, fileURLToPath } from "node:url";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
const slash = (p) => p.replaceAll("\\", "/");
const D = slash(dirname(fileURLToPath(import.meta.url)));
const W = slash(join(process.env.BIATEC_ROOT ?? process.cwd(), "packages/chat-widget"));
const vue = (await import(pathToFileURL(createRequire(W + "/package.json").resolve("@vitejs/plugin-vue")).href)).default;
export default {
  root: W, cacheDir: slash(join(tmpdir(), "biatec-audit-c2-vite")),
  plugins: [{
    name: "audit-resolve", enforce: "pre",
    async resolveId(id, importer, options) {
      if (!importer || !slash(importer).toLowerCase().startsWith(D.toLowerCase())) return;
      if (id.startsWith("@src/")) return this.resolve(W + "/src/" + id.slice(5), W + "/test/x.ts", { ...options, skipSelf: true });
      if (!/^[./]|^[a-zA-Z]:/.test(id)) return this.resolve(id, W + "/test/x.ts", { ...options, skipSelf: true });
    },
  }, vue()],
  server: { fs: { strict: false } },
  test: { environment: "jsdom", dir: D, include: ["**/widget.audit.ts"], css: { include: [/.+/] } },
};
