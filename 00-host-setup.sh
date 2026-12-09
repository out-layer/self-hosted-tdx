#!/usr/bin/env bash
# Host setup for a self-hosted TDX OutLayer worker node (Ubuntu 24.04).
# Idempotent-ish: safe to re-run. Run as root.
#
# Installs: build deps, docker, qemu-system-x86 (8.2.2 +tdx), Node.js, the
# canonical/tdx host kernel, and the SGX/TDX attestation stack (QGS + local PCCS).
#
# Scope: ONLY what the OutLayer worker's dstack/TDX host needs. No nearcore/NEAR-node
# tuning here (that belongs to a NEAR node, not the worker).
#
# After this script + reboot, verify: sudo dmesg | grep -i tdx  -> "module initialized"
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Packages come from the Ubuntu archive itself, not the hosting provider's mirror: a provider
# mirror on its private network fails silently when that network is not routed, and the host
# then gets no security updates without any error. apt checks the archive's signatures, so a
# mirror adds nothing. cloud-init is told to keep this file as written.
cat > /etc/apt/sources.list <<'EOF'
deb http://archive.ubuntu.com/ubuntu noble main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu noble-updates main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu noble-backports main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu noble-security main restricted universe multiverse
EOF
rm -f /etc/apt/sources.list.d/ubuntu.sources
if [ -d /etc/cloud/cloud.cfg.d ]; then
  printf 'apt:\n  preserve_sources_list: true\n' > /etc/cloud/cloud.cfg.d/99-outlayer-apt.cfg
fi

echo "[1/3] Base packages (build deps, docker, qemu, node)..."
apt-get update -qq
apt-get install -y -qq \
  build-essential chrpath diffstat lz4 wireguard-tools xorriso \
  git curl jq sqlite3 \
  docker.io docker-compose-v2 \
  qemu-system-x86 qemu-utils \
  nodejs npm \
  python3-pip
# vmm-cli.py deps (used by dstack deploy). eth-hash[pycryptodome] is REQUIRED: vmm-cli
# verifies the KMS env-encrypt pubkey signature with keccak — without a keccak backend
# `deploy --env-file` dies with "None of these hashing backends are installed".
pip install --break-system-packages -q eth_keys eth_utils cryptography pyyaml requests "eth-hash[pycryptodome]" || true

echo "[2/3] canonical/tdx host kernel + attestation stack (QGS + local PCCS)..."
if [ ! -d /root/tdx ]; then
  git clone -b main https://github.com/canonical/tdx.git /root/tdx
fi
# Enable the DCAP/attestation components (QGS + PCCS), then run host setup.
sed -i 's/^TDX_SETUP_ATTESTATION=0/TDX_SETUP_ATTESTATION=1/' /root/tdx/setup-tdx-config
( cd /root/tdx && ./setup-tdx-host.sh )   # installs TDX kernel + DCAP; reboot afterwards

echo "[3/4] Freeze the host so nothing bounces the CVMs (see docs/node-hardening.md)..."
# A restart of dockerd/containerd/dstack-vmm restarts the QEMU guests; for the keystore that
# wedges custody (ephemeral key + 30-min DAO-approval timeout). So: no unattended upgrades, no
# needrestart auto-restart, and the runtime/QEMU stack pinned. See docs/node-hardening.md.
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service 2>/dev/null || true
systemctl mask unattended-upgrades.service apt-daily-upgrade.service packagekit.service 2>/dev/null || true
systemctl disable --now fwupd-refresh.timer 2>/dev/null || true
printf 'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";\n' \
  > /etc/apt/apt.conf.d/20auto-upgrades
mkdir -p /etc/needrestart/conf.d
printf "# Never auto-restart services on this TDX host — a runtime restart bounces the CVMs.\n\$nrconf{restart} = 'l';\n" \
  > /etc/needrestart/conf.d/50-no-auto-restart.conf
apt-mark hold \
  containerd docker.io ipxe-qemu libslirp0 libvirt-daemon-driver-qemu \
  qemu-system-common qemu-system-data qemu-system-x86 qemu-utils 2>/dev/null || true
# ssh: keys only. The provider's image allows root passwords (50-cloud-init.conf,
# permit-root-login.conf); sshd takes the first value it reads, so 00- wins over both.
# Not applied while root has no key: that would lock the operator out.
if ssh-keygen -lf /root/.ssh/authorized_keys >/dev/null 2>&1; then
  printf '%s\n' "# OutLayer node: key-only logins. Read before 50-cloud-init.conf, and the first value sshd reads wins." \
    "PasswordAuthentication no" "KbdInteractiveAuthentication no" "PermitRootLogin prohibit-password" "X11Forwarding no" \
    > /etc/ssh/sshd_config.d/00-outlayer-hardening.conf
  sshd -t && systemctl reload ssh
else
  echo "!! /root/.ssh/authorized_keys has no key: ssh stays open to passwords. Add a key, re-run this script." >&2
fi

# Time: vote ends, request lifetimes and call windows are wall-clock times. The provider's
# image points timesyncd at time.servers.com (cloud-init.conf), which does not answer from
# these hosts. This file sorts after cloud-init's, and its empty NTP= drops that list.
mkdir -p /etc/systemd/timesyncd.conf.d
printf '%s\n' "# The provider's time.servers.com does not answer from this host." \
  "[Time]" "NTP=" "NTP=time.cloudflare.com pool.ntp.org" "FallbackNTP=time.cloudflare.com pool.ntp.org" \
  > /etc/systemd/timesyncd.conf.d/zz-outlayer.conf
if systemctl cat systemd-timesyncd.service >/dev/null 2>&1; then
  timedatectl set-ntp true
  systemctl restart systemd-timesyncd
else
  echo "!! systemd-timesyncd is not installed: set up NTP on this host by hand (time.cloudflare.com)." >&2
fi

echo "[4/4] Done. Verify services + reboot:"
echo "  systemctl is-active qgsd pccs docker"
echo "  timedatectl | grep synchronized   # expect yes"
echo "  apt-mark showhold        # expect the 9 runtime/qemu pkgs"
echo "  sshd -T | grep -E '^(passwordauthentication|permitrootlogin) '   # expect no / without-password"
echo "  REBOOT, then: sudo dmesg | grep -i tdx   # expect 'virt/tdx: module initialized'"
echo "Next: set the Intel PCS API key in /opt/intel/sgx-dcap-pccs/config/default.json (.ApiKey),"
echo "      restart pccs, and push the platform manifest (see README Step 2)."
