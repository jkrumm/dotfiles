#!/bin/bash
# The two lanes of `make check`: the serial suites CHECK_JOBS (default 4) at a time, each one's output printed whole
# when it finishes, the slow suites all at once in the background, replayed whole at the end. The first red suite ends
# the run and stops what is still running (measured 2026-11-30: a slow suite went red early and the run went on for
# minutes before it said so). The alone suites, if any, run one at a time after the serial pool has drained and the slow
# lane has finished: they fail beside another suite.
# CHECK_KEEP_GOING (set by `make -k`) runs every suite and lists every failure.
#
# Order: the serial suites that were red on the last run here go first (a lead re-runs check after a
# fix and used to wait through the whole lane for the same suite), then the ones named like a file changed since the
# merge base, then the rest, the quickest first (a red run costs the time to its first red suite, so a red that is
# found in seconds is cheaper than one found after the long suites; list order breaks a tie, a suite with no
# recorded time counts as 0). The last red run is kept in the checkout's git dir, the seconds each serial suite took
# on its last green finish in the repo's common git dir, shared by every worktree (CHECK_RED_FILE, CHECK_TIMES_FILE
# and CHECK_CHANGED_FILES, a newline list, override them for the suite).
#
# Selection (the set): a suite is skipped when scripts/check-select.py finds its recorded inputs unchanged since a
# green run of it; a suite with no record, one with a record older than 14 days, one red on the last run and one in
# CHECK_ALWAYS runs. CHECK_ALL or CI set runs every suite. A green suite is stamped with the digest taken before it
# started. CHECK_STORE overrides the store (the suite of this script; docs/check-selection.md).
#
# usage: check-run.sh <make> "<serial targets>" "<slow targets>" ["<alone targets>"]
set -u

MAKE_BIN="$1"
read -r -a serial <<<"$2"
read -r -a slow <<<"$3"
read -r -a alone <<<"${4:-}"
keep="${CHECK_KEEP_GOING:-}"
jobs="${CHECK_JOBS:-4}"
case "$jobs" in
  '' | *[!0-9]* | 0)
    echo "check-run: CHECK_JOBS must be an integer of 1 or more, got '$jobs'" >&2
    exit 2
    ;;
esac
# Not for the suites: a nested `make check` (the suite of this script) decides its own.
unset CHECK_KEEP_GOING

here=$(cd "$(dirname "$0")" && pwd)
red_file="${CHECK_RED_FILE:-}"
times_file="${CHECK_TIMES_FILE:-}"
changed="${CHECK_CHANGED_FILES:-}"
if gd=$(git -C "$here" rev-parse --absolute-git-dir 2>/dev/null); then
  [ -n "$red_file" ] || red_file="$gd/check-last-red"
  [ -n "$times_file" ] || times_file="$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/check-suite-seconds"
fi
if [ -z "${CHECK_CHANGED_FILES+x}" ] && [ -n "${gd:-}" ]; then
  base=$(git -C "$here" merge-base HEAD origin/master 2>/dev/null || git -C "$here" merge-base HEAD origin/main 2>/dev/null || echo HEAD)
  changed=$({
    git -C "$here" diff --name-only "$base" 2>/dev/null
    git -C "$here" ls-files --others --exclude-standard --full-name 2>/dev/null
  })
fi
last_red=""
[ -z "$red_file" ] || [ ! -f "$red_file" ] || last_red=$(tr '\n' ' ' <"$red_file")

skip_dir="${CHECK_STORE:-}"
if [ -z "$skip_dir" ] && [ -n "${gd:-}" ]; then
  skip_dir="$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/check-record"
fi
digests=" "
# A store with no record yet selects nothing; a selector that fails runs everything.
if [ -n "$skip_dir" ] && [ -d "$skip_dir" ]; then
  all_flag=""
  [ -z "${CHECK_ALL:-}${CI:-}" ] || all_flag=--all
  if picked=$(python3 -I "$here/check-select.py" select --root "$(dirname "$here")" --store "$skip_dir" \
    ${all_flag:+"$all_flag"} --force "$last_red ${CHECK_ALWAYS:-}" ${serial[@]+"${serial[@]}"} ${slow[@]+"${slow[@]}"}); then
    skip=" "
    nskip=0
    while read -r verb t digest; do
      if [ "$verb" = skip ]; then
        skip="$skip$t "
        nskip=$((nskip + 1))
      elif [ "$digest" != - ]; then
        digests="$digests$t=$digest "
      fi
    done <<<"$picked"
    keep_serial=() keep_slow=()
    for t in ${serial[@]+"${serial[@]}"}; do
      case "$skip" in *" $t "*) ;; *) keep_serial+=("$t") ;; esac
    done
    for t in ${slow[@]+"${slow[@]}"}; do
      case "$skip" in *" $t "*) ;; *) keep_slow+=("$t") ;; esac
    done
    nall=$((${#serial[@]} + ${#slow[@]}))
    serial=(${keep_serial[@]+"${keep_serial[@]}"})
    slow=(${keep_slow[@]+"${keep_slow[@]}"})
    [ "$nskip" = 0 ] || echo "  · skipped $nskip of $nall suites: recorded inputs unchanged since a green run (ALL=1 runs every one)"
  else
    echo "  · selection failed: every suite runs" >&2
  fi
fi
unset CHECK_ALL CHECK_ALWAYS

# Called for a suite that finished: green stamps its digest, red takes the stamp of that content away (a red after a
# green at the same content, ALL=1 or a changed tool, must not be skipped next time).
stamp() {
  local digest
  case "$digests" in *" $1="*) ;; *) return 0 ;; esac
  digest="${digests#* "$1"=}"
  if [ "$2" = 0 ]; then
    mkdir -p "$skip_dir/green/$1" 2>/dev/null && : >"$skip_dir/green/$1/${digest%% *}" 2>/dev/null
  else
    rm -f "$skip_dir/green/$1/${digest%% *}"
  fi
  return 0
}

# 0 red last run, 1 named like a changed file (rd-test: rd.sh, rd/…, rd-foo.ts), 2 the rest.
rank_of() {
  local t="$1" stem f
  case " $last_red " in *" $t "*) echo 0; return ;; esac
  stem="${t%-test}"
  stem="${stem%-check}"
  stem="${stem%-lint}"
  while IFS= read -r f; do
    f="${f%.*}"
    f="${f%.test}"
    case "/$f" in */"$stem" | */"$stem"-* | */"$stem"/*) echo 1; return ;; esac
  done <<<"$changed"
  echo 2
}
if [ "${#serial[@]}" -gt 0 ]; then
  r0="" r1="" r2=""
  for t in "${serial[@]}"; do
    case "$(rank_of "$t")" in 0) r0="$r0 $t" ;; 1) r1="$r1 $t" ;; *) r2="$r2 $t" ;; esac
  done
  if [ -n "$r2" ]; then
    r2=$(printf '%s\n' $r2 | awk -v f="$times_file" '
      BEGIN { while ((getline line < f) > 0) { split(line, a, " "); secs[a[1]] = a[2] } }
      { printf "%d %d %s\n", secs[$1] + 0, NR, $1 }' | sort -n -k1,1 -k2,2 | awk '{ print $3 }' | tr '\n' ' ')
  fi
  read -r -a serial <<<"$r0 $r1 $r2"
  [ -z "$r0$r1" ] || echo "  · first:$r0$r1 (red on the last run or named like a changed file)"
fi

# What is started, in order: the ranked serial suites, then the alone ones.
all=(${serial[@]+"${serial[@]}"} ${alone[@]+"${alone[@]}"})
nmain=${#serial[@]}
total=${#all[@]}

dir=$(mktemp -d "${TMPDIR:-/tmp}/check-run.XXXXXX") || exit 1
slow_pids=()
run_names=()
run_pids=()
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
  for pid in ${run_pids[@]+"${run_pids[@]}"} ${slow_pids[@]+"${slow_pids[@]}"}; do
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

# A serial suite writes its output, its seconds and then its exit code (the file that says it is done) into $dir.
start_suite() {
  local t="$1"
  (
    began=$(date +%s)
    "$MAKE_BIN" --no-print-directory "$t" >"$dir/s.$t.log" 2>&1
    rc=$?
    echo $(($(date +%s) - began)) >"$dir/s.$t.secs"
    echo "$rc" >"$dir/s.$t.tmp"
    mv "$dir/s.$t.tmp" "$dir/s.$t.rc"
  ) &
  run_names+=("$t")
  run_pids+=($!)
}

seen=" "
next=0
while :; do
  open=0
  for t in ${slow[@]+"${slow[@]}"}; do
    case "$seen" in *" $t "*) continue ;; esac
    if [ -f "$dir/$t.rc" ]; then
      seen="$seen$t "
      stamp "$t" "$(cat "$dir/$t.rc")"
      [ "$(cat "$dir/$t.rc")" = 0 ] || failed="$failed $t"
    else
      open=1
    fi
  done
  # A finished serial suite prints whole, in the order it was noticed finishing, so two never interleave.
  if [ "${#run_names[@]}" -gt 0 ]; then
    left_names=()
    left_pids=()
    for i in "${!run_names[@]}"; do
      t="${run_names[$i]}"
      if [ ! -f "$dir/s.$t.rc" ]; then
        left_names+=("$t")
        left_pids+=("${run_pids[$i]}")
        continue
      fi
      wait "${run_pids[$i]}" 2>/dev/null
      echo "== $t"
      cat "$dir/s.$t.log"
      if [ "$(cat "$dir/s.$t.rc")" = 0 ]; then
        printf '%s %s\n' "$t" "$(cat "$dir/s.$t.secs")" >>"$dir/times"
      else
        failed="$failed $t"
      fi
      stamp "$t" "$(cat "$dir/s.$t.rc")"
    done
    run_names=(${left_names[@]+"${left_names[@]}"})
    run_pids=(${left_pids[@]+"${left_pids[@]}"})
  fi
  [ -n "$failed" ] && [ -z "$keep" ] && break
  while [ "${#run_names[@]}" -lt "$jobs" ] && [ "$next" -lt "$total" ]; do
    # An alone suite starts only on an empty pool and a finished slow lane, and nothing starts beside it.
    [ "$next" -lt "$nmain" ] || { [ "${#run_names[@]}" -eq 0 ] && [ "$open" = 0 ]; } || break
    start_suite "${all[$next]}"
    next=$((next + 1))
    [ "$next" -le "$nmain" ] || break
  done
  [ "${#run_names[@]}" -eq 0 ] && [ "$open" = 0 ] && break
  sleep 0.2
done

stopped=""
if [ -n "$failed" ] && [ -z "$keep" ]; then
  stopped="${run_names[*]:+ ${run_names[*]}}"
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

# The seconds of the serial suites that finished green replace their old entries; a red or stopped suite keeps its old one.
if [ -n "$times_file" ] && [ -s "$dir/times" ]; then
  [ -f "$times_file" ] || : >"$times_file" 2>/dev/null || true
  if [ -f "$times_file" ] && awk 'NR == FNR { n[$1] = $2; next } !($1 in n) { print } END { for (k in n) print k, n[k] }' \
    "$dir/times" "$times_file" >"$times_file.$$" 2>/dev/null; then
    mv "$times_file.$$" "$times_file" 2>/dev/null || rm -f "$times_file.$$"
  else
    rm -f "$times_file.$$"
  fi
fi

# Only a run of the serial lane speaks for it: make check-slow leaves the record alone.
if [ -n "$red_file" ] && [ "$total" -gt 0 ]; then
  if [ -n "$failed" ]; then
    printf '%s\n' $failed >"$red_file" 2>/dev/null || true
  else
    rm -f "$red_file"
  fi
fi

[ -n "$failed" ] || exit 0
echo "  ✗ check failed:$failed"
if [ -z "$keep" ]; then
  [ -z "$stopped" ] || echo "    stopped unfinished:$stopped"
  [ "$next" -ge "$total" ] || echo "    not run: ${all[*]:$next}"
  echo "    every failure at once: make -k check"
fi
exit 1
