#!/bin/bash
# Hermetic suite for check-run.sh: a scratch Makefile with fake suites in its own mktemp dir.
set -u

RUNNER="$(cd "$(dirname "$0")" && pwd)/check-run.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/check-run-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
unset MAKEFLAGS MFLAGS MAKELEVEL CHECK_KEEP_GOING CHECK_JOBS
export CHECK_RED_FILE="$TMP/last-red" CHECK_TIMES_FILE="$TMP/suite-seconds" CHECK_CHANGED_FILES=""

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
# peer-N touches its marker, then finishes only once all four markers exist: it needs the others running with it.
peer-1 peer-2 peer-3 peer-4: ; @touch $@.mark; n=0; while [ ! -f peer-1.mark ] || [ ! -f peer-2.mark ] || [ ! -f peer-3.mark ] || [ ! -f peer-4.mark ]; do n=$$((n+1)); [ $$n -lt 100 ] || exit 4; sleep 0.1; done; echo ran-$@
chat-a: ; @for i in 1 2 3 4 5 6; do echo a-$$i; sleep 0.1; done
chat-b: ; @for i in 1 2 3 4 5 6; do echo b-$$i; sleep 0.1; done
# s1..s5 log their start and hold until four have started.
s1 s2 s3 s4 s5: ; @echo $@ >>started.log; n=0; while [ $$(wc -l <started.log) -lt 4 ] && [ $$n -lt 50 ]; do n=$$((n+1)); sleep 0.1; done; sleep 0.3
pool-a pool-b: ; @sleep 0.4; touch $@.done
alone-x: ; @[ -f pool-a.done ] && [ -f pool-b.done ] && echo ran-alone-after-pool
pool-slow: ; @sleep 1; touch pool-slow.done
alone-y: ; @[ -f pool-slow.done ] && echo ran-alone-after-slow
EOF

run() {
  rm -f "$TMP"/hang.pid "$TMP"/green-b.ran "$TMP"/peer-*.mark "$TMP"/started.log "$TMP"/pool-*.done
  [ -n "${KEEP_TIMES:-}" ] || rm -f "$TMP/suite-seconds"
  OUT=$(cd "$TMP" && CHECK_KEEP_GOING="${KEEP:-}" CHECK_JOBS="${JOBS:-1}" /bin/bash "$RUNNER" make "$1" "$2" "${3:-}" 2>&1)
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

echo "the rest run quickest first, from the seconds the last green runs took"
run "green-a green-b" ""
[ "$(awk '$1 == "green-a" { print "ok" }' "$TMP/suite-seconds" 2>/dev/null)" = ok ] && ok "a green serial suite is recorded" || bad "times: $(cat "$TMP/suite-seconds" 2>/dev/null)"
run "red" ""
[ ! -f "$TMP/suite-seconds" ] || ! grep -q '^red ' "$TMP/suite-seconds" && ok "a red suite is not recorded" || bad "red recorded"
printf 'green-a 90\ngreen-b 2\n' >"$TMP/suite-seconds"
KEEP_TIMES=1 run "green-a green-b" ""
rc_is "a green run exits 0" 0
case "$OUT" in *ran-green-b*ran-green-a*) ok "the quicker suite ran first" ;; *) bad "order: $OUT" ;; esac
lacks "no suite is dropped or announced as moved" "first:"
case "$(grep -c . "$TMP/suite-seconds")" in 2) ok "a re-run keeps one entry per suite" ;; *) bad "entries: $(cat "$TMP/suite-seconds")" ;; esac
printf 'green-a 90\n' >"$TMP/suite-seconds"
KEEP_TIMES=1 run "green-a green-b" ""
case "$OUT" in *ran-green-b*ran-green-a*) ok "a suite with no time counts as 0" ;; *) bad "order: $OUT" ;; esac
printf 'green-a 90\ngreen-b 2\n' >"$TMP/suite-seconds"
CHECK_CHANGED_FILES=$'scripts/green-a.sh' KEEP_TIMES=1 run "green-a green-b" ""
case "$OUT" in *ran-green-a*ran-green-b*) ok "a changed-file match still beats the quick order" ;; *) bad "order: $OUT" ;; esac
printf 'green-a 90\ngreen-b 2\n' >"$TMP/suite-seconds"
CHECK_TIMES_FILE="$TMP/no-such-dir/seconds" run "green-a" ""
rc_is "an unwritable times file never fails the run" 0

echo "serial suites run CHECK_JOBS at a time"
JOBS=4 run "peer-1 peer-2 peer-3 peer-4" ""
rc_is "four suites that wait for each other finish together" 0
has "all four ran" "ran-peer-4"
JOBS=4 run "chat-a chat-b" ""
rc_is "exits 0" 0
order=$(printf '%s\n' "$OUT" | sed -n -E 's/^([ab])-[0-9]$/\1/p' | uniq | tr -d '\n')
case "$order" in ab | ba) ok "the output of two suites does not interleave" ;; *) bad "interleaved: $order" ;; esac
has "each suite's log has a header" "== chat-a"
printf 's1 50\ns2 60\ns3 70\ns4 80\ns5 1\n' >"$TMP/suite-seconds"
KEEP_TIMES=1 JOBS=4 run "s1 s2 s3 s4 s5" ""
rc_is "exits 0" 0
[ "$(head -n 4 "$TMP/started.log" | sort | tr '\n' ' ')" = "s1 s2 s3 s5 " ] && ok "the first four started are the first four of the ranked order" || bad "started: $(tr '\n' ' ' <"$TMP/started.log")"
[ "$(sed -n 5p "$TMP/started.log")" = "s4" ] && ok "the slowest starts when a place frees" || bad "fifth: $(sed -n 5p "$TMP/started.log")"
JOBS=2 run "late-red hang green-a" ""
rc_is "a red suite beside others exits 1" 1
has "names the suite" "✗ check failed: late-red"
has "names the running one it stopped" "stopped unfinished: hang"
has "says what never started" "not run: green-a"
lacks "the suite that never started did not run" "ran-green-a"
gone "the running suite's grandchild is gone"
JOBS=4 run "pool-a pool-b" "" "alone-x"
rc_is "an alone suite beside a drained pool exits 0" 0
has "it starts only after the pool drained" "ran-alone-after-pool"
JOBS=4 run "green-a" "pool-slow" "alone-y"
rc_is "an alone suite beside a running slow lane exits 0" 0
has "it starts only after the slow lane finished" "ran-alone-after-slow"
JOBS=0 run "green-a" ""
rc_is "CHECK_JOBS=0 exits 2" 2
has "says why" "CHECK_JOBS must be an integer"
JOBS=two run "green-a" ""
rc_is "a non-integer CHECK_JOBS exits 2" 2
lacks "and nothing ran" "ran-green-a"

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
