#!/usr/bin/env bash
# bmc-guard: send to Telegram what the BMC records about this server's physical state.
# Installed as /usr/local/sbin/bmc-guard and run every minute by bmc-guard.timer; why, and what
# it does not see, is in the header of 48-bmc-guard.sh.
#
#   bmc-guard          check; send what changed since the last run
#   bmc-guard --test   send the current state once, change nothing
#
# A change is written to the state only after Telegram accepted the message about it: an event
# that happens while Telegram or the network is down is sent by the first run that gets through.
set -uo pipefail

CONF="${BMC_GUARD_CONF:-/etc/bmc-guard.env}"
STATE="${BMC_GUARD_STATE:-/var/lib/bmc-guard}"
IPMI_TIMEOUT=40              # seconds; a busy BMC answers `sel elist` slowly
HEARTBEAT_SEC=86400          # one "still watching" message a day: a silent guard is noticed
INTRUSION_REPEAT_SEC=3600    # a tripped sensor, or a BMC that does not answer, is repeated hourly
MAX_CHARS=4000               # Telegram takes 4096 characters; a longer message is refused forever
SEL_FULL_PCT=90
MAX_LINES=30                 # Telegram takes 4096 characters

[ -r "$CONF" ] || { echo "bmc-guard: $CONF is missing; run 48-bmc-guard.sh --apply" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
[ -n "${TG_TOKEN:-}" ] && [ -n "${TG_CHAT:-}" ] || { echo "bmc-guard: $CONF has no TG_TOKEN/TG_CHAT" >&2; exit 1; }
command -v ipmitool >/dev/null || { echo "bmc-guard: ipmitool is not installed" >&2; exit 1; }
mkdir -p "$STATE"; chmod 700 "$STATE"
exec 9>"$STATE/lock"
flock -n 9 || exit 0         # the previous run still waits on the BMC

HOST=$(hostname)
NOW=$(date +%s)

# The token reaches curl through its config on stdin, never through argv (`ps` shows argv).
send() { # message on stdin
  local msg rc
  msg=$(mktemp)
  { echo "[$HOST] bmc-guard"; cat; } | head -c "$MAX_CHARS" > "$msg"
  curl -sS --fail --max-time 20 -o /dev/null -K - \
    --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text@$msg" <<EOF
url = "https://api.telegram.org/bot${TG_TOKEN}/sendMessage"
EOF
  rc=$?
  rm -f "$msg"
  [ "$rc" -eq 0 ] || echo "bmc-guard: Telegram did not take the message (curl exit $rc); retrying next run" >&2
  return "$rc"
}

get() { cat "$STATE/$1" 2>/dev/null || true; }
# What this run will remember is staged in $NEXT and moved into $STATE only by commit().
NEXT="$STATE/next"
rm -rf "$NEXT"; mkdir -p "$NEXT"
stage() { printf '%s\n' "$2" > "$NEXT/$1"; }
commit() { local f; for f in "$NEXT"/*; do [ -e "$f" ] && mv "$f" "$STATE/"; done; return 0; }
cap() { awk -v max="$MAX_LINES" 'NR <= max { print } END { if (NR > max) print "... and " NR - max " more" }'; }

# --- read the BMC --------------------------------------------------------------------------
read_bmc() {
  local sdr_raw info elist_raw
  BMC_ERR=""
  sdr_raw=$(timeout "$IPMI_TIMEOUT" ipmitool sdr type "Physical Security" 2>&1) || BMC_ERR="sdr: ${sdr_raw%%$'\n'*}"
  info=$(timeout "$IPMI_TIMEOUT" ipmitool sel info 2>&1) || BMC_ERR="${BMC_ERR:+$BMC_ERR; }sel info: ${info%%$'\n'*}"
  elist_raw=$(timeout "$IPMI_TIMEOUT" ipmitool sel elist 2>&1) || BMC_ERR="${BMC_ERR:+$BMC_ERR; }sel elist: ${elist_raw%%$'\n'*}"
  [ -z "$BMC_ERR" ] || return 1

  # name | status | event. A discrete sensor reads "ok" even when tripped: the event column
  # ("General Chassis intrusion") is what says it, so any event, or a status other than ok
  # ("ns" = no reading: disabled), is a finding. No sensor at all is one too.
  SDR=$(awk -F'|' 'NF >= 3 { for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i); print $1 " | " $3 " | " $5 }' <<<"$sdr_raw")
  if [ -z "$SDR" ]; then
    INTRUSION_BAD="no Physical Security sensor is reported: intrusion detection is off in the BIOS, or the BMC hides it"
  else
    INTRUSION_BAD=$(awk -F' [|] ' '$2 != "ok" || $3 != ""' <<<"$SDR")
  fi
  ENTRIES=$(sed -n 's/^Entries *: *//p' <<<"$info")
  LAST_DEL=$(sed -n 's/^Last Del Time *: *//p' <<<"$info")
  PCT=$(sed -n 's/^Percent Used *: *\([0-9]*\)%.*/\1/p' <<<"$info")
  ELIST=$(grep -v -i '^SEL has no entries' <<<"$elist_raw" | sed 's/[ \t]*$//' | grep . || true)
}

summary() {
  if [ -z "$INTRUSION_BAD" ]; then echo "chassis intrusion: normal"; else echo "chassis intrusion: NOT NORMAL"; echo "$INTRUSION_BAD"; fi
  echo "SEL: ${ENTRIES:-?} entries, ${PCT:-?}% used, last cleared ${LAST_DEL:-?}"
}

if [ "${1:-}" = "--test" ]; then
  if read_bmc; then
    { echo "armed: checks every minute"; summary; } | send
  else
    { echo "armed, but the BMC does not answer: $BMC_ERR"; } | send
  fi
  exit $?
fi

# --- compare with the last run ----------------------------------------------------------------
MSG=""
add() { MSG="${MSG:+$MSG$'\n\n'}$1"; }

boot_id=$(cat /proc/sys/kernel/random/boot_id)
if [ -n "$(get boot_id)" ] && [ "$(get boot_id)" != "$boot_id" ]; then
  add "HOST BOOTED, up since $(uptime -s) UTC. A memory interposer can only be fitted with the server off: if no one here planned this boot, ask the hosting provider who powered it down."
fi
stage boot_id "$boot_id"

if ! read_bmc; then
  # Repeated hourly: one message followed by silence reads as a transient, and while the
  # BMC is mute nothing else (intrusion, SEL) can be reported.
  since=$(get unreadable_since); last=$(get unreadable)
  [ -n "$since" ] || since=$NOW
  if [ -z "$last" ]; then
    add "BMC DOES NOT ANSWER: $BMC_ERR"
    stage unreadable "$NOW"
  elif [ $((NOW - last)) -ge "$INTRUSION_REPEAT_SEC" ]; then
    add "BMC STILL DOES NOT ANSWER since $(date -u -d "@$since" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$since") UTC: $BMC_ERR"
    stage unreadable "$NOW"
  fi
  stage unreadable_since "$since"
  if [ -n "$MSG" ]; then send <<<"$MSG" || exit 1; fi
  commit; exit 0
fi
[ -n "$(get unreadable)" ] && add "BMC answers again"
stage unreadable ""
stage unreadable_since ""

if [ ! -f "$STATE/elist" ]; then
  add "$(printf 'baseline taken\n%s' "$(summary)")"
else
  # 1. the intrusion sensor
  if [ -n "$INTRUSION_BAD" ]; then
    last=$(get intrusion_alerted)
    if [ -z "$last" ] || [ $((NOW - last)) -ge "$INTRUSION_REPEAT_SEC" ]; then
      add "$(printf 'CHASSIS INTRUSION SENSOR NOT NORMAL:\n%s\nUnless a ticket of ours asked for work on this server, treat it as opened.' "$INTRUSION_BAD")"
      stage intrusion_alerted "$NOW"
    fi
  elif [ -n "$(get intrusion_alerted)" ]; then
    add "chassis intrusion sensor is normal again"
    stage intrusion_alerted ""
  fi

  # 2. the log cleared: its own "Last Del Time" moves, or it holds fewer entries than before
  old_del=$(get last_del); old_entries=$(get entries)
  if [ "$LAST_DEL" != "$old_del" ] || { [ -n "$old_entries" ] && [ "${ENTRIES:-0}" -lt "$old_entries" ]; }; then
    add "SEL CLEARED OR SHRUNK: last cleared ${LAST_DEL:-?} (was ${old_del:-?}), ${ENTRIES:-?} entries (were ${old_entries:-?}). Our copy of what it held before is $STATE/elist.prev on this host."
    cp -p "$STATE/elist" "$NEXT/elist.prev"
  fi

  # 3. entries we have not seen
  new_lines=$(grep -Fvx -f "$STATE/elist" <<<"$ELIST" || true)
  [ -n "$new_lines" ] && add "$(printf 'new SEL entries:\n%s' "$(cap <<<"$new_lines")")"

  # 4. a full log stops recording
  if [ -n "$PCT" ] && [ "$PCT" -ge "$SEL_FULL_PCT" ]; then
    [ -z "$(get full_alerted)" ] && add "SEL is ${PCT}% full: once full, new events (an intrusion among them) may not be recorded. Save it, then clear it from our iDRAC account."
    stage full_alerted 1
  else
    stage full_alerted ""
  fi
fi
stage entries "${ENTRIES:-}"
stage last_del "$LAST_DEL"
stage elist "$ELIST"

beat=$(get heartbeat)
if [ -z "$MSG" ] && { [ -z "$beat" ] || [ $((NOW - beat)) -ge "$HEARTBEAT_SEC" ]; }; then
  add "$(printf 'daily: still watching\n%s' "$(summary)")"
fi

if [ -n "$MSG" ]; then
  send <<<"$MSG" || exit 1
  stage heartbeat "$NOW"
fi
commit
exit 0
