#!/bin/bash
# herdr-core-start.sh — what com.jkrumm.herdr-core runs at login (mini): end with a launchd-born core.
#
#   launchd-born core answers            nothing
#   nothing answers                      `herdr-core serve` (detaches into its own launchd job)
#   stray, no terminal runs a program    `hc server stop`, serve, confirm
#   stray, a program runs (or unsure)    left alone, reported, exit 1
#
# A stray (a core started by a client, e.g. over ssh) is lib/core-up.sh's second clause. `stop` and not a signal to
# the core: its holder was born under sshd too, and new terminals would still have no keychain. Never a replacement
# of a core whose terminals run anything. Agents run no core verb by hand (hooks/herdr-core-guard.ts): this is
# launchd's script. docs/herdr-core.md §Strays. bash 3.2 (launchd).
#
# Overrides (tests): CORE_BIN, HC_BIN, PS_BIN, NC_BIN, HC_SOCKET, CORE_START_{SAMPLES,CLEAN,INTERVAL,WAIT}.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/core-up.sh
. "$HERE/lib/core-up.sh"

CORE_BIN="${CORE_BIN:-$HOME/.local/share/herdr-core/active/Herdr Core.app/Contents/MacOS/herdr-core}"
HC="${HC_BIN:-$HOME/.local/bin/hc}"
SAMPLES="${CORE_START_SAMPLES:-10}"  # reads of the process table before a stray counts as busy
CLEAN="${CORE_START_CLEAN:-3}"       # empty reads in a row that make it idle: a shell's startup files run programs too
INTERVAL="${CORE_START_INTERVAL:-3}" # s between reads
WAIT="${CORE_START_WAIT:-30}"        # s for a core to appear or go

say() { echo "$(date '+%Y-%m-%dT%H:%M:%S') herdr-core-start: $*"; }

# One line per program a holder's terminal runs: any holder child that is not a bare shell, and any child of one.
# Non-zero when this cannot be told.
running_programs() {
  local table out
  table="$("${PS_BIN:-/bin/ps}" -axo pid=,ppid=,command=)" && [ -n "$table" ] || return 1
  out="$(printf '%s\n' "$table" | /usr/bin/awk '
    { pid = $1; ppid = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); cmd[pid] = $0; par[pid] = ppid
      if ($0 ~ /(herdr-core|\/hc) hold( |$)/) holder[pid] = 1 }
    function bare(c,   n, a, i) {
      n = split(c, a, " ")
      if (a[1] !~ /^(-|.*\/)?(zsh|bash|sh|fish|nu)$/) return 0
      for (i = 2; i <= n; i++) if (a[i] !~ /^(-l|-i|-il|-li|--login)$/) return 0
      return 1
    }
    END {
      for (h in holder) holders++
      if (!holders) print "no-holder"
      for (p in cmd) {
        if (par[p] in holder) { if (!bare(cmd[p])) print p " " cmd[p] }
        else if (par[par[p]] in holder && bare(cmd[par[p]])) print p " " cmd[p]
      }
    }')" || return 1
  if [ "$out" = no-holder ]; then
    # No holder means no terminal. If the core says otherwise, the holder's name is not the one looked for.
    "$HC" ls --json | /usr/bin/python3 -c 'import json,sys
sys.exit(1 if json.load(sys.stdin)["terminals"] else 0)' || return 1
    return 0
  fi
  printf '%s' "$out"
}

# 0 idle; 1 something runs (PROGRAMS says what).
stray_is_idle() {
  local i=0 clean=0
  while [ "$i" -lt "$SAMPLES" ]; do
    i=$((i + 1))
    if PROGRAMS="$(running_programs)"; then
      if [ -z "$PROGRAMS" ]; then clean=$((clean + 1)); else clean=0; fi
    else
      PROGRAMS="(cannot tell what runs)"; clean=0
    fi
    [ "$clean" -lt "$CLEAN" ] || return 0
    sleep "$INTERVAL"
  done
  [ -n "$PROGRAMS" ] || PROGRAMS="(programs come and go)"
  return 1
}

# until_true <command...>: poll once a second for up to WAIT.
until_true() {
  local i=0
  while ! "$@"; do
    i=$((i + 1))
    [ "$i" -lt "$WAIT" ] || return 1
    sleep 1
  done
}
socket_silent() { ! core_socket_answers; }

# Three rounds: a client can still start a core between a stop and the serve.
for _ in 1 2 3; do
  core_up && exit 0
  if core_socket_answers; then
    if ! stray_is_idle; then
      say "a core launchd did not start answers (stray: no keychain) and terminals run programs, so it is left alone:"
      printf '%s\n' "$PROGRAMS" | cut -c1-120
      say "repair when they may end: hc server stop, then launchctl kickstart gui/$(id -u)/$CORE_LABEL (docs/herdr-core.md §Strays)"
      exit 1
    fi
    say "stray core and no terminal runs a program: replacing it"
    "$HC" server stop || { say "hc server stop failed"; exit 1; }
    until_true socket_silent || { say "the stray still answers after hc server stop"; exit 1; }
  fi
  "$CORE_BIN" serve || say "herdr-core serve exited $?"
  until_true core_up || true
done
core_up && exit 0
say "no launchd-born core: $CORE_UP_WHY"
exit 1
