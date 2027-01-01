#!/usr/bin/env bash
# planned-restart.sh — restart the mini in a window, without stranding the leads: for a pending macOS update, or (REASON=maintenance) a plain reboot.
#
#   make planned-restart                      MacBook, TTY or YES=1 (it reboots the host every agent runs on)
#   REASON=maintenance make planned-restart   a plain reboot, no macOS update pending (after brew/cask/Safari/Tailscale upgrades);
#                                             from the MacBook, or ON THE MINI itself (see "On the mini" below)
#   DRY_RUN=1 make planned-restart            prints every step with its command and runs NOTHING (no ssh, no factory call)
#
# WHY. 2026-11-15 01:09 softwareupdated ran its "tonight" install and restarted the mini at 01:11 with 12 leads
# working; the host was back at 01:23, 11 sessions stayed down for seven hours and seven Issues were stranded.
# Automatic install is now off (drift-check asserts it), so every macOS update needs a restart, and this is it:
#
#   1 drain     factory queue set drain          no new Issue is admitted. Refused = stop: an unannounced restart IS the incident.
#   2 tell      factory session note <lead> ...  every non-idle lead hears the time and what to do (commit, push, no new merge/deploy)
#   3 quiesce   factory merge-lock / deploy-lock <project> -- true, per project: returns once the running window ended
#   4 restart   mini-macos-update.sh (YES=1)     the existing applier: pins the label, snapshots the resume labels, waits down and up,
#                                                asserts the version moved. Its header owns the "do not force a reboot" lesson.
#               REASON=maintenance: mini-reboot.sh (YES=1) instead: the same snapshot, an op-fed `sudo -S shutdown -r +0`,
#                                                waits down and up, asserts the boot time moved. Steps 1-3 and 5-6 are unchanged;
#                                                step 0 no longer needs a pending update.
#   5 recover   make recovery-check              polls until 0 waiting (hc-resume is paced, minutes)
#   6 resume    factory queue set run            only after a clean recovery; an unclean one leaves the queue drained and says so
#
# On the mini (backend cache, REASON=maintenance only): the same steps 1-3, run here. Step 4 snapshots the resume labels,
# writes a marker (lib/restart-marker.sh: time, reason, queue state found) and runs `sudo -n /sbin/shutdown -r +0` off the
# passwordless root list (make sudoers-install). This script dies with the host, so steps 5 and 6 are restart-resume.sh,
# run after boot by com.jkrumm.restart-resume. Preflight refuses, changing nothing: no grant, job not loaded, an
# unfinished marker, or a session that may not read the queue (a factory lead's token). A failure before the reboot puts
# the queue back to the state found.
#
# Every drain this sets ends by itself after PLANNED_RESTART_DRAIN_S, so no failure leaves the queue held for good. A
# drain somebody else set is left as it is, never given an end and never released.
# A failure before step 4 starts puts the queue back to run (nothing happened). In step 4 the queue is put back only
# when the applier failed and nothing happened: no restart can still come (rc 75 or a signal says one can), the boot
# time is the same and factory health is ok. Anything else, an unreadable host included, stays drained: a half-restarted
# host with leads running into it is worse than a drained queue.
#
# Overrides (tests): SSH_BIN, MACOS_UPDATE_BIN, MINI_REBOOT_BIN, MINI_HOST, PLANNED_RESTART_{GRACE,LOCK_WAIT,RECOVER_WAIT,POLL,DRAIN_S}, BACKEND_FILE.
# On the mini: LOCAL_SH_BIN, SUDO_BIN, LAUNCHCTL_BIN, PLANNED_RESTART_MARKER, SYSCTL_BIN.
# bash 3.2 (the MacBook's /bin/bash).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="${MINI_HOST:-mini}"
SSH_BIN="${SSH_BIN:-ssh}"
UPDATER="${MACOS_UPDATE_BIN:-$HERE/mini-macos-update.sh}"
REBOOTER="${MINI_REBOOT_BIN:-$HERE/mini-reboot.sh}"
DRY_RUN="${DRY_RUN:-0}"
REASON="${REASON:-update}"
GRACE="${PLANNED_RESTART_GRACE:-300}"                 # s the leads get to wrap up after the note
LOCK_WAIT="${PLANNED_RESTART_LOCK_WAIT:-5400}"        # s per lock, the merge lock's own cap
RECOVER_WAIT="${PLANNED_RESTART_RECOVER_WAIT:-2700}"  # s for hc-resume to bring every terminal back
POLL="${PLANNED_RESTART_POLL:-30}"
DRAIN_S="${PLANNED_RESTART_DRAIN_S:-21600}"            # s until the drain ends by itself: the safety net
BACKEND_FILE="${BACKEND_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend}"
SU_DOMAIN=/Library/Preferences/com.apple.SoftwareUpdate
# Expands on the mini: a non-interactive ssh has neither ~/.local/bin (factory) nor brew on its PATH.
MINI_PATH='PATH=$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin'

say() { echo "  $*"; }
die() { echo "✗ $*" >&2; exit 1; }
case "$REASON" in
  update) APPLIER="$UPDATER"; WHAT="macOS update" ;;
  maintenance) APPLIER="$REBOOTER"; WHAT="maintenance reboot" ;;
  *) die "unknown REASON '$REASON': use REASON=maintenance for a plain reboot, or leave it unset for a pending macOS update" ;;
esac
backend="$( [ -f "$BACKEND_FILE" ] && cat "$BACKEND_FILE" || echo op )"
ON_MINI=0
[ "$backend" = cache ] && [ "$REASON" = maintenance ] && ON_MINI=1
RESTORE_STATE=run # what a failure before the reboot sets the queue to; the state found
# Also how a later run knows its own drain, and the other side's: the lock below only keeps runs on one machine apart,
# so the other side's drain may be a live run's and step 0 refuses.
DRAIN_REASON="planned restart from the MacBook"
OTHER_REASON="planned restart on the mini"
if [ "$ON_MINI" = 1 ]; then
  DRAIN_REASON="planned restart on the mini"
  OTHER_REASON="planned restart from the MacBook"
fi
SUDO="${SUDO_BIN:-/usr/bin/sudo}"
RESUME_LABEL=com.jkrumm.restart-resume
# shellcheck source=lib/restart-marker.sh
. "$HERE/lib/restart-marker.sh"
if [ "$ON_MINI" = 1 ]; then
  # A test seam with the real sudo would reboot the machine the test runs on: the grant needs no password.
  if [ -n "${LOCAL_SH_BIN:-}${PLANNED_RESTART_MARKER:-}" ] && [ -z "${SUDO_BIN:-}" ]; then
    die "a test override is set without SUDO_BIN: refusing to reach the real sudo"
  fi
  HOST="this mini"
  SSH_BIN="${LOCAL_SH_BIN:-$HERE/lib/local-sh.sh}"
  # shellcheck source=lib/sudo-listed.sh
  . "$HERE/lib/sudo-listed.sh"
  # shellcheck source=lib/resume-snapshot.sh
  . "$HERE/lib/resume-snapshot.sh"
fi
mini() { "$SSH_BIN" -o ConnectTimeout=6 -o BatchMode=yes "$HOST" "$MINI_PATH; $*"; }
# shellcheck source=lib/update-prepare.sh
. "$HERE/lib/update-prepare.sh"

NOTE_TEXT="Planned restart of the mini ($WHAT) in about $((GRACE / 60)) min. The queue is draining: start no merge window and no deploy. Commit and push your branch and report or ship what is done; whatever is not done waits. Your terminal is resumed by hc-resume afterwards: re-read git, the pull request and production before you repeat anything."

STEP_DRAIN="factory queue set drain --until <now + $((DRAIN_S / 3600))h> --reason '$DRAIN_REASON'"
STEP_LIST='factory read sessions --live --format json    (told: every lead not idle)'
STEP_NOTE='factory session note <lead> "<restart notice>"   (each non-idle lead)'
STEP_LOCKS='factory merge-lock --project <p> -- true ; factory deploy-lock --project <p> -- true   (every project of the queue)'
STEP_RESTART="YES=1 $APPLIER"
STEP_RECOVER='make recovery-check ARGS=--json   (until waiting = 0)'
STEP_RUN='factory queue set run'

if [ "$DRY_RUN" = 1 ]; then
  echo "planned-restart (DRY_RUN=1: nothing below is run)"
  if [ "$ON_MINI" = 1 ]; then
    say "0 preflight   on this mini: sudo runs /sbin/shutdown -r +0 without a password; $RESUME_LABEL loaded; no unfinished marker; queue state readable and not drained by a MacBook run; no macOS update prepare busy"
  elif [ "$REASON" = maintenance ]; then
    say "0 preflight   backend must be op (MacBook); $HOST reachable; queue not drained by a run on the mini; no macOS update needed (REASON=maintenance)"
  else
    say "0 preflight   backend must be op (MacBook); $HOST reachable; queue not drained by a run on the mini; a macOS update pending ($SU_DOMAIN RecommendedUpdates)"
  fi
  say "1 drain       on $HOST: $STEP_DRAIN   (refused = stop)"
  say "2 tell        on $HOST: $STEP_LIST"
  say "              on $HOST: $STEP_NOTE"
  say "              note: $NOTE_TEXT"
  say "              then ${GRACE}s for the leads to wrap up"
  say "3 quiesce     on $HOST: $STEP_LOCKS   (${LOCK_WAIT}s per lock)"
  if [ "$ON_MINI" = 1 ]; then
    say "4 snapshot    resume labels of every Claude terminal to ~/Library/Logs/herdr-core-resume-pre-reboot-<stamp>.tsv (lib/resume-snapshot.sh)"
    say "4 marker      write $RESTART_MARKER (time, reason, queue state found)"
    say "4 reboot      sudo -n /sbin/shutdown -r +0   (this script ends with the host)"
    say "5 recover     after boot, $RESUME_LABEL (jobrun): $STEP_RECOVER"
    say "6 resume      after boot, the same job: factory queue set <state found>, marker removed (only after 0 waiting)"
    say "failure before the reboot: the queue is set back to the state found; after it, it stays drained until the recovery is clean"
    exit 0
  elif [ "$REASON" = maintenance ]; then
    say "4 snapshot    on $HOST: resume labels of every Claude terminal to ~/Library/Logs/herdr-core-resume-pre-reboot-<stamp>.tsv (lib/resume-snapshot.sh)"
    say "4 reboot      here: $STEP_RESTART   (op-fed sudo -S shutdown -r +0, waits down and up, boot time must move)"
  else
    say "4 restart     here: $STEP_RESTART"
  fi
  say "5 recover     on $HOST: $STEP_RECOVER   (up to ${RECOVER_WAIT}s, every ${POLL}s)"
  say "6 resume      on $HOST: $STEP_RUN   (only after step 5 read 0 waiting)"
  say "failure before step 4: the queue is set back to run; in step 4 only when the host did not restart and none can still come; else it stays drained until its end time"
  exit 0
fi

DRAINED=0
RESTARTING=0
UNTIL=""
# The boot time of the host, empty or rc != 0 when it cannot be read. /usr/sbin is not on MINI_PATH.
host_boot() { mini "/usr/sbin/sysctl -n kern.boottime" 2>/dev/null | sed -n 's/^{ *sec *= *\([0-9][0-9]*\).*/\1/p'; }
undrain() {
  local cmd="factory queue set $RESTORE_STATE"
  mini "$cmd" >/dev/null 2>&1 || { echo "✗ could not set the queue back to $RESTORE_STATE: run '$cmd' on $HOST" >&2; return 1; }
  DRAINED=0
  say "queue: $RESTORE_STATE"
}
LOCK="" # held from preflight to exit, so two runs on one machine never share a drain
on_exit() {
  local rc=$?
  # A closed terminal or a second signal must not end the trap before the queue is restored.
  set +e
  trap '' PIPE HUP INT TERM
  if [ "$rc" -eq 0 ]; then
    :
  elif [ "$DRAINED" = 1 ] && [ "$RESTARTING" = 0 ]; then
    say "failed before the restart started: putting the queue back"
    undrain || true
  elif [ "$DRAINED" = 1 ]; then
    echo "✗ the queue stays DRAINED until $UNTIL, then it runs by itself (the restart started, so $HOST is not known to be healthy)." >&2
    echo "  Read: make recovery-check (on $HOST). When the leads are back: $STEP_RUN (on $HOST)" >&2
  fi
  # Last: a second run that takes the lock before the queue is settled would record the drain as the state found.
  [ -z "$LOCK" ] || rm -f "$LOCK"
}
trap on_exit EXIT
# A killed run (a tool call's timeout, a closed terminal) must read as a failure, so on_exit puts the queue back.
trap 'exit 143' HUP INT TERM

# Named after the boot: a run killed by a power loss leaves its file, and its pid may be somebody else's after the boot.
take_lock() {
  local lock
  lock="$RESTART_MARKER.lock-$(boot_id)" || die "cannot read the boot id. Nothing changed"
  /usr/bin/shlock -f "$lock" -p $$ || die "another planned restart is running (pid $(cat "$lock" 2>/dev/null), $lock). Nothing changed"
  LOCK="$lock"
}

# --- 0 preflight -------------------------------------------------------------
if [ "$ON_MINI" = 1 ]; then
  sudo_listed /sbin/shutdown -r +0 || die "the passwordless root list is missing: sudo does not run '/sbin/shutdown -r +0' without a password here (the owner installs it: make sudoers-install). Nothing changed"
  mkdir -p "$(dirname "$RESTART_MARKER")" || die "cannot create $(dirname "$RESTART_MARKER"). Nothing changed"
  take_lock
  [ ! -e "$RESTART_MARKER" ] || die "an earlier restart is not finished ($RESTART_MARKER): read make recovery-check and ~/Library/Logs/restart-resume.log. Nothing changed"
  "${LAUNCHCTL_BIN:-/bin/launchctl}" print "gui/$(id -u)/$RESUME_LABEL" >/dev/null 2>&1 \
    || die "$RESUME_LABEL is not loaded, so nothing would resume the queue after the boot: make restart-resume-setup. Nothing changed"
else
  [ "$backend" = "op" ] || die "backend is '$backend': run this from the MacBook (the applier needs biometric 1Password)"
  [ -f "$APPLIER" ] || die "applier not found: $APPLIER"
  mini true >/dev/null 2>&1 || die "$HOST is not reachable over ssh"
  mkdir -p "$(dirname "$RESTART_MARKER")" || die "cannot create $(dirname "$RESTART_MARKER"). Nothing changed"
  take_lock
fi
# A drain that ran out, or one an earlier run of this left behind, counts as run.
RESTORE_STATE="$(mini "factory queue get --format json" 2>/dev/null | jq -r --arg ours "$DRAIN_REASON" --arg theirs "$OTHER_REASON" '
  if .switches.queue.lapsed == true then "run"
  elif .global == "drain" and .switches.queue.reason == $theirs then "theirs"
  elif .global == "drain" and .switches.queue.reason == $ours then "run"
  else .global // empty end' 2>/dev/null)" || RESTORE_STATE=""
case "$RESTORE_STATE" in
  run|pace|drain) ;;
  theirs) die "the queue is drained for a '$OTHER_REASON', which may still be running. Nothing changed. Wait for it to end; if that run is dead, release its drain on the mini: factory queue set run" ;;
  *) die "cannot read the queue state of $HOST (a factory lead's token may not; start this from a session that may set the queue). Nothing changed" ;;
esac
if [ "$REASON" = maintenance ]; then
  # A pending update is fine (it stays pending); a BUSY prepare is not: a forced reboot aborts it and boots the old OS.
  # Busy means CPU use or a young process (lib/update-prepare.sh). Only "idle" passes: an ssh failure is not evidence of idle.
  rc=0
  verdict="$(update_prepare_check mini)" || rc=$?
  [ "$rc" -eq 0 ] || die "$HOST: $verdict. A forced reboot during a macOS update prepare aborts it and boots the old OS"
  say "maintenance reboot: no macOS update required (no prepare busy)"
else
  pending="$(mini "defaults read $SU_DOMAIN RecommendedUpdates 2>/dev/null || true" | sed -n 's/.*"Display Name" = "\(.*\)";/\1/p' | tr '\n' ',' | sed 's/,$//')"
  [ -n "$pending" ] || { say "no macOS update pending: nothing to restart for (REASON=maintenance reboots anyway)"; exit 0; }
  say "pending: $pending"
fi

if [ "${YES:-0}" != 1 ]; then
  [ -t 0 ] || die "refusing to restart $HOST unattended: re-run with YES=1"
  printf "  This drains the factory queue and restarts %s. Type 'yes' to continue: " "$HOST"
  read -r reply
  [ "$reply" = yes ] || die "aborted"
fi

# --- 1 drain -----------------------------------------------------------------
say "1 drain the queue"
if [ "$RESTORE_STATE" = drain ]; then
  say "· already drained by somebody else: left as it is, and not released afterwards"
else
  UNTIL="$(jq -nr --argjson s "$DRAIN_S" 'now + $s | floor | todate')" || die "cannot compute the end of the drain. Nothing changed"
  # Set before the call: a signal or a lost connection can end it after the factory took the drain.
  DRAINED=1
  rc=0
  mini "factory queue set drain --until $UNTIL --reason '$DRAIN_REASON'" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    # 7: no answer to the factory CLI. Above 128: the call was killed by a signal. 255: ssh lost the connection.
    if [ "$rc" -eq 7 ] || [ "$rc" -gt 128 ]; then
      die "the connection was lost during '$STEP_DRAIN' (rc=$rc): the drain may have been applied"
    fi
    DRAINED=0
    die "the factory refused '$STEP_DRAIN': an unannounced restart is the incident this exists to prevent"
  fi
  say "· drained until $UNTIL"
fi

# --- 2 tell the leads --------------------------------------------------------
say "2 tell the leads"
# No remote pipe into jq: it would exit 0 after a failed factory call.
sessions="$(mini "factory read sessions --live --format json" 2>/dev/null)" \
  || die "could not read the session list from the factory: no lead could be told"
# -e with the type test: jq exits 0 on empty input, which is no empty list.
printf '%s' "$sessions" | jq -e '.sessions | type == "array"' >/dev/null 2>&1 \
  || die "the factory's session list is not readable: no lead could be told"
leads="$(printf '%s' "$sessions" | jq -r '.sessions[] | select(.role == "lead" and .state != "idle") | .id')" \
  || die "the factory's session list is not readable: no lead could be told"
n=0
for lead in $leads; do
  if mini "factory session note $lead $(printf '%q' "$NOTE_TEXT")" >/dev/null 2>&1; then n=$((n + 1)); else say "· note to $lead failed"; fi
done
say "· $n lead(s) told; ${GRACE}s to wrap up"
sleep "$GRACE"

# --- 3 quiesce ---------------------------------------------------------------
say "3 wait for merge windows and deploys to end"
projects="$(mini "factory capacity get | jq -r '.queue.projects | keys[]'" 2>/dev/null)" || die "could not read the project list from the factory"
[ -n "$projects" ] || die "the factory returned no projects: refusing to guess that nothing is merging"
for p in $projects; do
  for lock in merge-lock deploy-lock; do
    rc=0
    /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' "$LOCK_WAIT" \
      "$SSH_BIN" -o ConnectTimeout=6 -o BatchMode=yes "$HOST" "$MINI_PATH; factory $lock --project $p -- true" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || die "$lock of $p did not free within ${LOCK_WAIT}s (rc=$rc): a window is still running"
  done
done
say "· every merge window and deploy lock is free"

# --- 4 restart ---------------------------------------------------------------
if [ "$ON_MINI" = 1 ]; then
  say "4 restart this mini"
  resume_snapshot "$HOST" "$(date +%Y%m%d-%H%M)"
  restart_marker_write "$REASON" "$RESTORE_STATE" || die "could not write $RESTART_MARKER: nothing would resume the queue"
  # Set before the call: the shutdown's own TERM must not read as a failure that releases the queue.
  RESTARTING=1
  if ! "$SUDO" -n /sbin/shutdown -r +0; then
    RESTARTING=0
    rm -f "$RESTART_MARKER"
    die "sudo did not run the shutdown"
  fi
  say "reboot requested. $RESUME_LABEL sets the queue back to $RESTORE_STATE after a clean recovery (~/Library/Logs/restart-resume.log)"
  exit 0
fi
say "4 restart $HOST ($(basename "$APPLIER" .sh))"
boot_before="$(host_boot)" || boot_before=""
RESTARTING=1
rc=0
YES=1 bash "$APPLIER" || rc=$?
if [ "$rc" -ne 0 ]; then
  boot_now="$(host_boot)" || boot_now=""
  if [ "$rc" -eq 75 ] || [ "$rc" -gt 128 ]; then
    why="a restart of $HOST may still come"
  elif [ -z "$boot_before" ] || [ -z "$boot_now" ]; then
    why="the boot time of $HOST cannot be read"
  elif [ "$boot_before" != "$boot_now" ]; then
    why="$HOST did restart"
  elif ! mini "factory health get --format json" 2>/dev/null | jq -e '.status == "ok"' >/dev/null 2>&1; then
    why="$HOST did not restart, but factory health is not ok"
  else
    why="$HOST did not restart and factory health is ok"
    RESTARTING=0 # so on_exit puts the queue back
  fi
  die "the applier failed (rc=$rc): $why"
fi

# --- 5 recover ---------------------------------------------------------------
say "5 wait for the terminals to come back"
waited=0
while :; do
  out="$(mini "cd \$HOME/SourceRoot/dotfiles && make --no-print-directory recovery-check ARGS=--json" 2>/dev/null | tail -1 || true)"
  if [ -n "$out" ] && [ "$(printf '%s' "$out" | jq -r '.waiting // empty' 2>/dev/null)" = 0 ]; then
    say "· $(printf '%s' "$out" | jq -r '"\(.resumable) resumable, \(.running) running claude, \(.waiting) waiting, \(.skipped) skipped"')"
    break
  fi
  [ "$waited" -lt "$RECOVER_WAIT" ] || die "recovery-check still does not read 0 waiting after ${RECOVER_WAIT}s (last: ${out:-no answer})"
  sleep "$POLL"
  waited=$((waited + POLL))
done

# --- 6 resume ----------------------------------------------------------------
if [ "$DRAINED" = 1 ]; then
  say "6 queue back to run"
  undrain || die "recovered, but the queue is still drained until $UNTIL"
else
  say "6 the queue was drained before this run: left drained"
fi
echo "  ✓ planned restart done"
