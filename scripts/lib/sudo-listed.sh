# shellcheck shell=bash
# sudo_listed <command> [args…] — 0 when sudo runs exactly this as root WITHOUT a password. Sourced; SUDO_BIN overrides (tests).
#
# `sudo -n -l <command>` is not that proof: once one NOPASSWD rule exists it exits 0 for every command the admin's
# `(ALL) ALL` entry allows WITH a password. The long form (-ll) prints the matching entry, where `!authenticate` is NOPASSWD.
sudo_listed() {
  local out
  out=$("${SUDO_BIN:-/usr/bin/sudo}" -n -ll "$@" 2>/dev/null) || return 1
  case "$out" in
    *'!authenticate'*) return 0 ;;
    *) return 1 ;;
  esac
}
