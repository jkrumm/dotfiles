#!/bin/bash
# Hermetic suite for vps-steps-trim.sh: ssh is a stub that runs the remote script locally against a fake df, pgrep and HOME.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
check() { local name=$1; shift; if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi; }
has() { printf '%s' "$out" | grep -q -- "$1"; }

mkdir -p "$TMP/bin" "$TMP/home/factory-steps/.cache/bun/pkg" "$TMP/home/factory-steps/basalt-ui/1"
dd if=/dev/zero of="$TMP/home/factory-steps/.cache/bun/pkg/blob" bs=1024 count=2048 2>/dev/null
# the stub ssh drops its options and the host, then runs the remote shell with the fake commands first on PATH
cat > "$TMP/ssh" <<'STUB'
#!/bin/sh
while [ "$1" = "-o" ]; do shift 2; done
shift
HOME="$FAKE_HOME" PATH="$FAKE_BIN:$PATH" exec "$@"
STUB
cat > "$TMP/bin/df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda2 100 %s 10 %s%% /\n' "$FAKE_PCT" "$FAKE_PCT"
STUB
cat > "$TMP/bin/pgrep" <<'STUB'
#!/bin/sh
[ "${FAKE_BUN:-0}" = 1 ]
STUB
chmod +x "$TMP/ssh" "$TMP/bin/df" "$TMP/bin/pgrep"
export FAKE_HOME="$TMP/home" FAKE_BIN="$TMP/bin" SSH_BIN="$TMP/ssh"
cache="$TMP/home/factory-steps/.cache/bun"

out=$(FAKE_PCT=60 bash "$HERE/vps-steps-trim.sh" 2>&1); rc=$?
check "under the limit: exit 0, nothing removed" bash -c "[ $rc -eq 0 ] && [ -e '$cache/pkg/blob' ]"
check "...says nothing to trim" has "nothing to trim"

out=$(FAKE_PCT=81 FAKE_BUN=1 bash "$HERE/vps-steps-trim.sh" 2>&1); rc=$?
check "over the limit with a bun process running: skipped, cache intact" bash -c "[ $rc -eq 0 ] && [ -e '$cache/pkg/blob' ]"
check "...says why" has "a bun process runs"

out=$(FAKE_PCT=81 bash "$HERE/vps-steps-trim.sh" --dry-run 2>&1); rc=$?
check "dry run: names the size, removes nothing" bash -c "[ $rc -eq 0 ] && [ -e '$cache/pkg/blob' ]"
check "...would remove 2 MiB" has "would remove 2 MiB"

out=$(FAKE_PCT=81 bash "$HERE/vps-steps-trim.sh" 2>&1); rc=$?
check "over the limit, idle: the cache is emptied" bash -c "[ $rc -eq 0 ] && [ ! -e '$cache/pkg' ] && [ -d '$cache' ]"
check "...a slot copy is left alone" test -d "$TMP/home/factory-steps/basalt-ui/1"
check "...reports what it removed" has "removed 2 MiB"

printf '#!/bin/sh\necho boom >&2; exit 255\n' > "$TMP/ssh-bad"; chmod +x "$TMP/ssh-bad"
out=$(SSH_BIN="$TMP/ssh-bad" bash "$HERE/vps-steps-trim.sh" 2>&1); rc=$?
check "an unreachable VPS is exit 1 with the reason" bash -c "[ $rc -eq 1 ]"
check "...names ssh" has "ssh vps failed"

[ "$fail" -eq 0 ] && echo "vps-steps-trim: all checks passed" || { echo "vps-steps-trim: FAILED"; exit 1; }
