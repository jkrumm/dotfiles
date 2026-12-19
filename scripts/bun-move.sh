#!/bin/bash
# bun-move.sh — move the system Bun (the oven-sh/bun tap formula) without breaking what runs on it.
#
#   upgrade  HOMEBREW_NO_INSTALL_CLEANUP=1 brew upgrade oven-sh/bun/bun, nothing else, no restart. A Homebrew upgrade
#            cleans up by default and deletes the old Cellar path under running services: their process.execPath
#            spawns then fail with ENOENT. Prints both versions and the bun processes still on an old path.
#   cleanup  Refuses, naming them, while a bun process runs from a Cellar path but the current one or from
#            ~/.bun/bin/bun, or a plist in ~/Library/LaunchAgents names ~/.bun/bin/bun. Otherwise removes
#            ~/.bun/bin/bun and bunx, then runs `brew cleanup oven-sh/bun/bun`.
#
# Order of a move: skills/upgrade-deps/machine.md §Bun. Way back before cleanup: brew install oven-sh/bun/bun@<old> &&
# brew unlink bun && brew link --overwrite bun@<old>.
#
# Env (tests): HOMEBREW_PREFIX, BUN_MOVE_BREW (the brew command), BUN_MOVE_LSOF (a command printing `lsof -F pn` rows).
set -u

PREFIX="${HOMEBREW_PREFIX:-/opt/homebrew}"
BREW="${BUN_MOVE_BREW:-brew}"
LSOF="${BUN_MOVE_LSOF:-lsof -a -c bun -d txt -Fpn}"
FORMULA="oven-sh/bun/bun"
HOME_BUN="$HOME/.bun/bin/bun"

die() { echo "bun-move: $*" >&2; exit 1; }

version_of() { "$1" --version 2>/dev/null || echo "none"; }

# "pid path" for each bun process whose executable is not the current one: a Cellar path other than the one
# $PREFIX/bin/bun resolves to, or ~/.bun/bin/bun.
stale_procs() {
  local cur pid="" line path
  cur=$(realpath "$PREFIX/bin/bun" 2>/dev/null || true)
  # shellcheck disable=SC2086
  $LSOF 2>/dev/null | while IFS= read -r line; do
    case "$line" in
      p*) pid=${line#p} ;;
      n*)
        path=${line#n}
        case "$path" in
          */Cellar/bun/*/bin/bun) [ "$path" = "$cur" ] || echo "$pid $path" ;;
          "$HOME_BUN") echo "$pid $path" ;;
        esac
        ;;
    esac
  done | sort -u
}

# Plists in ~/Library/LaunchAgents that name ~/.bun/bin/bun.
plists_naming_home_bun() {
  grep -lF '.bun/bin/bun' "$HOME"/Library/LaunchAgents/*.plist 2>/dev/null || true
}

cmd_upgrade() {
  local before after stale
  before=$(version_of "$PREFIX/bin/bun")
  HOMEBREW_NO_INSTALL_CLEANUP=1 "$BREW" upgrade "$FORMULA" </dev/null || die "brew upgrade $FORMULA failed"
  after=$(version_of "$PREFIX/bin/bun")
  echo "bun: $before -> $after ($PREFIX/bin/bun)"
  stale=$(stale_procs)
  if [ -n "$stale" ]; then
    echo "bun processes still on an old path (restart each through its deploy):"
    printf '%s\n' "$stale" | sed 's/^/  /'
  else
    echo "no bun process on an old path"
  fi
}

cmd_cleanup() {
  local stale plists
  [ -x "$PREFIX/bin/bun" ] || die "$PREFIX/bin/bun is missing: brew install $FORMULA first"
  stale=$(stale_procs)
  plists=$(plists_naming_home_bun)
  if [ -n "$stale" ] || [ -n "$plists" ]; then
    echo "bun-move: cleanup refused; these still depend on an old Bun:" >&2
    [ -z "$stale" ] || { echo "processes on an old path:" >&2; printf '%s\n' "$stale" | sed 's/^/  /' >&2; }
    [ -z "$plists" ] || { echo "plists naming ~/.bun/bin/bun:" >&2; printf '%s\n' "$plists" | sed 's/^/  /' >&2; }
    exit 1
  fi
  rm -f "$HOME/.bun/bin/bun" "$HOME/.bun/bin/bunx"
  "$BREW" cleanup "$FORMULA" </dev/null || die "brew cleanup $FORMULA failed"
  echo "bun: cleaned up; $(version_of "$PREFIX/bin/bun") at $PREFIX/bin/bun is the only Bun"
}

case "${1:-}" in
  upgrade) cmd_upgrade ;;
  cleanup) cmd_cleanup ;;
  *) echo "usage: $(basename "$0") upgrade|cleanup" >&2; exit 2 ;;
esac
