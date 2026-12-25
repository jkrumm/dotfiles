#!/usr/bin/env bash
# init.sh <dir name> <tag>: copies the sweep kit to ~/.local/state/plan/<dir name> and fills in the paths; refuses an existing folder
set -euo pipefail
[ $# = 2 ] || { echo "usage: init.sh <dir name> <tag>, for example: init.sh sweep-2027-02 s2702" >&2; exit 2; }
[[ $2 =~ ^[a-z][a-z0-9]{1,7}$ ]] || { echo "the tag is 2 to 8 lower-case letters and digits" >&2; exit 2; }
kit="$(cd "$(dirname "$0")/../kit" && pwd)" dir="${SWEEP_STATE:-$HOME/.local/state/plan}/$1"
[ -e "$dir" ] && { echo "$dir exists: choose another name" >&2; exit 1; }
mkdir -p "$dir"
cp -R "$kit"/. "$dir"/
mkdir -p "$dir"/{sessions,inbox,slices,snapshot,wt} "$dir"/out/attack/rows
touch "$dir"/STATE.md "$dir"/ledger.md "$dir"/files.tsv
find "$dir" -type f \( -name '*.md' -o -name '*.js' -o -name '*.ts' -o -name '*.sh' \) -print0 |
  xargs -0 perl -pi -e "s#\@DIR\@#$dir#g; s#\@ROOT\@#$HOME/SourceRoot#g; s#\@HOME\@#$HOME#g; s#\@TAG\@#$2#g"
chmod +x "$dir"/*.sh "$dir"/out/tenx/pg.sh
echo "$dir"
grep -rn '<FILL' "$dir" || true
