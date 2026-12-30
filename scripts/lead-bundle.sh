#!/bin/bash
# The agent files a lead container mounts at its ~/.claude: hooks, skills, agents, rules, output styles, CLAUDE.md and
# settings.json of this checkout, without what needs the mini. Only files git tracks go in; <out-dir>/claude is rebuilt
# whole each time, and nothing is written when an input is missing.
#
# usage: lead-bundle.sh <out-dir> --factory <software-factory checkout>
set -euo pipefail

# Hooks that need the mini: its secrets backend, hc, secrets-run. Their files and settings entries are left out, and so
# are the settings entries of claude-appearance.sh (a script outside the bundle) and the status line.
DROP_HOOKS="machine-role hc-session-label hermes-notify"
DROP_ENTRIES="$DROP_HOOKS claude-appearance"

die() { echo "lead-bundle: $*" >&2; exit 1; }
usage() { echo "usage: lead-bundle.sh <out-dir> --factory <software-factory checkout>" >&2; exit 2; }

out="" factory=""
while [ $# -gt 0 ]; do
  case "$1" in
    --factory) [ $# -ge 2 ] || usage; factory="$2"; shift 2 ;;
    -*) usage ;;
    *) [ -z "$out" ] || usage; out="$1"; shift ;;
  esac
done
[ -n "$out" ] && [ -n "$factory" ] || usage

root=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$factory/integrations/claude-code/hooks.json" ] || die "no factory hooks at $factory/integrations/claude-code/hooks.json"
factory=$(cd "$factory" && pwd)

# Sources as "<tracked dir>:<name in the bundle>".
TREES="hooks:hooks skills:skills agents:agents rules:rules config/output-styles:output-styles"
for pair in $TREES; do
  [ -n "$(git -C "$root" ls-files -- "${pair%:*}")" ] || die "no tracked files in $root/${pair%:*}"
done
for f in config/global.CLAUDE.md rules/attribution.md config/settings.template.json scripts/lead-link-account.sh; do
  [ -f "$root/$f" ] && git -C "$root" ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || die "missing or untracked: $root/$f"
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lead-bundle.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
dst="$tmp/claude"
mkdir -p "$dst"

copy() { # <tracked file> <path in the bundle>
  mkdir -p "$(dirname "$dst/$2")"
  cp -p "$root/$1" "$dst/$2"
}

for pair in $TREES; do
  src="${pair%:*}" name="${pair#*:}"
  git -C "$root" ls-files -z -- "$src" >"$tmp/files"
  while IFS= read -r -d '' file; do
    rel="${file#"$src"/}"
    case "$name" in
      hooks)
        case "$rel" in *.test.ts) continue ;; esac
        for h in $DROP_HOOKS; do [ "$rel" != "$h.ts" ] || continue 2; done
        ;;
      # ~/.claude/skills holds the skill folders only
      skills) case "$rel" in */*) ;; *) continue ;; esac ;;
    esac
    copy "$file" "$name/$rel"
  done <"$tmp/files"
done
copy config/global.CLAUDE.md CLAUDE.md
copy scripts/lead-link-account.sh link-account

# The same render as `make setup`: the template plus the factory hooks.
env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL make --no-print-directory -C "$root" DOTFILES_DIR="$root" \
  FACTORY_DIR="$factory" SETTINGS_DIR="$dst" _render-settings >/dev/null || die "settings render failed"
jq --arg drop "$DROP_ENTRIES" '($drop | split(" ")) as $d
  | del(.statusLine)
  | .hooks |= (with_entries(.value |= (map(.hooks |= map(select((.command // "") as $c | all($d[]; . as $n | $c | contains($n) | not))))
      | map(select(.hooks | length > 0))))
    | with_entries(select(.value | length > 0)))' "$dst/settings.json" >"$tmp/settings.json"
mv "$tmp/settings.json" "$dst/settings.json"

# The container user is not the owner of these files, and a checkout under umask 077 has them private.
chmod -R u=rwX,go=rX "$dst"
chmod 755 "$dst/link-account"

mkdir -p "$out"
rm -rf "$out/claude"
mv "$dst" "$out/claude"
echo "lead-bundle: $out/claude"
