# Dependency advisories (BCHAT-046)

State after T-275: no known advisory in the npm lockfile or the NuGet packages (2026-12-23), and the allow-list is empty.

## The check

CI job `dependencies` runs on every pull request and before every stage deploy, and the workflow `dependency-scan` runs the same check on `main` every day. It covers `pnpm-lock.yaml` (development packages included) and the four backend projects
with their transitive packages. The authenticator's `pubspec.lock` has its own OSV scan (job `authenticator-security`). Run it locally with Python 3, pnpm and the .NET SDK:

```bash
python infra/ci/check_dependencies.py              # --npm or --nuget for one of the two
python infra/ci/check_dependencies.py --self-test
```

| Result | Meaning |
| --- | --- |
| Exit code 1 | An advisory of moderate severity or above, an invalid or expired allow-list entry, or `auditConfig` in `pnpm-workspace.yaml` or `package.json`. Low advisories are printed and do not fail. |
| Exit code 2, "the registry could not be reached" | No answer from npm or NuGet in three attempts. Nothing is known about the dependencies, so the job fails, but it is not a finding: run it again. In a stage deploy (`--unreachable-warns`) this is a warning, also in the job summary, and the deploy goes on. |
| Exit code 3, "no usable answer" | npm or NuGet answered, but not with a complete result: a changed format, a refused request, or fewer advisories listed than counted. Blocks a stage deploy too. |

### When the check fails

A new advisory can fail it without a change in this repository.

1. Update the package. For a transitive one: `pnpm update -r --depth Infinity --no-save <package>` (it does not move a package that is only an optional peer, such as `terser`: change its version
   and `integrity`, from `npm view <package>@<version> dist.integrity`, in the lockfile, then check with `pnpm install --frozen-lockfile`. That does not compare the
   dependencies with the registry: compare `npm view <package>@<version> dependencies peerDependencies` with its entries under `snapshots` (dependencies) and `packages` (peer dependencies)), or a direct reference in the `.csproj` as for `MessagePack` below. Prefer a release that is
   at least a week old, as Dependabot does here (`cooldown`), unless the fix is newer.
2. If the package is declared but never loaded, leave it out with an override of value `"-"` in `pnpm-workspace.yaml`.
3. If neither is possible, add an entry to [`infra/ci/dependency-allowlist.json`](../infra/ci/dependency-allowlist.json), reviewed in a pull request like any change:

```json
{
  "entries": [
    {
      "ecosystem": "npm",
      "advisory": "GHSA-xxxx-xxxx-xxxx",
      "package": "example",
      "reason": "Why it cannot be updated, and why the affected code is not reachable here.",
      "expires": "2027-03-31"
    }
  ]
}
```

`ecosystem` is `npm` or `nuget`. All fields are required. `expires` is the last day the entry counts, at most 180 days ahead; after it the check fails until the package is updated or the entry is
reviewed again. An entry that matches nothing any more gives a warning: remove it. The check fails when pnpm's own ignore list (`auditConfig`) is set: it has no reason and no date.

## .NET

`MessagePack` (GHSA-qhrr-8q5h-9q3h, moderate) reaches the backend transitively. `Biatec.Chat.Tools` (referenced by Api and Tests) now references the patched
`MessagePack 3.1.12` directly, which wins over the transitive version. `dotnet list package --vulnerable --include-transitive` reports nothing.

## npm

`biatec-concentrated-liquidity-amm` declares its documentation site (Docusaurus), `sharp`, an IPFS client and logging as runtime `dependencies`, about 1,200 packages, but its
published code loads only `algosdk` and `@algorandfoundation/algokit-utils`. [`pnpm-workspace.yaml`](../pnpm-workspace.yaml) (`overrides`, value `"-"`) leaves these dependencies, and a few
other declared but never loaded ones of the sidecar's libraries and of `js-beautify` (tests only), out of the lockfile, so they are neither installed nor shipped. The advisories that came in with them (`braces`, `cross-spawn`,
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

## Updated in T-275

| Package | From | To | Where it runs |
| --- | --- | --- | --- |
| `hono` | 4.13.13 | 4.13.27 | sidecar image |
| `@hono/node-server` | 1.19.17 | 2.1.13 | sidecar image. A major update: 1.x has no fix for GHSA-rmxm-3fg6-px4f. The sidecar uses only `serve()` |
| `vue-i18n`, `@intlify/*` | 11.4.16 | 11.4.29 | widget and demo bundles. Host pages get it with the next release of the widget |
| `ws` | 8.22.0 | 8.23.3 | mock Biatec OIDC |
| `vite`, `terser` | 7.3.7, 5.51.2 | 7.3.8, 5.51.4 | build |
| `jsdom` with `parse5` | 26.1.0, 7.3.0 | 29.1.1, 8.1.1 | tests. A major update: only `parse5` 8.1.1 has the fix |
| `fast-uri` | 3.1.8 | 3.1.9 | tests and mock Biatec OIDC |
| `glob`, `minimatch`, `semver` | | removed | tests: only the command line of `js-beautify` loads them |

SBOM and image provenance are tracked separately (BCHAT-018).
