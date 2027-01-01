#!/usr/bin/env bash
# restart-resume — steps 5 and 6 of a planned restart started on the mini: the script that starts it dies with the host.
# com.jkrumm.restart-resume runs this under jobrun at login and every 15 min; without a marker it does nothing.
#
#   queue no longer drain     released by hand or the drain ran out since the restart: drop the marker, touch nothing.
#   marker of this boot       the reboot has not happened yet. After NEVER_AFTER it never will: put the queue back to
#                             the state the restart found, drop the marker, exit 1.
#   marker of an earlier boot wait until recovery-check reads 0 waiting, twice in a row and with the host up MIN_UP
#                             (right after a boot nothing is "waiting" yet), set the queue back, drop the marker.
#                             Not clean within WAIT: queue and marker stay, exit 1 naming what waits; the next run retries.
#
# The marker: lib/restart-marker.sh. docs/recovery-drill.md section 4. bash 3.2 (launchd).
# Overrides (tests): FACTORY_BIN, RECOVERY_CHECK_BIN, SYSCTL_BIN, PLANNED_RESTART_MARKER, RESTART_RESUME_{WAIT,POLL,MIN_UP,NEVER_AFTER}.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/restart-marker.sh
. "$HERE/lib/restart-marker.sh"

[ -f "$RESTART_MARKER" ] || exit 0

FACTORY="${FACTORY_BIN:-factory}"
RECOVERY="${RECOVERY_CHECK_BIN:-$HERE/recovery-check.sh}"
WAIT="${RESTART_RESUME_WAIT:-1200}"               # s one run waits for a clean recovery
POLL="${RESTART_RESUME_POLL:-30}"
MIN_UP="${RESTART_RESUME_MIN_UP:-600}"            # s since kernel start; userspace starts about 6 min in
NEVER_AFTER="${RESTART_RESUME_NEVER_AFTER:-1800}" # s after which a reboot that was asked for is not coming

die() { echo "✗ $*" >&2; exit 1; }

at="$(restart_marker_field at)"
epoch="$(restart_marker_field epoch)"
marked_boot="$(restart_marker_field boot)"
found="$(restart_marker_field queue)"
case "$epoch" in ''|*[!0-9]*) die "unreadable marker $RESTART_MARKER (epoch): the queue is left as it is" ;; esac
case "$found" in run|pace|drain) ;; *) die "unreadable marker $RESTART_MARKER (queue): the queue is left as it is" ;; esac
[ -n "$marked_boot" ] || die "unreadable marker $RESTART_MARKER (boot): the queue is left as it is"
now_boot="$(boot_id)" && [ -n "$now_boot" ] || die "cannot read the boot id"

queue_state() { "$FACTORY" queue get --format json 2>/dev/null | jq -r '.global // empty' 2>/dev/null; }
released_by_hand() { rm -f "$RESTART_MARKER"; echo "queue is $1 (set by hand, or the drain ran out) since the restart of $at: marker removed"; exit 0; }
release() {
  # A drain found at the start is somebody else's: setting it again would take away its end time and reason.
  [ "$found" = drain ] || "$FACTORY" queue set "$found" >/dev/null 2>&1 || return 1
  rm -f "$RESTART_MARKER"
}

if [ "$marked_boot" = "$now_boot" ]; then
  age=$(( $(date +%s) - epoch ))
  if [ "$age" -lt "$NEVER_AFTER" ]; then
    echo "reboot asked for ${age}s ago, still the same boot: waiting for it"
    exit 0
  fi
  state="$(queue_state)"
  case "$state" in
    '') die "the reboot of $at never happened and 'factory queue get' fails: marker kept" ;;
    drain) ;;
    *) released_by_hand "$state" ;;
  esac
  release || die "the reboot of $at never happened and 'factory queue set $found' failed: marker kept"
  die "the reboot of $at never happened: queue set back to $found, marker removed"
fi

uptime_s() {
  local boot
  boot="$("${SYSCTL_BIN:-/usr/sbin/sysctl}" -n kern.boottime | sed -n 's/^{ *sec *= *\([0-9][0-9]*\).*/\1/p')"
  echo $(( $(date +%s) - ${boot:-0} ))
}

deadline=$(( $(date +%s) + WAIT ))
clean=0
why="no read yet"
rec=""
while :; do
  state="$(queue_state)"
  case "$state" in
    '') clean=0; why="'factory queue get' fails" ;;
    drain)
      rec="$(/bin/bash "$RECOVERY" --json 2>/dev/null | tail -1)"
      waiting="$(printf '%s' "$rec" | jq -r '.waiting // empty' 2>/dev/null)"
      up="$(uptime_s)"
      if [ -z "$waiting" ]; then
        clean=0; why="recovery not measured: $(printf '%s' "$rec" | jq -r '.why // "no answer"' 2>/dev/null)"
      elif [ "$waiting" != 0 ]; then
        clean=0; why="$waiting terminal(s) still waiting at a shell"
      elif [ "$up" -lt "$MIN_UP" ]; then
        clean=0; why="0 waiting, but the host is up only ${up}s"
      else
        clean=$((clean + 1)); why="0 waiting once, not yet confirmed"
      fi
      if [ "$clean" -ge 2 ]; then
        if release; then
          printf '%s' "$rec" | jq -r '"recovered: \(.resumable) resumable, \(.running) running claude, \(.waiting) waiting, \(.skipped) skipped"'
          echo "queue: $found (restart of $at done, marker removed)"
          exit 0
        fi
        why="'factory queue set $found' failed"
      fi ;;
    *) released_by_hand "$state" ;;
  esac
  # A first clean read always gets its confirming one, whatever the deadline says.
  [ "$(date +%s)" -lt "$deadline" ] || [ "$clean" = 1 ] || break
  sleep "$POLL"
done

echo "✗ recovery after the restart of $at is not clean after ${WAIT}s: $why" >&2
printf '%s' "$rec" | jq -r '(.terminals // [])[] | select(.state == "waiting")
  | "  waiting: \(.name // .address) (\(.address)): hc-resume \(.verdict // "has not typed")\(if .reason != null then " (\(.reason))" else "" end)"' >&2 2>/dev/null
echo "  the queue stays drained and the marker stays; the next run tries again. By hand: make recovery-check, then factory queue set $found" >&2
exit 1
