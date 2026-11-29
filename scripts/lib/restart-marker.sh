# shellcheck shell=bash
# restart-marker — the one format of the marker of a planned restart started on the mini: planned-restart.sh writes it
# right before the reboot, restart-resume.sh consumes it. Sourced. Overrides (tests): PLANNED_RESTART_MARKER, SYSCTL_BIN.

RESTART_MARKER="${PLANNED_RESTART_MARKER:-$HOME/.local/state/planned-restart/marker}"

# Unique per boot. Not kern.boottime: macOS moves that when the clock is stepped.
boot_id() { "${SYSCTL_BIN:-/usr/sbin/sysctl}" -n kern.bootsessionuuid; }

# restart_marker_write <reason> <queue state found>
restart_marker_write() {
  local boot
  boot="$(boot_id)" && [ -n "$boot" ] || return 1
  mkdir -p "$(dirname "$RESTART_MARKER")" || return 1
  printf 'at=%s\nepoch=%s\nboot=%s\nreason=%s\nqueue=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(date +%s)" "$boot" "$1" "$2" > "$RESTART_MARKER.tmp" || return 1
  mv "$RESTART_MARKER.tmp" "$RESTART_MARKER"
}

# restart_marker_field <name>
restart_marker_field() { sed -n "s/^$1=//p" "$RESTART_MARKER"; }
