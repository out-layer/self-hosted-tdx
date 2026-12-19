#!/usr/bin/env bash
# Deploy the OutLayer worker as a dstack CVM (KMS mode, encrypted env).
# Usage: ./40-deploy-worker.sh <version> [vmm-url]
#   <version>  : OutLayer release tag, e.g. v0.1.35 (resolves the verifiable digest)
#   vmm-url    : dstack-vmm RPC (default from VMM_URL or http://127.0.0.1:11000)
#
# Prereqs: dstack-vmm running (Step 3), per-node KMS deployed + worker app allowlisted
# in auth-simple (Step 4), worker/worker.env filled (secrets, among them the read-only token of the
# private worker image), guest image present.
set -euo pipefail

VERSION="${1:?usage: 40-deploy-worker.sh <version> [vmm-url]}"
VMM_URL="${2:-${VMM_URL:-http://127.0.0.1:11000}}"
HERE="$(cd "$(dirname "$0")" && pwd)"
COMPOSE="$HERE/worker/docker-compose.yaml"
# ENVFILE: per-network secrets file (gitignored). Override for testnet/mainnet, e.g.
#   ENVFILE=worker/.env.mainnet-worker-tdx ./40-deploy-worker.sh v0.1.35
# Resolved as given (cwd/absolute) if it exists, else relative to this script's dir.
ENVFILE="${ENVFILE:-$HERE/worker/worker.env}"
[ -f "$ENVFILE" ] || ENVFILE="$HERE/$ENVFILE"
VMM_CLI="${VMM_CLI:-/opt/mpc/dstack/vmm/src/vmm-cli.py}"   # adjust to your dstack path
IMAGE_OS="${IMAGE_OS:-dstack-0.5.12}"   # must exist in vmm's image dir (vmm-cli lsimage); affects MRTD/RTMR0-2
# KMS_URL is used for BOTH (a) host-side env-encryption at deploy AND (b) baked into the CVM as
# its RUNTIME kms_urls (vmm-cli.py: params["kms_urls"]=args.kms_url). So it MUST be the URL the
# CVM uses at runtime: https://kms.1022.dstack.org:11001 -> resolves to 10.0.2.2 (the host) via
# slirp INSIDE the CVM. (Do NOT use 127.0.0.1 here — it bakes the CVM's own loopback and boot
# fails "Connection refused".) The catch: that hostname resolves to 10.0.2.2 on the HOST too,
# which the host can't reach — so for the host-side encryption we add a TEMPORARY /etc/hosts
# entry kms.1022.dstack.org->127.0.0.1, then REMOVE it before the CVM boots (else slirp hands the
# guest 127.0.0.1). See the /etc/hosts dance around the deploy below.
KMS_URL="${KMS_URL:-https://kms.1022.dstack.org:11001}"
KMS_HOST="$(printf '%s' "$KMS_URL" | sed -E 's#^https?://([^:/]+).*#\1#')"
# APP_NAME  = the CVM's VM LABEL (shown in lsvm, targeted by worker-ctl.sh). Unique per instance.
# COMPOSE_NAME = the name baked into the MEASURED app-compose (drives the compose hash -> RTMR3 ->
#   measurements). Keep it STABLE per (network, version) so all instances of a version share the
#   same measurements and you approve them ONCE. Defaults to APP_NAME if unset (single-instance).
# Neither is a worker.env variable — both are deploy-time args.
APP_NAME="${APP_NAME:-outlayer-worker}"
COMPOSE_NAME="${COMPOSE_NAME:-$APP_NAME}"

[ -f "$ENVFILE" ] || { echo "Missing $ENVFILE (cp from worker/<net>-worker.env.template + fill secrets)"; exit 1; }
[ "$(stat -c %a "$ENVFILE")" = 600 ] || { echo "$ENVFILE holds secrets and is mode $(stat -c %a "$ENVFILE"); run: chmod 600 $ENVFILE"; exit 1; }
# The worker image is private: worker/prelaunch.sh logs the CVM in with these two before the pull.
for k in DSTACK_DOCKER_USERNAME DSTACK_DOCKER_PASSWORD; do
  grep -qE "^$k=.+" "$ENVFILE" || { echo "$ENVFILE has no $k: the worker image is private, the CVM pulls it with a read-only token (see worker/<net>-worker.env.template)" >&2; exit 1; }
done
echo "[env] reading secrets from: $(readlink -f "$ENVFILE" 2>/dev/null || echo "$ENVFILE")  (on $(hostname))"

echo "[1/3] Resolve verifiable worker digest for $VERSION..."
if [ -n "${WORKER_DIGEST:-}" ]; then
  # Operator-supplied, pre-verified digest. Use this on nodes WITHOUT gh (e.g. the TDX node):
  # resolve + attest the digest once on a trusted machine that has gh, then pass it here.
  case "$WORKER_DIGEST" in sha256:*) DIGEST="$WORKER_DIGEST" ;; *) DIGEST="sha256:$WORKER_DIGEST" ;; esac
  echo "  using WORKER_DIGEST override: $DIGEST"
elif command -v gh >/dev/null 2>&1; then
  # `|| true`: don't let set -e kill us inside the command substitution — the guard below
  # prints a useful message instead of dying silently.
  DIGEST=$(gh release view "$VERSION" --repo out-layer/outlayer --json body -q '.body' 2>/dev/null \
    | grep -iE '\| *worker *\|' | grep -oE 'sha256:[a-f0-9]{64}' | head -1) || true
  echo "  worker digest (GitHub release, Sigstore-attested): ${DIGEST:-<none found>}"
else
  echo "ERROR: gh is not installed and WORKER_DIGEST is not set." >&2
  echo "  On a machine WITH gh (e.g. your laptop), resolve + verify the digest:" >&2
  echo "    gh release view $VERSION --repo out-layer/outlayer --json body -q .body | grep -iE '\\| *worker *\\|'" >&2
  echo "    gh attestation verify oci://docker.io/outlayer/near-outlayer-worker-tee@<digest> -R out-layer/outlayer" >&2
  echo "  then re-run here with:  WORKER_DIGEST=sha256:<digest> $0 $VERSION" >&2
  exit 1
fi
[ -n "$DIGEST" ] || { echo "Could not resolve worker digest for $VERSION — pass WORKER_DIGEST=sha256:..." >&2; exit 1; }
echo "  worker digest: $DIGEST"
echo "  verify (on a trusted machine): gh attestation verify oci://docker.io/outlayer/near-outlayer-worker-tee@$DIGEST -R out-layer/outlayer   (releases <= v0.1.58: --owner fastnear)"
# Render the compose with the pinned digest into a TEMP file — never mutate the committed
# docker-compose.yaml (that would dirty the git tree and block `git pull` on the node).
RENDERED="$(mktemp "${TMPDIR:-/tmp}/outlayer-worker-compose.XXXXXX")"
sed "s|image: docker.io/outlayer/near-outlayer-worker-tee@sha256:.*|image: docker.io/outlayer/near-outlayer-worker-tee@$DIGEST|" "$COMPOSE" > "$RENDERED"

# The coordinator and keystore addresses are MEASURED: written into the compose as literals, so
# they are in its hash (the app id, and RTMR3) and an approved build talks to exactly them. Left
# in the env, anyone could re-encrypt that env with other addresses (the env key is public) and
# put a relay between the worker and its peers without changing a measurement. The env passed to
# the CVM (SEALED_ENV) carries everything else, and these two names are not in its allowed_envs.
# keystore_urls.sh keeps writing KEYSTORE_BASE_URLS into the env file; it is read from there.
MEASURED_ENV="API_BASE_URL KEYSTORE_BASE_URLS"
SEALED_ENV="$(mktemp "${TMPDIR:-/tmp}/outlayer-worker-env.XXXXXX")"
chmod 600 "$SEALED_ENV"
trap 'rm -f "$RENDERED" "$SEALED_ENV"' EXIT   # replaced by cleanup() below
python3 -I - "$ENVFILE" "$RENDERED" "$SEALED_ENV" $MEASURED_ENV <<'PY'
import re, sys
envf, compose, sealed, *names = sys.argv[1:]
vals, rest = {}, []
for line in open(envf):
    if re.match(r"\s*export\s+(" + "|".join(names) + r")\s*=", line):
        sys.exit("write " + line.split("=")[0].split()[-1] + "=… without `export`: the address is read from that line")
    m = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$", line.rstrip("\n"))
    if m and m.group(1) in names:
        v = m.group(2).strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        vals[m.group(1)] = v
        continue
    rest.append(line)
if not vals.get("API_BASE_URL"):
    sys.exit("API_BASE_URL is missing in the env file")
for n in names:
    v = vals.get(n, "")
    if any(c in v for c in '"\\$\n#') or any(c.isspace() for c in v):
        sys.exit(f"{n}: a quote, backslash, $, # or whitespace cannot go into the compose")
    for u in (x.strip() for x in v.split(",")):
        if u and not u.startswith("https://"):
            sys.exit(f"{n}: {u} is not https:// (the worker refuses it in a TEE)")
text = open(compose).read()
for n in names:
    pat = re.compile(r"^(\s*" + n + r":\s*)\$\{" + n + r"(?::-)?\}\s*$", re.M)
    text, k = pat.subn(lambda m: m.group(1) + '"' + vals.get(n, "") + '"', text)
    if k != 1:
        sys.exit(f"{n}: expected one ${{{n}}} line in the compose, found {k}")
open(compose, "w").write(text)
open(sealed, "w").writelines(rest)
for n in names:
    print(f"  measured {n}={vals.get(n, '')}")
PY

# --- temporary /etc/hosts so the HOST-side KMS encryption can reach $KMS_HOST (see KMS_URL note).
#     Removed before the CVM boots so the guest resolves $KMS_HOST -> 10.0.2.2 (host), not 127.0.0.1.
HOSTS_MARK="outlayer-tdx-deploy-kms"
hosts_cleanup() { sudo sed -i "\|${HOSTS_MARK}|d" /etc/hosts 2>/dev/null || true; }
cleanup() { hosts_cleanup; rm -f "$RENDERED" "$SEALED_ENV"; }
trap cleanup EXIT
if ! grep -qF "$HOSTS_MARK" /etc/hosts; then
  echo "127.0.0.1 $KMS_HOST # $HOSTS_MARK" | sudo tee -a /etc/hosts >/dev/null
  echo "  (temporary) /etc/hosts: $KMS_HOST -> 127.0.0.1 (host-side KMS encryption only)"
fi

echo "[2/3] Build app-compose (measured name=$COMPOSE_NAME; KMS env NOT baked into it)..."
python3 "$VMM_CLI" --url "$VMM_URL" compose \
  --name "$COMPOSE_NAME" \
  --docker-compose "$RENDERED" \
  --kms \
  --public-logs --no-instance-id \
  --env-file "$SEALED_ENV" \
  --prelaunch-script "$HERE/worker/prelaunch.sh" \
  --output "$HERE/worker/app-compose.json"

# Replace-on-redeploy: vmm ALLOWS duplicate VM names, so re-running with the same name would
# create a SECOND CVM and the reboot/lookup below could target the wrong one. Remove any existing
# CVM with this exact VM label first. (For multiple concurrent instances, use distinct names.)
for old in $(python3 "$VMM_CLI" --url "$VMM_URL" lsvm 2>/dev/null | grep -Fw "$APP_NAME" \
  | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'); do
  echo "Replacing existing CVM '$APP_NAME' ($old) — stop + remove..."
  python3 "$VMM_CLI" --url "$VMM_URL" stop -f "$old" >/dev/null 2>&1 || true
  python3 "$VMM_CLI" --url "$VMM_URL" remove "$old" >/dev/null 2>&1 || true
done

echo "[3/3] Deploy worker CVM (outbound-only)..."
# The --port maps the guest-agent (8090) to a host port (logs/measurements via worker-ctl.sh).
# vmm does NOT auto-map 8090 without it. A FIXED port (e.g. 9210) collides as soon as a 2nd worker
# is deployed ("Could not set up host forwarding rule" -> qemu crash-loops). So pick a FREE host
# port per worker; worker-ctl.sh discovers the live port afterwards (vmm may reassign on restart).
# The host port is bound to 127.0.0.1 (loopback): it is NOT WAN-exposed, so the host firewall
# (45-firewall.sh) deliberately does NOT open the 9210-9999 range (ufw always allows loopback).
# Just keep 9210-9999 free of OTHER host listeners (a port-allocation concern, not a firewall one).
AGENT_HOST_PORT=""
for p in $(seq 9210 9999); do
  ss -ltn 2>/dev/null | grep -q "127.0.0.1:$p " || { AGENT_HOST_PORT=$p; break; }
done
[ -n "$AGENT_HOST_PORT" ] || { echo "No free host port in 9210-9999 for the agent" >&2; exit 1; }
echo "  agent host port: $AGENT_HOST_PORT (initial; worker-ctl.sh discovers the live port)"
# 2 vCPU rather than 1. One core also works — this is comfort, not a fix: tokio sizes its
# runtime to the visible core count, so on a single-core CVM the ONE worker thread is parked for
# the duration of every blocking keystore call the WASI host functions make (storage 30s / VRF
# 10s timeouts), and heartbeats, task polling and the wasmtime epoch ticker stall with it. Task
# execution stays sequential either way; that is enforced by the main loop, not the core count.
#
# vCPU count feeds the guest ACPI tables, so it CHANGES RTMR0 — a CVM redeployed with a
# different value produces a new measurement set and must be approved again before it can
# register. `scripts/deploy_tdx.sh` does that automatically (owner-signed, clear_others=false,
# so previously approved sets survive); doing it by hand means running
# `add_approved_measurements` before the worker can register.
#
# --memory 2G: every run is given 1024 MB of linear memory, all its memories together (the
# worker's DEFAULT_MEMORY_CEILING_MB), and beside it the worker holds what the run keeps there
# (its HTTP bodies and fields, an RPC answer, a task store answer, its stdout and compiled code;
# listed in worker/src/executor/mod.rs), its own process and the kernel. A CVM too small for
# that is ended by the kernel when a guest uses what it is given. Memory feeds RTMR0/1 like the
# vCPU count: a change is a new measurement set.
#
# --disk 2G: the image, the container's writable layer and the worker's two caches share it —
# the WASM bytes and the native code wasmtime compiles from them, each up to
# WASM_CACHE_MAX_SIZE_MB. --disk is unmeasured: it changes no measurement and needs no approval.
DEPLOY_OUT="$(python3 "$VMM_CLI" --url "$VMM_URL" deploy \
  --name "$APP_NAME" \
  --compose "$HERE/worker/app-compose.json" \
  --image "$IMAGE_OS" \
  --env-file "$SEALED_ENV" \
  --kms-url "$KMS_URL" \
  --vcpu 2 --memory 2G --disk 2G \
  --port "tcp:127.0.0.1:$AGENT_HOST_PORT:8090" 2>&1)" || { echo "$DEPLOY_OUT" >&2; echo "vmm deploy failed" >&2; exit 1; }
echo "$DEPLOY_OUT"

# Remove the temp /etc/hosts NOW (before the guest's KMS DNS query), then reboot the CVM so its
# boot resolves $KMS_HOST -> 10.0.2.2 cleanly (the first boot may race the entry and fail KMS).
# (The EXIT trap still runs cleanup() to remove $RENDERED + re-assert the /etc/hosts removal.)
hosts_cleanup
# Capture the JUST-CREATED VM id from the deploy output — NOT a name lookup (names can collide).
VM_ID="$(printf '%s' "$DEPLOY_OUT" | grep -oE 'Created VM with ID: [0-9a-f-]+' \
  | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)"
if [ -n "$VM_ID" ]; then
  echo "Clean-DNS reboot of $APP_NAME ($VM_ID) so the guest reaches the KMS at 10.0.2.2..."
  python3 "$VMM_CLI" --url "$VMM_URL" stop -f "$VM_ID" >/dev/null 2>&1 || true
  python3 "$VMM_CLI" --url "$VMM_URL" start "$VM_ID" >/dev/null 2>&1 || true
fi

echo "Done. Worker boots, gets its KMS app key + a TDX quote, and attempts registration."
echo "First boot fails on measurements-not-approved (expected) but the CVM stays up — the"
echo "orchestrator (scripts/deploy_tdx.sh) reads the 5 measurements + owner-approves + restarts."
echo "Logs:  NAME=$APP_NAME worker-ctl.sh follow"
