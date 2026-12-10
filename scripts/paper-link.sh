#!/bin/bash
# paper-link.sh: paper on PATH on this Mac (rules/clis.md, skill documents).
#
# paper (apps/paper in the argo repo, private) is the one CLI for scan, inbox, the document index and print. This script
# makes the machine it runs on current:
#   1. retires the old print wrapper: ~/.local/bin/print, when it is a link to this repo's scripts/print.sh (even a dead one);
#   2. on the mini (herdr-core loaded) it stops there: Argo's deploy links paper from the live release, in one switch with
#      the inbox jobs;
#   3. elsewhere: no checkout at ~/SourceRoot/argo: clone it over https; a checkout: fast-forward it (a refusal is a
#      warning, not a stop);
#   4. `make install` in apps/paper links ~/.local/bin/paper (the repo owns that recipe; no bun install needed);
#   5. on the MacBook (secrets backend `op`) a missing ~/.config/paper/config.json is written with host "mini", so scan,
#      inbox and docs verbs run on the mini, where the one scanner state lives. An existing config is never touched.
# Needs no 1Password, sudo or SSH identity: setup and the MacBook's dotfiles-sync (config/macbook-sync.tsv) both run it.
# Exit 0 when paper is linked or the mini's deploy owns the link; 1 when there is no checkout and none could be cloned
# (an existing link stays as it was), or the install failed.
#
# Test seam (tests only): PAPER_LINK_REMOTE replaces the https remote. Runs under /bin/bash 3.2.
set -u

REMOTE="${PAPER_LINK_REMOTE:-https://github.com/jkrumm/argo.git}"
SRC="$HOME/SourceRoot/argo"
APP="$SRC/apps/paper"
CONFIG="$HOME/.config/paper/config.json"
BACKEND="$HOME/.config/secrets/backend"

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.bun/bin:$PATH"
export GIT_TERMINAL_PROMPT=0

# 1. the old print wrapper
legacy="$HOME/.local/bin/print"
if [ -L "$legacy" ]; then
  case "$(readlink "$legacy")" in
    */dotfiles/scripts/print.sh | */scripts/print.sh)
      rm -f "$legacy"
      echo "paper-link: removed the old $legacy"
      ;;
  esac
fi

# 2. the mini's link belongs to Argo's deploy
if launchctl print "gui/$(id -u)/com.jkrumm.herdr-core" >/dev/null 2>&1; then
  echo "paper: the argo deploy links it"
  exit 0
fi

# 3. the checkout
if [ -e "$SRC/.git" ]; then
  git -C "$SRC" pull --ff-only --quiet || echo "paper-link: warning: $SRC did not fast-forward (dirty, diverged or no access); linking what is there"
else
  mkdir -p "$HOME/SourceRoot"
  git clone --quiet "$REMOTE" "$SRC" || {
    echo "paper-link: FAIL - no checkout at $SRC and the clone of $REMOTE failed (the repo is private: the first clone needs a stored https git credential)"
    exit 1
  }
fi

# 4. the link
make --no-print-directory -C "$APP" install || {
  echo "paper-link: FAIL - make install in $APP failed"
  exit 1
}

# 5. the MacBook forwards scan, inbox and docs to the mini
if [ "$(cat "$BACKEND" 2>/dev/null)" = "op" ]; then
  if [ -e "$CONFIG" ]; then
    echo "paper-link: $CONFIG exists, left as is"
  else
    mkdir -p "$(dirname "$CONFIG")"
    printf '{\n  "host": "mini"\n}\n' >"$CONFIG"
    echo "paper-link: wrote $CONFIG (host: mini)"
  fi
fi
