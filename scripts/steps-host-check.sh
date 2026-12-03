#!/usr/bin/env bash
# steps-host-check — the MacBook's steps folder and VM disk, read-only. Called by `make runner-mode-setup` and `make steps-host-check`.
#
#   steps-host-check.sh indexing   Spotlight is off on the volume that holds ~/.factory-steps
#   steps-host-check.sh vm-disk    the steps VM's root disk, WARN over 80 %
#   steps-host-check.sh folder     how much ~/.factory-steps holds (info)
#
# WHY. Issue 4595: the steps VM mounts ~/.factory-steps (bare repos, slot copies, bun cache) from macOS, so a step's installs and
# deletes inside the VM are macOS file events on the machine the owner works on. docs/macbook.md §Runner mode, docs/remote-dev.md
# §File churn. Spotlight has no per-folder switch that holds (docs/spotlight.md: a .metadata_never_index marker is ignored, a
# *.noindex name is honoured, the folder's name belongs to the factory), so the volume's setting is what counts: this reads it, never sets it.
#
# Exit 0 = fine or nothing to read, 2 = WARN (the line says what and how to fix). Overrides (tests): MDUTIL_BIN COLIMA_BIN STEPS_DIR STEPS_DISK_MAX.
# bash 3.2 (macOS /bin/bash).
set -uo pipefail

MDUTIL_BIN="${MDUTIL_BIN:-/usr/bin/mdutil}"
COLIMA_BIN="${COLIMA_BIN:-colima}"
STEPS_DIR="${STEPS_DIR:-$HOME/.factory-steps}"
STEPS_DISK_MAX="${STEPS_DISK_MAX:-80}"
PROFILE=steps

check_indexing() {
  local vol out
  vol=$(df -P "$STEPS_DIR" 2>/dev/null | awk 'NR == 2 { print $NF }')
  [ -n "$vol" ] || { echo "$STEPS_DIR does not exist yet: nothing to read"; return 0; }
  # df names the Data volume's firmlink path ("/System/Volumes/Data"); mdutil reads a volume, not a folder.
  out=$("$MDUTIL_BIN" -s "$vol" 2>&1)
  if grep -qi 'indexing disabled' <<<"$out"; then
    echo "Spotlight is off on $vol, which holds $STEPS_DIR"
    return 0
  fi
  echo "Spotlight is on or unreadable for $vol ($(tr -d '\n\t' <<<"$out")): $STEPS_DIR is indexed; sudo mdutil -i off $vol (the MDM empties sudoers, so an owner step; docs/spotlight.md)"
  return 2
}

check_vm_disk() {
  local out pct
  out=$("$COLIMA_BIN" ssh --profile "$PROFILE" -- df -P / 2>/dev/null) || { echo "the steps VM is not running: nothing to read"; return 0; }
  pct=$(awk 'NR == 2 { gsub("%", "", $5); print $5 }' <<<"$out")
  [ -n "$pct" ] || { echo "the steps VM's df is unreadable"; return 0; }
  if [ "$pct" -gt "$STEPS_DISK_MAX" ]; then
    echo "the steps VM's root disk is at $pct % (limit $STEPS_DISK_MAX %): colima ssh --profile $PROFILE -- sudo fstrim -v /, then docker system prune"
    return 2
  fi
  echo "the steps VM's root disk is at $pct % (limit $STEPS_DISK_MAX %)"
}

check_folder() {
  [ -d "$STEPS_DIR" ] || { echo "$STEPS_DIR does not exist yet"; return 0; }
  echo "$STEPS_DIR holds $(du -sk "$STEPS_DIR" 2>/dev/null | awk '{ printf "%.1f GiB", $1 / 1048576 }')"
}

case "${1:-}" in
  indexing) check_indexing ;;
  vm-disk) check_vm_disk ;;
  folder) check_folder ;;
  *) echo "usage: steps-host-check.sh indexing|vm-disk|folder" >&2; exit 64 ;;
esac
