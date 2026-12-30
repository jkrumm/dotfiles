#!/bin/sh
# Ships in the lead bundle as `link-account`: links the bundle's files into a Claude account dir. A link or file of the
# same name is replaced; a real directory is refused, since a link would land inside it.
#
# usage: link-account <CLAUDE_CONFIG_DIR>
set -eu

[ $# -eq 1 ] && [ -n "$1" ] || { echo "usage: link-account <CLAUDE_CONFIG_DIR>" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"

for item in settings.json CLAUDE.md hooks skills agents rules output-styles; do
  src="$here/$item" dst="$1/$item"
  [ -e "$src" ] || { echo "link-account: the bundle has no $item" >&2; exit 1; }
  # leads of one account start side by side: an existing right link is left alone
  [ "$(readlink "$dst" || true)" != "$src" ] || continue
  if [ -d "$dst" ] && [ ! -L "$dst" ]; then
    echo "link-account: $dst is a directory, not a link" >&2
    exit 1
  fi
  ln -sfn "$src" "$dst"
done
