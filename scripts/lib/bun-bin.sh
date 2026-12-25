# shellcheck shell=bash
# bun-bin.sh — resolve the directory holding bun (and its bunx shim) without
# trusting the caller's PATH. A non-login make (launchd, an agent dispatch, a
# herdr-core terminal) inherits no login shell's PATH, so callers resolve it here.
#
# bun_bin_dir prints the first directory holding an executable `bun` and
# returns 0, or returns 1 with no output when none does. The system Bun is the
# Homebrew formula (oven-sh/bun/bun, moved with `make bun-upgrade`); there is no
# second copy in ~/.bun/bin. Order: the Homebrew prefix (BUN_BIN_BREW_DIR
# overrides it for tests), the caller's PATH, /usr/local/bin.
bun_bin_dir() {
  local d="${BUN_BIN_BREW_DIR:-/opt/homebrew/bin}"
  if [ -x "$d/bun" ]; then
    printf '%s\n' "$d"
    return 0
  fi
  if command -v bun >/dev/null 2>&1; then
    dirname "$(command -v bun)"
    return 0
  fi
  if [ -x /usr/local/bin/bun ]; then
    printf '%s\n' /usr/local/bin
    return 0
  fi
  return 1
}

# Executed (not sourced): print the resolved directory and exit on its code.
# Callers capture it as `$(bash …/bun-bin.sh)`; sourcing it
# only defines the function and prints nothing.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  bun_bin_dir
fi
