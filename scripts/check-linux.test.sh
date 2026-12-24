#!/bin/bash
# Hermetic suite for check-linux.sh: where the Linux step runs. A scratch checkout in its own mktemp dir with a fake
# check-select.py, a stub `factory` and a stub make.
set -u

here=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/check-linux-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
unset MAKEFLAGS MFLAGS MAKELEVEL CHECK_ALL CHECK_ALWAYS CHECK_KEEP_GOING FACTORY_SLOT_ACTIVE

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "  ✓ $1"; }
bad() { fail=$((fail + 1)); echo "  ✗ $1 — rc=$RC out: $OUT calls: $(cat "$TMP/calls")"; }
is() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

git init -q "$TMP/repo"
mkdir -p "$TMP/repo/scripts" "$TMP/bin"
cp "$here/check-linux.sh" "$TMP/repo/scripts/"
echo 'print("run suite-a d1")' >"$TMP/repo/scripts/check-select.py"
cat >"$TMP/bin/factory" <<'EOF'
#!/bin/bash
echo "factory slot=${FACTORY_SLOT_ACTIVE:-unset} $*" >>"$CALLS"
exit "${STUB_RC:-0}"
EOF
cat >"$TMP/bin/make" <<'EOF'
#!/bin/bash
echo "make slot=${FACTORY_SLOT_ACTIVE:-unset} $*" >>"$CALLS"
EOF
chmod +x "$TMP/bin/factory" "$TMP/bin/make"
stamp="$TMP/repo/.git/check-record/green/suite-a/d1"

# run <factory exit> [FACTORY_SLOT_ACTIVE]
run() {
  : >"$TMP/calls"
  OUT=$(CALLS="$TMP/calls" STUB_RC="$1" FACTORY_SLOT_ACTIVE="${2-}" PATH="$TMP/bin:$PATH" \
    /bin/bash "$TMP/repo/scripts/check-linux.sh" "$TMP/bin/make" "suite-a" 2>&1)
  RC=$?
}
called() { grep -q -- "$1" "$TMP/calls"; }
mkdir -p "$TMP/repo/.git/check-record"

echo "inside a slot, a host takes the step"
run 0 1
is "exits 0" '[ $RC = 0 ]'
is "asks off the mini only, without the slot marker" 'called "^factory slot=unset slot run --off-mini --name dotfiles linux -- "'
is "runs nothing here" '! called "^make "'
is "stamps the suite" '[ -e "$stamp" ]'

echo "inside a slot, no host judges the step"
rm -f "$stamp"
run 75 1
is "exits 0" '[ $RC = 0 ]'
is "runs it here, in the held slot" 'called "^make slot=1 check-linux-step LINUX_RUN=suite-a "'
is "asks for no second slot" '[ "$(grep -c "^factory " "$TMP/calls")" = 1 ]'
is "stamps the suite" '[ -e "$stamp" ]'

echo "inside a slot, the step is red off the mini"
run 2 1
is "exits with the step's code" '[ $RC = 2 ]'
is "runs nothing here" '! called "^make "'
is "clears the stamp" '[ ! -e "$stamp" ]'

echo "outside a slot"
run 0
is "queues as before" 'called "^factory slot=unset slot run --name dotfiles linux -- "'

echo "check-linux: $pass passed, $fail failed"
[ "$fail" = 0 ]
