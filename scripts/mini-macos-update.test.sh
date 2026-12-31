#!/bin/bash
# Hermetic: the label pick and the failed-install reading of mini-macos-update.sh (scripts/lib/macos-label.sh). No host is touched.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/macos-label.sh
. "$HERE/lib/macos-label.sh"
fails=0
is() { if [ "$2" = "$3" ]; then echo "  ✓ $1"; else echo "  ✗ $1: got '$2', wanted '$3'"; fails=$((fails + 1)); fi; }
N=$'\xc2\xa0'
list="Software Update found the following new or updated software:
* Label: Safari27.3.1TahoeAuto-27.3.1
	Title: Safari, Version: 27.3.1
* Label: macOS${N}Tahoe${N}26.7.5-25G450
	Title: macOS${N}Tahoe${N}26.7.5, Version: 26.7.5
* Label: macOS${N}27.3.1-26C91"
raw="macOS${N}Tahoe${N}26.7.5-25G450"
is "non-breaking spaces: the raw label comes back" "$(printf '%s\n' "$list" | macos_pick_label 26)" "$raw"
is "a wanted label typed with plain spaces finds the raw one" "$(printf '%s\n' "$list" | macos_pick_label 26 'macOS Tahoe 26.7.5-25G450')" "$raw"
is "plain spaces in Apple's list still work" "$(printf '%s\n' '* Label: macOS Tahoe 26.7.5-25G450' | macos_pick_label 26)" "macOS Tahoe 26.7.5-25G450"
is "the newest of the major wins" "$(printf '* Label: macOS Tahoe 26.%s\n' '7.10-A' '7.9-B' | macos_pick_label 26)" "macOS Tahoe 26.7.10-A"
is "another major is never picked, wanted or not" "$(printf '%s\n' "$list" | macos_pick_label 26 "macOS 27.3.1-26C91")" ""
is "only a major pending: nothing" "$(printf '%s\n' "* Label: macOS${N}27.3.1-26C91" | macos_pick_label 26)" ""
is "a wanted label that is not offered: nothing" "$(printf '%s\n' "$list" | macos_pick_label 26 'macOS Tahoe 26.7.4-25G429')" ""
is "a swallowed install is read from the log" "$(printf 'Password:x: No such update\nNo updates are available.\n' | macos_install_failure)" "Password:x: No such update"
is "a running install is no failure" "$(printf 'Downloading macOS\nDownloaded\nRestarting...\n' | macos_install_failure)" ""
queued='2026-12-31 11:20:45+01 mini softwareupdated[45401]: SUOSUServiceDaemon: Queued descriptor up for postlogout apply: ('
printf '%s\n' "$queued" | macos_restart_queued '2026-12-31 11:13:00'; is "a restart queued after the launch is seen" "$?" 0
printf '%s\n' "$queued" | macos_restart_queued '2026-12-31 12:00:00'; is "one queued before the launch is an old run's" "$?" 1
printf '' | macos_restart_queued '2026-12-31 11:13:00'; is "an empty log: not queued" "$?" 1
[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
