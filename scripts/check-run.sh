#!/bin/bash
# The two lanes of `make check`: the serial suites one at a time with their output live, the slow suites all at once
# in the background, replayed whole at the end. The first red suite ends the run and stops what is still running
# (measured 2026-11-30: a slow suite went red early and the run went on for minutes before it said so).
# CHECK_KEEP_GOING (set by `make -k`) runs every suite and lists every failure.
#
# usage: check-run.sh <make> "<serial targets>" "<slow targets>"
set -u

MAKE_BIN="$1"
read -r -a serial <<<"$2"
read -r -a slow <<<"$3"
keep="${CHECK_KEEP_GOING:-}"
# Not for the suites: a nested `make check` (the suite of this script) decides its own.
unset CHECK_KEEP_GOING

dir=$(mktemp -d "${TMPDIR:-/tmp}/check-run.XXXXXX") || exit 1
slow_pids=()
serial_pid=""
failed=""

# A pid and everything below it, by parent pid: a suite's fake servers may sit in process groups of their own.
tree() {
  local child
  echo "$1"
  for child in $(ps -axo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do tree "$child"; done
}

# TERM first so a suite's EXIT trap cleans up; KILL what ignores it. The list is taken once, before anything
# is reparented.
stop_running() {
  local pid pids="" alive
  for pid in ${serial_pid:+"$serial_pid"} ${slow_pids[@]+"${slow_pids[@]}"}; do
    kill -0 "$pid" 2>/dev/null && pids="$pids $(tree "$pid" | tr '\n' ' ')"
  done
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null
  for _ in $(seq 1 25); do
    alive=""
    for pid in $pids; do kill -0 "$pid" 2>/dev/null && alive=1; done
    [ -n "$alive" ] || return 0
    sleep 0.2
  done
  # shellcheck disable=SC2086
  kill -KILL $pids 2>/dev/null
}

trap 'rm -rf "$dir"' EXIT
trap 'stop_running; exit 130' INT
trap 'stop_running; exit 143' TERM HUP

for t in ${slow[@]+"${slow[@]}"}; do
  (
    "$MAKE_BIN" --no-print-directory "$t" >"$dir/$t.log" 2>&1
    echo $? >"$dir/$t.tmp"
    mv "$dir/$t.tmp" "$dir/$t.rc"
  ) &
  slow_pids+=($!)
done

seen=" "
next=0
serial_name=""
while :; do
  open=0
  for t in ${slow[@]+"${slow[@]}"}; do
    case "$seen" in *" $t "*) continue ;; esac
    if [ -f "$dir/$t.rc" ]; then
      seen="$seen$t "
      [ "$(cat "$dir/$t.rc")" = 0 ] || failed="$failed $t"
    else
      open=1
    fi
  done
  if [ -n "$serial_pid" ] && ! kill -0 "$serial_pid" 2>/dev/null; then
    wait "$serial_pid" || failed="$failed $serial_name"
    serial_pid=""
  fi
  [ -n "$failed" ] && [ -z "$keep" ] && break
  if [ -z "$serial_pid" ] && [ "$next" -lt "${#serial[@]}" ]; then
    serial_name="${serial[$next]}"
    next=$((next + 1))
    "$MAKE_BIN" --no-print-directory "$serial_name" &
    serial_pid=$!
  fi
  [ -z "$serial_pid" ] && [ "$open" = 0 ] && break
  sleep 0.2
done

stopped=""
if [ -n "$failed" ] && [ -z "$keep" ]; then
  [ -z "$serial_pid" ] || stopped=" $serial_name"
  for t in ${slow[@]+"${slow[@]}"}; do
    case "$seen" in *" $t "*) ;; *) stopped="$stopped $t" ;; esac
  done
  stop_running
fi

# Replay what finished, in list order, the red ones last so they end the log.
for want in green red; do
  for t in ${slow[@]+"${slow[@]}"}; do
    case "$seen" in *" $t "*) ;; *) continue ;; esac
    colour=green
    case "$failed " in *" $t "*) colour=red ;; esac
    [ "$colour" = "$want" ] || continue
    echo "== $t"
    cat "$dir/$t.log"
  done
done

[ -n "$failed" ] || exit 0
echo "  ✗ check failed:$failed"
if [ -z "$keep" ]; then
  [ -z "$stopped" ] || echo "    stopped unfinished:$stopped"
  [ "$next" -ge "${#serial[@]}" ] || echo "    not run: ${serial[*]:$next}"
  echo "    every failure at once: make -k check"
fi
exit 1
