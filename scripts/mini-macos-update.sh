#!/usr/bin/env bash
# mini-macos-update.sh — apply a pending macOS update to the Mac mini, from here.
#
# `make drift-check` NAMES a pending macOS update; this applies it. It exists
# because the obvious spelling of "apply it" is wrong in a way that leaves no
# error behind, and the whole cost lands on the one host every agent runs on.
#
# WHAT IS COUNTER-INTUITIVE. `softwareupdate -i -a -R` returns in SECONDS with
# `Restarting...` and does not restart. That line is a request; the work starts
# afterwards, asynchronously — UpdateBrainService and SoftwareUpdateLauncher
# prepare the update for several minutes and then reboot the machine themselves.
# Forcing `shutdown -r now` there ABORTS the prepare and boots the old OS, with
# every artifact still looking armed (Update.plist personalized, nvram
# ota-updateType set, RecommendedUpdates still populated). Learned the hard way
# 2026-08-29: two spurious reboots before the third attempt was left alone.
# The only honest check is `sw_vers -productVersion`, which is what this asserts.
#
# WHY THE REQUEST GETS SWALLOWED. macOS can route the restart to a *notification*
# instead of performing it (usernoted registers RESTART_NOW / RESTART_LATER); a
# stale GUI session with a modal up is how that happens — after 22 days of uptime
# this mini had an EscrowSecurityAlert and a leftover Chrome pinning two cores.
# Re-running against a freshly booted session worked first try. So: if the
# prepare never starts, reboot the mini plainly and run this again. If it
# finished and only the logout hangs, the loop below asks for the restart again.
#
# WHY THE PASSWORD GOES IN TWICE. Apple Silicon needs volume-owner auth, hence
# `--user … --stdinpass`. `sudo -S` eats one stdin line and `--stdinpass` reads
# the next, so the same password twice satisfies both and never reaches argv —
# which `sudo softwareupdate … --stdinpass "$PW"` would (visible in ps auxww).
# If sudo's timestamp is already warm it consumes nothing and softwareupdate
# takes line 1; both orderings work because both lines are the same secret.
#
# MacBook-only: op://Private/* is refused by the mini's secrets cache by design.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="${MINI_HOST:-mini}"
ACCOUNT="tkrumm"
PW_REF="op://Private/mac-mini-server/password"
REMOTE_USER="${MINI_ADMIN_USER:-jkrumm}"

PREPARE_WAIT="${PREPARE_WAIT:-900}"   # s to see a busy prepare: the download comes first
DOWN_WAIT="${DOWN_WAIT:-3600}"        # s to see the host go down: download and prepare included
UP_WAIT="${UP_WAIT:-2400}"            # s to see it come back

SSH_OPTS=(-o ConnectTimeout=6 -o BatchMode=yes)

# shellcheck source=lib/resume-snapshot.sh
. "$HERE/lib/resume-snapshot.sh"
# shellcheck source=lib/macos-label.sh
. "$HERE/lib/macos-label.sh"
# shellcheck source=lib/update-prepare.sh
. "$HERE/lib/update-prepare.sh"

die() { echo "✗ $*" >&2; exit 1; }
# rc 75: the installer may still restart the host. planned-restart.sh then keeps the queue drained.
die_pending() { echo "✗ $*" >&2; exit 75; }
say() { echo "  $*"; }

# --- guards ------------------------------------------------------------------
# Present-human machine only. The mini cannot run this against itself: the
# password is op://Private/*, which its cache refuses unconditionally.
backend_file="${XDG_CONFIG_HOME:-$HOME/.config}/secrets/backend"
backend="$( [ -f "$backend_file" ] && cat "$backend_file" || echo op )"
[ "$backend" = "op" ] || die "backend is '$backend' — run this from the MacBook, not the dev host"

bash "$HERE/lib/op-signed-in.sh" "$ACCOUNT" \
  || die "1Password is locked for $ACCOUNT — unlock it and re-run"

ssh "${SSH_OPTS[@]}" "$HOST" true 2>/dev/null || die "$HOST is not reachable over ssh"

# --- what is pending ---------------------------------------------------------
# Apple's own cached scan, same source as drift-check — no network round trip,
# no tens of seconds of `softwareupdate -l`.
before="$(ssh "${SSH_OPTS[@]}" "$HOST" 'sw_vers -productVersion')"
pending="$(ssh "${SSH_OPTS[@]}" "$HOST" \
  'defaults read /Library/Preferences/com.apple.SoftwareUpdate RecommendedUpdates 2>/dev/null || true' \
  | sed -n 's/.*"Display Name" = "\(.*\)";/\1/p' | sed 's/\\\\U00a0/ /g')"

echo "  $HOST is on macOS $before"
if [ -z "$pending" ]; then
  echo "  ✓ no recommended update pending — nothing to do"
  exit 0
fi
echo "  pending: $(echo "$pending" | tr '\n' ',' | sed 's/,$//')"

# --- pick ONE label, same major only ------------------------------------------
# `softwareupdate -i -a` installs every RECOMMENDED update, and Apple marks the
# next major (macOS 27 while this host is on 26) as recommended too — so -a is a
# remote major upgrade waiting to happen. A major resets TCC grants (the core launcher and op
# FDA) and can break brew/colima/caddy; it is done in person, never from here.
# So the install is pinned to the newest macOS label on the CURRENT major;
# MACOS_LABEL overrides with an exact label from `softwareupdate -l`.
major="${before%%.*}"
offered="$(ssh "${SSH_OPTS[@]}" "$HOST" 'softwareupdate -l 2>&1')" || die "could not list the updates on $HOST: $offered"
label="$(printf '%s\n' "$offered" | macos_pick_label "$major" "${MACOS_LABEL:-}")"
if [ -z "$label" ] && [ -n "${MACOS_LABEL:-}" ]; then
  die "MACOS_LABEL '$MACOS_LABEL' is not offered on macOS $major.x — see softwareupdate -l on $HOST"
fi
case "$label" in *\'*) die "unexpected quote in the update label: $label" ;; esac
if [ -z "$label" ]; then
  echo "  ✓ no macOS $major.x update pending — a new major is never applied remotely"
  exit 0
fi
echo "  installing: $label"

# --- confirm -----------------------------------------------------------------
# Reboots the host every agent runs on: the core's terminals survive a core restart but
# every process inside them dies on a reboot. Policy override, not a doubt override.
if [ "${YES:-0}" != "1" ]; then
  [ -t 0 ] || die "refusing to reboot $HOST unattended — re-run with YES=1"
  printf "  This reboots %s and kills every core terminal. Type 'yes' to continue: " "$HOST"
  read -r reply
  [ "$reply" = "yes" ] || die "aborted"
fi

# --- snapshot resumable agents ----------------------------------------------
# Terminals survive a core restart but not a reboot: record what hc-resume should find (lib/resume-snapshot.sh).
stamp="$(date +%Y%m%d-%H%M)"
resume_snapshot "$HOST" "$stamp"
launched_at="$(ssh "${SSH_OPTS[@]}" "$HOST" 'date "+%Y-%m-%d %H:%M:%S"')" || die "cannot read the clock of $HOST"

# --- launch the installer, detached -----------------------------------------
# Detached on purpose: a brew upgrade of the tailscale formula in the same
# maintenance window restarts tailscaled — the transport this ssh rides — and a
# foreground installer dies with it. Log lands in ~/Library/Logs, never /tmp
# (launchd-style unlinked-inode class; see docs/background-jobs.md §Agent logs).
PW="$(op read "$PW_REF" --account "$ACCOUNT")" || die "could not read $PW_REF"
log="\$HOME/Library/Logs/macos-update-$stamp.log"
# shellcheck disable=SC2029  # $REMOTE_USER/$log are meant to expand here; $pw is read remotely
printf '%s\n' "$PW" | ssh "${SSH_OPTS[@]}" "$HOST" "read -r pw
  { printf '%s\n' \"\$pw\"; printf '%s\n' \"\$pw\"; } |
    nohup sudo -S softwareupdate -i '$label' -R --user $REMOTE_USER --stdinpass \
      > $log 2>&1 &
  echo ok" >/dev/null || die_pending "could not launch the installer on $HOST"
unset PW
say "· installer launched, logging to $log"

# --- assert the prepare actually started ------------------------------------
# Dies with the installer's own words when it gave up. ssh's 255 is the host going away, which the loops below judge.
install_gave_up() {
  local text why rc=0
  # shellcheck disable=SC2029  # $log expands remotely
  text="$(ssh "${SSH_OPTS[@]}" "$HOST" "cat $log" 2>&1)" || rc=$?
  [ "$rc" -ne 255 ] || return 0
  [ "$rc" -eq 0 ] || die_pending "cannot read the installer's log on $HOST: $text"
  why="$(printf '%s\n' "$text" | macos_install_failure)" || return 0
  die "the installer on $HOST gave up, nothing was restarted: $why"
}

# The prepare is finished and waits for the logout. A re-run after a blocked logout gets here without a busy prepare.
restart_is_queued() {
  local text
  text="$(ssh "${SSH_OPTS[@]}" "$HOST" 'grep "Queued descriptor up for postlogout" /var/log/install.log | tail -n 5')" || return 1
  printf '%s\n' "$text" | macos_restart_queued "$launched_at"
}

say "· waiting up to ${PREPARE_WAIT}s for the prepare to start…"
waited=0
prepared=0
gone=0
while [ "$waited" -lt "$PREPARE_WAIT" ]; do
  install_gave_up
  if restart_is_queued; then prepared=1; break; fi
  # A resident UpdateBrainService idles for hours after an earlier scan, so presence proves nothing (2026-12-31: 15 min
  # of "preparing" with no installer running). The snippet's rc: 0 busy, 1 idle, 2 cannot tell, 255 ssh itself failed.
  rc=0
  err="$(ssh "${SSH_OPTS[@]}" "$HOST" "$UPDATE_PREPARE_SNIPPET" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    prepared=1; break
  elif [ "$rc" -eq 255 ]; then
    # The host going away IS the success case, but only a connection-level failure says so.
    # Any other 255 (auth, key, config, resolve) proves nothing: fail closed. A single blip
    # is not enough either: the host must stay gone for two checks in a row.
    case "$err" in
      *"Connection refused"*|*"Connection timed out"*|*"Operation timed out"*|*"Connection closed"*|*"Connection reset"*|*"No route to host"*|*"kex_exchange_identification"*|*"Broken pipe"*) ;;
      *) die_pending "cannot tell whether the prepare started: ssh to $HOST failed, not as a host-down error: $err" ;;
    esac
    gone=$(( gone + 1 ))
    if [ "$gone" -ge 2 ]; then prepared=1; break; fi
  else
    gone=0
  fi
  sleep 10
  waited=$(( waited + 10 ))
done

if [ "$prepared" != "1" ] && [ "$rc" -ne 1 ]; then
  die_pending "cannot tell whether a prepare runs on $HOST (rc=$rc): $err. Do not reboot it; read $log there first"
fi
if [ "$prepared" != "1" ]; then
  echo "" >&2
  echo "  ✗ no prepare after ${PREPARE_WAIT}s — the restart request was swallowed." >&2
  echo "    That is the stale-GUI-session case: a modal (EscrowSecurityAlert) or an" >&2
  echo "    app is vetoing the restart. Reboot $HOST plainly and run this again:" >&2
  echo "      ssh $HOST 'sudo shutdown -r now'   # needs the password" >&2
  echo "    Do NOT force a reboot once a prepare IS running — that boots the old OS." >&2
  echo "    Check by hand: a resident UpdateBrainService at 0 % CPU is idle; a prepare uses CPU." >&2
  exit 1
fi
say "· preparing (this takes minutes, and $HOST restarts itself — leave it alone)"

# --- down, then up -----------------------------------------------------------
# The prepared update is applied at LOGOUT, and one GUI program that will not quit vetoes it for good, with no error
# (2026-12-31: ready at 11:20, still up at 12:10). Known blockers: the EscrowSecurityAlert window, and the headless
# research Chrome, whose KeepAlive job is booted out here and loads again at the next login. Then loginwindow is asked for a
# normal restart, from an hc terminal because ssh has no GUI session. Never `shutdown`: that boots the old OS.
read -r -d '' ASK_RESTART <<'SNIP' || true
exec >> "$HOME/Library/Logs/macos-update-ask-restart.log" 2>&1
date
for p in $(pgrep -x EscrowSecurityAlert); do kill "$p"; done
launchctl bootout "gui/$(id -u)/com.jkrumm.research-chrome"
osascript -e 'tell application "loginwindow" to «event aevtrrst»'
SNIP
ask_restart() {
  say "· the update is ready but the logout is blocked: closing the known blockers and asking again"
  # shellcheck disable=SC2029  # the snippet is meant to be expanded here
  # core-up first: an hc call with no core up starts a stray one.
  ssh "${SSH_OPTS[@]}" "$HOST" "bash \$HOME/SourceRoot/dotfiles/scripts/lib/core-up.sh && \$HOME/.local/bin/hc run --bg --no-parent --rm sh -c $(printf '%q' "$ASK_RESTART")" >/dev/null \
    || say "! could not ask $HOST for the restart; click it at its screen"
}

waited=0
queued_for=0
answers() { ssh "${SSH_OPTS[@]}" "$HOST" true 2>/dev/null; }
# Down is two failures in a row: one lost connection is a network blip.
while answers || { sleep 10; answers; }; do
  install_gave_up
  if restart_is_queued; then queued_for=$(( queued_for + 15 )); fi
  # A healthy logout is down within a minute; a repeat every 5 min covers a blocker that came back.
  if [ "$queued_for" -ge 90 ]; then ask_restart; queued_for=-210; fi
  [ "$waited" -lt "$DOWN_WAIT" ] || die_pending "$HOST never went down after ${DOWN_WAIT}s — check it by hand"
  sleep 15
  waited=$(( waited + 15 ))
done
say "· $HOST went down — applying"

waited=0
while ! ssh "${SSH_OPTS[@]}" "$HOST" true 2>/dev/null; do
  [ "$waited" -lt "$UP_WAIT" ] || die "$HOST did not come back within ${UP_WAIT}s — it may be at a boot prompt"
  sleep 20
  waited=$(( waited + 20 ))
done

after="$(ssh "${SSH_OPTS[@]}" "$HOST" 'sw_vers -productVersion')"
if [ "$after" = "$before" ]; then
  die "$HOST rebooted but is still on $after — the prepare was interrupted; re-run (see the header)"
fi

echo ""
echo "  ✓ $HOST: macOS $before → $after"
echo "    next: make doctor   (on $HOST)"
