#!/usr/bin/env bash
# macos-label.sh: pick the macOS update label to install, and read what the installer logged. Sourced, not run.
#
# Apple writes the label with NON-BREAKING SPACES ("macOS<U+00A0>Tahoe<U+00A0>26.7.5-25G450") and softwareupdate -i compares
# bytes: the same label typed with plain spaces is "No such update" (2026-12-31), and a pattern with a plain space
# matches nothing. So every comparison here is on the normalized text and the answer is the raw label. bash 3.2.

macos_label_normalize() { LC_ALL=C sed $'s/\xc2\xa0/ /g'; }

# macos_pick_label <major> [wanted label]: `softwareupdate -l` on stdin, the raw label on stdout, nothing when none fits.
# Never another major, not even when it is the wanted label.
macos_pick_label() {
  local major="$1" want="${2:-}" raw norm v
  want="$(printf '%s' "$want" | macos_label_normalize)"
  while IFS= read -r raw; do
    norm="$(printf '%s' "$raw" | macos_label_normalize)"
    case "$norm" in "* Label: macOS "*) ;; *) continue ;; esac
    norm="${norm#\* Label: }"
    v="${norm##* }"; v="${v%%-*}"
    [ "${v%%.*}" = "$major" ] || continue
    [ -z "$want" ] || [ "$norm" = "$want" ] || continue
    printf '%s\t%s\n' "$v" "${raw#\* Label: }"
  done | sort -V | tail -1 | cut -f2-
}

# The installer's log on stdin: rc 0 and the line when it gave up. "Restarting..." is no failure, and it is no proof either.
macos_install_failure() { grep -m1 -i -E 'No such update|No updates are available|not authorized|failed to authenticate|incorrect password|Sorry, try again'; }

# macos_restart_queued <since, "YYYY-mm-dd HH:MM:SS" of the host>: /var/log/install.log on stdin; rc 0 once a prepared
# update waits for the logout. From then on nothing but a blocked logout keeps the host up.
macos_restart_queued() {
  awk -v since="$1" '/Queued descriptor up for postlogout apply/ && substr($0, 1, 19) >= since { found = 1 } END { exit !found }'
}
