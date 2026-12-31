#!/usr/bin/env bash
set -euo pipefail

# ardia-settings — apply the Ardia browser settings on the MacBook, safe to rerun.
#
# Usage: ardia-settings.sh [--check]
#
# The managed keys are data in dotfiles-private (ardia/settings.json, a private repo): this script carries
# no values. Each key is written with `ardia config set`, which checks the value against Ardia's schema.
# Ardia reads config.json at launch and whenever it changes, so the app neither quits nor relaunches.
# Only the managed keys are set; the rest of the file is left as it is.
#
# --check reads only: exit 0 when config.json holds every managed value, else exit 1 naming the drifted keys.
# When nothing drifted, a plain run changes nothing either.

PRIVATE="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
DATA="$PRIVATE/ardia/settings.json"
CONFIG="$HOME/.config/ardia/config.json"

die() { echo "ardia-settings: $*" >&2; exit 1; }

mode="apply"
case "${1:-}" in
  "") ;;
  --check) mode="check" ;;
  *) die "usage: ardia-settings.sh [--check]" ;;
esac

command -v ardia >/dev/null || die "the ardia CLI is not on PATH: the Ardia cask (Brewfile) is not installed"
[[ -f "$DATA" ]] || die "managed settings missing: $DATA (is dotfiles-private checked out?)"
jq -e 'type == "object" and all(.[]; type == "string")' "$DATA" >/dev/null \
  || die "$DATA must be a JSON object of string values; nothing touched"

# Managed keys whose value in config.json differs; a missing file or a missing key counts as drift.
drifted_keys() {
  local live="{}"
  if [[ -f "$CONFIG" ]]; then
    jq -e . "$CONFIG" >/dev/null || die "$CONFIG is not valid JSON; nothing touched"
    live="$(cat "$CONFIG")"
  fi
  jq -r --argjson live "$live" 'keys[] as $k | select((($live.settings // {})[$k] // null) != .[$k]) | $k' "$DATA"
}

if [[ "$mode" == check ]]; then
  drift="$(drifted_keys)"
  if [[ -z "$drift" ]]; then
    echo "ardia-settings: ok — every managed key matches config.json"
    exit 0
  fi
  die "drift in: $(tr '\n' ' ' <<<"$drift")— run make ardia-settings"
fi

drift="$(drifted_keys)"
if [[ -z "$drift" ]]; then
  echo "ardia-settings: ok — already applied, nothing written"
  exit 0
fi

[[ -f "$CONFIG" ]] || ardia config init || die "ardia config init failed; nothing written"

while IFS= read -r key; do
  value="$(jq -r --arg k "$key" '.[$k]' "$DATA")"
  ardia config set "$key" "$value" || die "ardia config set $key refused the value; the keys before it are written"
done <<<"$drift"

drift="$(drifted_keys)"
[[ -z "$drift" ]] || die "write did not converge, drift in: $(tr '\n' ' ' <<<"$drift")"
ardia config check || die "config.json does not check against Ardia's schema"
echo "ardia-settings: ok — set $(jq 'length' "$DATA") managed keys in config.json"
