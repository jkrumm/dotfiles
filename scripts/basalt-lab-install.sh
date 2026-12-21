#!/bin/bash
# basalt-lab-install.sh: runs on the MacBook as com.jkrumm.basalt-lab-install (WatchPaths on the inbox, then every 300 s).
# Installs what the dev host pushed with `macbook-file put` into ~/Inbox/mini/basalt-lab/:
#   app-<arm>-<version>.zip    a Developer ID signed .app  -> ~/Applications/Basalt Lab/<Name>.app
#   tool-<name>-<version>.zip  a tool's files              -> ~/BasaltLab/bin/<name>/<version>, `current` moved to it
#   rating-<campaign>.zip      a rating set               -> ~/BasaltLab/rating/<campaign>/
# Each zip comes with a <zip>.sha256 sidecar, sent last: a zip without one waits.
#   installed  -> the zip and its sidecar move to basalt-lab/done/
#   refused    -> they move to basalt-lab/rejected/, with a .why file beside them
#   deferred   -> they stay: ~/BasaltLab/run.lock exists, or the zip is still growing
# An app install also rewrites ~/Applications/Basalt Lab/installed.json. The dataset is fetched once per manifest.
# Teardown: make basalt-lab-teardown. Plan nl-deliver-macbook; the delivery spike is basalt-native-lab docs/spikes/delivery.md.
#
# Test seams (tests only): BASALT_LAB_INBOX, BASALT_LAB_SETTLE_S (seconds the zip size must hold; 2 by default).
# Runs under the MacBook's /bin/bash 3.2: no associative arrays, no mapfile, no lowercase expansion.
set -u

INBOX="${BASALT_LAB_INBOX:-$HOME/Inbox/mini/basalt-lab}"
LAB_HOME="$HOME/BasaltLab"
APPS="$HOME/Applications/Basalt Lab"
LOCK="$LAB_HOME/run.lock"
TEAM_PIN="$LAB_HOME/team-id"
SETTLE="${BASALT_LAB_SETTLE_S:-2}"
ZIP=""
STAGE=""

say() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*"; }

# valid: one word of letters, digits, dots, dashes and underscores; no leading dot or dash, no ".."
valid() {
  case "$1" in
    "" | . | .. | *..* | *[!A-Za-z0-9._-]* | [.-]*) return 1 ;;
  esac
  return 0
}

locked() { [ -e "$LOCK" ]; }

defer_if_locked() { # a swap is refused while a run holds the lock; the zip stays for the next run
  if ! locked; then return 0; fi
  say "$(basename "$ZIP") deferred: run.lock is held"
  drop_stage
  return 1
}

drop_stage() {
  if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
  STAGE=""
}

reject() { # reject <why>: the zip and its sidecar move to rejected/, with the reason beside them
  local base
  base=$(basename "$ZIP")
  mkdir -p "$INBOX/rejected"
  mv -f "$ZIP" "$INBOX/rejected/$base"
  if [ -f "$ZIP.sha256" ]; then mv -f "$ZIP.sha256" "$INBOX/rejected/$base.sha256"; fi
  printf '%s\n' "$1" >"$INBOX/rejected/$base.why"
  say "rejected $base: $1"
  drop_stage
}

finish() { # the zip and its sidecar move to done/
  local base
  base=$(basename "$ZIP")
  mkdir -p "$INBOX/done"
  mv -f "$ZIP" "$INBOX/done/$base"
  if [ -f "$ZIP.sha256" ]; then mv -f "$ZIP.sha256" "$INBOX/done/$base.sha256"; fi
  drop_stage
}

settled() { # the size holds for SETTLE seconds: macbook-file put streams a tar
  local before after
  before=$(stat -f %z "$ZIP") || return 1
  sleep "$SETTLE"
  after=$(stat -f %z "$ZIP") || return 1
  [ "$before" = "$after" ]
}

write_installed() { # installed.json: one record per arm under ~/BasaltLab/installed/
  local f n=0
  mkdir -p "$APPS"
  {
    printf '{"apps":['
    for f in "$LAB_HOME"/installed/*.json; do
      [ -f "$f" ] || continue
      if [ "$n" -gt 0 ]; then printf ','; fi
      tr -d '\n' <"$f"
      n=$((n + 1))
    done
    printf ']}\n'
  } >"$APPS/installed.json.tmp" && mv -f "$APPS/installed.json.tmp" "$APPS/installed.json"
}

install_app() { # install_app <arm> <version>: STAGE holds the unpacked zip
  local arm="$1" ver="$2" app="" c name team pin bundle short build labsha quarantine
  for c in "$STAGE"/*.app; do
    if [ -d "$c" ]; then app="$c"; break; fi
  done
  if [ -z "$app" ]; then reject "no .app in the zip"; return 0; fi
  name=$(basename "$app")
  if [ "$(printf '%s' "$name" | tr -d '"')" != "$name" ]; then reject "quote in the app name"; return 0; fi
  if ! codesign --verify --deep --strict "$app" >/dev/null 2>&1; then reject "signature does not verify: $name"; return 0; fi
  team=$(codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -1)
  if [ -z "$team" ]; then reject "no TeamIdentifier in $name"; return 0; fi
  if [ -f "$TEAM_PIN" ]; then
    pin=$(cat "$TEAM_PIN")
    if [ "$pin" != "$team" ]; then reject "Team ID $team, pinned $pin"; return 0; fi
  fi
  bundle=$(defaults read "$app/Contents/Info" CFBundleIdentifier 2>/dev/null)
  short=$(defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null)
  build=$(defaults read "$app/Contents/Info" CFBundleVersion 2>/dev/null)
  labsha=$(defaults read "$app/Contents/Info" LabSha 2>/dev/null)
  if [ "$short" != "$ver" ]; then reject "$name says version ${short:-none}, the zip name says $ver"; return 0; fi
  if ! valid "$bundle" || ! valid "$build" || ! valid "$labsha"; then reject "Info.plist of $name lacks a bundle id, build or LabSha"; return 0; fi
  defer_if_locked || return 0
  mkdir -p "$APPS"
  if [ -e "$APPS/$name" ]; then
    rm -rf "${APPS:?}/$name.previous"
    mv "$APPS/$name" "$APPS/$name.previous"
  fi
  if ! mv "$app" "$APPS/$name"; then
    if [ -e "$APPS/$name.previous" ]; then mv "$APPS/$name.previous" "$APPS/$name"; fi
    reject "could not move $name into place"; return 0
  fi
  if xattr -p com.apple.quarantine "$APPS/$name" >/dev/null 2>&1; then quarantine=present; else quarantine=absent; fi
  if [ ! -f "$TEAM_PIN" ]; then printf '%s\n' "$team" >"$TEAM_PIN"; say "pinned Team ID $team"; fi
  mkdir -p "$LAB_HOME/installed"
  printf '{"arm":"%s","name":"%s","bundle":"%s","version":"%s","build":"%s","labsha":"%s","installed_at":"%s","quarantine":"%s"}\n' "$arm" "$name" "$bundle" "$short" "$build" "$labsha" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$quarantine" >"$LAB_HOME/installed/$arm.json"
  write_installed
  say "installed $name $short (arm $arm, quarantine $quarantine)"
  finish
}

install_tool() { # install_tool <name> <version>
  local name="$1" ver="$2"
  defer_if_locked || return 0
  mkdir -p "$LAB_HOME/bin/$name"
  rm -rf "${LAB_HOME:?}/bin/$name/$ver"
  if ! mv "$STAGE" "$LAB_HOME/bin/$name/$ver"; then reject "could not move $name $ver into place"; return 0; fi
  ln -sfn "$ver" "$LAB_HOME/bin/$name/current"
  say "installed tool $name $ver"
  finish
}

install_rating() { # install_rating <campaign>
  local campaign="$1"
  defer_if_locked || return 0
  mkdir -p "$LAB_HOME/rating"
  rm -rf "${LAB_HOME:?}/rating/$campaign"
  if ! mv "$STAGE" "$LAB_HOME/rating/$campaign"; then reject "could not move rating set $campaign into place"; return 0; fi
  say "installed rating set $campaign"
  finish
}

process_zip() { # process_zip <zip>
  local base kind="" arm="" name="" ver="" want
  ZIP="$1"
  base=$(basename "$ZIP")
  [ -f "$ZIP.sha256" ] || return 0 # the sidecar is sent last: wait for it
  if [[ "$base" =~ ^app-([^-]+)-(.+)[.]zip$ ]]; then
    kind=app
    arm="${BASH_REMATCH[1]}"
    ver="${BASH_REMATCH[2]}"
    if ! valid "$arm" || ! valid "$ver"; then reject "app name needs a valid arm and version"; return 0; fi
  elif [[ "$base" =~ ^tool-(.+)-([^-]+)[.]zip$ ]]; then
    kind=tool
    name="${BASH_REMATCH[1]}"
    ver="${BASH_REMATCH[2]}"
    if ! valid "$name" || ! valid "$ver"; then reject "tool name needs a valid name and version"; return 0; fi
  elif [[ "$base" =~ ^rating-(.+)[.]zip$ ]]; then
    kind=rating
    name="${BASH_REMATCH[1]}"
    if ! valid "$name"; then reject "rating campaign name is not valid"; return 0; fi
  else
    reject "name is not app-, tool- or rating-"; return 0
  fi
  if ! settled; then say "$base still growing, the next run takes it"; return 0; fi
  want=$(awk 'NR == 1 { print $1 }' "$ZIP.sha256")
  if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then reject "sidecar holds no sha256"; return 0; fi
  if [ "$want" != "$(shasum -a 256 "$ZIP" | cut -d' ' -f1)" ]; then reject "sha256 mismatch: sidecar $want"; return 0; fi
  if ! unzip -tq "$ZIP" >/dev/null 2>&1; then reject "not a readable zip"; return 0; fi
  if locked; then say "$base deferred: run.lock is held"; return 0; fi
  STAGE=$(mktemp -d "$LAB_HOME/stage.XXXXXX") || { say "no stage dir for $base"; return 0; }
  if ! ditto -x -k "$ZIP" "$STAGE" >/dev/null 2>&1; then reject "ditto could not unpack it"; return 0; fi
  case "$kind" in
    app) install_app "$arm" "$ver" ;;
    tool) install_tool "$name" "$ver" ;;
    rating) install_rating "$name" ;;
  esac
}

fetch_dataset() { # once per manifest: lab dataset fetch, then verify, then a marker named for the manifest's sha256
  local lab="$LAB_HOME/bin/lab/current/lab" manifest sum marker
  [ -x "$lab" ] || return 0
  manifest="$LAB_HOME/bin/lab/current/dataset/manifest.json"
  if [ ! -f "$manifest" ]; then say "dataset: no manifest beside lab, not fetched"; return 0; fi
  sum=$(shasum -a 256 "$manifest" | cut -d' ' -f1)
  marker="$LAB_HOME/dataset/.fetched-$sum"
  if [ -f "$marker" ]; then return 0; fi
  if locked; then say "dataset deferred: run.lock is held"; return 0; fi
  mkdir -p "$LAB_HOME/dataset"
  if BASALT_LAB_HOME="$LAB_HOME" "$lab" dataset fetch && BASALT_LAB_HOME="$LAB_HOME" "$lab" dataset verify; then
    : >"$marker"
    say "dataset fetched and verified (manifest ${sum:0:12})"
  else
    say "dataset fetch or verify failed; the next run retries"
  fi
}

main() {
  mkdir -p "$INBOX" "$LAB_HOME" || { say "cannot create $INBOX or $LAB_HOME"; exit 1; }
  shopt -s nullglob
  for zip in "$INBOX"/*.zip; do
    process_zip "$zip"
  done
  shopt -u nullglob
  fetch_dataset
}

main
