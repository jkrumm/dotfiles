#!/usr/bin/env bash
# update-prepare.sh — is a macOS update prepare BUSY on the mini? Sourced, not run.
#
#   . "$HERE/lib/update-prepare.sh"
#   verdict="$(update_prepare_check <run>)" || rc=$?   # 0 idle, 1 busy, 2 cannot tell
#
# <run> is a function that runs one command on the mini (planned-restart's mini, mini-reboot's remote).
#
# WHY CPU, NOT PRESENCE. UpdateBrainService stays resident for hours at 0 % CPU when nothing is being prepared, so a
# presence check refused every maintenance reboot. A prepare is busy when a matching process used CPU across a 10 s
# sample, or started less than 10 min ago (a fresh prepare may idle between phases). The snippet runs on the host in one
# call. Only its own "idle" exit (1) with "idle" as its last line passes: anything else, ssh's 255 included, is "cannot tell"
# and refuses. A ps sample of 10 lines or fewer is "cannot tell" too: an empty or broken listing must not read as idle,
# because a working ps lists far more processes than that.
#
# Matching keeps the bracket trick (the snippet's own command line never matches). POSIX sh only: the host's login
# shell runs it, and macOS's ps and awk. Overrides (tests): none; the test stubs ps and sleep on the PATH.
# bash 3.2 (the MacBook's /bin/bash).

read -r -d '' UPDATE_PREPARE_SNIPPET <<'SNIP' || true
a=$(ps -axww -o pid=,etime=,time=,command=) || exit 2
printf '%s\n' "$a" | awk 'END { exit (NR > 10 ? 0 : 1) }' || exit 2
b=$(sleep 10; ps -axww -o pid=,etime=,time=,command=) || exit 2
printf '%s\n' "$b" | awk 'END { exit (NR > 10 ? 0 : 1) }' || exit 2
f='/[U]pdateBrainService|[S]oftwareUpdateLauncher/ { match($0, /[U]pdateBrainService|[S]oftwareUpdateLauncher/); print tag, $1, $2, $3, substr($0, RSTART, RLENGTH) }'
{ printf '%s\n' "$a" | awk -v tag=1 "$f"; printf '%s\n' "$b" | awk -v tag=2 "$f"; } | awk '
function secs(v,   d, n, i, s, p) {
  d = 0
  if (index(v, "-")) { split(v, p, "-"); d = p[1]; v = p[2] }
  n = split(v, p, ":"); s = 0
  for (i = 1; i <= n; i++) s = s * 60 + p[i]
  return d * 86400 + s
}
$1 == 1 { cpu[$2] = secs($4); next }
secs($3) < 600 { print "busy: " $5 " started " int(secs($3) / 60) " min ago"; busy = 1; exit }
($2 in cpu) && secs($4) > cpu[$2] { print "busy: " $5 " used CPU in the last 10 s"; busy = 1; exit }
END { if (!busy) print "idle"; exit busy ? 0 : 1 }
'
SNIP

# Prints the verdict; the return code is the answer: 0 idle, 1 busy (the verdict names it), 2 cannot tell.
update_prepare_check() {
  local out last rc=0
  out="$("$1" "$UPDATE_PREPARE_SNIPPET")" || rc=$?
  last=$(printf '%s\n' "$out" | tail -n 1)
  case "$rc" in
    0) printf '%s\n' "$out"; return 1 ;;
    1) [ "$last" = idle ] && { printf '%s\n' "$out"; return 0; } ;;
  esac
  echo "cannot tell whether a prepare is busy (rc=$rc)"
  return 2
}
