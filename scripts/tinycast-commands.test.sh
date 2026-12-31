#!/usr/bin/env bash
# The launcher's custom commands (config/tinycast/defaults.json customCommands). Every command runs under zsh with a
# fake home and a fake paper as the only ones on PATH: no scene, speaker or printer is touched. Hermetic.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="$ROOT/config/tinycast/defaults.json"
ZSH="$(command -v zsh)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"
ln -s "$(command -v jq)" "$TMP/bin/jq"

fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

# FAKE_MODE: ok, stderr (refuses the way homeclaw does) or json (refuses on stdout the way paper does).
cat >"$TMP/bin/home" <<'EOF'
#!/bin/sh
(IFS='|'; printf '%s\n' "home|$*" >>"$FAKE_LOG")
case $FAKE_MODE in
  stderr) echo "Error: refused" >&2; exit 1 ;;
  json) echo '{"ok":false,"message":"refused"}'; exit 1 ;;
esac
case $1 in
  audio) echo '{"status":"playing","volume":50,"track":"Song","artists":["One","Two"]}' ;;
  *) echo '{"success":true}' ;;
esac
EOF
cat >"$TMP/bin/paper" <<'EOF'
#!/bin/sh
(IFS='|'; printf '%s\n' "paper|$*" >>"$FAKE_LOG")
case $FAKE_MODE in
  stderr) echo "Error: refused" >&2; exit 1 ;;
  json) echo '{"ok":false,"message":"refused"}'; exit 1 ;;
esac
echo '{"ok":true,"message":"Cancelled 2 print jobs"}'
EOF
chmod +x "$TMP/bin/home" "$TMP/bin/paper"

# run <mode> <command>: sets rc, out, err and call (what the fake was asked). -f skips the shell's startup files.
run() {
  : >"$TMP/log"
  env -i HOME="$TMP/home" PATH="$TMP/bin:/usr/bin:/bin" FAKE_LOG="$TMP/log" FAKE_MODE="$1" \
    "$ZSH" -f -c "$2" </dev/null >"$TMP/out" 2>"$TMP/err"
  rc=$?
  out="$(cat "$TMP/out")"
  err="$(cat "$TMP/err")"
  call="$(cat "$TMP/log")"
}

# Nothing below runs unless the fakes are what the commands would find.
run ok 'command -v home paper'
[ "$out" = "$TMP/bin/home
$TMP/bin/paper" ] || { echo "FAIL: the fakes are not first on PATH: $out"; exit 1; }

q() { jq -r "$1" "$CONFIG"; }
commands='.customCommands["$json"]'
[ "$(q "$commands | length")" = 18 ] || fail "expected 18 commands"
[ -z "$(q "${commands}[].id" | sort | uniq -d)" ] || fail "ids are not unique"
[ -z "$(q "${commands}[].name" | tr '[:upper:]' '[:lower:]' | sort | uniq -d)" ] || fail "names are not unique"
[ "$(q "$commands | all(.showsConfirmation and (.requiresConfirmation | not) and (.id == (.id | ascii_upcase))
  and (.iconSymbol | length > 0))")" = true ] || fail "a command has the wrong flags, a lower-case id or no icon"
cancel="$(q "${commands}[] | select(.name == \"Cancel Print Jobs\") | .id | ascii_downcase")"
[ "$(q ".launcherAliases[\"custom-command:$cancel\"]")" = pc ] || fail "alias pc is not on Cancel Print Jobs"

# name|the call the fake gets|the line shown on success
while IFS='|' read -r name want line; do
  command="$(jq -r --arg name "$name" "${commands}[] | select(.name == \$name) | .command" "$CONFIG")"
  [ -n "$command" ] || { fail "$name: no such command"; continue; }
  want="${want// /|}"
  want="${want//_/ }"

  run ok "$command"
  [ "$rc" = 0 ] || fail "$name: exit $rc ($err)"
  [ "$call" = "$want" ] || fail "$name: called '$call', wanted '$want'"
  last="$(printf '%s\n' "$out" | tail -n 1)"
  [ "$last" = "$line" ] || fail "$name: shows '$last', wanted '$line'"
  case $out in *[{}]*) fail "$name: a brace on stdout: $out" ;; esac

  for mode in stderr json; do
    # home trigger and home set refuse on stderr (seen with an unknown scene and accessory), so their commands drop
    # stdout. The others forward a refusal printed on stdout to stderr.
    case "$mode $want" in "json home|trigger"* | "json home|set"*) continue ;; esac
    run "$mode" "$command"
    [ "$rc" != 0 ] || fail "$name ($mode refusal): exit 0"
    case $err in *refused*) ;; *) fail "$name ($mode refusal): stderr says '$err'" ;; esac
    [ -z "$out" ] || fail "$name ($mode refusal): stdout says '$out'"
  done
done <<'EOF'
Arbeit|home trigger Arbeit|Arbeit
Aus|home trigger Aus|Aus
Bett Dunkel|home trigger Bett_Dunkel|Bett Dunkel
Bett Hell|home trigger Bett_Hell|Bett Hell
Chill|home trigger Chill|Chill
Gute Nacht|home trigger Gute_Nacht|Gute Nacht
Guten Morgen|home trigger Guten_Morgen|Guten Morgen
Hell|home trigger Hell|Hell
TV|home trigger TV|TV
Nami Comes Along|home set Nami_zu_Hause power false|Nami kommt mit
Nami Stays Home|home set Nami_zu_Hause power true|Nami bleibt zu Hause
Spotify Play/Pause|home audio toggle|Song — One, Two
Spotify Next|home audio next|Song — One, Two
Spotify Previous|home audio prev|Song — One, Two
Spotify Louder|home audio volume +10|Volume 50 %
Spotify Quieter|home audio volume -10|Volume 50 %
Spotify Play on Mine|home audio take|Song — One, Two
Cancel Print Jobs|paper print cancel --all|Cancelled 2 print jobs
EOF

[ "$fails" = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "tinycast-commands: ok"
