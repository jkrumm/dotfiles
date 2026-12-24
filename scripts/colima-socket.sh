#!/usr/bin/env bash
# colima-socket.sh <template> <home> — converges the root daemon that links /var/run/docker.sock to Colima.
#
# Three things must match: the plist on disk, the job launchd has loaded (a rewritten plist is read only on a
# bootstrap), and the link. Reading them needs no root. Reload is on the passwordless list
# (scripts/sudoers.d/factory-host); writing the plist is not, so without a terminal that stays the owner's step.
#
# Exit 0: the daemon is loaded and the link is right ("!" names what is still stale). Exit 1: it is not.
# bash 3.2. Test seams: CS_DAEMON CS_LINK CS_WAIT_TRIES.
set -euo pipefail

template="${1:?usage: colima-socket.sh <template> <home>}"
home="${2:?usage: colima-socket.sh <template> <home>}"
label=com.colima.docker-socket
daemon="${CS_DAEMON:-/Library/LaunchDaemons/$label.plist}"
link="${CS_LINK:-/var/run/docker.sock}"
# shellcheck source=lib/colima-socket-target.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/colima-socket-target.sh"
target=$(colima_socket_target "$home")

wanted=$(mktemp)
trap 'rm -f "$wanted"' EXIT
sed -e "s|__HOME__|$home|g" -e "s|__TARGET__|$target|g" "$template" > "$wanted"

# Without a password first; a terminal may be asked for one.
as_root() {
  sudo -n "$@" 2>/dev/null && return 0
  [ -t 0 ] && sudo "$@"
}

loaded() { launchctl print "system/$label" > /dev/null 2>&1; }

file_current() { cmp -s "$wanted" "$daemon"; }

args_of() {
  awk '/<key>ProgramArguments<\/key>/ { f = 1; next }
    f && /<\/array>/ { exit }
    f && /<string>/ { gsub(/.*<string>|<\/string>.*/, ""); print }' "$1"
}

loaded_args() {
  launchctl print "system/$label" 2>/dev/null | awk '/^\targuments = \{/ { f = 1; next }
    f && /^\t\}/ { exit }
    f { sub(/^\t\t/, ""); print }'
}

job_current() { loaded && [ "$(loaded_args)" = "$(args_of "$wanted")" ]; }

link_right() { [ "$(readlink "$link" 2>/dev/null)" = "$target" ]; }

changed=0
if ! file_current && as_root install -m 0644 -o root -g wheel "$wanted" "$daemon"; then
  changed=1
fi

# A plist only the owner can replace still works: hold the link to what it says until then.
if ! file_current && [ -f "$daemon" ]; then
  installed=$(args_of "$daemon" | sed -n 3p)
  [ -z "$installed" ] || target=$installed
fi

# A bootstrap of a loaded job fails ("5: Input/output error"), so it is unloaded first and only when needed.
if [ -f "$daemon" ] && { [ "$changed" -eq 1 ] || ! link_right || ! loaded || { file_current && ! job_current; }; }; then
  if loaded; then as_root launchctl bootout system "$daemon" || true; fi
  if ! loaded && as_root launchctl bootstrap system "$daemon"; then
    changed=1
    # RunAtLoad makes the link a moment after bootstrap returns.
    tries="${CS_WAIT_TRIES:-50}"
    while [ "$tries" -gt 0 ] && ! link_right; do sleep 0.1; tries=$((tries - 1)); done
  fi
fi

if ! loaded || ! link_right; then
  echo "    ✗ docker-socket LaunchDaemon: not loaded, or $link does not point at $target (make sudoers-check; launchctl print system/$label)"
  exit 1
fi
if ! file_current; then
  echo "    ! docker-socket LaunchDaemon works, but $daemon differs from its template; the owner installs it: make sudoers-install"
elif ! job_current; then
  echo "    ! docker-socket LaunchDaemon works, but the loaded job is older than $daemon and could not be reloaded: make sudoers-check"
elif [ "$changed" -eq 1 ]; then
  echo "    ✓ docker-socket LaunchDaemon reloaded"
else
  echo "    · docker-socket LaunchDaemon (ok)"
fi
