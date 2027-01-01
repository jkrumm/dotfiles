#!/bin/bash
# Hermetic test for the boot path: herdr-core-start.sh (stray replaced only when idle) and config/zsh/core-gate.zsh
# (an ssh dial starts no core). Stub ps / nc / hc / herdr-core over one state file, no live core touched.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "herdr-core-start.test.sh: FAIL: $*" >&2; cat "$T/out" 2>/dev/null >&2; exit 1; }

mkdir -p "$T/bin"
# state: down | stray | born
cat > "$T/bin/nc" <<'S'
#!/bin/bash
[ "$(cat "$STATE")" != down ]
S
cat > "$T/bin/ps" <<'S'
#!/bin/bash
[ -z "${PS_FAIL:-}" ] || exit 1
core() { [ "$(cat "$STATE")" != born ] || echo "$1/x/Herdr Core.app/Contents/MacOS/herdr-core --hc-launchd /tmp/hc-launchd-1/ready"; }
case "$*" in
  *pid=,ppid=*) echo "1 0 /sbin/launchd"; core "50 1 "; cat "$PROCS" ;;
  *) echo "0 /sbin/launchd"; core "1 " ;;
esac
S
cat > "$T/bin/hc" <<'S'
#!/bin/bash
echo "hc $*" >> "$CALLS"
case "$*" in
  "server stop") echo down > "$STATE" ;;
  "ls --json") echo "{\"terminals\":${TERMINALS:-[]}}" ;;
esac
S
cat > "$T/bin/herdr-core" <<'S'
#!/bin/bash
echo "serve" >> "$CALLS"
# RACE: a client gets there first, once
if [ -n "${RACE:-}" ] && [ ! -e "$CALLS.raced" ]; then touch "$CALLS.raced"; echo stray > "$STATE"; else echo born > "$STATE"; fi
S
chmod +x "$T/bin/"*
export NC_BIN="$T/bin/nc" PS_BIN="$T/bin/ps" HC_BIN="$T/bin/hc" CORE_BIN="$T/bin/herdr-core" HC_SOCKET="$T/sock" \
  STATE="$T/state" CALLS="$T/calls" PROCS="$T/procs" CORE_START_INTERVAL=0 CORE_START_WAIT=2

holder='100 1 /x/Herdr Core.app/Contents/MacOS/herdr-core hold --socket /s/default.holder.1.sock'
idle() { printf '%s\n' "$holder" '101 100 /bin/zsh -l' '102 100 -zsh' > "$PROCS"; }
run() { echo "$1" > "$STATE"; : > "$CALLS"; rm -f "$CALLS.raced"; /bin/bash "$HERE/herdr-core-start.sh" > "$T/out" 2>&1; rc=$?; calls=$(tr '\n' ';' < "$CALLS"); }

idle; run born
[ "$rc" = 0 ] && [ -z "$calls" ] || fail "a healthy core is untouched: rc=$rc calls=$calls"
run down
[ "$rc" = 0 ] && [ "$calls" = "serve;" ] || fail "no core: serve. rc=$rc calls=$calls"
run stray
[ "$rc" = 0 ] && [ "$calls" = "hc server stop;serve;" ] && [ "$(cat "$STATE")" = born ] || fail "idle stray is replaced: rc=$rc calls=$calls"
RACE=1 run down
[ "$rc" = 0 ] && [ "$calls" = "serve;hc server stop;serve;" ] || fail "a client winning the serve is replaced: rc=$rc calls=$calls"

# A program in a shell, a program as the terminal itself, a shell running a command: all left alone and named.
for extra in '200 101 claude --resume x' '200 100 claude --dangerously-skip-permissions' '200 100 /bin/sh -c make check'; do
  idle; echo "$extra" >> "$PROCS"; run stray
  [ "$rc" = 1 ] && [ -z "$calls" ] && [ "$(cat "$STATE")" = stray ] || fail "busy stray ($extra) must stay: rc=$rc calls=$calls"
  grep -qF "${extra#* * }" "$T/out" && grep -q "left alone" "$T/out" || fail "busy stray must be reported ($extra)"
done
PS_FAIL=1 run stray
[ "$rc" = 1 ] && [ -z "$calls" ] || fail "an unreadable process table keeps the stray: rc=$rc calls=$calls"
: > "$PROCS"; TERMINALS='[{}]' run stray
[ "$rc" = 1 ] && [ "$(cat "$STATE")" = stray ] || fail "terminals without a recognised holder keep the stray: rc=$rc calls=$calls"
: > "$PROCS"; run stray
[ "$rc" = 0 ] && [ "$(cat "$STATE")" = born ] || fail "a stray without terminals is replaced: rc=$rc calls=$calls"

# The gate, as ssh runs it: zsh -c with ~/.zshenv sourcing the file.
if command -v zsh >/dev/null; then
  mkdir -p "$T/home/.config/secrets"
  echo cache > "$T/home/.config/secrets/backend"
  echo "source ${HERE%/scripts}/config/zsh/core-gate.zsh" > "$T/home/.zshenv"
  # the link's own command line, with `true` standing in for the connect
  link="sh -c 'p=herdr-core; exec true connect'"
  gate() { echo "$1" > "$STATE"; HOME="$T/home" ZDOTDIR="$T/home" XDG_CONFIG_HOME="$T/home/.config" SSH_CONNECTION="${SSH-a b c d}" zsh -c "$2" > "$T/out" 2>&1; rc=$?; }
  gate down "$link"; [ "$rc" = 75 ] && grep -q "must not start one" "$T/out" || fail "a dial with no core is refused: rc=$rc"
  gate down 'hc connect'; [ "$rc" = 75 ] || fail "hc connect with no core is refused: rc=$rc"
  gate born "$link"; [ "$rc" = 0 ] || fail "a dial to a running core passes: rc=$rc"
  gate down 'true'; [ "$rc" = 0 ] || fail "other ssh commands pass: rc=$rc"
  SSH='' gate down "$link"; [ "$rc" = 0 ] || fail "a local shell passes: rc=$rc"
  echo op > "$T/home/.config/secrets/backend"
  gate down "$link"; [ "$rc" = 0 ] || fail "not the dev host: rc=$rc"
else
  echo "  · zsh missing: gate cases skipped"
fi
echo "herdr-core-start.test.sh: ok"
