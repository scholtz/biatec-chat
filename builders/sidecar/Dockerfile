# Build context is the repository root: docker compose build builders
FROM node:22-alpine@sha256:fe4f6d74e20370acb04ad889077d14d0f64a9c8ea6a42bc60cddf1e844699914 AS manifests
RUN corepack enable
WORKDIR /repo
COPY package.json pnpm-workspace.yaml pnpm-lock.yaml .npmrc ./
COPY builders/sidecar/package.json builders/sidecar/

FROM manifests AS build
RUN pnpm install --frozen-lockfile --filter builders...
COPY builders/sidecar builders/sidecar
RUN pnpm --filter builders build

# Only what the sidecar loads: no dev dependency, and none of the CLAMM library's unused ones (pnpm-workspace.yaml, overrides).
FROM manifests AS runtime-deps
RUN pnpm install --frozen-lockfile --prod --filter builders...

FROM node:22-alpine@sha256:fe4f6d74e20370acb04ad889077d14d0f64a9c8ea6a42bc60cddf1e844699914
# The package managers of the base image are not needed to run the sidecar, and npm brings about 200 packages of its own.
# infra/ci/check_sidecar_image.py compares every package left in the image with builders/sidecar/runtime-packages.txt (BCHAT-070).
RUN rm -rf /usr/local/lib/node_modules /opt/yarn-* /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg
ENV NODE_ENV=production PORT=3100
WORKDIR /repo
# pnpm's node_modules are symlinks into the root .pnpm store, so both keep their relative layout.
COPY --from=runtime-deps /repo/node_modules ./node_modules
COPY --from=runtime-deps /repo/builders/sidecar/node_modules ./builders/sidecar/node_modules
COPY --from=build /repo/builders/sidecar/dist ./builders/sidecar/dist
COPY builders/sidecar/package.json ./builders/sidecar/
WORKDIR /repo/builders/sidecar
USER node
EXPOSE 3100
HEALTHCHECK --interval=5s --timeout=3s --retries=10 CMD wget -qO- http://127.0.0.1:3100/health || exit 1
CMD ["node", "dist/main.js"]
