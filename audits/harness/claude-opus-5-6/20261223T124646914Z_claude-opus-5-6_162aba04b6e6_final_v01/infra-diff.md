# Infrastructure diff, acc0471b1903 to 162aba04b6e6

## (a) Rendered manifests (`kubectl kustomize`, kubectl v1.31.1, kustomize v5.4.2)

| Change | stage | main |
|---|---|---|
| ServiceAccount `biatec-chat-backend`: `automountServiceAccountToken: false` | yes | yes |
| Backend and builders pod templates: `automountServiceAccountToken: false` | yes | yes |
| Backend env `Admin__Admins` from `biatec-chat-secrets/admins` (optional) | yes | yes |
| New NetworkPolicy `biatec-chat-builders-from-backend` (ingress TCP 3100 from backend pods) | yes | yes |
| ConfigMap `ForwardedHeaders__KnownNetworks__0..2` = 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 | yes | yes |
| ConfigMap `Evidence__PublicBaseUrl` | unchanged (`https://stage.chat.biatec.io`) | added (`https://chat.biatec.io`) |
| ConfigMap `Caps__NoDevice__Enabled: "true"`, `Caps__OidcHonoursRequireConsent: "false"` | added | not set (code defaults) |

Nothing else differs: ingresses, storage, databases, probes, resources and security contexts are the same.
New files that are not part of an overlay: `k8s/rbac/` (deploy Role, RoleBinding template, stage PersistentVolume ClusterRole, `check_role.py`, `preflight.sh`, `test-preflight.sh`).

## (b) Workflows

| File | Change |
|---|---|
| all | Third-party actions pinned to commit SHAs (they were major-version tags) and moved to newer majors |
| `ci.yml` | New jobs `changes` (path filter for the authenticator), `authenticator-security` (lockfile, OSV scan, SBOM, source gates, MASVS matrix, hardening tests) and `deploy-rbac`. `authenticator` adds an obfuscated release build and encrypted debug symbols (new secret `AUTHENTICATOR_SYMBOLS_PASSPHRASE`). `js` adds the conformance, evidence-verifier and admin suites. `images` adds the base-image pin check and the mock OIDC build |
| `deploy-stage.yml` | Build job gets `id-token: write`; cosign signing and SPDX SBOM attestation. Failures only warn unless `IMAGE_SIGNING_REQUIRED` is `true` |
| `deploy.yml` | Identity preflight, signature verification with digest pinning (same switch), a check that the rendered overlay has the digest, and the optional `ADMINS` secret |
| `publish-widget.yml` | The release job downloads the tarball and adds the SRI hash to the release notes |
| `promote-production.yml`, `kanban-sync.yml` | Action pins only |
| `rolesanywhere-expiry.yml` | New: weekly certificate expiry check, `issues: write` |
| `.github/dependabot.yml` | New: `github-actions` and `docker`, weekly, 7-day cooldown |
| `.github/agents/adam.md` | New agent instructions |

Infrastructure scripts: client certificates default to 90 days (was 365), new expiry and revocation scripts, teardown deletes the CRL, new `infra/ci/check_dockerfile_pins.py`. `scripts/run.sh` starts the mock with `MOCK_TEST_HELPERS=1`.

## (c) Base images

| Dockerfile | Before | After |
|---|---|---|
| `backend` (new stage `admin-ui`) | none | `node:22-alpine@sha256:fe4f6d74e20370acb04ad889077d14d0f64a9c8ea6a42bc60cddf1e844699914` |
| `backend` (build) | `dotnet/sdk:10.0` | `dotnet/sdk:10.0@sha256:747cbade5bfd918a175ac32f8f1d931edec2c7d0d5397a3de72eaef1ac1f66d2` |
| `backend` (signing helper, runtime) | `dotnet/aspnet:10.0` | `dotnet/aspnet:10.0@sha256:8af87eba5e7cdafb1514d7388be287365da97c132509e84dfe252ffd552398ca` |
| `builders/sidecar` (both stages) | `node:22-alpine` | `node:22-alpine@sha256:fe4f6d74...` (as above) |
| `apps/demo` (build) | `node:22-alpine` | `node:22-alpine@sha256:fe4f6d74...` (as above) |
| `apps/demo` (runtime) | `nginx-unprivileged:1.27-alpine` | `nginx-unprivileged:1.29-alpine@sha256:0c79d56aee561a1d81c63f00eee5fb5fe29279560cdc55e91425133104c7fbe6` |
| `mock-oidc` (now two stages) | `node:24-alpine`, `npm install --no-package-lock` | `node:24-alpine@sha256:06d7adf3e0ef61a13f1d28682726366f97a15aa1888c934d3ecec86c33918b53`, `pnpm install --frozen-lockfile --prod` |

Still by tag: `postgres:16` and `redis:7` (`k8s/base`, compose, CI services). The mock OIDC image now listens on 127.0.0.1 by default (was 0.0.0.0).

## (d) Dependencies

**NuGet (`PackageReference`):** added `MessagePack 3.1.12` in `Biatec.Chat.Tools`. No other change.

**npm, direct**

| Package file | Change |
|---|---|
| `apps/admin` (new) | `vue ^3.5.21`; dev: `vite ^7.1.5`, `vitest ^4.1.12`, `@vitejs/plugin-vue ^6.0.1`, `@vue/test-utils ^2.4.6`, `jsdom ^26.1.0`, `typescript ^5.9.2`, `vue-tsc ^3.0.6`, `@types/node ^22.20.5` |
| `mock-oidc` | added `algosdk 3.9.0`, `ws 8.22.0`; dev `@types/ws 8.18.2` |
| `apps/demo`, `builders/sidecar`, `e2e`, `chat-widget`, `consent-protocol`, `evidence-verifier` | `vitest` 3.2 to `^4.1.12` |
| `pnpm-workspace.yaml` | new `overrides`: parse-duration, serialize-javascript, undici 6, sharp, nanoid 5, @fastify/busboy, uuid, postcss-selector-parser, tinypool |
| `.npmrc` | new: `ignore-scripts=true` |

**Dart (`pubspec.lock`)**, SDK floor Dart 3.12 to 3.13 and Flutter 3.44 to 3.47; all packages from pub.dev or the SDK:

- Added, direct: connectivity_plus 6.1.5, cupertino_ui 1.1.7, file_selector 1.1.0, flutter_appauth 13.0.0, flutter_local_notifications 19.5.0, material_ui 1.11.1, mobile_scanner 7.5.0, share_plus 12.0.2, web_socket_channel 3.0.3.
- Removed, direct: firebase_core 5.0.0, firebase_messaging 17.0.0, local_auth 3.0.2, with their platform packages.
- Changed, transitive: meta 1.18.3 to 1.19.0, test_api 0.7.12 to 0.7.14, vector_math 2.4.0 to 2.4.4.
- Added, transitive: platform packages of the plugins above, plus cross_file, dbus, file, fixnum, listen, mime, nm, petitparser, timezone, uuid, web_socket, xml.
- `pubspec.yaml` now also declares crypto, path_provider and fake_async (dev), and moves pointycastle from dev to main; their locked versions did not change.
