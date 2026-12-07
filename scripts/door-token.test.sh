#!/usr/bin/env bash
# Hermetic test of door-token.sh: a temp door-token file and a fake secrets-run.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir "$TMP/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$FAKE_TOKEN"\n' >"$TMP/bin/secrets-run"
chmod +x "$TMP/bin/secrets-run"
export PATH="$TMP/bin:$PATH" AGW_DOOR_CALLERS_FILE="$TMP/door-tokens"
TOKEN=$(printf 'a%.0s' {1..64})
export FAKE_TOKEN=$TOKEN

fail() { echo "door-token test: $*" >&2; exit 1; }
run() { bash "$HERE/door-token.sh" mail-core op://v/i/f; }

run >/dev/null || fail "a missing file must not fail setup"
[[ ! -e $AGW_DOOR_CALLERS_FILE ]] || fail "a missing file must not be created"

printf 'hermes=keep\nmail-core=old' >"$AGW_DOOR_CALLERS_FILE"
chmod 600 "$AGW_DOOR_CALLERS_FILE"
out=$(run)
[[ $out != *"$TOKEN"* ]] || fail "the token was printed"
[[ $(cat "$AGW_DOOR_CALLERS_FILE") == "hermes=keep"$'\n'"mail-core=$TOKEN" ]] || fail "the line was not replaced"
[[ -n $(command find "$AGW_DOOR_CALLERS_FILE" -perm 600) ]] || fail "the mode is not 0600"
[[ -z $(run) ]] || fail "a second run is not a no-op"
printf 'mail-core=old\n' >>"$AGW_DOOR_CALLERS_FILE"
run >/dev/null
[[ $(grep -c '^mail-core=' "$AGW_DOOR_CALLERS_FILE") == 1 ]] || fail "a second line for the caller was left"

FAKE_TOKEN=short
! run >/dev/null 2>&1 || fail "a short value must be refused"
grep -q "mail-core=$TOKEN" "$AGW_DOOR_CALLERS_FILE" || fail "a refused value changed the file"
echo "door-token: ok"
