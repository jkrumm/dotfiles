#!/bin/bash
# ForkLift as the MacBook's file viewer (docs/macbook.md §ForkLift).
#   forklift-setup.sh        ForkLift answers "Reveal in Finder" and folder opens
#   forklift-setup.sh --off  hand both back to Finder
# It also writes ForkLift's own settings from config/forklift/ (One Zinc themes, Zed, Ghostty);
# `themes` holds every custom theme, so make one in the repo file, not the app.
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

# Preferences ForkLift keeps in its own domain; a running ForkLift keeps its own copy, so
# they are written only while it is closed. Favorites and tools live in its database instead.
#   themes, editors   JSON blobs from config/forklift/ (ForkLift stores them as data)
#   theme             the One Zinc Dark id from themes.json (ForkLift has one theme, not a light/dark pair)
#   TerminalApplication 5 = Ghostty in its Settings → General picker
#   cloudSync         off: favorites stay local (one Mac); iCloud kept rows the UI could not delete
config="$(cd "$(dirname "$0")/.." && pwd)/config/forklift"
plan=$(/usr/bin/python3 -I -c '
import json, plistlib, subprocess, sys
cfg = sys.argv[1]
blob = lambda f: json.dumps(json.load(open(f"{cfg}/{f}")), separators=(",", ":")).encode()
want = {
    "themes": blob("themes.json"),
    "editors": blob("editors.json"),
    "theme": json.load(open(f"{cfg}/themes.json"))[0]["id"],
    "TerminalApplication": 5,
    "cloudSync": False,
}
out = subprocess.run(["defaults", "export", sys.argv[2], "-"], capture_output=True).stdout
have = plistlib.loads(out) if out else {}
for key, value in want.items():
    current = have.get(key)
    if isinstance(value, bytes) and isinstance(current, bytes):
        try:
            current = json.dumps(json.loads(current), separators=(",", ":")).encode()
        except ValueError:
            pass
    if current == value:
        continue
    if isinstance(value, bytes):
        print(key, "-data", value.hex())
    elif isinstance(value, bool):
        print(key, "-bool", "true" if value else "false")
    elif isinstance(value, int):
        print(key, "-int", value)
    else:
        print(key, "-string", value)
' "$config" "$FORKLIFT")
if [ -z "$plan" ]; then
  echo "    ✓ ForkLift settings: One Zinc, Zed, Ghostty"
elif pgrep -xq ForkLift; then
  echo "    ↳ ForkLift settings: quit ForkLift and re-run make forklift-setup"
else
  while read -r key type value; do
    defaults write "$FORKLIFT" "$key" "$type" "$value"
  done <<<"$plan"
  echo "    ✓ ForkLift settings written: One Zinc, Zed, Ghostty"
fi
