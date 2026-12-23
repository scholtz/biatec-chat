# Dependency advisories (BCHAT-046)

State after T-274. Re-check with:

```bash
dotnet list backend package --vulnerable --include-transitive
pnpm audit
```

## .NET

`MessagePack` (GHSA-qhrr-8q5h-9q3h, moderate) reaches the backend transitively. `Biatec.Chat.Tools` (referenced by Api and Tests) now references the patched
`MessagePack 3.1.12` directly, which wins over the transitive version. `dotnet list package --vulnerable --include-transitive` reports nothing.

## npm

`biatec-concentrated-liquidity-amm` declares its documentation site (Docusaurus), `sharp`, an IPFS client and logging as runtime `dependencies`, about 1,200 packages, but its
published code loads only `algosdk` and `@algorandfoundation/algokit-utils`. [`pnpm-workspace.yaml`](../pnpm-workspace.yaml) (`overrides`, value `"-"`) leaves these dependencies, and a few
other declared but never loaded ones of the sidecar's libraries, out of the lockfile, so they are neither installed nor shipped. The advisories that came in with them (`braces`, `cross-spawn`,
`websocket-driver` and others) no longer apply, and the version overrides that patched some of them are gone.

### What the sidecar image contains

`builders/sidecar/Dockerfile` installs production dependencies only and removes npm, corepack and yarn of the base image. What is left is the list in
[`runtime-packages.txt`](../builders/sidecar/runtime-packages.txt): 13 npm packages (listed from the built image on 2026-12-23; before T-274 it held 1,327 store entries, among them
Docusaurus, `braces` and `sharp`, although this note said otherwise). Checks:

- `infra/ci/check_sidecar_image.py <image>` (CI job `images`) reads every `package.json` in the image's file system and fails on any package that is not on the list, or missing.
  Do not check with `require('<package>')`: pnpm hides transitive packages from the sidecar, so it fails for packages that are present.
- `builders/sidecar/test/runtime-packages.test.ts` compares the list with the lockfile and with what the libraries load. When a library update starts to load a removed package it fails:
  delete that override and add the package to the list.
- `builders/sidecar/test/image.test.ts` (CI job `images`) compares the image's answers with the source's.

Every image installs with the repository's `.npmrc` (`ignore-scripts=true`), checked by `infra/ci/check_dockerfile_installs.py`.

## Remaining

`pnpm audit` on 2026-12-23 reports 30 advisories (1 critical, 8 high, 17 moderate, 4 low), down from 63; updating them is tracked under BCHAT-046. In the sidecar image: `hono` 4.13.13 and
`@hono/node-server` 1.19.17 (moderate and low). In the widget and demo bundles: `vue-i18n` with `@intlify/*` (high). The others are build and test tools that no image runs: `vite` (critical), `parse5`,
`ws` (mock Biatec OIDC only), `fast-uri`, `glob`, `minimatch`, `semver`, `terser`.

SBOM and image provenance are tracked separately (BCHAT-018).
