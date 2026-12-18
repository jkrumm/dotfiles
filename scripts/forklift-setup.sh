#!/bin/bash
# ForkLift as the MacBook's file viewer (docs/macbook.md §ForkLift).
#   forklift-setup.sh        ForkLift answers "Reveal in Finder" and folder opens
#   forklift-setup.sh --off  hand both back to Finder
# It also installs the One Zinc themes (config/forklift/themes.json, ForkLift's own `themes`
# preference, which holds every custom theme: make one in the repo file, not the app).
# Idempotent; a no-op on the mini and on a Mac without ForkLift. Apps read the
# setting at launch, so a running app picks it up after a restart (or a re-login).
set -euo pipefail

FORKLIFT=com.binarynights.ForkLift
FINDER=com.apple.finder
LS_DOMAIN=com.apple.LaunchServices/com.apple.launchservices.secure
APP="$HOME/Applications/ForkLift.app"

backend=$(tr -d '[:space:]' < "$HOME/.config/secrets/backend" 2>/dev/null || true)
if [ "$backend" != "op" ]; then
  echo "    ↳ ForkLift: skipped (MacBook only)"
  exit 0
fi

# Leave exactly one public.folder handler, for $1; every other handler is replayed as it was.
set_folder_handler() {
  local current
  current=$(defaults export "$LS_DOMAIN" - 2>/dev/null || true)
  [ -n "$current" ] || current='<plist version="1.0"><dict/></plist>'
  /usr/bin/python3 -I -c '
import plistlib, sys
bundle = sys.argv[1]
prefs = plistlib.loads(sys.stdin.buffer.read())
handlers = prefs.get("LSHandlers", [])
folder = [h for h in handlers if h.get("LSHandlerContentType") == "public.folder"]
if [h.get("LSHandlerRoleAll") for h in folder] == [bundle]:
    sys.exit(3)
handlers = [h for h in handlers if h.get("LSHandlerContentType") != "public.folder"]
handlers.append({"LSHandlerContentType": "public.folder", "LSHandlerRoleAll": bundle})
prefs["LSHandlers"] = handlers
sys.stdout.buffer.write(plistlib.dumps(prefs))' "$1" <<<"$current" > "$TMP" && defaults import "$LS_DOMAIN" "$TMP" \
    || [ $? -eq 3 ]
}

point_at() {
  local bundle=$1
  if [ "$bundle" = "$FINDER" ]; then defaults delete -g NSFileViewer 2>/dev/null || true
  else defaults write -g NSFileViewer -string "$bundle"; fi
  set_folder_handler "$bundle"
}

TMP=$(mktemp -t forklift-ls)
trap 'rm -f "$TMP"' EXIT

if [ "${1:-}" = "--off" ]; then
  point_at "$FINDER"
  echo "    ✓ Finder is the file viewer again (restart apps to pick it up)"
  exit 0
fi

if [ ! -d "$APP" ]; then
  echo "    ↳ ForkLift: not installed at $APP (brew bundle installs it), skipped"
  exit 0
fi
point_at "$FORKLIFT"
echo "    ✓ ForkLift is the file viewer (Reveal in Finder, folder opens)"

# A running ForkLift keeps its own copy of the preference, so write only while it is closed.
themes=$(/usr/bin/python3 -I -c 'import json, sys
sys.stdout.write(json.dumps(json.load(open(sys.argv[1])), separators=(",", ":")).encode().hex())' \
  "$(cd "$(dirname "$0")/.." && pwd)/config/forklift/themes.json")
current=$(defaults export "$FORKLIFT" - 2>/dev/null | /usr/bin/python3 -I -c 'import plistlib, sys
sys.stdout.write(plistlib.loads(sys.stdin.buffer.read()).get("themes", b"").hex())' 2>/dev/null || true)
if [ "$current" = "$themes" ]; then
  echo "    ✓ ForkLift themes: One Zinc"
elif pgrep -xq ForkLift; then
  echo "    ↳ ForkLift themes: quit ForkLift and re-run make forklift-setup"
else
  defaults write "$FORKLIFT" themes -data "$themes"
  echo "    ✓ ForkLift themes: One Zinc installed (pick them in Settings → Themes)"
fi
