#!/bin/bash
# bun-move.test — hermetic suite for scripts/bun-move.sh: a stubbed brew and lsof in a temp prefix and HOME.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/bun-move-test.XXXXXX")" && pwd -P) || exit 1
trap 'rm -rf "$TMP"' EXIT
fails=0
ok()  { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; fails=$((fails + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — got '$2', want '$3'"; fi; }
assert_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 — '$3' not in: $2" ;; esac; }

P="$TMP/prefix"; H="$TMP/home"
mkdir -p "$P/bin" "$P/Cellar/bun/1.4.5/bin" "$P/Cellar/bun/1.5.0/bin" "$H"
for v in 1.4.5 1.5.0; do printf '#!/bin/sh\necho %s\n' "$v" > "$P/Cellar/bun/$v/bin/bun"; chmod +x "$P/Cellar/bun/$v/bin/bun"; done
ln -s ../Cellar/bun/1.4.5/bin/bun "$P/bin/bun"

CALLS="$TMP/brew.calls"
cat > "$TMP/brew" <<'STUB'
#!/bin/sh
echo "$* cleanup=${HOMEBREW_NO_INSTALL_CLEANUP:-unset}" >> "$CALLS"
if [ "$1" = upgrade ]; then ln -sf ../Cellar/bun/1.5.0/bin/bun "$HOMEBREW_PREFIX/bin/bun"; fi
STUB
chmod +x "$TMP/brew"
cat > "$TMP/lsof" <<'STUB'
#!/bin/sh
cat "$PROCS" 2>/dev/null
STUB
chmod +x "$TMP/lsof"
export CALLS PROCS="$TMP/procs"

mv_run() { env HOME="$H" HOMEBREW_PREFIX="$P" BUN_MOVE_BREW="$TMP/brew" BUN_MOVE_LSOF="$TMP/lsof" /bin/bash "$HERE/bun-move.sh" "$@" 2>&1; }

echo "upgrade"
printf 'p10\nn%s\n' "$P/Cellar/bun/1.4.5/bin/bun" > "$PROCS"
: > "$CALLS"
out=$(mv_run upgrade); rc=$?
assert_eq "upgrade: exit 0" 0 "$rc"
assert_eq "upgrade: one brew call, the formula only, install cleanup off" "upgrade oven-sh/bun/bun cleanup=1" "$(cat "$CALLS")"
assert_has "upgrade: prints both versions" "$out" "1.4.5 -> 1.5.0"
assert_has "upgrade: names the process on the old Cellar path" "$out" "10 $P/Cellar/bun/1.4.5/bin/bun"
printf 'p12\nn%s\n' "$P/Cellar/bun/1.5.0/bin/bun" > "$PROCS"
out=$(mv_run upgrade)
assert_has "upgrade: a process on the current path is not stale" "$out" "no bun process on an old path"

echo "cleanup"
printf 'p10\nn%s\n' "$P/Cellar/bun/1.4.5/bin/bun" > "$PROCS"; : > "$CALLS"
out=$(mv_run cleanup); rc=$?
assert_eq "old Cellar process: refuses" 1 "$rc"
assert_has "old Cellar process: names it" "$out" "10 $P/Cellar/bun/1.4.5/bin/bun"
assert_eq "old Cellar process: no brew call" "" "$(cat "$CALLS")"

ln -sf ../Cellar/bun/1.5.0/bin/bun "$P/bin/bun"
printf 'p13\nn%s\n' "$P/Cellar/bun/1.5.0/bin/bun" > "$PROCS"
: > "$CALLS"
out=$(mv_run cleanup); rc=$?
assert_eq "nothing on an old Bun: exit 0" 0 "$rc"
assert_eq "cleanup: one brew call, the formula only" "cleanup oven-sh/bun/bun cleanup=unset" "$(cat "$CALLS")"

rm "$P/bin/bun"; : > "$CALLS"
out=$(mv_run cleanup); rc=$?
assert_eq "no system bun: refuses" 1 "$rc"

echo
if [ "$fails" -eq 0 ]; then echo "bun-move: all passed"; else echo "bun-move: $fails failed"; exit 1; fi
