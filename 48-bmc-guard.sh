#!/usr/bin/env bash
# BMC guard (bmc-guard): what the server's BMC records about its physical state goes to Telegram.
#
# Why: Intel TDX does not defend against someone at the machine. With the server off, a memory
# bus interposer fitted between a DIMM and its slot reads and replays TDX memory. The host sits
# in a hosting provider's open rack inside a shared locked cage; opening the rack is not logged,
# and the provider keeps its own iDRAC account, which can power the server and clear its logs.
# The signals the hardware keeps are the chassis intrusion switch and the System Event Log
# (SEL), both in the BMC. Read from inside the host (in-band IPMI, /dev/ipmi0) and sent off the
# box at once, a later clear of the SEL does not take back what was already sent.
#
# The limit: the bot token lives on this host's disk. Whoever can read the disk (the server off,
# at the machine) can also use the token — delete what the bot sent in the last 48 hours and post
# messages of its own. The alerts raise the cost of tampering; they do not make it impossible.
#
# What it reports (tools/bmc-guard.sh, every minute):
#   - the chassis intrusion sensor not normal (repeated hourly until it is)
#   - the SEL cleared or shrunk ("Last Del Time" moves, fewer entries); the copy it held is kept
#     on the host as /var/lib/bmc-guard/elist.prev
#   - every new SEL entry (power supply lost, memory errors, intrusion, ...)
#   - the SEL nearly full (it stops recording)
#   - the host booted: fitting an interposer needs the server off
#   - the BMC not answering (repeated hourly), and answering again
#   - once a day, the current state: a guard that went silent is noticed by its silence
#
# What it does not see: the iDRAC Lifecycle Log (iDRAC logins, power commands, BIOS and firmware
# changes) is not in the SEL and IPMI does not read it; that takes Redfish from our iDRAC account.
# A chassis opened with the power cords out leaves an SEL entry only if the BMC latches the switch
# until power returns.
#
# The Telegram bot token and chat id live in /etc/bmc-guard.env (root, 0600). They come from the
# environment of the run that applies them, never from argv, and from a subshell, so the token
# does not stay in the login shell:
#   ( read -rs BMC_GUARD_TG_TOKEN; export BMC_GUARD_TG_TOKEN BMC_GUARD_TG_CHAT=<chat id>; ./48-bmc-guard.sh --apply )
# Without them a re-apply keeps the file that is there.
#
# Needs ipmitool (`apt-get install --no-install-recommends ipmitool`; simulate with -s first and
# set NEEDRESTART_SUSPEND=1 on a node running CVMs). Nothing restarts. Run as root.
# NON-MUTATING by default.
#   sudo ./48-bmc-guard.sh            # dry-run: what the BMC says now, what would be installed
#   ( ...; ./48-bmc-guard.sh --apply ) # install, send a test message, start the timer (as root)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

HELPER=/usr/local/sbin/bmc-guard
CONF=/etc/bmc-guard.env
STATE=/var/lib/bmc-guard
APPLY=0
[ "${1:-}" = "--apply" ] && APPLY=1

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
command -v ipmitool >/dev/null || { echo "ipmitool is not installed (see the header)" >&2; exit 1; }
[ -c /dev/ipmi0 ] || { echo "/dev/ipmi0 missing: the in-band IPMI driver (ipmi_si, ipmi_devintf) is not loaded" >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is not installed" >&2; exit 1; }

echo "=== what the BMC says now ==="
ipmitool sdr type "Physical Security"
ipmitool sel info | grep -E "^(Entries|Percent Used|Last Add Time|Last Del Time)"
echo

if [ -n "${BMC_GUARD_TG_TOKEN:-}" ] || [ -n "${BMC_GUARD_TG_CHAT:-}" ]; then
  [ -n "${BMC_GUARD_TG_TOKEN:-}" ] && [ -n "${BMC_GUARD_TG_CHAT:-}" ] \
    || { echo "set both BMC_GUARD_TG_TOKEN and BMC_GUARD_TG_CHAT, or neither" >&2; exit 1; }
  [[ "$BMC_GUARD_TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || { echo "BMC_GUARD_TG_TOKEN is not shaped like a bot token (<digits>:<key>)" >&2; exit 1; }
  [[ "$BMC_GUARD_TG_CHAT" =~ ^-?[0-9]+$ ]] || { echo "BMC_GUARD_TG_CHAT must be a numeric chat id" >&2; exit 1; }
  echo "Telegram: token from the environment (${#BMC_GUARD_TG_TOKEN} characters), chat $BMC_GUARD_TG_CHAT → $CONF"
  NEW_CONF=1
elif [ -f "$CONF" ]; then
  echo "Telegram: keeping $CONF"
  NEW_CONF=0
else
  echo "no $CONF and no BMC_GUARD_TG_TOKEN/BMC_GUARD_TG_CHAT in the environment (see the header)" >&2
  exit 1
fi

if cmp -s "$HERE/tools/bmc-guard.sh" "$HELPER"; then echo "helper: $HELPER is current"; else echo "helper: $HELPER will be (re)installed"; fi
systemctl -q is-active bmc-guard.timer 2>/dev/null && echo "timer: bmc-guard.timer is active" || echo "timer: bmc-guard.timer will be started"

if [ "$APPLY" -eq 0 ]; then
  echo; echo "DRY-RUN: nothing changed. Re-run with --apply."
  exit 0
fi

echo "=== install ==="
install -m 755 "$HERE/tools/bmc-guard.sh" "$HELPER"
if [ "$NEW_CONF" -eq 1 ]; then
  ( umask 077
    { echo "# Managed by 48-bmc-guard.sh. Secret: the Telegram bot token."
      printf 'TG_TOKEN=%q\nTG_CHAT=%q\n' "$BMC_GUARD_TG_TOKEN" "$BMC_GUARD_TG_CHAT"
    } > "$CONF.tmp" )
  chown root:root "$CONF.tmp"; mv "$CONF.tmp" "$CONF"
fi
cat > /etc/systemd/system/bmc-guard.service <<UNIT
[Unit]
Description=BMC guard: chassis intrusion and SEL changes to Telegram (48-bmc-guard.sh)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$HELPER
TimeoutStartSec=5min
UNIT
cat > /etc/systemd/system/bmc-guard.timer <<UNIT
[Unit]
Description=BMC guard, every minute (48-bmc-guard.sh)
[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload

echo "=== test message ==="
"$HELPER" --test || { echo "the test message did not reach Telegram: the timer is NOT started" >&2; exit 1; }
echo "delivered"
echo "=== first run (baseline) ==="
"$HELPER" || { echo "the first run failed: the timer is NOT started" >&2; exit 1; }
systemctl enable --now bmc-guard.timer >/dev/null
echo "applied. Status: systemctl list-timers bmc-guard.timer; journalctl -u bmc-guard -n 20; state in $STATE"
