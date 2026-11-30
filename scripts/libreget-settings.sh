#!/usr/bin/env bash
set -euo pipefail

# libreget-settings — apply the LibreGet download settings on the MacBook, safe to rerun.
#
# Usage: libreget-settings.sh [--check]
#
# The managed keys are data in dotfiles-private (libreget/download.json, a private repo): this script
# carries no values. The app rewrites its whole settings file and keeps other state there (accounts,
# onboarding, ...), so the file is never replaced: the managed keys are merged into .app_settings.download
# and the result is written atomically (temp file in the same directory, then mv). The app must not run
# during the write, because it may write its in-memory copy back: a running LibreGet is quit by pid, and
# relaunched only if it was running. Not part of make setup: a setup run would undo in-app changes.
#
# --check reads only: exit 0 when the live file holds every managed value, else exit 1 naming the drifted
# keys. When nothing drifted, a plain run changes nothing either: no quit, no backup.

PRIVATE="${SECRETS_PRIVATE_REPO:-$HOME/SourceRoot/dotfiles-private}"
DATA="$PRIVATE/libreget/download.json"
SETTINGS="$HOME/Library/Application Support/com.openselena.libreget/settings.json"
APP="/Applications/LibreGet.app"
PROCESS="libreget"
QUIT_WAIT=30

die() { echo "libreget-settings: $*" >&2; exit 1; }

mode="apply"
case "${1:-}" in
  "") ;;
  --check) mode="check" ;;
  *) die "usage: libreget-settings.sh [--check]" ;;
esac

[[ -f "$DATA" ]] || die "managed settings missing: $DATA (is dotfiles-private checked out?)"
[[ -f "$SETTINGS" ]] || die "no settings file at $SETTINGS: launch LibreGet once, then rerun"
jq -e . "$SETTINGS" >/dev/null 2>&1 || die "$SETTINGS is not valid JSON; nothing touched"

# Managed keys whose live value differs; a key missing from the live file counts as drift.
drifted_keys() {
  jq -r --slurpfile live "$SETTINGS" \
    'keys[] as $k | select($live[0].app_settings.download[$k] != .[$k]) | $k' "$DATA"
}

if [[ "$mode" == check ]]; then
  drift="$(drifted_keys)"
  if [[ -z "$drift" ]]; then
    echo "libreget-settings: ok — every managed key matches the live settings"
    exit 0
  fi
  die "drift in: $(tr '\n' ' ' <<<"$drift")— run make libreget-settings"
fi

if [[ -z "$(drifted_keys)" ]]; then
  echo "libreget-settings: ok — already applied, nothing written"
  exit 0
fi

running="$(pgrep -x "$PROCESS" || true)"
while read -r pid; do
  [[ -n "$pid" ]] && kill "$pid"
done <<<"$running"
for ((i = 0; i < QUIT_WAIT; i++)); do
  pgrep -x "$PROCESS" >/dev/null || break
  sleep 1
done
if pgrep -x "$PROCESS" >/dev/null; then
  die "LibreGet did not quit within ${QUIT_WAIT}s; nothing written"
fi

backup="$SETTINGS.bak-$(date +%F)"
[[ -e "$backup" ]] || cp -p "$SETTINGS" "$backup"

tmp="$(mktemp "$(dirname "$SETTINGS")/.settings.json.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
jq --slurpfile managed "$DATA" '.app_settings.download += $managed[0]' "$SETTINGS" >"$tmp"
chmod "$(stat -f %Lp "$SETTINGS")" "$tmp"
mv -f "$tmp" "$SETTINGS"

drift="$(drifted_keys)"
[[ -z "$drift" ]] || die "write did not converge, drift in: $(tr '\n' ' ' <<<"$drift")"

if [[ -n "$running" ]]; then
  open -g -a "$APP"
fi
echo "libreget-settings: ok — merged $(jq 'length' "$DATA") managed keys, backup ${backup##*/}"
