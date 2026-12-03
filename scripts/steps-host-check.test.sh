#!/bin/bash
# Hermetic suite for steps-host-check.sh: mdutil and colima are stubs.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
check() { local name=$1; shift; if "$@"; then echo "  ok  $name"; else echo "  FAIL $name"; fail=1; fi; }
has() { printf '%s' "$out" | grep -q -- "$1"; }
rc_is() { [ "$rc" -eq "$1" ]; }

mkdir -p "$TMP/steps"
printf '#!/bin/sh\necho "$MD_STATE"\n' > "$TMP/mdutil"
cat > "$TMP/colima" <<'STUB'
#!/bin/sh
[ "${COLIMA_UP:-1}" = 1 ] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/root 100 %s 10 %s%% /\n' "$VM_PCT" "$VM_PCT"
STUB
chmod +x "$TMP/mdutil" "$TMP/colima"
export MDUTIL_BIN="$TMP/mdutil" COLIMA_BIN="$TMP/colima" STEPS_DIR="$TMP/steps"

out=$(MD_STATE='/System/Volumes/Data:
	Indexing disabled.' bash "$HERE/steps-host-check.sh" indexing 2>&1); rc=$?
check "indexing off: exit 0" rc_is 0
check "...says Spotlight is off" has "Spotlight is off"
out=$(MD_STATE='/x:
	Indexing enabled.' bash "$HERE/steps-host-check.sh" indexing 2>&1); rc=$?
check "indexing on: WARN (2)" rc_is 2
check "...names the fix" has "mdutil -i off"
out=$(STEPS_DIR="$TMP/none" MD_STATE=x bash "$HERE/steps-host-check.sh" indexing 2>&1); rc=$?
check "no steps folder yet: exit 0" rc_is 0

out=$(VM_PCT=7 bash "$HERE/steps-host-check.sh" vm-disk 2>&1); rc=$?
check "VM disk at 7 %: exit 0" rc_is 0
out=$(VM_PCT=91 bash "$HERE/steps-host-check.sh" vm-disk 2>&1); rc=$?
check "VM disk at 91 %: WARN (2)" rc_is 2
check "...names fstrim" has "fstrim"
out=$(COLIMA_UP=0 VM_PCT=1 bash "$HERE/steps-host-check.sh" vm-disk 2>&1); rc=$?
check "VM not running: exit 0, nothing to read" rc_is 0

out=$(bash "$HERE/steps-host-check.sh" folder 2>&1); rc=$?
check "folder size line: exit 0" rc_is 0
out=$(bash "$HERE/steps-host-check.sh" bogus 2>&1); rc=$?
check "unknown verb: 64" rc_is 64

[ "$fail" -eq 0 ] && echo "steps-host-check: all checks passed" || { echo "steps-host-check: FAILED"; exit 1; }
