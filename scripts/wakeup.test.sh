#!/usr/bin/env bash
# wakeup.test.sh — hermetic test for scripts/wakeup.sh under launchd's default PATH, what sleepwatcher hands it.
#
# A copy of the hook runs with BREW pointed at a stub Homebrew (whose bin holds the only `bun`) and /bin/sleep at a
# stub, so neither the real caddy nor the real pauses run. Its two report programs are `env bun` scripts in a temp HOME.
#
# Usage: scripts/wakeup.test.sh   (exit 0 = all pass)
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0
fail=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wakeup-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
BREW="$TMP/brew"
H="$TMP/home"
mkdir -p "$BREW/bin" "$H/.local/bin" "$H/Library/Logs" "$TMP/repo/scripts"

sed -e "s|^BREW=.*|BREW=$BREW|" -e "s|/bin/sleep |$BREW/bin/sleep |g" "$HERE/wakeup.sh" >"$TMP/repo/scripts/wakeup.sh"
if grep -q "^BREW=$BREW\$" "$TMP/repo/scripts/wakeup.sh" && ! grep -Eq '(^|[ (])/bin/sleep ' "$TMP/repo/scripts/wakeup.sh"; then
  ok "the copy uses the stub brew and sleep"
else
  bad "the copy uses the stub brew and sleep"
  exit 1
fi

stub() { printf '#!/bin/sh\n%s\n' "$2" >"$1"; chmod +x "$1"; }
stub "$BREW/bin/caddy" 'exit 0'
stub "$BREW/bin/sleep" 'exit 0'
# The stub bun: record the call, and say something on stderr for the hook to keep.
stub "$BREW/bin/bun" 'n=${1##*/}; echo "$n stderr line" >&2; shift; echo "$*" >"$HOME/$n.ran"'
for tool in jobs-grade claude-account; do
  printf '#!/usr/bin/env bun\n' >"$H/.local/bin/$tool"
  chmod +x "$H/.local/bin/$tool"
done

env -i HOME="$H" PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh "$TMP/repo/scripts/wakeup.sh" </dev/null >/dev/null 2>&1

# Both steps are backgrounded: wait for them, bounded.
for _ in $(seq 1 100); do
  [[ -s "$H/jobs-grade.ran" && -s "$H/claude-account.ran" ]] && break
  sleep 0.1
done

check() { # <tool> <args> <log>
  local got
  got="$(cat "$H/$1.ran" 2>/dev/null)"
  if [[ "$got" == "$2" ]]; then ok "$1 starts with $2"; else bad "$1 starts with $2" "got [$got]"; fi
  if grep -q "$1 stderr line" "$H/Library/Logs/$3" 2>/dev/null; then ok "$1 stderr is kept in $3"; else bad "$1 stderr is kept in $3"; fi
}
check jobs-grade --notify wakeup-jobs-grade.log
check claude-account "health --wake" wakeup-claude-account.log

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
