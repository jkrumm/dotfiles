#!/usr/bin/env bash
# colima-socket.test.sh — scripts/colima-socket.sh against a temp daemon plist and link, with launchctl and sudo stubbed.
#
# The sudo stub models the mini unattended: `sudo -n` passes for launchctl only (the passwordless list), anything
# else wants a password. Usage: scripts/colima-socket.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/colima-socket.sh"
TEMPLATE="$HERE/../colima/com.colima.docker-socket.plist.template"

pass=0
fail=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/colima-socket-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

export CS_DAEMON="$TMP/daemon.plist" CS_LINK="$TMP/docker.sock" CS_WAIT_TRIES=1
export STUB="$TMP"
HOME_DIR="$TMP/home"
mkdir -p "$HOME_DIR/.config/secrets"; echo cache > "$HOME_DIR/.config/secrets/backend"
TARGET="$HOME_DIR/.colima/docker-front.sock"

# The job is $STUB/job (its arguments, one per line); absent = not loaded.
cat > "$TMP/bin/launchctl" <<'STUBEOF'
#!/usr/bin/env bash
args_of() { awk '/<key>ProgramArguments<\/key>/{f=1;next} f&&/<\/array>/{exit} f&&/<string>/{gsub(/.*<string>|<\/string>.*/,"");print}' "$1"; }
case "$1" in
  print)
    [ -f "$STUB/job" ] || exit 113
    printf 'system/x = {\n\targuments = {\n'; sed 's/^/\t\t/' "$STUB/job"; printf '\t}\n}\n' ;;
  bootout) echo bootout >> "$STUB/calls"; rm -f "$STUB/job" ;;
  bootstrap)
    echo bootstrap >> "$STUB/calls"
    [ ! -f "$STUB/job" ] || { echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; }
    args_of "$3" > "$STUB/job"
    ln -sfn "$(sed -n 3p "$STUB/job")" "$CS_LINK" ;;
esac
STUBEOF
cat > "$TMP/bin/sudo" <<'STUBEOF'
#!/usr/bin/env bash
[ "$1" = -n ] && shift
if [ "$1" = launchctl ] && [ ! -f "$STUB/no-rules" ]; then "$@"; exit; fi
echo "sudo: a password is required" >&2
exit 1
STUBEOF
chmod +x "$TMP/bin/launchctl" "$TMP/bin/sudo"
PATH="$TMP/bin:$PATH"

render() { sed -e "s|__HOME__|$HOME_DIR|g" -e "s|__TARGET__|$TARGET|g" "$TEMPLATE"; }
converged() {
  render > "$CS_DAEMON"
  printf '/bin/ln\n-sfh\n%s\n/var/run/docker.sock\n' "$TARGET" > "$TMP/job"
  ln -sfn "$TARGET" "$CS_LINK"
  rm -f "$TMP/calls" "$TMP/no-rules"
}
run() { out="$(bash "$SCRIPT" "$TEMPLATE" "$HOME_DIR" 2>&1 < /dev/null)"; rc=$?; calls="$(tr '\n' ' ' 2>/dev/null < "$TMP/calls")"; }
expect() { # name, rc, substring of the output, calls
  if [[ $rc -eq $2 && "$out" == *"$3"* && "$calls" == "$4" && "$out" != *"password is required"* && "$out" != *"Bootstrap failed"* ]]; then
    ok "$1"
  else bad "$1" "rc=$rc calls=[$calls] $out"; fi
}

converged; run
expect "converged: no root command, no noise" 0 "(ok)" ""

converged; printf '/bin/ln\n-sf\n%s\n/var/run/docker.sock\n' "$TARGET" > "$TMP/job"; run
expect "a stale loaded job is reloaded" 0 "reloaded" "bootout bootstrap "

converged; rm "$TMP/job"; run
expect "an unloaded daemon is bootstrapped" 0 "reloaded" "bootstrap "

converged; rm "$CS_LINK"; run
expect "a missing link is restored by a reload" 0 "reloaded" "bootout bootstrap "

converged; echo "<!-- old -->" >> "$CS_DAEMON"; run
expect "a stale plist that needs a password warns, exit 0" 0 "make sudoers-install" ""

converged; rm "$TMP/job"; touch "$TMP/no-rules"; run
expect "an unloaded daemon that cannot be loaded fails" 1 "✗" ""

converged; rm "$CS_DAEMON" "$TMP/job" "$CS_LINK"; run
expect "no plist and no password fails" 1 "✗" ""

# The dev host before the owner installed the new plist: the old link keeps working, nothing is reloaded.
old="$HOME_DIR/.colima/default/docker.sock"
converged; TARGET="$old" converged; run
expect "an older plist and its link warn, exit 0, no reload" 0 "make sudoers-install" ""

echo op > "$HOME_DIR/.config/secrets/backend"; TARGET="$old"
converged; run
expect "without the activator the link is Colima's socket" 0 "(ok)" ""

echo "  $pass passed, $fail failed"
[[ $fail -eq 0 ]]
