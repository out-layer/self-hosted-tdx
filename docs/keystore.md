# Keystore (self-hosted TDX) — deploy + register a keystore CVM

The keystore is an inbound axum HTTP server (`:8081`) that workers + the coordinator call to decrypt
secrets / sign. It runs as a dstack CVM, derives its master key **in-TEE from MPC CKD** after a DAO
vote approves its measurements, and is reached over HTTPS where **TLS terminates inside the attested
dstack-gateway** (the public endpoint is `https://<keystore-app-id>-8081.<gateway-domain>`).

**This is a complete standalone runbook.** Following it on a node whose base stack + gateway are up
gets you from nothing to a registered, READY keystore with a public TEE-terminated endpoint, with no
knowledge of the session that first set it up. Order: Prerequisites → Configure → Deploy → Govern
(approve + vote) → Verify → testnet+mainnet on one node → Ops → Redeploy/gotchas.

> One node can run **testnet AND mainnet keystores simultaneously** behind ONE gateway — see that
> section. Keystores are single-instance (no scaling).

---

## Prerequisites

### A. Base node + gateway up
The keystore sits on top of the full base node AND the gateway (it needs the gateway for a public
endpoint). Have these done first:

| Step | Gives the keystore |
|---|---|
| README 0–3 | TDX host + attestation + the outlayer `dstack-vmm` (`127.0.0.1:11000`) |
| README 4 + **4b** (`30-deploy-kms.sh` + `kms/apply-auth-simple.sh`) | per-node KMS + **`allowAnyApp` + this node's device allowlist** (MANDATORY — see `gateway.md` Prereq B) |
| `gateway.md` (40-deploy-gateway.sh deploy + bootstrap) | a running gateway with a wildcard cert, and the KMS `gatewayAppId` set to the gateway's app-id |

Verify the gateway is up and the KMS trusts it (run on the node):
```bash
curl -sk -X POST 'https://127.0.0.1:11001/prpc/GetMeta?json' -d '{}' \
  | python3 -c 'import json,sys; print("KMS gateway_app_id:", json.load(sys.stdin).get("gateway_app_id"))'
# must be non-empty and equal to the live dstack-gateway app-id (worker-ctl.sh status)
```
If `gateway_app_id` is empty, the keystore will reboot-loop with `Missing allowed dstack-gateway app
id`. Re-run `40-deploy-gateway.sh deploy` (it auto-sets it) — do NOT hand-deploy the keystore first.

### B. The OS + keystore image
- `IMAGE_OS=dstack-0.5.12` must exist in the vmm image dir (`vmm-cli lsimage`; `15-add-os-image.sh` adds it).
- The keystore container image is pinned **by digest** and is Sigstore-attested. `40-deploy-keystore.sh`
  resolves the `| keystore |` digest for the chosen `--version` from the GitHub release. On a node
  **without `gh`** (the TDX node), resolve + verify the digest once on a trusted machine and pass it in:
  ```bash
  gh release view <version> --repo out-layer/outlayer --json body -q .body | grep -iE '\| *keystore *\|'
  gh attestation verify oci://docker.io/outlayer/near-outlayer-keystore@<digest> -R out-layer/outlayer
  # then on the node:  WORKER_DIGEST=sha256:<digest> ...
  ```
  Releases up to `v0.1.58` are attested under the `fastnear` GitHub organization: verify those
  with `--owner fastnear` instead of `-R out-layer/outlayer`.
  The Mac orchestrator (`scripts/deploy_tdx.sh`, parent repo) does this resolve+verify for you.

### C. The secrets env file (per network)
Copy the template for the network to the node as a gitignored file and fill the `<SECRET>`/`<...>`:
```bash
cp keystore/testnet-keystore.env.template  keystore/.env.testnet-keystore-tdx   # testnet
cp keystore/mainnet-keystore.env.template  keystore/.env.mainnet-keystore-tdx   # mainnet
```
Env values are **encrypted by the per-node KMS at deploy** (`vmm-cli --env-file`) and are NOT baked
into the measured compose — plaintext secrets never enter the app-compose. NEVER commit the filled
file. Rule: **no inline `# comment` after a value** (the parser takes the whole line after `=`).

Fill, per network:
- `NEAR_RPC_API_KEY` — the FastNEAR RPC key (a secret). For `dao.outlayer.<net>` the keystore
  reads the chain only through `rpc.<net>.fastnear.com`, about `worker.outlayer.<net>` and
  `outlayer.<net>`, all fixed in its code: the env passed through the KMS is not measured, and an
  RPC or account chosen at deploy would decide who opens a TEE session and which access
  conditions apply. It refuses to start when `NEAR_RPC_URL` is set, or when
  `OPERATOR_ACCOUNT_ID` / `NEAR_CONTRACT_ID` name anything else. Without the key it starts
  against the same host unkeyed and warns. Changing the RPC provider of a production DAO is a
  keystore release. Any other DAO (a test stand) takes `NEAR_RPC_URL`, `OPERATOR_ACCOUNT_ID` and
  `NEAR_CONTRACT_ID` from the env.
- `INIT_ACCOUNT_ID` / `INIT_ACCOUNT_PRIVATE_KEY` — the account that self-submits
  `submit_keystore_registration` on boot and pays its gas (full-access ed25519 key).
- `ALLOWED_WORKER_TOKEN_HASHES` / `ALLOWED_COORDINATOR_TOKEN_HASHES` — `sha256` of the bearer token
  each caller (worker / coordinator) sends; must match their `KEYSTORE_AUTH_TOKEN`.
- `MPC_CONTRACT_ID` (`v1.signer-prod.testnet` / `v1.signer`) and **`MPC_PUBLIC_KEY`**
  (BLS12-381 G2 CKD key). The templates ship the current keys. The CKD domain is not a setting: the
  keystore asks domain 2, fixed in its code.

> **KEY CONTINUITY — read before a first MAINNET deploy.** The master is derived in-TEE from MPC CKD
> keyed by `(MPC_CONTRACT_ID, MPC_PUBLIC_KEY)`, the keystore's fixed CKD domain and the DAO predecessor — NOT by the
> CVM measurements. A wrong/changed MPC key or contract derives a **different master**, and every
> already-stored user secret becomes unreadable. For mainnet, confirm `MPC_PUBLIC_KEY` matches the key
> the existing (Phala) keystore used before deploying. (Do NOT set `KEYSTORE_MASTER_SECRET` — it is
> incompatible with TEE mode and would override the TEE-derived master.)

---

## Configure — deploy-time names (drive the app-id)

Two deploy-time args (NOT env vars), both passed to `40-deploy-keystore.sh`:
- **`APP_NAME`** — the CVM's VM label (shown in `lsvm`, targeted by `worker-ctl.sh`). Unique per instance.
- **`COMPOSE_NAME`** — the name baked into the **measured** app-compose → drives the compose hash →
  RTMR3 → **measurements + app-id**. Keep it **STABLE per (network, version)** so you approve the
  measurements once. Defaults to `APP_NAME` if unset.

Use a network-qualified COMPOSE_NAME so testnet + mainnet get distinct app-ids/URLs:
`outlayer-keystore-testnet-<version>` / `outlayer-keystore-mainnet-<version>`.

---

## Deploy

### Path A — Mac orchestrator (recommended; does digest + governance for you)
From the parent repo on your laptop (`scripts/deploy_tdx.sh`):
```bash
scripts/deploy_tdx.sh keystore testnet <vm-name> \
  --version 0.1.35 --node root@<node-ip> \
  --gateway-url https://gateway.dstack.outlayer.ai:9202
```
It resolves+verifies the digest (gh), runs the node-side deploy, then drives governance ([3–6/6]:
read measurements → owner-approve on the DAO → create proposal + vote → wait for READY) and prints
the keystore URL (`KEYSTORE_URL=…`). **`--gateway-url` is REQUIRED for a public endpoint** — omit it and you get a
PLAIN, loopback-only keystore (the gateway URL 404s); the orchestrator now WARNS when it's missing.

### Path B — directly on the node (manual governance, below)
```bash
cd ~/self-hosted-tdx        # the deploy dir on the node
APP_NAME=outlayer-keystore-testnet-0.1.35-1 \
COMPOSE_NAME=outlayer-keystore-testnet-0.1.35 \
ENVFILE=keystore/.env.testnet-keystore-tdx \
GATEWAY_URL=https://gateway.dstack.outlayer.ai:9202 \
WORKER_DIGEST=sha256:<keystore-digest> \
  ./40-deploy-keystore.sh v0.1.35
```
`40-deploy-keystore.sh` handles the four gateway-mode requirements automatically (see Gotchas):
`--gateway` + dropping `--no-instance-id`, the `port_policy`/`public_tcbinfo` jq-injection, `--gateway-url`,
`--disk 20G`, `ports: 8081:8081` (in the compose), and the temporary `/etc/hosts` KMS dance +
clean-DNS reboot. It prints the keystore URL (`KEYSTORE_URL=…`) at the end.

---

## Govern — the DAO approves the build once, the members vote for every instance

A keystore registers with its TDX quote and the quote's boot event log. The DAO replays the log
against the quote and takes the registration only for a build it approved: the guest OS (MRTD,
RTMR0–2) and the compose hash, both the same for every instance of a release. On boot the keystore
asks the DAO first; an unapproved build logs `this build is not approved by the DAO yet` with
its compose hash and OS measurements, submits nothing and stops.

1. **The build, once per release** (the OS once per dstack version and platform). DAO members
   propose and vote `ApproveCompose {compose_hash}` and, for a new OS, `ApproveOsImage {mrtd,
   rtmr0, rtmr1, rtmr2}`; each executes after the DAO's delay. `scripts/deploy_tdx.sh` reads both
   values from the CVM's guest agent, proposes what is missing and prints the votes. Restart the
   keystore afterwards (the same CVM; a new deploy is a new instance): `--resume` does.
2. **The instance.** The keystore logs `Using keystore public key: K` and `Proposal ID: N`. Read
   `K` and `N` from the current boot of its own log, and its measurements, `instance_id` and
   `compose_hash` from its guest agent, on the node (`scripts/deploy_tdx.sh` does, and refuses a
   registration on chain that is not this CVM's). DAO members vote **for that key** — the vote is
   refused on a registration for another key:
   ```bash
   near contract call-function as-transaction dao.outlayer.testnet \
     vote json-args '{"proposal_id":<N>,"approve":true,"public_key":"<K>"}' \
     prepaid-gas '100.0 Tgas' attached-deposit '0 NEAR' \
     sign-as <member> network-config testnet sign-with-legacy-keychain send
   ```
Once the proposal passes, the keystore pulls its MPC-CKD master and logs **"Keystore is now ready to
serve requests."** On **testnet** the single trusted-signer vote is enough; on **mainnet** the DAO may
require additional signers — verify the DAO's vote threshold before counting on a one-vote pass.

---

## Verify

```bash
# The port opens only once the instance is READY (registration + DAO vote + MPC master done):
# before that every connect is refused, which is what keeps the gateway from routing to it.
curl -s https://<keystore-app-id>-8081.<gateway-domain>/health
# -> {"status":"ok","tee_mode":"outlayer_tee"}   (HTTP 200, valid Let's Encrypt TLS)
```
The app-id is `sha256(app-compose.json)[:40]`; the deploy prints the full URL (`KEYSTORE_URL=…`). It is
**stable** across redeploys (the gateway-mode compose is deterministic for a given COMPOSE_NAME).

Wire that URL into callers as one entry of the comma-separated `KEYSTORE_BASE_URLS`, the same
variable in the worker env and in the coordinator env, one entry per keystore instance of the live
version. The coordinator spreads requests across the instances and fails over between them; a worker
sticks to the first reachable instance (its TEE session lives there) and moves to the next only when
that one becomes unreachable. One instance per node is the layout these URLs assume: two instances
of the same version behind ONE gateway share the app-id URL and the gateway balances between them
per TCP connection, which splits a worker's challenge/register handshake across instances. For that
layout list `https://<instance-id>-8081.<gateway-domain>` per instance instead (`instance_id` in the
CVM's `shared/.instance_info`).

Retiring the previous version afterwards, once the coordinator serves through the new instances only,
the old workers are gone and the old keystore CVMs are stopped:
```bash
outlayer keystore-keys testnet   # on dal -> `export KEEP_DAL="<key> <key>"`, on ams -> `export KEEP_AMS="…"` (running keystore CVMs)
# on the Mac: paste BOTH export lines (the script refuses to run with one of them unset), then
scripts/revoke_old_keystore_keys.sh testnet          # report only: what is kept, what is retired
scripts/revoke_old_keystore_keys.sh testnet --send   # signs as zavodil.testnet after a prompt
scripts/revoke_old_keystore_keys.sh mainnet          # prints the near commands for the machine with zavodil.near
```
The nodes are the source of truth for "live": measurements cannot be, because a sibling instance of
the current version and an old version on the same dstack image differ only in RTMR3, and the script
refuses to guess between them. `keystore-keys` prints no export line while a RUNNING keystore CVM
of that network has no readable `Using keystore public key` line (older release, or the line has
scrolled out of the log): a line missing a live key is a line that revokes it. Such a CVM is the one
being retired — stop it, then run the command again.

---

## testnet + mainnet keystores on ONE node

Both run behind the **same gateway** (one `gatewayAppId` covers both — the keystore trusts the
gateway, not the reverse). They differ only by network-qualified names + env → distinct app-ids →
distinct URLs:

| | testnet | mainnet |
|---|---|---|
| `COMPOSE_NAME` | `outlayer-keystore-testnet-<v>` | `outlayer-keystore-mainnet-<v>` |
| `ENVFILE` | `.env.testnet-keystore-tdx` | `.env.mainnet-keystore-tdx` |
| DAO | `dao.outlayer.testnet` | `dao.outlayer.near` |
| MPC | `v1.signer-prod.testnet` | `v1.signer` |
| `--gateway-url` | `https://gateway.dstack.outlayer.ai:9202` | same |

Deploy them as two separate `40-deploy-keystore.sh` runs (distinct `APP_NAME`s, e.g. `…-testnet-…-1`
and `…-mainnet-…-1`). Each gets its own `https://<app-id>-8081.<gateway-domain>`. The mainnet DAO must
have the multi-collateral upgrade + this node's collateral seeded first (see `mainnet-launch.md`).

---

## Ops

```bash
# logs (CONTAINER is always dstack-keystore-1 inside the CVM)
NAME=<app-name> CONTAINER=dstack-keystore-1 ./worker-ctl.sh follow
NAME=<app-name> CONTAINER=dstack-keystore-1 ./worker-ctl.sh logs

# node-local smoke test (deploy printed the loopback host port mapped to guest :8081)
NAME=<app-name> ./worker-ctl.sh status        # uptime / state
```
Production traffic reaches `:8081` over the WireGuard mesh / dstack-gateway, NOT the loopback host
port (which is a node-local smoke-test only).

---

## Redeploy + gotchas

- **Start keystore instances ONE AT A TIME** (also after a node reboot or a fleet-wide restart). Every
  instance signs `submit_keystore_registration` with the same `init-keystore.outlayer.<net>` account;
  two instances booting in the same second race on its nonce, the loser's transaction is rejected
  before inclusion and that instance stays not-ready with no port until you `outlayer restart` it.
  Start the next one only after the previous logs `Keystore is now ready`.
- **Same `APP_NAME` → replace-on-redeploy.** The script stops+removes the existing CVM with that VM
  label first, so re-running redeploys in place. The app-id/URL stay the same (deterministic compose).
- **Gateway REDEPLOY couples to the keystore.** A gateway *restart* is transparent (app-id + port 9202
  + URL stable). A gateway *redeploy* changes the gateway's app-id → the deploy auto-updates the KMS
  `gatewayAppId` → you must then **redeploy the keystore** so it re-registers under the new gateway
  app-id. The keystore's own URL does not change.
- **The four gateway-mode requirements** (all handled by the script — do not undo them):
  1. **`--disk 20G`** — the encrypted-ZFS persistent volume can't be created in 1G; a smaller disk
     reboot-loops at first boot right after `Filesystem options: encryption=true, filesystem=Zfs`.
     (`--disk` is unmeasured — does not change the app-id.)
  2. **Drop `--no-instance-id`** in gateway mode — the gateway's `register_cvm` rejects an empty
     instance id (`instance id is empty` → 400 → reboot-loop), so the CVM needs a real, disk-persisted
     instance id.
  3. **`port_policy` + `public_tcbinfo` jq-injection** — restricts gateway-exposed ports to ONLY
     `:8081` (never the guest-agent `:8090`) and publishes the TCB the gateway routes by. (Changes the
     app-id vs plain mode — correct: the prod keystore IS the gateway-enabled compose.)
  4. **`ports: 8081:8081`** in `keystore/docker-compose.yaml` — publishes `:8081` to the CVM network so
     the gateway reaches it over WireGuard; without it the gateway gets `connection refused (os error 111)`.
- **Plain mode** (no `--gateway-url`) deploys a loopback-only keystore — registers + serves on the
  node, but no public endpoint; the gateway URL 404s. Pass `--gateway-url` for the public endpoint.
- Never `systemctl restart` the vmm to apply anything — the qemu CVMs share its cgroup, so a restart
  kills every CVM on the node. The script never touches `vmm.toml` (uses per-VM `--gateway-url`).

Related: `gateway.md` (the ingress this depends on), `cvm-operations.md` (day-2 ops),
`mainnet-launch.md` (mainnet DAO + collateral).
