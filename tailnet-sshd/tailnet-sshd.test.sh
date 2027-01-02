#!/bin/bash
# Hermetic suite for tailnet-sshd.sh: the serve door comes back while sshd keeps running. Stub CLI, stub sshd, scratch HOME.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tailnet-sshd-test.XXXXXX") || exit 1
pid=""
cleanup() { [ -z "$pid" ] || { kill "$pid"; wait "$pid"; } 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }
# The limit only tells a hang from a slow run.
wait_for() { local n=0; until eval "$2"; do n=$((n + 1)); [ "$n" -lt 150 ] || { bad "$1"; sed 's/^/      /' "$TMP/err"; return 1; }; sleep 0.1; done; ok "$1"; }

# $TMP/door is the live serve config; $TMP/down makes every CLI call fail; $TMP/refuse makes only the assert fail.
cat > "$TMP/ts" <<STUB
#!/bin/bash
[ ! -e "$TMP/down" ] || exit 1
case "\$*" in
  "serve status --json") if [ -e "$TMP/door" ]; then echo '{"TCP":{"2222":{"TCPForward":"127.0.0.1:2222"}}}'; else echo '{}'; fi ;;
  "serve --bg --tcp 2222 tcp://127.0.0.1:2222") [ ! -e "$TMP/refuse" ] || exit 1; echo x >> "$TMP/asserts"; touch "$TMP/door" ;;
  *) echo "unexpected: \$*" >> "$TMP/unexpected"; exit 1 ;;
esac
STUB
printf '#!/bin/bash\necho $$ > "%s/sshd.pid"\nexec sleep 120\n' "$TMP" > "$TMP/sshd"
chmod +x "$TMP/ts" "$TMP/sshd"

echo "tailnet-sshd"
touch "$TMP/down"   # Tailscale is not up yet at login
HOME="$TMP" TAILSCALE_BIN="$TMP/ts" TAILNET_SSHD_BIN="$TMP/sshd" TAILNET_SSHD_DOOR_INTERVAL=0.2 \
  /bin/bash "$HERE/tailnet-sshd.sh" >/dev/null 2>"$TMP/err" &
pid=$!
wait_for "Tailscale down: sshd starts anyway" '[ -s "$TMP/sshd.pid" ]'
wait_for "Tailscale down: the log says unreadable" 'grep -q "door tcp:2222 unreadable" "$TMP/err"'
[ ! -e "$TMP/asserts" ] && ok "Tailscale down: nothing asserted" || bad "Tailscale down: asserted on an unreadable state"

rm "$TMP/down"
wait_for "Tailscale comes up: door asserted" '[ -e "$TMP/door" ]'

touch "$TMP/refuse"; rm "$TMP/door"
wait_for "logged out: the log says it could not be asserted" 'grep -q "could not be asserted" "$TMP/err"'
rm "$TMP/refuse"
wait_for "new login profile: door asserted again" '[ -e "$TMP/door" ]'
sleep 1
[ "$(wc -l < "$TMP/asserts" | tr -d ' ')" = 2 ] && ok "a present door is left alone" || bad "asserts: $(wc -l < "$TMP/asserts"), expected 2"
[ "$(cat "$TMP/sshd.pid")" = "$pid" ] && kill -0 "$pid" && ok "sshd kept its pid throughout" || bad "sshd was restarted"
[ ! -e "$TMP/unexpected" ] && ok "no other CLI call" || bad "$(cat "$TMP/unexpected")"

exit "$((fails > 0))"
