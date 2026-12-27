#!/usr/bin/env bash
# Guest half of the Colima VMs' clock rule, run as root inside a VM (runner-mode: `sudo bash -s -- <host epoch>`).
# Lima's guest agent sets the clock to the host's stamp every 10 s and steps it backwards, by the RPC latency or by the
# host's own NTP offset (lima-vm/lima issue 5543). So once systemd-timesyncd is synchronised, the agent loses
# CAP_SYS_TIME and timesyncd alone owns the clock (it slews offsets under 0.4 s). What Lima's sync was for, a guest left
# behind by the host's sleep, is kept here: the clock is set forward, never back.
# Prints one line: unchanged | changed | waiting | caught-up <s>. Remove once a Lima release fixes 5543.
#   env (tests): VM_CLOCK_ROOT prefixes every written and read path
set -euo pipefail

host="${1:?usage: vm-clock-guest.sh <host epoch>}"
root="${VM_CLOCK_ROOT:-}"
agent="$root/etc/systemd/system/lima-guestagent.service.d/10-no-clock-write.conf"
poll="$root/etc/systemd/timesyncd.conf.d/10-poll.conf"

systemctl is-active --quiet systemd-timesyncd || { echo "waiting: systemd-timesyncd is not active"; exit 0; }

behind=$((host - $(date +%s)))
if [ "$behind" -gt 5 ]; then
  date -u -s "@$host" >/dev/null
  echo "caught-up $behind"
  exit 0
fi

write() { # <file> <content>; true when it changed
  if [ -f "$1" ] && [ "$(cat "$1")" = "$2" ]; then return 1; fi
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "$2" >"$1"
}

changed=false
# a short poll, so an offset is corrected within about a minute (timesyncd's default grows to 34 min)
if write "$poll" $'[Time]\nPollIntervalMaxSec=64'; then
  systemctl restart systemd-timesyncd
  changed=true
fi

# never before the first synchronisation: a network that blocks NTP keeps Lima's sync
if [ ! -e "$agent" ] && [ "$(timedatectl show -p NTPSynchronized --value)" != yes ]; then
  echo "waiting: the clock is not synchronised yet"
  exit 0
fi

reload=false
write "$agent" $'[Service]\nCapabilityBoundingSet=~CAP_SYS_TIME' && reload=true
# read from the running process, so an interrupted earlier run is finished too (25 = CAP_SYS_TIME)
pid=$(systemctl show -p MainPID --value lima-guestagent)
bound=$(awk '/^CapBnd:/ { print $2 }' "$root/proc/$pid/status")
if $reload || (((16#$bound >> 25) & 1)); then
  systemctl daemon-reload
  systemctl restart lima-guestagent
  changed=true
fi

if $changed; then echo changed; else echo unchanged; fi
