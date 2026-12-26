#!/usr/bin/env bash
# kuma-push.test — hermetic regression suite for scripts/lib/kuma-push.sh.
#
# The push URL carries the monitor token in its path. Asserted: a fake curl sees
# no push URL in its argv (every user can read argv through ps), gets the URL as a
# quoted config line on the -K descriptor, and escapes a quote or a backslash in it;
# a real curl still pushes to a local HTTP server, with status and msg as the query.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/lib/kuma-push.sh"
[ -f "$LIB" ] || { echo "✗ $LIB not found"; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/kuma-push-test.XXXXXX") || exit 1
SRV=""
trap 'if [ -n "$SRV" ]; then kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; fi; rm -rf "$TMP"' EXIT

fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — got '$2', want '$3'"; fi
}
assert_contains() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 — missing '$3' in: $2"; fi
}
assert_not_contains() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 — unexpected '$3' in: $2"; fi
}

TOKEN="tok-s3cret-123"
export KP_ARGV="$TMP/argv.log" KP_CONFIG="$TMP/config.log"

# Fake curl on PATH: records every argv word, and the content of the -K config file.
mkdir -p "$TMP/fake"
cp "$HERE/kuma-push-fake-curl.sh" "$TMP/fake/curl" || { echo "✗ fake curl missing"; exit 1; }
chmod +x "$TMP/fake/curl"

# shellcheck source=lib/kuma-push.sh
source "$LIB"

echo "kuma_push_once keeps the push URL off curl's argv"
: > "$KP_ARGV"; : > "$KP_CONFIG"
PATH="$TMP/fake:$PATH" kuma_push_once 5 "https://kuma.example.com/api/push/$TOKEN" up "all good" \
  || bad "fake curl run returned non-zero"
assert_not_contains "no token in argv" "$(cat "$KP_ARGV")" "$TOKEN"
assert_contains "argv carries the -K descriptor" "$(cat "$KP_ARGV")" "-K"
assert_eq "config holds the URL, quoted" \
  "$(cat "$KP_CONFIG")" "url = \"https://kuma.example.com/api/push/$TOKEN\""

echo "kuma_push_once escapes quote and backslash in the URL"
: > "$KP_ARGV"; : > "$KP_CONFIG"
PATH="$TMP/fake:$PATH" kuma_push_once 5 'https://h.example.com/api/push/a"b\c' down "x" \
  || bad "fake curl run (escaping) returned non-zero"
assert_eq "config escapes \" and \\" \
  "$(cat "$KP_CONFIG")" 'url = "https://h.example.com/api/push/a\"b\\c"'

echo "a real curl still pushes, status and msg as the query"
python3 -I "$HERE/kuma-push-fake-server.py" "$TMP/req.log" > "$TMP/port" 2>"$TMP/srv.err" &
SRV=$!
for _ in $(seq 1 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
PORT=$(head -n1 "$TMP/port" 2>/dev/null)
if [ -z "$PORT" ]; then
  bad "local push server did not start: $(cat "$TMP/srv.err")"
else
  rc=0
  kuma_push_once 5 "http://127.0.0.1:$PORT/api/push/$TOKEN" up "disk 90% & rising" || rc=$?
  assert_eq "real push exits 0" "$rc" "0"
  assert_contains "real push arrives with status and msg" "$(cat "$TMP/req.log" 2>/dev/null)" \
    "/api/push/$TOKEN?status=up&msg=disk+90%25+%26+rising"
fi

echo
if [ "$fails" -eq 0 ]; then echo "✓ kuma-push: all checks pass"; exit 0; fi
echo "✗ kuma-push: $fails check(s) failed"; exit 1
