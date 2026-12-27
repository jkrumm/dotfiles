#!/bin/bash
# Hermetic suite for vm-clock-guest.sh: systemctl, timedatectl and date are stubs; every path is under a temp root.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
eq() { if [ "$2" = "$3" ]; then echo "  ok  $1"; pass=$((pass + 1)); else echo "  FAIL $1 (expected [$2], got [$3])"; fail=$((fail + 1)); fi; }

STUB="$TMP/bin"; W="$TMP/world"; ROOT="$TMP/root"; CALLS="$TMP/calls"
mkdir -p "$STUB"
stub() { printf '#!/bin/bash\nW=%q; CALLS=%q; ROOT=%q\n%s\n' "$W" "$CALLS" "$ROOT" "$2" >"$STUB/$1"; chmod +x "$STUB/$1"; }
# a restarted guest agent has the bounding set its drop-in says: all capabilities but bit 25
stub systemctl 'case "$1" in
  is-active) [ ! -f "$W/no-timesyncd" ] ;;
  show) echo 42 ;;
  *) echo "$*" >>"$CALLS"
     [ "$*" = "restart lima-guestagent" ] && echo "CapBnd: 000001fffdffffff" >"$ROOT/proc/42/status"; exit 0 ;;
esac'
stub timedatectl 'cat "$W/synced"'
stub date 'case "$*" in
  "+%s") echo 1000000 ;;
  *) echo "date $*" >>"$CALLS" ;;
esac'

world() {
  rm -rf "$W" "$ROOT"; mkdir -p "$W" "$ROOT/proc/42"; : >"$CALLS"
  echo yes >"$W/synced"; echo "CapBnd: 000001ffffffffff" >"$ROOT/proc/42/status"
}
run() { PATH="$STUB:$PATH" VM_CLOCK_ROOT="$ROOT" bash "$HERE/vm-clock-guest.sh" "${1:-1000000}"; }
AGENT="$ROOT/etc/systemd/system/lima-guestagent.service.d/10-no-clock-write.conf"

world
eq "a synchronised guest: changed" changed "$(run)"
eq "the agent loses CAP_SYS_TIME" "CapabilityBoundingSet=~CAP_SYS_TIME" "$(tail -n 1 "$AGENT")"
eq "the agent is restarted" 1 "$(grep -c '^restart lima-guestagent$' "$CALLS")"
eq "timesyncd polls at most every 64 s" "PollIntervalMaxSec=64" "$(tail -n 1 "$ROOT/etc/systemd/timesyncd.conf.d/10-poll.conf")"
: >"$CALLS"; eq "a second run: unchanged" unchanged "$(run)"
eq "and restarts nothing" "" "$(cat "$CALLS")"
echo "CapBnd: 000001ffffffffff" >"$ROOT/proc/42/status"
eq "an agent still holding the capability is restarted" changed "$(run)"
echo no >"$W/synced"; eq "the rule stays when NTP later stops answering" unchanged "$(run)"

world; echo no >"$W/synced"
eq "never synchronised: waiting" "waiting: the clock is not synchronised yet" "$(run)"
eq "Lima's sync stays" no "$([ -e "$AGENT" ] && echo yes || echo no)"

world; touch "$W/no-timesyncd"
eq "no timesyncd: waiting" "waiting: systemd-timesyncd is not active" "$(run)"
eq "and nothing is written" no "$([ -e "$ROOT/etc" ] && echo yes || echo no)"

world
eq "a guest behind the host is set forward" "caught-up 3600" "$(run 1003600)"
eq "to the host's time" 1 "$(grep -c '^date -u -s @1003600$' "$CALLS")"
: >"$CALLS"; run 999000 >/dev/null
eq "a guest ahead of the host is never set back" 0 "$(grep -c '^date' "$CALLS")"

echo "vm-clock-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
