#!/usr/bin/env bash
# planned-restart.test — hermetic suite for scripts/planned-restart.sh.
#
# ssh is a stub that records every remote command and answers the factory/jq/recovery-check calls from files; the
# applier (mini-macos-update.sh) is a stub that records that it ran. Nothing touches a host.
# Asserted: DRY_RUN prints every step and runs nothing; the order drain -> notes -> locks -> restart -> recover -> run;
# a refused drain stops before anything else; a failure before the restart puts the queue back; a failed applier puts it
# back only when the host did not restart and none can come, else it stays drained with an end time; "0 waiting" is awaited, not assumed; nothing pending exits 0 without draining.
# REASON=maintenance: the plain-reboot mode runs the same steps with no update pending and the reboot applier in step 4.
# mini-reboot.sh (that applier) runs against the same stubs: snapshot, then the op-fed shutdown, then down, up, boot time moved.
# On the mini (backend cache, REASON=maintenance): the same script with a stubbed local shell, sudo, launchctl and sysctl,
# and restart-resume.sh (the after-boot half). SUDO_BIN is exported for the whole suite: the real sudo grants this reboot
# without a password, so no case may ever run without the stub.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/planned-restart.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/planned-restart-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — got '$2', want '$3'"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 — missing '$3' in: $2"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 — unexpected '$3' in: $2"; fi; }

ST="$TMP/st"; BIN="$TMP/bin"
export ST
mkdir -p "$BIN"

# ssh <opts> <host> '<cmd>': the command is the last argument. Recorded, then answered.
cat > "$BIN/ssh" <<'EOF'
#!/bin/sh
for last; do :; done
printf '%s\n' "$last" >> "$ST/ssh.log"
case "$last" in
  true)
    if [ -f "$ST/shutdown_sent" ] && [ ! -f "$ST/nodown" ] && [ ! -f "$ST/down_seen" ]; then touch "$ST/down_seen"; exit 255; fi ;;
  *"ps -axww"*) [ -f "$ST/prepare_ssh_fail" ] && exit 255
    if [ -f "$ST/prepare_busy" ]; then echo "busy: UpdateBrainService used CPU in the last 10 s"; exit 0; fi
    echo idle; exit 1 ;;
  *"kern.boottime"*)
    [ -f "$ST/boot_unreadable" ] && exit 255
    if [ -f "$ST/rebooted" ] || { [ -f "$ST/shutdown_sent" ] && [ ! -f "$ST/same_boot" ]; }; then echo "{ sec = 200 }"; else echo "{ sec = 100 }"; fi ;;
  *"nohup sudo -S shutdown -r +0"*) cat > "$ST/stdin"; touch "$ST/shutdown_sent" ;;
  *"python3 -"*) cat > /dev/null; echo 2 ;;
  *"RecommendedUpdates"*)
    [ -f "$ST/nopending" ] || printf '    "Display Name" = "macOS Tahoe 26.7.3";\n' ;;
  *"health get"*) [ -f "$ST/unhealthy" ] && { echo '{"status":"degraded"}'; exit 0; }; echo '{"status":"ok"}' ;;
  *"queue get"*) [ -f "$ST/queue_forbidden" ] && exit 3; [ -f "$ST/queue_json" ] && { cat "$ST/queue_json"; exit 0; }; printf '{"global":"%s"}\n' "$(cat "$ST/queue_global" 2>/dev/null || echo run)" ;;
  *"queue set drain"*) [ -f "$ST/drain_sleep" ] && sleep 60
    [ -f "$ST/drain_rc" ] && exit "$(cat "$ST/drain_rc")"
    [ -f "$ST/drain_fail" ] && exit 1 ;;
  *"queue set run"*) [ -f "$ST/run_fail" ] && exit 1 ;;
  *"read sessions"*) [ -f "$ST/sessions_fail" ] && exit 1
    [ -f "$ST/sessions_empty" ] && exit 0
    [ -f "$ST/no_leads" ] && { echo '{"sessions":[]}'; exit 0; }
    echo '{"sessions":[{"id":"lead-1-1","role":"lead","state":"working"},{"id":"lead-2-1","role":"lead","state":"blocked"},{"id":"lead-3-1","role":"lead","state":"idle"},{"id":"w-1","role":"worker","state":"working"}]}' ;;
  *"capacity get"*) [ -f "$ST/nocapacity" ] && exit 1; printf 'alpha\nbeta\n' ;;
  *"merge-lock --project beta"*) [ -f "$ST/lock_fail" ] && exit 1 ;;
  *"recovery-check"*)
    n=$(cat "$ST/rc_calls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$ST/rc_calls"
    if [ "$n" -le "$(cat "$ST/rc_waiting_calls" 2>/dev/null || echo 0)" ]; then
      echo '{"resumable":9,"running":8,"waiting":1,"skipped":0}'
    else
      echo '{"resumable":9,"running":9,"waiting":0,"skipped":0}'
    fi ;;
esac
exit 0
EOF
cat > "$BIN/updater" <<'EOF'
#!/bin/bash
echo "updater YES=${YES:-}" >> "$ST/ssh.log"
[ -f "$ST/updater_reboots" ] && touch "$ST/rebooted"
[ -f "$ST/updater_blinds" ] && touch "$ST/boot_unreadable"
[ -f "$ST/updater_rc" ] && exit "$(cat "$ST/updater_rc")"
[ -f "$ST/updater_fail" ] && exit 1
exit 0
EOF
cat > "$BIN/rebooter" <<'EOF'
#!/bin/bash
echo "rebooter YES=${YES:-}" >> "$ST/ssh.log"
[ -f "$ST/updater_rc" ] && exit "$(cat "$ST/updater_rc")"
[ -f "$ST/updater_fail" ] && exit 1
exit 0
EOF
cat > "$BIN/op" <<'EOF'
#!/bin/sh
[ -f "$ST/op_locked" ] && exit 1
[ "$1" = read ] && echo "the-password"
exit 0
EOF
cat > "$BIN/localsh" <<'EOF'
#!/bin/sh
touch "$ST/local_used"
exec "$(dirname "$0")/ssh" "$@"
EOF
cat > "$BIN/no-ssh" <<'EOF'
#!/bin/sh
touch "$ST/real_ssh_used"
exit 255
EOF
cat > "$BIN/sudo" <<'EOF'
#!/bin/sh
if [ "$1 $2" = "-n -ll" ]; then
  if [ -f "$ST/nogrant" ]; then printf 'Sudoers entry:\n    Options: authenticate\n'; else printf 'Sudoers entry:\n    Options: !authenticate\n'; fi
  exit 0
fi
echo "sudo $*" >> "$ST/ssh.log"
[ -f "$ST/sudo_fail" ] && exit 1
exit 0
EOF
cat > "$BIN/launchctl" <<'EOF'
#!/bin/sh
[ -f "$ST/notloaded" ] && exit 1
exit 0
EOF
cat > "$BIN/sysctl" <<'EOF'
#!/bin/sh
case "$2" in
  kern.bootsessionuuid) cat "$ST/boot_id" 2>/dev/null || echo BOOT-A ;;
  kern.boottime) printf '{ sec = %s, usec = 0 } Sun\n' "$(cat "$ST/boot_sec" 2>/dev/null || echo 100)" ;;
esac
EOF
# restart-resume.sh's factory and recovery-check.
cat > "$BIN/factory" <<'EOF'
#!/bin/sh
echo "factory $*" >> "$ST/ssh.log"
case "$1 $2" in
  "queue get") [ -f "$ST/factory_down" ] && exit 7; printf '{"global":"%s"}\n' "$(cat "$ST/queue_global" 2>/dev/null || echo drain)" ;;
  "queue set") [ -f "$ST/set_fail" ] && exit 1 ;;
esac
exit 0
EOF
cat > "$BIN/recovery" <<'EOF'
n=$(cat "$ST/rc_calls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$ST/rc_calls"
if [ -f "$ST/no_core" ]; then echo '{"measured":false,"why":"no core answers"}'; exit 1; fi
if [ "$n" -le "$(cat "$ST/rc_waiting_calls" 2>/dev/null || echo 0)" ]; then
  echo '{"resumable":2,"running":1,"waiting":1,"skipped":0,"terminals":[{"address":"t1","name":"lead-7-1","state":"waiting","verdict":"sent","reason":null}]}'
else
  echo '{"resumable":2,"running":2,"waiting":0,"skipped":0,"terminals":[]}'
fi
EOF
chmod +x "$BIN"/*
export SUDO_BIN="$BIN/sudo" LAUNCHCTL_BIN="$BIN/launchctl" SYSCTL_BIN="$BIN/sysctl"
[ -x "$SUDO_BIN" ] || { echo "no sudo stub: refusing to run"; exit 1; }

export SSH_BIN="$BIN/ssh" MACOS_UPDATE_BIN="$BIN/updater" BACKEND_FILE="$TMP/backend"
export OP_BIN="$BIN/op" MINI_REBOOT_BIN="$BIN/rebooter" REBOOT_POLL=0 REBOOT_DOWN_WAIT=1 REBOOT_UP_WAIT=1
export PLANNED_RESTART_GRACE=0 PLANNED_RESTART_POLL=0 PLANNED_RESTART_RECOVER_WAIT=2 PLANNED_RESTART_LOCK_WAIT=10
export YES=1
export PLANNED_RESTART_MARKER="$ST/marker"
unset DRY_RUN

reset() { rm -rf "$ST"; mkdir -p "$ST"; echo op > "$BACKEND_FILE"; : > "$ST/ssh.log"; }
OUT=""; RC=0
run() { RC=0; OUT=$(/bin/bash "$SRC" 2>&1 </dev/null) || RC=$?; }
log() { cat "$ST/ssh.log"; }
line_of() { grep -n -- "$1" "$ST/ssh.log" | head -1 | cut -d: -f1; }

echo "DRY_RUN"
reset; DRY_RUN=1 run
assert_eq "exit 0" "$RC" 0
for step in "0 preflight" "1 drain" "2 tell" "3 quiesce" "4 restart" "5 recover" "6 resume"; do
  assert_contains "prints step $step" "$OUT" "$step"
done
assert_contains "names the drain command" "$OUT" "factory queue set drain"
assert_contains "names the lock waits" "$OUT" "factory merge-lock --project <p> -- true"
assert_contains "names the recovery read" "$OUT" "make recovery-check ARGS=--json"
assert_contains "names the queue release" "$OUT" "factory queue set run"
assert_eq "touches nothing: no ssh call" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
reset; DRY_RUN=1 run
assert_eq "DRY_RUN runs even where the backend is not op" "$RC" 0
echo cache > "$BACKEND_FILE"; DRY_RUN=1 run
assert_eq "DRY_RUN does not need the MacBook" "$RC" 0

echo "full run"
reset; run
assert_eq "exit 0" "$RC" 0
assert_contains "done line" "$OUT" "planned restart done"
assert_contains "recovery line printed" "$OUT" "9 resumable, 9 running claude, 0 waiting, 0 skipped"
assert_contains "both non-idle leads get the note" "$(log)" "factory session note lead-1-1"
assert_contains "second lead too" "$(log)" "factory session note lead-2-1"
assert_not_contains "an idle lead gets none" "$(log)" "session note lead-3-1"
assert_not_contains "a worker gets none" "$(log)" "session note w-1"
assert_contains "every project's merge lock" "$(log)" "factory merge-lock --project alpha -- true"
assert_contains "every project's deploy lock" "$(log)" "factory deploy-lock --project beta -- true"
assert_contains "the applier runs with YES=1" "$(log)" "updater YES=1"
d=$(line_of "queue set drain"); n=$(line_of "session note"); l=$(line_of "merge-lock --project alpha"); u=$(line_of "updater"); r=$(line_of "recovery-check"); q=$(line_of "queue set run")
if [ -n "$d" ] && [ "$d" -lt "$n" ] && [ "$n" -lt "$l" ] && [ "$l" -lt "$u" ] && [ "$u" -lt "$r" ] && [ "$r" -lt "$q" ]; then
  ok "order: drain, notes, locks, restart, recover, run"; else bad "order wrong: $d $n $l $u $r $q"; fi

echo "session list"
reset; touch "$ST/sessions_fail"; run
assert_eq "unreadable session list: exit 1" "$RC" 1
assert_contains "says why" "$OUT" "could not read the session list"
assert_not_contains "no restart" "$(log)" "updater"
assert_contains "the queue goes back" "$(log)" "queue set run"
reset; touch "$ST/sessions_empty"; run
assert_eq "no answer at all: exit 1" "$RC" 1
assert_not_contains "no answer: no restart" "$(log)" "updater"
assert_contains "no answer: the queue goes back" "$(log)" "queue set run"
reset; touch "$ST/no_leads"; run
assert_eq "an empty list is valid: exit 0" "$RC" 0
assert_contains "says none told" "$OUT" "0 lead(s) told"

echo "signals in the grace time"
# signalled <signal> [<ssh.log line to wait for>]: run in an own process group, signal the whole group once that line is there.
signalled() {
  local at="${2:-session note lead-2-1}"
  PLANNED_RESTART_GRACE=60 /usr/bin/perl -e 'setpgrp(0, 0); $SIG{$_} = "DEFAULT" for qw(HUP INT TERM); exec @ARGV' \
    /bin/bash "$SRC" >"$ST/out" 2>&1 </dev/null &
  local pid=$! i=0
  while ! grep -q "$at" "$ST/ssh.log" && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 0.5
  kill "-$1" -- "-$pid"
  RC=0; wait "$pid" || RC=$?
  OUT=$(cat "$ST/out")
}
for sig in HUP INT TERM; do
  reset; signalled "$sig"
  assert_eq "$sig: exit 143" "$RC" 143
  assert_contains "$sig: the queue goes back" "$(log)" "queue set run"
  assert_not_contains "$sig: no restart" "$(log)" "updater"
done

echo "a cut drain"
reset; touch "$ST/drain_sleep"; signalled TERM "queue set drain"
assert_eq "signal during the drain: exit 143" "$RC" 143
assert_contains "signal during the drain: the queue goes back" "$(log)" "queue set run"
for code in 7 137 255; do
  reset; echo "$code" > "$ST/drain_rc"; run
  assert_eq "drain rc $code: exit 1" "$RC" 1
  assert_contains "drain rc $code: says the drain may be applied" "$OUT" "drain may have been applied"
  assert_contains "drain rc $code: the queue goes back" "$(log)" "queue set run"
  assert_not_contains "drain rc $code: no note" "$(log)" "session note"
done

echo "REASON=maintenance"
reset; DRY_RUN=1 REASON=maintenance run
assert_eq "exit 0" "$RC" 0
for step in "0 preflight" "1 drain" "2 tell" "3 quiesce" "4 snapshot" "4 reboot" "5 recover" "6 resume"; do
  assert_contains "prints step $step" "$OUT" "$step"
done
assert_contains "names the reboot applier" "$OUT" "rebooter"
assert_not_contains "no update is required" "$OUT" "a macOS update pending"
assert_eq "touches nothing: no ssh call" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
reset; touch "$ST/nopending"; REASON=maintenance run
assert_eq "no update pending, maintenance: exit 0" "$RC" 0
assert_contains "done line" "$OUT" "planned restart done"
assert_contains "the reboot applier runs with YES=1" "$(log)" "rebooter YES=1"
assert_not_contains "the macOS applier does not run" "$(log)" "updater"
assert_not_contains "no RecommendedUpdates read" "$(log)" "RecommendedUpdates"
assert_contains "the leads are told it is a maintenance reboot" "$(log)" 'maintenance\ reboot'
d=$(line_of "queue set drain"); n=$(line_of "session note"); l=$(line_of "merge-lock --project alpha"); u=$(line_of "rebooter"); r=$(line_of "recovery-check"); q=$(line_of "queue set run")
if [ -n "$d" ] && [ "$d" -lt "$n" ] && [ "$n" -lt "$l" ] && [ "$l" -lt "$u" ] && [ "$u" -lt "$r" ] && [ "$r" -lt "$q" ]; then
  ok "order: drain, notes, locks, reboot, recover, run"; else bad "order wrong: $d $n $l $u $r $q"; fi
reset; touch "$ST/prepare_busy"; REASON=maintenance run
assert_eq "a macOS prepare is busy: exit 1" "$RC" 1
assert_contains "says why" "$OUT" "busy: UpdateBrainService used CPU"
assert_not_contains "refused before draining" "$(log)" "queue set drain"
assert_not_contains "no reboot" "$(log)" "rebooter"
reset; touch "$ST/prepare_ssh_fail"; REASON=maintenance run
assert_eq "ssh fails on the prepare check: exit 1" "$RC" 1
assert_contains "says it cannot tell" "$OUT" "cannot tell whether a prepare is busy (rc=255)"
assert_not_contains "fails closed: no drain" "$(log)" "queue set drain"
assert_not_contains "fails closed: no drain" "$(log)" "queue set drain"
reset; touch "$ST/updater_fail"; REASON=maintenance run
assert_eq "reboot applier failed: exit 1" "$RC" 1
assert_contains "no reboot happened: the queue goes back" "$(log)" "queue set run"
reset; echo 75 > "$ST/updater_rc"; REASON=maintenance run
assert_not_contains "a shutdown that may still come keeps the drain" "$(log)" "queue set run"
reset; touch "$ST/lock_fail"; REASON=maintenance run
assert_eq "a lock that does not free: exit 1" "$RC" 1
assert_not_contains "no reboot with a window running" "$(log)" "rebooter"
assert_contains "failure before the reboot puts the queue back" "$(log)" "queue set run"
reset; REASON=bogus run
assert_eq "unknown REASON: exit 1" "$RC" 1
assert_contains "names the valid mode" "$OUT" "REASON=maintenance"
assert_eq "unknown REASON: no ssh at all" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0

echo "mini-reboot.sh"
REBOOT_SRC="$HERE/mini-reboot.sh"
run_reboot() { RC=0; OUT=$(/bin/bash "$REBOOT_SRC" 2>&1 </dev/null) || RC=$?; }
reset; run_reboot
assert_eq "exit 0" "$RC" 0
assert_contains "says it rebooted" "$OUT" "rebooted"
assert_contains "the resume snapshot runs" "$(log)" "resume-pre-reboot"
assert_contains "the shutdown is requested" "$(log)" "shutdown -r +0"
assert_eq "the password reaches the host over stdin" "$(cat "$ST/stdin")" "the-password"
assert_not_contains "the password is never an argument" "$(log)" "the-password"
s=$(line_of "resume-pre-reboot"); d=$(line_of "shutdown -r +0")
if [ -n "$s" ] && [ -n "$d" ] && [ "$s" -lt "$d" ]; then ok "order: snapshot, then shutdown"; else bad "order wrong: $s $d"; fi
reset; touch "$ST/nodown" "$ST/same_boot"; REBOOT_DOWN_WAIT=1 REBOOT_POLL=1 run_reboot
assert_eq "a host that never goes down: exit 75, the shutdown may still come" "$RC" 75
assert_contains "says so" "$OUT" "never went down"
reset; touch "$ST/same_boot"; run_reboot
assert_eq "boot time unchanged: exit 1" "$RC" 1
assert_contains "says it never rebooted" "$OUT" "it never rebooted"
reset; touch "$ST/prepare_busy"; run_reboot
assert_eq "a macOS prepare is busy: exit 1" "$RC" 1
assert_contains "busy is named" "$OUT" "busy: UpdateBrainService used CPU"
assert_not_contains "prepare busy: no shutdown" "$(log)" "shutdown -r +0"
reset; touch "$ST/prepare_ssh_fail"; run_reboot
assert_eq "ssh fails on the prepare check: exit 1" "$RC" 1
assert_not_contains "fails closed: no shutdown" "$(log)" "shutdown -r +0"
assert_not_contains "fails closed: no shutdown" "$(log)" "shutdown -r +0"
reset; touch "$ST/op_locked"; run_reboot
assert_eq "1Password locked: exit 1" "$RC" 1
assert_not_contains "locked: no shutdown" "$(log)" "shutdown -r +0"
reset; echo cache > "$BACKEND_FILE"; run_reboot
assert_eq "not the MacBook: exit 1" "$RC" 1
assert_eq "not the MacBook: no ssh at all" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
reset; unset YES; run_reboot
assert_eq "no TTY and no YES: refused" "$RC" 1
assert_not_contains "refused before the shutdown" "$(log)" "shutdown -r +0"
export YES=1

echo "recovery is awaited"
reset; echo 2 > "$ST/rc_waiting_calls"; PLANNED_RESTART_RECOVER_WAIT=60 run
assert_eq "waiting>0 twice, then 0: exit 0" "$RC" 0
assert_eq "recovery-check polled 3 times" "$(cat "$ST/rc_calls")" 3
reset; echo 99 > "$ST/rc_waiting_calls"; PLANNED_RESTART_POLL=1 PLANNED_RESTART_RECOVER_WAIT=1 run
assert_eq "waiting never reaches 0: exit 1" "$RC" 1
assert_contains "says why" "$OUT" "still does not read 0 waiting"
assert_not_contains "the queue is NOT set back to run" "$(log)" "queue set run"
assert_contains "and the output says it stays drained" "$OUT" "stays DRAINED until 20"
assert_contains "the drain ends by itself" "$(log)" "queue set drain --until 20"

echo "refusals and failures"
reset; touch "$ST/nopending"; run
assert_eq "nothing pending: exit 0" "$RC" 0
assert_contains "nothing pending says so" "$OUT" "no macOS update pending"
assert_not_contains "nothing pending never drains" "$(log)" "queue set drain"
reset; touch "$ST/drain_fail"; run
assert_eq "drain refused: exit 1" "$RC" 1
assert_contains "drain refusal named" "$OUT" "the factory refused"
assert_not_contains "no note after a refused drain" "$(log)" "session note"
assert_not_contains "no restart after a refused drain" "$(log)" "updater"
assert_not_contains "nothing was drained, so nothing is released" "$(log)" "queue set run"
reset; touch "$ST/lock_fail"; run
assert_eq "a lock that does not free: exit 1" "$RC" 1
assert_contains "names the project" "$OUT" "merge-lock of beta"
assert_not_contains "no restart with a window running" "$(log)" "updater"
assert_contains "failure before the restart puts the queue back" "$(log)" "queue set run"
reset; touch "$ST/nocapacity"; run
assert_eq "no project list: exit 1, no guess" "$RC" 1
assert_not_contains "no restart without the project list" "$(log)" "updater"

echo "the applier fails"
reset; touch "$ST/updater_fail"; run
assert_eq "installer failure, no reboot: exit 1" "$RC" 1
assert_contains "says nothing restarted" "$OUT" "did not restart and factory health is ok"
assert_contains "installer failure without a reboot undrains" "$(log)" "queue set run"
assert_not_contains "and does not claim a drain" "$OUT" "stays DRAINED"
kept() { # <label> <reason in the output>
  assert_eq "$1: exit 1" "$RC" 1
  assert_not_contains "$1: stays drained" "$(log)" "queue set run"
  assert_contains "$1: says why" "$OUT" "$2"
  assert_contains "$1: says until when" "$OUT" "stays DRAINED until 20"
  assert_contains "$1: the drain has an end" "$(log)" "queue set drain --until 20"
}
reset; touch "$ST/updater_fail" "$ST/updater_reboots"; run
kept "rebooted" "mini did restart"
reset; touch "$ST/updater_fail" "$ST/updater_blinds"; run
kept "unreadable host" "the boot time of mini cannot be read"
reset; touch "$ST/updater_fail" "$ST/unhealthy"; run
kept "factory not healthy" "factory health is not ok"
for code in 75 143; do
  reset; echo "$code" > "$ST/updater_rc"; run
  kept "applier rc $code" "a restart of mini may still come"
done
reset; touch "$ST/updater_fail"; echo '{"global":"drain","switches":{"queue":{"reason":"owner","until":null,"lapsed":false}}}' > "$ST/queue_json"; run
assert_not_contains "somebody else's drain is not set again" "$(log)" "queue set"
reset; echo '{"global":"drain","switches":{"queue":{"reason":"owner","until":null,"lapsed":false}}}' > "$ST/queue_json"; run
assert_eq "restart under somebody else's drain: exit 0" "$RC" 0
assert_not_contains "and it is left drained, untouched" "$(log)" "queue set"
reset; touch "$ST/updater_fail"; echo '{"global":"drain","switches":{"queue":{"reason":"planned restart from the MacBook","lapsed":false}}}' > "$ST/queue_json"; run
assert_contains "a drain left by an earlier run is taken over and released" "$(log)" "queue set run"
reset; echo $$ > "$ST/marker.lock-BOOT-A"; run # a live pid: this suite's own
assert_eq "a second MacBook run while one is live: exit 1" "$RC" 1
assert_not_contains "the second run touches no queue" "$(log)" "queue set"
reset; touch "$ST/updater_fail"; echo '{"global":"drain","switches":{"queue":{"reason":"planned restart on the mini","lapsed":false}}}' > "$ST/queue_json"; run
assert_eq "a drain of a run on the mini may be live: exit 1" "$RC" 1
assert_contains "names the other run" "$OUT" "planned restart on the mini"
assert_not_contains "nothing drained or released" "$(log)" "queue set"
assert_not_contains "no lead told" "$(log)" "session note"
assert_not_contains "no restart" "$(log)" "updater"
reset; echo '{"global":"drain","switches":{"queue":{"reason":"planned restart on the mini","lapsed":true}}}' > "$ST/queue_json"; run
assert_eq "a lapsed drain of the mini's run does not refuse" "$RC" 0
reset; touch "$ST/queue_forbidden"; run
assert_eq "unreadable queue state: exit 1" "$RC" 1
assert_not_contains "unreadable queue state: nothing drained" "$(log)" "queue set"
reset; echo cache > "$BACKEND_FILE"; run
assert_eq "not the MacBook: exit 1" "$RC" 1
assert_eq "not the MacBook: no ssh at all" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
reset; unset YES; run
assert_eq "no TTY and no YES: refused" "$RC" 1
assert_contains "says so" "$OUT" "re-run with YES=1"
assert_not_contains "refused before draining" "$(log)" "queue set drain"
export YES=1

# --- on the mini --------------------------------------------------------------
export LOCAL_SH_BIN="$BIN/localsh"
export SSH_BIN="$BIN/no-ssh"
mini_reset() { reset; echo cache > "$BACKEND_FILE"; }
mrun() { REASON=maintenance run; }
marker() { cat "$ST/marker" 2>/dev/null; }
absent() { if [ ! -e "$2" ]; then ok "$1"; else bad "$1 — $2 exists"; fi; }

echo "on the mini: DRY_RUN"
mini_reset; DRY_RUN=1 mrun
assert_eq "exit 0" "$RC" 0
for step in "0 preflight" "1 drain" "2 tell" "3 quiesce" "4 snapshot" "4 marker" "4 reboot" "5 recover" "6 resume"; do
  assert_contains "prints step $step" "$OUT" "$step"
done
assert_contains "names the passwordless reboot" "$OUT" "sudo -n /sbin/shutdown -r +0"
assert_contains "names the after-boot job" "$OUT" "com.jkrumm.restart-resume"
assert_eq "runs nothing" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
absent "writes no marker" "$ST/marker"

echo "on the mini: full run"
mini_reset; mrun
assert_eq "exit 0" "$RC" 0
absent "no ssh on the mini" "$ST/real_ssh_used"
d=$(line_of "queue set drain"); n=$(line_of "session note"); l=$(line_of "merge-lock --project alpha"); s=$(line_of "resume-pre-reboot"); u=$(line_of "^sudo -n /sbin/shutdown -r +0")
if [ -n "$d" ] && [ -n "$u" ] && [ "$d" -lt "$n" ] && [ "$n" -lt "$l" ] && [ "$l" -lt "$s" ] && [ "$s" -lt "$u" ]; then
  ok "order: drain, notes, locks, snapshot, reboot"; else bad "order wrong: $d $n $l $s $u"; fi
assert_contains "marker: reason" "$(marker)" "reason=maintenance"
assert_contains "marker: queue state found" "$(marker)" "queue=run"
assert_contains "marker: boot id" "$(marker)" "boot=BOOT-A"
assert_contains "marker: time" "$(marker)" "at=20"
assert_not_contains "the queue is not released before the reboot" "$(log)" "queue set run"

echo "on the mini: refusals change nothing"
mini_reset; touch "$ST/nogrant"; mrun
assert_eq "no grant: exit 1" "$RC" 1
assert_contains "says the list is missing" "$OUT" "passwordless root list is missing"
assert_eq "no grant: nothing ran" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
absent "no grant: no marker" "$ST/marker"
mini_reset; touch "$ST/notloaded"; mrun
assert_eq "job not loaded: exit 1" "$RC" 1
assert_contains "says how to load it" "$OUT" "make restart-resume-setup"
assert_not_contains "job not loaded: no drain" "$(log)" "queue set drain"
mini_reset; printf 'queue=run\n' > "$ST/marker"; mrun
assert_eq "unfinished marker: exit 1" "$RC" 1
assert_eq "unfinished marker: left as it was" "$(marker)" "queue=run"
assert_not_contains "unfinished marker: no drain" "$(log)" "queue set drain"
mini_reset; echo $$ > "$ST/marker.lock-BOOT-A"; mrun # a live pid: this suite's own
assert_eq "another run holds the lock: exit 1" "$RC" 1
assert_contains "says so" "$OUT" "another planned restart is running"
assert_not_contains "locked: no drain" "$(log)" "queue set drain"
assert_eq "locked: the other run's lock stays" "$(cat "$ST/marker.lock-BOOT-A")" "$$"
mini_reset; echo $$ > "$ST/marker.lock-BOOT-OLD"; mrun
assert_eq "a lock of an earlier boot does not count" "$RC" 0
absent "a finished run releases its lock" "$ST/marker.lock-BOOT-A"
mini_reset; touch "$ST/lock_fail"; mrun
absent "a failed run releases its lock" "$ST/marker.lock-BOOT-A"
mini_reset; touch "$ST/queue_forbidden"; mrun
assert_eq "may not read the queue: exit 1" "$RC" 1
assert_contains "says why" "$OUT" "cannot read the queue state"
assert_not_contains "may not read the queue: no drain" "$(log)" "queue set drain"
mini_reset; run # REASON unset: the macOS update
assert_eq "update on the mini: refused" "$RC" 1
assert_contains "update stays the MacBook's" "$OUT" "run this from the MacBook"

mini_reset; echo '{"global":"drain","switches":{"queue":{"reason":"planned restart from the MacBook","lapsed":false}}}' > "$ST/queue_json"; mrun
assert_eq "a drain of a MacBook run may be live: exit 1" "$RC" 1
assert_contains "names the other run" "$OUT" "planned restart from the MacBook"
assert_not_contains "nothing drained or released" "$(log)" "queue set"
assert_not_contains "no lead told" "$(log)" "session note"
assert_not_contains "no reboot" "$(log)" "sudo -n"
absent "no marker" "$ST/marker"

echo "on the mini: failures before the reboot"
mini_reset; echo pace > "$ST/queue_global"; touch "$ST/lock_fail"; mrun
assert_eq "lock does not free: exit 1" "$RC" 1
assert_contains "the queue goes back to the state found" "$(log)" "queue set pace"
assert_not_contains "no reboot" "$(log)" "sudo -n"
absent "no marker" "$ST/marker"
mini_reset; touch "$ST/sudo_fail"; mrun
assert_eq "sudo refuses: exit 1" "$RC" 1
assert_contains "the queue goes back" "$(log)" "queue set run"
absent "the marker is removed" "$ST/marker"
# The guard itself, behind a refused drain so that a broken guard still cannot reach the reboot.
mini_reset; touch "$ST/drain_fail"; SUDO_BIN="" mrun
assert_eq "test override without a sudo stub: exit 1" "$RC" 1
assert_contains "says why" "$OUT" "refusing to reach the real sudo"

echo "restart-resume.sh"
JOB="$HERE/restart-resume.sh"
export FACTORY_BIN="$BIN/factory" RECOVERY_CHECK_BIN="$BIN/recovery" RESTART_RESUME_POLL=0 RESTART_RESUME_WAIT=1 RESTART_RESUME_MIN_UP=600
job() { RC=0; OUT=$(/bin/bash "$JOB" 2>&1 </dev/null) || RC=$?; }
# put_marker <queue found> [age in s]; the host then reports another boot unless boot_id says BOOT-A
put_marker() { printf 'at=2026-01-01T00:00:00Z\nepoch=%s\nboot=BOOT-A\nreason=maintenance\nqueue=%s\n' "$(( $(date +%s) - ${2:-60} ))" "$1" > "$ST/marker"; }
booted() { reset; put_marker "${1:-run}"; echo BOOT-B > "$ST/boot_id"; }

reset; job
assert_eq "no marker: exit 0" "$RC" 0
assert_eq "no marker: asks nothing" "$(wc -l < "$ST/ssh.log" | tr -d ' ')" 0
booted; RESTART_RESUME_WAIT=0 job
assert_eq "clean recovery: exit 0, the confirming read even past the deadline" "$RC" 0
assert_contains "sets the queue back" "$(log)" "factory queue set run"
absent "removes the marker" "$ST/marker"
assert_eq "clean is read twice" "$(cat "$ST/rc_calls")" 2
booted pace; echo 2 > "$ST/rc_waiting_calls"; RESTART_RESUME_WAIT=60 job
assert_eq "waiting, then clean: exit 0" "$RC" 0
assert_contains "back to the state found" "$(log)" "factory queue set pace"
booted drain; job
assert_not_contains "a drain found at the start is not set again" "$(log)" "queue set"
absent "and the marker goes" "$ST/marker"
booted; echo 999999 > "$ST/rc_waiting_calls"; job
assert_eq "unclean: exit 1" "$RC" 1
assert_contains "names what waits" "$OUT" "lead-7-1"
assert_not_contains "unclean: the queue stays drained" "$(log)" "queue set"
assert_contains "unclean: the marker stays" "$(marker)" "queue=run"
booted; touch "$ST/no_core"; job
assert_eq "no core: exit 1" "$RC" 1
assert_contains "says why" "$OUT" "no core answers"
assert_not_contains "no core: the queue stays drained" "$(log)" "queue set"
booted; date +%s > "$ST/boot_sec"; job
assert_eq "just booted, nothing waiting yet: exit 1" "$RC" 1
assert_not_contains "too early: the queue stays drained" "$(log)" "queue set"
booted; touch "$ST/factory_down"; job
assert_eq "factory down: exit 1" "$RC" 1
assert_contains "factory down: the marker stays" "$(marker)" "queue=run"
booted; touch "$ST/set_fail"; job
assert_eq "queue set fails: exit 1" "$RC" 1
assert_contains "set fails: the marker stays" "$(marker)" "queue=run"
booted; echo run > "$ST/queue_global"; job
assert_eq "released by hand: exit 0" "$RC" 0
assert_not_contains "released by hand: touches nothing" "$(log)" "queue set"
absent "released by hand: marker removed" "$ST/marker"
reset; put_marker run 60; job
assert_eq "same boot, just asked: exit 0" "$RC" 0
assert_not_contains "same boot: the queue stays drained" "$(log)" "queue set"
assert_contains "same boot: the marker stays" "$(marker)" "queue=run"
reset; put_marker run 7200; job
assert_eq "the reboot never happened: exit 1" "$RC" 1
assert_contains "queue back to the state found" "$(log)" "factory queue set run"
absent "marker removed" "$ST/marker"
reset; printf 'garbage\n' > "$ST/marker"; job
assert_eq "unreadable marker: exit 1" "$RC" 1
assert_not_contains "unreadable marker: no queue change" "$(log)" "queue set"

# The busy check itself (lib/update-prepare.sh): the real snippet runs under /bin/sh against a stub ps that answers
# the first and second sample from files, and a stub sleep. ssh is not involved.
PSB="$TMP/psbin"; mkdir -p "$PSB"
cat > "$PSB/ps" <<'EOF'
#!/bin/sh
n=$(cat "$ST/ps_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$ST/ps_n"
[ -f "$ST/ps_fail" ] && exit 1
if [ "$n" -eq 1 ]; then cat "$ST/ps1"; else cat "$ST/ps2"; fi
EOF
printf '#!/bin/sh\nexit 0\n' > "$PSB/sleep"
chmod +x "$PSB/ps" "$PSB/sleep"
# A working ps lists the whole host: 12 unrelated processes make the base, so every sample clears the 10-line guard.
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do printf '%6d 01-02:00:00 0:00.10 /usr/libexec/host-daemon-%s\n' "$((100 + i))" "$i"; done > "$TMP/base"
UBS='  4242 14-06:12:33 0:00.10 /usr/libexec/UpdateBrainService'
{ cat "$TMP/base"; printf '%s\n' "$UBS"; } > "$TMP/idle1"
{ cat "$TMP/base"; printf '%s\n' '  4242 14-06:12:33 0:03.20 /usr/libexec/UpdateBrainService'; } > "$TMP/busy2"
{ cat "$TMP/base"; printf '%s\n' "$UBS" '    77 00:01 0:09.00 /usr/sbin/cfprefsd'; } > "$TMP/decoy2"
{ cat "$TMP/base"; printf '%s\n' '  4243 04:30 0:00.02 /usr/libexec/UpdateBrainService'; } > "$TMP/young"
printf '%s\n' "$UBS" > "$TMP/few"
: > "$TMP/empty"
# prepare_check <ps sample 1> <ps sample 2>: sets PREP_RC and PREP_OUT from update_prepare_check.
prepare_check() {
  cp "$1" "$ST/ps1"; cp "$2" "$ST/ps2"; rm -f "$ST/ps_n"
  PREP_RC=0
  PREP_OUT="$( (. "$HERE/lib/update-prepare.sh"; run_sh() { PATH="$PSB:$PATH" /bin/sh -c "$1"; }; update_prepare_check run_sh) )" || PREP_RC=$?
}
prepare_check "$TMP/idle1" "$TMP/idle1"
assert_eq "idle resident UpdateBrainService: rc 0 (idle)" "$PREP_RC" 0
assert_eq "idle resident UpdateBrainService: verdict idle" "$PREP_OUT" idle
prepare_check "$TMP/idle1" "$TMP/decoy2"
assert_eq "other processes' CPU does not count: rc 0" "$PREP_RC" 0
prepare_check "$TMP/idle1" "$TMP/busy2"
assert_eq "CPU time rose across the sample: rc 1 (busy)" "$PREP_RC" 1
assert_contains "CPU rise names the process" "$PREP_OUT" "busy: UpdateBrainService used CPU in the last 10 s"
prepare_check "$TMP/young" "$TMP/young"
assert_eq "young process (4 min): rc 1 (busy)" "$PREP_RC" 1
assert_contains "young process names its age" "$PREP_OUT" "busy: UpdateBrainService started 4 min ago"
prepare_check "$TMP/base" "$TMP/base"
assert_eq "full listing without UpdateBrainService: rc 0 (idle, positive control)" "$PREP_RC" 0
assert_eq "full listing without UpdateBrainService: verdict idle" "$PREP_OUT" idle
prepare_check "$TMP/empty" "$TMP/empty"
assert_eq "ps prints nothing: rc 2 (cannot tell)" "$PREP_RC" 2
assert_contains "empty ps says cannot tell" "$PREP_OUT" "cannot tell whether a prepare is busy (rc=2)"
prepare_check "$TMP/idle1" "$TMP/few"
assert_eq "ps prints few lines on the second sample: rc 2 (cannot tell)" "$PREP_RC" 2
prepare_check "$TMP/few" "$TMP/idle1"
assert_eq "ps prints few lines on the first sample: rc 2 (cannot tell)" "$PREP_RC" 2
PREP_RC=0
PREP_OUT="$( (. "$HERE/lib/update-prepare.sh"; stray() { echo 'something else went wrong'; return 1; }; update_prepare_check stray) )" || PREP_RC=$?
assert_eq "runner exits 1 without the idle line: rc 2 (cannot tell)" "$PREP_RC" 2
assert_contains "stray exit 1 says cannot tell" "$PREP_OUT" "cannot tell whether a prepare is busy (rc=1)"
touch "$ST/ps_fail"; prepare_check "$TMP/idle1" "$TMP/idle1"; rm -f "$ST/ps_fail"
assert_eq "ps fails on the host: rc 2 (cannot tell)" "$PREP_RC" 2
assert_contains "ps failure says cannot tell" "$PREP_OUT" "cannot tell whether a prepare is busy (rc=2)"

echo
if [ "$fails" -eq 0 ]; then echo "planned-restart: all passed"; else echo "planned-restart: $fails failed"; exit 1; fi
