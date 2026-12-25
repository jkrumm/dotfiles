#!/usr/bin/env bash
# host-churn — what the file churn costs the dev host: system CPU share, fseventsd, the busiest processes with their parents.
#
#   host-churn.sh sample            append one TSV row to ~/Library/Logs/host-churn.tsv (the job com.jkrumm.host-churn, every 600 s)
#   host-churn.sh report [MINUTES]  summarise the rows of the last MINUTES (default 60): means and peaks, the busiest processes
#
# WHY. Issue 4595: at load 41 the mini ran 57 % system CPU with fseventsd at 69 %, two rm -rf at 70 %+ and photoanalysisd at
# 17 %, while the factory granted one test slot. Every change of that issue needs a before and an after figure over a real
# hour with the leads running; this is the recorder, so the figures are the host's own rows and not a one-off sample.
# docs/remote-dev.md §File churn.
#
# Columns: ts (UTC) | load1 | sys % | user % | idle % | fseventsd cores | claude processes | top rows "name(pid<-parent)=cpu%;...".
# fseventsd cores is its CPU-time delta since the previous row over the wall time between them (the first row after a restart of
# fseventsd or of this job has none: "-"). Overrides (tests): HOST_CHURN_LOG, HOST_CHURN_STATE, TOP_BIN, PS_BIN.
# bash 3.2 (launchd hands us Apple's /bin/bash).
set -euo pipefail

LOG="${HOST_CHURN_LOG:-$HOME/Library/Logs/host-churn.tsv}"
STATE="${HOST_CHURN_STATE:-$HOME/.local/state/host-churn.prev}"
TOP="${TOP_BIN:-/usr/bin/top}"
PS="${PS_BIN:-/bin/ps}"
MAX_ROWS=20000

# "1-02:03:04.50", "03:04.50" or "4:05" (ps cputime) to seconds.
cpu_secs() {
  awk -v t="$1" 'BEGIN {
    d = 0; if (index(t, "-")) { split(t, a, "-"); d = a[1]; t = a[2] }
    n = split(t, p, ":"); s = 0
    for (i = 1; i <= n; i++) s = s * 60 + p[i]
    printf "%.2f", d * 86400 + s }'
}

sample() {
  mkdir -p "$(dirname "$LOG")" "$(dirname "$STATE")"
  local out now ts load sys user idle fs_pid fs_secs prev_t prev_pid prev_secs cores="-" claude rows
  out=$("$TOP" -l 2 -s 1 -o cpu -n 6 -stats pid,ppid,cpu,command 2>/dev/null) || out=""
  now=$(date +%s)
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  load=$(sysctl -n vm.loadavg | awk '{ print $2 }')
  # The second sample of top (the first is since boot; its line reads user, sys, idle): its CPU usage line and the process rows under its last header.
  read -r user sys idle < <(awk '/^CPU usage:/ { u = $0 } END {
    gsub(/%/, "", u); split(u, f, " "); printf "%s %s %s\n", f[3], f[5], f[7] }' <<<"$out")
  rows=$(awk '/^ *PID +PPID/ { buf = ""; next } /^ *[0-9]+ +[0-9]+ / { buf = buf $0 "\n" } END { printf "%s", buf }' <<<"$out" |
    while read -r pid ppid cpu cmd; do
      parent=$("$PS" -o comm= -p "$ppid" 2>/dev/null | awk -F/ '{ print $NF }')
      printf '%s(%s<-%s)=%s;' "$cmd" "$pid" "${parent:-?}" "$cpu"
    done)
  fs_pid=$(pgrep -x fseventsd | head -1 || true)
  if [ -n "$fs_pid" ]; then
    fs_secs=$(cpu_secs "$("$PS" -o time= -p "$fs_pid" | tr -d ' ')")
    if [ -r "$STATE" ]; then
      read -r prev_t prev_pid prev_secs <"$STATE" || true
      if [ "${prev_pid:-}" = "$fs_pid" ] && [ "$((now - ${prev_t:-0}))" -gt 0 ]; then
        cores=$(awk -v a="$prev_secs" -v b="$fs_secs" -v dt="$((now - prev_t))" 'BEGIN { printf "%.2f", (b - a) / dt }')
      fi
    fi
    echo "$now $fs_pid $fs_secs" >"$STATE"
  fi
  claude=$({ pgrep -x claude || true; } | wc -l | tr -d ' ')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ts" "${load:-?}" "${sys:-?}" "${user:-?}" "${idle:-?}" "$cores" "$claude" "$rows" >>"$LOG"
  # Bounded: a day of ten-minute rows is 144; the cap keeps ten weeks or more.
  if [ "$(wc -l <"$LOG")" -gt "$MAX_ROWS" ]; then
    tail -n "$((MAX_ROWS / 2))" "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

report() {
  local minutes="${1:-60}" since
  [ -s "$LOG" ] || { echo "host-churn: no rows in $LOG yet"; return 0; }
  since=$(date -u -v-"${minutes}"M +%Y-%m-%dT%H:%M:%SZ)
  awk -F'\t' -v since="$since" -v minutes="$minutes" '
    $1 >= since && $3 != "?" {
      n++; sys += $3; user += $4; idle += $5; load += $2
      if ($3 > maxsys) maxsys = $3
      if ($2 > maxload) maxload = $2
      if ($6 != "-") { fn++; fs += $6; if ($6 > fsmax) fsmax = $6 }
      cl += $7
      m = split($8, r, ";")
      for (i = 1; i <= m; i++) if (r[i] != "") {
        split(r[i], q, "=")
        # top reads a process that started between its two samples as millions of percent: past 100 cores is that, not load
        name = q[1]; sub(/\(.*/, "", name); if (q[2] + 0 <= 10000) cpu[name] += q[2]
      }
      if (n == 1) first = $1
      last = $1
    }
    END {
      if (!n) { printf "host-churn: no rows in the last %s minutes\n", minutes; exit }
      printf "window      %s .. %s (%d rows)\n", first, last, n
      printf "load1       mean %.1f, peak %.1f\n", load / n, maxload
      printf "cpu         system %.1f %% mean (peak %.1f), user %.1f %%, idle %.1f %%\n", sys / n, maxsys, user / n, idle / n
      if (fn) printf "fseventsd   %.2f cores mean (peak %.2f)\n", fs / fn, fsmax; else printf "fseventsd   no delta yet\n"
      printf "claude      %.1f processes on average\n", cl / n
      print "busiest     summed CPU % of the top-6 rows per sample, per process name:"
      for (k in cpu) printf "%8.0f  %s\n", cpu[k], k | "sort -rn | head -8"
    }' "$LOG"
}

case "${1:-}" in
  sample) sample ;;
  report) report "${2:-60}" ;;
  *) echo "usage: host-churn.sh sample | report [MINUTES]" >&2; exit 64 ;;
esac
