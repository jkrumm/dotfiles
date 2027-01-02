#!/usr/bin/env bash
# Wrapper that runs a userland Apple sshd on LOOPBACK:2222, fronted by a
# `tailscale serve --tcp 2222` forwarder — a personal ssh door into iumac (the
# work MacBook) that BYPASSES the MDM SACL (see sshd_config.template header).
# Launched by the com.jkrumm.tailnet-sshd LaunchAgent (RunAtLoad + KeepAlive) in
# the GUI session.
#
# Why loopback + serve instead of binding the tailnet IP directly: tailscaled
# owns the tailnet exposure and re-applies serve config across its restarts and
# interface flaps, while sshd binds 127.0.0.1 (which never flaps). Serve config
# belongs to the Tailscale login profile, though: a logout deletes it and the next
# login starts empty, so keep_door re-asserts it for as long as sshd runs.
set -euo pipefail

TS_BIN="${TAILSCALE_BIN:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
SSHD_BIN="${TAILNET_SSHD_BIN:-/usr/sbin/sshd}"            # test seam
DOOR_INTERVAL="${TAILNET_SSHD_DOOR_INTERVAL:-60}"        # test seam, seconds
DOOR="127.0.0.1:2222"
CFG_DIR="$HOME/.config/tailnet-sshd"
TEMPLATE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sshd_config.template"
HOSTKEY="$CFG_DIR/ssh_host_ed25519_key"
RENDERED="$CFG_DIR/sshd_config"

log() { echo "$(date '+%Y-%m-%dT%H:%M:%S') tailnet-sshd: $*" >&2; }

# The app's CLI can hang while its extension is down; macOS has no timeout(1).
ts() { /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' 20 "$TS_BIN" "$@"; }

door_state() { # present | missing | unreadable
  local conf
  conf=$(ts serve status --json 2>/dev/null) || { echo unreadable; return; }
  case "$conf" in *"\"$DOOR\""*) echo present ;; *) echo missing ;; esac
}

# Re-assert the door while process $1 lives; one log line per change of state.
keep_door() {
  local last="" state
  while kill -0 "$1" 2>/dev/null; do
    state=$(door_state)
    if [ "$state" = missing ]; then
      if ts serve --bg --tcp 2222 "tcp://$DOOR" >/dev/null 2>&1; then
        state=present
        log "serve door tcp:2222 was missing, asserted"
      else
        state="missing, and it could not be asserted (logged out?)"
      fi
    fi
    [ "$state" = "$last" ] || log "serve door tcp:2222 $state"
    last=$state
    sleep "$DOOR_INTERVAL"
  done
}

mkdir -p "$CFG_DIR"
chmod 700 "$CFG_DIR"

# 1. Persistent host key (stable known_hosts on the mini).
if [ ! -f "$HOSTKEY" ]; then
  ssh-keygen -q -t ed25519 -f "$HOSTKEY" -N "" -C "iumac-tailnet-sshd"
fi
chmod 600 "$HOSTKEY"

# 2. Render the config (absolute paths, loopback bind).
sed -e "s#__HOME__#$HOME#g" \
    -e "s#__USER__#$(whoami)#g" \
    "$TEMPLATE" > "$RENDERED"
chmod 600 "$RENDERED"

# 3. Keep the tailnet door. In the background: the loopback listener must never
#    wait for the tailnet. $$ is sshd after the exec; launchd ends both together.
keep_door $$ &

log "binding $DOOR (userland sshd, UsePAM no, SACL bypassed)"
# -D: foreground, so launchd KeepAlive supervises it directly.
exec "$SSHD_BIN" -D -f "$RENDERED"
