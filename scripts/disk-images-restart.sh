#!/usr/bin/env bash
# disk-images-restart — end a hung disk-image or eject call on the mini (`make disk-images-restart`).
#
# WHY. hdiejectd and storagekitd wedge: hdiutil and diskutil then never answer and every gate that attaches or ejects a
# disk image fails (issue 4910: two of the owner's Errands in nine hours, 2026-12-04/05). Only a restart as root ends it;
# macOS starts each again on demand.
#
# WHEN. Only while such a call hangs: it also cuts any mount, eject or image operation that is running on the host.
#
# HOW. The two lines of the sudoers list (scripts/sudoers.d/factory-host), exactly as listed. An agent runs this script,
# not killall: the Bash guard (hooks/broad-kill-guard.ts) denies killall.
# Exit 0 = both done (or not running); 1 = a rule is not installed, or a restart failed. SUDO_BIN PGREP_BIN: tests.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/sudo-listed.sh
source "$HERE/lib/sudo-listed.sh"

SUDO_BIN="${SUDO_BIN:-/usr/bin/sudo}"
PGREP_BIN="${PGREP_BIN:-/usr/bin/pgrep}"
KILLALL=/usr/bin/killall
failed=0

running() {
  local name
  for name in "$@"; do
    if "$PGREP_BIN" -x "$name" > /dev/null; then return 0; fi
  done
  return 1
}

# restart <process name>… — one call with exactly these arguments, the shape the sudoers line allows.
restart() {
  if ! sudo_listed "$KILLALL" "$@"; then
    echo "disk-images-restart: no sudoers rule for $KILLALL $* (the owner installs it: make sudoers-install)" >&2
    failed=1
  elif ! running "$@"; then
    echo "disk-images-restart: not running: $*"
  elif "$SUDO_BIN" -n "$KILLALL" "$@"; then
    echo "disk-images-restart: restarted: $*"
  else
    echo "disk-images-restart: FAILED: sudo -n $KILLALL $*" >&2
    failed=1
  fi
}

restart hdiejectd diskimages-helper
restart storagekitd
exit "$failed"
