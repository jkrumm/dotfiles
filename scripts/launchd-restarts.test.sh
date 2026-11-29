#!/usr/bin/env bash
# launchd-restarts.test — proves check_launchd_restarts' classification against a
# stubbed `launchctl print` and a SCRATCH state/marker dir. Runs on either Mac,
# touches no real launchd job and no real heartbeat state.
#
# The facts worth asserting are the ones that decide whether a page fires: a
# MARKED clean restart is report-only; an UNMARKED clean exit 0 still pages (the
# crash-loop review finding on PR #7); a kill still pages; a marker older than
# the window excuses nothing; a crash loop after a deploy outnumbers its marker;
# a marker never launders a kill; and a bump consumes exactly its own lines.
set -uo pipefail

LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launchd-restarts.sh"
[ -f "$LIB" ] || { echo "✗ $LIB not found"; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/launchd-restarts-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

LABEL=com.example.svc
PLIST="$TMP/$LABEL.plist"
: > "$PLIST"

# Stub: prints $TMP/print for any `print gui/<uid>/<label>`.
cat > "$TMP/launchctl" <<EOF
#!/bin/sh
[ "\$1" = print ] && cat "$TMP/print"
EOF
chmod +x "$TMP/launchctl"

export DEVHOST_DELIBERATE_RESTART_DIR="$TMP/markers"
export DEVHOST_DELIBERATE_RESTART_WINDOW=600
export STATE_DIR="$TMP/state"
export LAUNCHCTL_BIN="$TMP/launchctl"
export AWK_BIN=/usr/bin/awk
export DATE_BIN=/bin/date
export LAUNCHD_KEEPALIVE="$LABEL|$PLIST"
# shellcheck source=lib/launchd-restarts.sh
source "$LIB"

fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }

# launchctl print shape: runs, then either a signal or an exit code.
fake_print() {
  { echo "$LABEL = {"; echo "	runs = $1"
    [ -n "$2" ] && echo "	last terminating signal = $2"
    [ -n "$3" ] && echo "	last exit code = $3"
    echo "}"; } > "$TMP/print"
}

# case NAME PREV RUNS SIG EXIT MARKER_AGES WANT_RC [WANT_SUBSTRING]
# MARKER_AGES: space-separated seconds-ago, one marker line each ("" = none).
case_() {
  local name=$1 prev=$2 runs=$3 sig=$4 code=$5 ages=$6 want=$7 needle=${8:-} now a out rc
  rm -rf "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"
  mkdir -p "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"
  printf '%s %s\n' "$LABEL" "$prev" > "$STATE_DIR/launchd-runs"
  now=$(date +%s)
  for a in $ages; do echo $((now - a)) >> "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL"; done
  fake_print "$runs" "$sig" "$code"
  rc=0; out=$(check_launchd_restarts) || rc=$?
  if [ "$rc" = "$want" ] && [[ "$out" == *"$needle"* ]]; then
    ok "$name → rc=$rc ($out)"
  else
    bad "$name → got rc=$rc out='$out', want rc=$want containing '$needle'"
  fi
}

echo "launchd-restarts classification"
case_ "marked exit-0 restart"                5 6 ""               0 "120"    0 "marked deliberate"
case_ "unmarked exit-0 restart"              5 6 ""               0 ""       1 "exit 0"
case_ "Killed: 9, unmarked"                  5 6 "Killed: 9"      "" ""      1 "Killed: 9"
case_ "exit-0, marker outside 10-min window" 5 6 ""               0 "900"    1 "exit 0"
case_ "crash loop after a deploy (+3, 1 mark)" 5 8 ""             0 "120"    1 "only 1 marked"
case_ "two deploys in one cycle (+2, 2 marks)" 5 7 ""             0 "240 60" 0 "marked deliberate"
case_ "non-zero exit, unmarked"              5 6 ""               78 ""      1 "exit 78"
case_ "Terminated: 15, unmarked (unchanged)" 5 6 "Terminated: 15" "" ""     0 "SIGTERM — deliberate"
case_ "Terminated: 15, marked"               5 6 "Terminated: 15" "" "60"   0 "marked deliberate"
case_ "exit 1 despite a marker (crashing new build)" 5 6 "" 1 "60" 1 "exit 1, marker ignored"
case_ "Killed: 9 despite a marker"           5 6 "Killed: 9"      "" "60"   1 "Killed: 9, marker ignored"
case_ "no bump, history shown"               6 6 ""               0 ""       0 "history: svc=6(exit 0)"

echo "kill marks"
# kill_case NAME RUNS SIG EXIT LINE_SUFFIX WANT_RC: one fresh marker line, bump from 5.
kill_case() {
  local rc out
  rm -rf "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"; mkdir -p "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"
  printf '%s 5\n' "$LABEL" > "$STATE_DIR/launchd-runs"
  echo "$(date +%s)$5" > "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL"
  fake_print "$2" "$3" "$4"
  rc=0; out=$(check_launchd_restarts) || rc=$?
  [ "$rc" = "$6" ] && ok "$1 → rc=$rc ($out)" || bad "$1 → got rc=$rc out='$out', want rc=$6"
}
kill_case "exit 137 with a kill mark"          6 ""          137 " kill" 0
kill_case "Killed: 9 with a kill mark"         6 "Killed: 9" ""  " kill" 0
kill_case "exit 137 with a plain mark"         6 ""          137 ""      1
kill_case "kill mark, but two bumps"           7 ""          137 " kill" 1
kill_case "kill mark excuses no other failure" 6 ""          1   " kill" 1

echo "marker lifecycle"
case_ "consumed by the bump it excused" 5 6 "" 0 "120" 0
[ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] && bad "marker left behind after its bump" || ok "marker removed after its bump"

case_ "surplus marker (+1, 2 marks)" 5 6 "" 0 "300 30" 0 "marked deliberate"
[ "$(wc -l < "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" | tr -d ' ')" = 1 ] \
  && ok "only the oldest line consumed, the pending one kept" \
  || bad "surplus marker not kept — a second deploy's pending marker was destroyed"

case_ "Killed: 9 with a marker" 5 6 "Killed: 9" "" "60" 1
[ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] && bad "marker survived a bump it did not excuse" || ok "marker consumed by the kill's bump too"

# Seed run: no prior reading — nothing compared, a fresh marker waits for its bump.
rm -rf "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"; mkdir -p "$DEVHOST_DELIBERATE_RESTART_DIR"
date +%s > "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL"; fake_print 9 "" 0
rc=0; out=$(check_launchd_restarts) || rc=$?
[ "$rc" = 0 ] && [ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] && grep -q "^$LABEL 9$" "$STATE_DIR/launchd-runs" \
  && ok "seed run → rc=0, state seeded, marker kept" \
  || bad "seed run → rc=$rc out='$out'"

# State write fails → the marker must NOT be consumed, or next run re-sees the
# same bump with its marker gone and pages it.
rm -rf "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"; mkdir -p "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"
if [ "$(id -u)" -eq 0 ]; then
  echo "  skip state write failed → marker kept (root bypasses a read-only dir)"
else
  printf '%s 5\n' "$LABEL" > "$STATE_DIR/launchd-runs"; date +%s > "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL"
  fake_print 6 "" 0; chmod 555 "$STATE_DIR"
  rc=0; out=$(check_launchd_restarts) || rc=$?
  chmod 755 "$STATE_DIR"
  [ "$rc" = 0 ] && [ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] \
    && ok "state write failed → marker kept for the re-seen bump" \
    || bad "state write failed → rc=$rc, marker $( [ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] && echo kept || echo CONSUMED)"
fi

echo "malformed markers never excuse (a crash loop must still page)"
# raw_case NAME PREV RUNS MARKER_CONTENT_CMD — exit-0 bump, marker file written by the cmd.
raw_case() {
  local name=$1 prev=$2 runs=$3 out rc
  rm -rf "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"; mkdir -p "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"
  printf '%s %s\n' "$LABEL" "$prev" > "$STATE_DIR/launchd-runs"
  eval "$4"
  fake_print "$runs" "" 0
  rc=0; out=$(check_launchd_restarts) || rc=$?
  chmod -R u+rwx "$DEVHOST_DELIBERATE_RESTART_DIR" 2>/dev/null
  [ "$rc" = 1 ] && ok "$name → pages ($out)" || bad "$name → rc=$rc out='$out', want a page"
}
M='"$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL"'
raw_case "millisecond timestamp"        5 6 "echo \$((\$(date +%s) * 1000)) > $M"
raw_case "empty marker file"            5 6 ": > $M"
raw_case "partial/garbage line"         5 6 "printf '17905' > $M; echo abc >> $M"
raw_case "ISO date instead of epoch"    5 6 "date -u +%Y-%m-%dT%H:%M:%SZ > $M"
raw_case "marker 1h in the future (clock stepped back)" 5 6 "echo \$((\$(date +%s) + 3600)) > $M"
raw_case "marker dir missing"           5 6 "rm -rf \"\$DEVHOST_DELIBERATE_RESTART_DIR\""
if [ "$(id -u)" -eq 0 ]; then
  echo "  skip marker file unreadable (root reads a chmod 000 file)"
else
  raw_case "marker file unreadable"       5 6 "date +%s > $M; chmod 000 $M"
fi
raw_case "marker for another label"     5 6 "date +%s > \"\$DEVHOST_DELIBERATE_RESTART_DIR/com.example.else\""

# bootout + bootstrap: runs falls back to 1 — no bump, no page, and a marker
# is not spent on it (it cannot excuse more than its one later bump anyway).
case_ "bootout+bootstrap resets runs (5 → 1)" 5 1 "" 0 "" 0 "no crash restarts"

echo "per-label isolation"
# Two services, only one marked, both bumped: the marker belongs to its label.
OTHER=com.example.other
: > "$TMP/$OTHER.plist"
cat > "$TMP/launchctl" <<EOF2
#!/bin/sh
[ "\$1" = print ] || exit 0
case "\$2" in */$OTHER) printf '\\truns = 3\\n\\tlast exit code = 0\\n' ;; *) cat "$TMP/print" ;; esac
EOF2
LAUNCHD_KEEPALIVE="$LABEL|$PLIST
$OTHER|$TMP/$OTHER.plist"
rm -rf "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"; mkdir -p "$STATE_DIR" "$DEVHOST_DELIBERATE_RESTART_DIR"
printf '%s 5\n%s 2\n' "$LABEL" "$OTHER" > "$STATE_DIR/launchd-runs"
date +%s > "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL"; fake_print 6 "" 0
rc=0; out=$(check_launchd_restarts) || rc=$?
[ "$rc" = 1 ] && [[ "$out" == "$OTHER restarted (2→3, exit 0); also $LABEL restarted (5→6, exit 0 — marked deliberate)" ]] \
  && ok "marked label report-only, unmarked sibling pages ($out)" \
  || bad "per-label → rc=$rc out='$out'"

case_ "fresh marker, no bump yet" 6 6 "" 0 "30" 0
[ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] && ok "fresh marker kept until its bump" || bad "fresh marker deleted before its bump"
case_ "stale marker, no bump" 6 6 "" 0 "900" 0
[ -e "$DEVHOST_DELIBERATE_RESTART_DIR/$LABEL" ] && bad "stale marker lingers" || ok "stale marker pruned"

echo
[ "$fails" -eq 0 ] && { echo "all passed"; exit 0; }
echo "$fails failed"; exit 1
