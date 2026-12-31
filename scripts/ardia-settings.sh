#!/usr/bin/env bash
set -euo pipefail

# ardia-settings — apply the Ardia browser settings on the MacBook, safe to rerun.
#
# Usage: ardia-settings.sh [--check]
#
# The managed keys are data in dotfiles-private (ardia/settings.json, a private repo): this script carries
# no values. They go through the running app's control socket (`ardia call settings.set`), which checks every
# value and changes nothing unless all are valid. Ardia has to be open. config.json is not used: Ardia's source
# leaves newTabUrl out of the keys that file takes.
#
# --check reads only: exit 0 when the app holds every managed value, else exit 1 naming the drifted keys.
# When nothing drifted, a plain run changes nothing either.

PRIVATE="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
DATA="$PRIVATE/ardia/settings.json"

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

# Managed keys whose value in the running app differs.
drifted_keys() {
  local live
  live="$(jq -c '{keys: keys}' "$DATA" | ardia call settings.get --params - --json)" \
    || die "Ardia did not answer: open it, then run again"
  jq -r --argjson live "$live" 'keys[] as $k | select($live[$k] != .[$k]) | $k' "$DATA"
}

drift="$(drifted_keys)"
if [[ -z "$drift" ]]; then
  echo "ardia-settings: ok — every managed key is set, nothing written"
  exit 0
fi
[[ "$mode" == apply ]] || die "drift in: $(tr '\n' ' ' <<<"$drift")— run make ardia-settings"

jq -c '{values: .}' "$DATA" | ardia call settings.set --params - --json >/dev/null \
  || die "Ardia refused the values; nothing written"

drift="$(drifted_keys)"
[[ -z "$drift" ]] || die "write did not converge, drift in: $(tr '\n' ' ' <<<"$drift")"
echo "ardia-settings: ok — set $(jq 'length' "$DATA") managed keys"
