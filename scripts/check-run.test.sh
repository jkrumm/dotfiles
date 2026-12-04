#!/bin/bash
# Hermetic suite for check-run.sh: a scratch Makefile with fake suites in its own mktemp dir.
set -u

RUNNER="$(cd "$(dirname "$0")" && pwd)/check-run.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/check-run-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
unset MAKEFLAGS MFLAGS MAKELEVEL CHECK_KEEP_GOING
export CHECK_RED_FILE="$TMP/last-red" CHECK_CHANGED_FILES=""

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "  ✓ $1"; }
bad() { fail=$((fail + 1)); echo "  ✗ $1"; }
has() { case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 — missing '$2' in: $OUT" ;; esac; }
lacks() { case "$OUT" in *"$2"*) bad "$1 — found '$2' in: $OUT" ;; *) ok "$1" ;; esac; }
rc_is() { [ "$RC" = "$2" ] && ok "$1" || bad "$1 — got $RC, want $2"; }

# hang waits for a marker nobody writes, with a grandchild whose pid it records.
cat >"$TMP/Makefile" <<'EOF'
green-a: ; @echo ran-green-a
green-b: ; @echo ran-green-b; touch green-b.ran
red: ; @echo ran-red; exit 3
late-red: ; @while [ ! -f hang.pid ]; do sleep 0.1; done; echo ran-late-red; exit 3
hang: ; @sh -c 'sleep 60 & echo $$! >hang.tmp; mv hang.tmp hang.pid; wait'
after-hang: ; @while [ ! -f hang.pid ]; do sleep 0.1; done; echo ran-after-hang
EOF

run() {
  rm -f "$TMP"/hang.pid "$TMP"/green-b.ran
  OUT=$(cd "$TMP" && CHECK_KEEP_GOING="${KEEP:-}" /bin/bash "$RUNNER" make "$1" "$2" 2>&1)
  RC=$?
}
gone() {
  local pid
  pid=$(cat "$TMP/hang.pid" 2>/dev/null) || { bad "$1 — hang never started"; return; }
  for _ in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || { ok "$1"; return; }
    sleep 0.1
  done
  bad "$1 — pid $pid still runs"
  kill "$pid" 2>/dev/null
}

echo "all green"
run "green-a" "green-b"
rc_is "exits 0" 0
has "serial output" "ran-green-a"
has "slow output replayed" "== green-b"
lacks "no failure line" "check failed"

echo "a slow suite goes red"
run "after-hang green-a green-b" "late-red hang"
rc_is "exits 1" 1
has "names the suite" "✗ check failed: late-red"
has "replays its log" "ran-late-red"
has "names what it stopped" "stopped unfinished:"
gone "the other suite's grandchild is gone"

echo "a serial suite goes red"
run "late-red green-a" "hang"
rc_is "exits 1" 1
has "names the suite" "✗ check failed: late-red"
has "says what did not run" "not run: green-a"
lacks "the next serial suite never ran" "ran-green-a"
gone "the slow suite's grandchild is gone"

echo "keep going"
KEEP=k
run "red green-b" "late-red-none green-a"
rc_is "exits 1" 1
summary=$(printf '%s\n' "$OUT" | grep 'check failed:')
case "$summary " in *" late-red-none "*) ok "lists the slow failure" ;; *) bad "slow failure not listed: $summary" ;; esac
case "$summary " in *" red "*) ok "lists the serial failure" ;; *) bad "serial failure not listed: $summary" ;; esac
[ -f "$TMP/green-b.ran" ] && ok "the later serial suite ran" || bad "the later serial suite did not run"
has "the other slow suite ran" "ran-green-a"
KEEP=""

echo "the red suite of the last run goes first, then one named like a changed file"
rm -f "$TMP/last-red"
run "green-a green-b red" ""
rc_is "a red run exits 1" 1
[ "$(cat "$TMP/last-red" 2>/dev/null)" = "red" ] && ok "the red suite is recorded" || bad "record: $(cat "$TMP/last-red" 2>/dev/null)"
run "green-a green-b red" ""
has "the next run says what it moved" "first: red"
lacks "and the run ended before green-a, which was listed first" "ran-green-a"
CHECK_CHANGED_FILES=$'scripts/green-b.sh\nREADME.md' run "green-a green-b" ""
rc_is "a green run exits 0" 0
[ ! -f "$TMP/last-red" ] && ok "a green run clears the record" || bad "record kept"
has "a suite named like a changed file moves up" "first: green-b"
case "$OUT" in *ran-green-b*ran-green-a*) ok "green-b ran before green-a" ;; *) bad "order: $OUT" ;; esac
CHECK_CHANGED_FILES=$'scripts/green-bb.sh' run "green-a green-b" ""
lacks "a longer name is no match" "first:"
echo x >"$TMP/last-red"
run "" "green-a"
[ -f "$TMP/last-red" ] && ok "a slow-only run leaves the record" || bad "slow-only run cleared the record"

echo "TERM stops the suites"
rm -f "$TMP/hang.pid"
(cd "$TMP" && exec /bin/bash "$RUNNER" make "" "hang" >/dev/null 2>&1) &
runner=$!
for _ in $(seq 1 100); do [ -f "$TMP/hang.pid" ] && break; sleep 0.1; done
kill -TERM "$runner"
wait "$runner"
RC=$?
rc_is "exits 143" 143
gone "the grandchild is gone"

echo "check-run: $pass passed, $fail failed"
[ "$fail" = 0 ]
