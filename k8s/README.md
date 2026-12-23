# Kubernetes manifests

Kustomize overlays: `base/` (backend, builders sidecar, demo site, in-namespace Postgres and Redis), `main/`
(chat.biatec.io; deletes the demo Deployment and Service) and `stage/` (stage.chat.biatec.io, plus `storage.yaml` and the
demo site's `demo-ingress.yaml` on demo.stage.chat.biatec.io). `.github/workflows/deploy.yml` renders and applies them
(docs/cicd.md).

Validate offline: `kubectl kustomize k8s/stage` and `kubectl kustomize k8s/main` must render. `kubectl apply --dry-run=client`
still needs a reachable API server for discovery (even with `--validate=false`), so run it against a kind cluster.

## Environment-specific endpoints

`base/` holds no environment endpoints. Each overlay sets them in `backend-config.patch.yaml` (ConfigMap:
`Oidc__Issuer`, `Oidc__McpResource`, `Mcp__Endpoint`, `Algod__Networks__*`) and `builders-env.patch.yaml` (`ALGOD_URL_*`).
`main` uses `oidc.biatec.io` and `mcp.biatec.io/tools`; `stage` uses `stage.oidc.biatec.io` and `stage.mcp.biatec.io/tools`
(per `docs/AWS-AGENTCORE-GUIDE.md`). Both use the public Nodely mainnet/testnet algod; change per overlay if stage needs other nodes.
Liquidity (`dex.addLiquidity`, `dex.removeLiquidity`, liquidity proposals of a safe) is refused on a network without `Algod__Networks__<network>__Url`: pools are confirmed there.

## Client address behind the ingress

The backend honours `X-Forwarded-For` only from the networks in `ForwardedHeaders__KnownNetworks__N` (both overlays set the
RFC 1918 ranges; with nothing configured it trusts loopback only), and `ForwardLimit` is 1, so only the last hop is used.
With ingress-nginx's default settings the header carries the real peer. Known limits (BCHAT-005):

- The trust is by network, not by pod: another in-cluster pod that calls the backend Service directly could set the header.
  A NetworkPolicy that admits only the ingress namespace (BCHAT-016) closes that; narrow the networks to the ingress pod CIDR once known.
- If the ingress sits behind a load balancer with `externalTrafficPolicy: Cluster`, or `use-forwarded-headers` / proxy protocol is
  enabled, the peer or the header differs; check a `RemoteIp` in an admin log line after any ingress change.
- Traffic that arrives through the DEX cluster's ingress (`beta.dex.biatec.io`) carries that cluster's egress address as the peer,
  so those visitors still share one bucket until that hop is configured as the trusted proxy.

Per-IP limits (public chat, admin, onboarding) and the operator audit log depend on this.

## Pinning the algo-safe release

`safe.create` deploys an algo-safe. The backend refuses a deployment whose compiled approval or clear-state program is not the release of the
`algo-safe` package the builder sidecar uses (BCHAT-010); the hashes are in `AlgoSafeRelease` (`SafeDeploymentOptions.cs`) and need no
configuration. After an `algo-safe` update that changes the contract, a sidecar test fails until the new release is reviewed and its hashes are
committed; deploy the backend and the sidecar together then. To accept another release on one network, set
`Safe__Deployment__Pins__mainnet__ApprovalSha256` and `...__ClearSha256` (hex SHA-256 of the program bytes) in the backend ConfigMap.

Set `Safe__Deployment__Pins__mainnet__ValidatorAppId` (and `...__testnet__...`) to the validator application you reviewed. It is compared with the
id in the call that is signed. Without it the backend accepts the validator the sidecar chooses and logs a warning at start; the safe's own
program still refuses, on chain, a validator whose code differs from the reviewed one. Every safe-create group must also carry the genesis id of
the requested network.

## Bitcoin transfers

`wallet.transfer` does not offer `bitcoin` until Biatec Chat can sign Bitcoin transactions (BCHAT-037): the Bitcoin preview code exists, but Confirm
signs only Algorand groups. Setting `Wallet__BitcoinTransfers: "true"` in the backend ConfigMap offers it again; do that only together with a PSBT
signing path. Reading Bitcoin addresses and balances is not affected.

## Dry-run status

`kubectl kustomize` renders both overlays offline (the substitute used when no cluster is reachable). The literal
`kubectl apply --dry-run=client` step needs an API server (for example a kind cluster) and was not run here; the cluster
owner should run `kubectl kustomize k8s/stage | kubectl apply --dry-run=client -f -`.

## Secrets (never in git)

`deploy.yml` writes three cluster secrets on each deploy (docs/cicd.md, "Who creates which secret"):

- `biatec-chat-secrets` (`oidc-client-secret`, and the optional `admins`) and `biatec-chat-aws` (Roles Anywhere client
  certificate, key and AWS config file, see "AWS access") come from GitHub environment secrets, which must be set (except `ADMINS`).
- `biatec-chat-generated` holds the five random values `postgres-password`, `redis-password`, `builders-internal-secret`,
  `vault-master-key` and `evidence-master-key`. For each one the deploy takes the GitHub environment secret if it is set, else the
  value already in the cluster. Only when the cluster secret does not exist at all (first deploy) does it generate them. If the
  secret cannot be read, or one of its keys is missing, the deploy stops and writes nothing. A generated value exists only in this
  cluster secret: back up `vault-master-key` and `evidence-master-key`.

Postgres and Redis run in the namespace (`base/postgres.yaml`, `base/redis.yaml`, reachable only from the
backend through network policies); the backend's connection strings are built from those passwords. Schema
migrations are a deploy step (docs/cicd.md).

## AWS access (Bedrock only, no keys)

AWS is used for Bedrock (model and guardrail) and nothing else. The backend authenticates with an environment-specific
client certificate through IAM Roles Anywhere: `AWS_CONFIG_FILE` points at the `config` of the `biatec-chat-aws` secret
(mounted at `/var/run/secrets/aws-rolesanywhere`), whose `credential_process` runs the `aws_signing_helper` shipped in
the backend image. This needs nothing from the cluster (no public service-account issuer, no API-server flag). One-time
setup with `infra/aws/rolesanywhere.sh`; the full walk-through is [docs/aws-setup.md](../docs/aws-setup.md).

## Images

`scholtz2/biatec-chat-backend` (`backend/Dockerfile`), `scholtz2/biatec-chat-builders`
(`builders/sidecar/Dockerfile`) and, stage only, `scholtz2/biatec-chat-demo` (`apps/demo/Dockerfile`, readiness on
`/healthz`); all build with the repository root as context. Startup and readiness probes use `/health` (Redis and PostgreSQL checks); liveness uses `/health/live`, which runs no dependency checks, so a dependency outage removes pods from service without restarting them.

## Deployment prerequisites

- **Image tags.** The `newTag` values in the overlays are placeholders. `.github/workflows/deploy.yml` replaces them with
  the immutable tag it deploys: `1.<date>-<sha7>-beta` on stage (deploy-stage.yml), `1.<date>-<sha7>-main` on production
  (promote-production.yml, the same images re-tagged). Applying an overlay by hand without pinning fails on purpose
  (`REPLACE-WITH-RELEASE-SHA` doesn't exist). See `docs/cicd.md`.
- **Tenants are not seeded by the backend outside Development.** `deploy.yml` upserts the `biatec-chat` tenant row after
  the migration: host from the environment URL, client id from the `OIDC_CLIENT_ID` secret,
  `ClientSecretRef=secret://biatec-chat/oidc-client-secret`.
  The secret itself is the `oidc-client-secret` key above, exposed as `Secrets__biatec-chat__oidc-client-secret`.
- **Mounted hosts.** `stage` serves `beta.dex.biatec.io` under `/chat` (`Hosting__Mounts__*` in `backend-config.patch.yaml`).
  The backend answers that host only under the prefix. `dex-beta-ingress.yaml` routes `/chat` of that host to the backend
  Service with the full path (the DEX repo, in another cluster, owns the host, its certificate and the catch-all and forwards `/chat` here over HTTPS keeping the Host header; checked in kind by
  `dex-beta-ingress-test/run.sh`; plain HTTP is redirected, and the DEX side has to verify the certificate of `stage.chat.biatec.io`,
  docs/integration-biatec-dex.md section 7); the deploy provisions the host's tenant (docs/cicd.md, "Mounted hosts"). The backend's
  own Ingress here is unchanged and keeps serving `stage.chat.biatec.io` without a prefix.
- **Vault** uses the `Secret` key provider: `Vault__MasterKey` from `biatec-chat-generated` wraps the per-entry data keys
  (AES-GCM). Losing that key only forces users to sign in again.
- **Evidence signing keys** (`Evidence__KeyStore=Secret`). `base/backend.yaml` reads `Evidence__Secret__MasterKey` from
  the key `evidence-master-key` of `biatec-chat-generated` (see "Secrets"; the GitHub environment secret `EVIDENCE_MASTER_KEY`
  pins it): base64 of at least 32 random bytes (`openssl rand -base64 32`). The
  reference is not optional, so the pods stay in `CreateContainerConfigError` without it. Every replica derives the same ES256 keys from it (HKDF), and the
  key metadata (kid, public point, created/retired dates, which key is active) lives in the PostgreSQL table
  `EvidenceSigningKeys`, so all replicas publish an identical JWKS and retired keys stay published across restarts and
  rollouts. Rotation is automatic: every replica checks hourly and, when the active key is older than
  `Evidence__RotationDays` (default 90, `0` disables), retires it and activates a new kid (one replica wins; others
  follow within 30 s, signing meanwhile with the retired kid, which still verifies). To rotate sooner, lower
  `Evidence__RotationDays` (for example `1`) and roll out; there is no HTTP endpoint for it. Back the master key up and never change it: a new master cannot sign for the existing kids (see "Evidence key mismatch"). Rotation
  retires the active key and activates a new kid; the database holds no private key material.
  Alternative `Evidence__KeyStore=Kms` with `Evidence__Kms__KeyIds__0=<key id>`, `...__1=...` (oldest first): operators
  pre-create ECC_NIST_P256 `SIGN_VERIFY` keys in eu-central-1 tagged `Project=biatec` (about 1 USD/month each plus
  per-sign requests; ask the user first), and the pod role needs `kms:Sign` and `kms:GetPublicKey` on them. The backend
  never creates KMS keys. Add a new KMS key id and finish the rollout before the active key is due for rotation: a pod that does not
  have the id yet refuses payments as soon as another pod activates it. Outside Development the app refuses to start without a configured store.
- **Evidence key mismatch.** At start and every 5 minutes each replica compares the key it holds for the active kid with the public key
  in `EvidenceSigningKeys`. If they differ (the master was replaced, the key store was switched, or another KMS key is behind the same
  id), it logs a **critical** message with the kid, `/health` answers `Degraded` (still 200, so the pods stay in service), and until it
  is fixed nothing is signed under that kid: the chat works but its turns are not recorded, payments and other signed actions are
  refused (`evidence_unavailable`), letting the agent do more (resume, analyze to prepare), evidence export and administrator actions that need evidence fail, and the key is not rotated.
  The same happens when there is no active key and every id in `Evidence__Kms__KeyIds` has been used. The comparison is also made for every payment, and
  each signature is verified before it is stored, so a KMS alias that is pointed at another key is noticed at once.
  A database or KMS error during the comparison is only a warning, and it is tried again.
  *Fix:* restore the previous value (set the `EVIDENCE_MASTER_KEY` GitHub secret from the backup and deploy, which restarts the backend, see docs/cicd.md "Changing a secret"; or put the KMS key back, which is noticed within 5 minutes).
  *Only if the old key is lost, or the switch is intended* (for example `Secret` to `Kms`): first make sure that every replica runs with the new key, then
  retire the active kid in PostgreSQL: `UPDATE "EvidenceSigningKeys" SET "IsActive" = false, "RetiredAt" = now() WHERE "IsActive";`.
  With `Kms`, first add a key id that was never used to `Evidence__Kms__KeyIds`: the kid is made from the id, so an id whose alias now
  points to another key cannot be used again, and without an unused id no key can be activated and payments stay refused.
  The next evidence entry, payment or check activates a new kid; entries signed before keep verifying, because the retired public key stays published. Never delete the row.
- **Evidence anchoring** (`Evidence__Anchoring__Enabled=true`, network `testnet`, set in `base/backend.yaml`, so stage and
  main both anchor). Every 10 minutes the backend writes a Merkle root of the conversation heads into the note of a 0 ALGO
  self-payment from the *evidence account*, a dedicated account whose address is public (publish it so anyone can read
  the anchor chain from the indexer). Create it once per environment and put its 25-word mnemonic in the secret
  `biatec-chat-evidence-anchor`, key `account-mnemonic` (never in the repository or a manifest; the env var is
  `Evidence__Anchoring__AccountMnemonic`):
  `kubectl -n biatec-chat-stage create secret generic biatec-chat-evidence-anchor --from-literal=account-mnemonic="word1 ... word25"`
  (`deploy.yml` does not manage this secret yet; the reference is `optional`, so a missing secret does not stop the pods,
  and the anchoring job then logs one warning at startup and stays inactive, writing no attempt or gap rows, until the secret exists and the pods restart). **Fund it** from the testnet dispenser (https://bank.testnet.algorand.network/)
  with the address of that mnemonic: each anchor costs 0.001 ALGO, about 144 per day (roughly 0.15 ALGO/day), so 10 testnet
  ALGO lasts months; top up when the balance falls below 1 ALGO. Mainnet is an operator decision (change
  `Evidence__Anchoring__Network` and fund with real ALGO).
  **Two replicas:** every tick takes a PostgreSQL session advisory lock (`pg_try_advisory_lock`) held across the broadcast.
  The replica that gets it anchors; the other skips that tick and logs "Another replica is anchoring". The lock is dropped
  when the connection closes, so a crashed pod never blocks anchoring. Residual risk: if that connection drops mid-broadcast (a Postgres failover) the lock is lost
  while the tick continues; the unique sequence number and the idempotent broadcaster still protect the data, but a duplicate
  broadcast is possible in that rare case.
- The backend runs as numeric UID 1654 (`runAsUser` plus `USER 1654` in the Dockerfile).
