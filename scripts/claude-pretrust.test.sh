#!/usr/bin/env bash
# claude-pretrust.test.sh — hermetic: a scratch HOME and a stub jq that hangs on the trust write; never a real .claude.json.
# Usage: scripts/claude-pretrust.test.sh   (exit 0 = all pass)
# A run SIGKILLed mid-write leaves its progress file and its temporary copy; the next run must fold the
# progress into claude-pretrust.log and remove that copy.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/claude-pretrust.sh"
pass=0; fail=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }

REAL_JQ="$(command -v jq)" || { echo "jq is required" >&2; exit 2; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pretrust-test.XXXXXX")" || exit 2
trap 'if [[ -s "$TMP/stub.pid" ]]; then kill -9 "$(cat "$TMP/stub.pid")" 2>/dev/null; fi; rm -rf "$TMP"' EXIT

BIN="$TMP/bin"; mkdir -p "$BIN"
cat >"$BIN/jq" <<'STUB'
#!/usr/bin/env bash
# Stub jq: the real jq, except the trust write, which hangs while $PRETRUST_HANG exists.
if [[ "$*" == *'hasTrustDialogAccepted = true'* && -e "$PRETRUST_HANG" ]]; then
  echo $$ >"$PRETRUST_STUB_PID"
  exec sleep 300
fi
exec "$PRETRUST_REAL_JQ" "$@"
STUB
chmod +x "$BIN/jq"

export PRETRUST_REAL_JQ="$REAL_JQ" PRETRUST_HANG="$TMP/hang" PRETRUST_STUB_PID="$TMP/stub.pid"
export HOME="$TMP/home" PATH="$BIN:$PATH"
mkdir -p "$HOME" "$TMP/work"
printf '{"projects":{}}\n' >"$HOME/.claude.json"
WORK="$(cd "$TMP/work" && pwd -P)"
STATE="$HOME/.local/state/claude-pretrust"
LOG="$STATE/claude-pretrust.log"

echo "a run SIGKILLed while its trust write hangs"
: >"$PRETRUST_HANG"
bash "$SCRIPT" "$WORK" >"$TMP/run1.out" 2>&1 &
victim=$!
for _ in $(seq 1 200); do [[ -s $PRETRUST_STUB_PID ]] && break; sleep 0.05; done
stub=$(cat "$PRETRUST_STUB_PID" 2>/dev/null)
kill -9 "$victim" 2>/dev/null; wait "$victim" 2>/dev/null
kill -9 "$stub" 2>/dev/null

run="$STATE/run.$victim"
tmp=$(awk -F'\t' '$2 ~ /^write / { t = $3 } END { print t }' "$run" 2>/dev/null)
assert_eq "the killed run left its progress file" yes "$([[ -f $run ]] && echo yes || echo no)"
assert_eq "its progress names the write it hung in" yes "$([[ $tmp == "$HOME"/.claude.json.?????? ]] && echo yes || echo no)"
assert_eq "its empty temporary copy is there" yes "$([[ -e $tmp ]] && echo yes || echo no)"

echo "the next run folds the dead run away"
rm -f "$PRETRUST_HANG"
bash "$SCRIPT" "$WORK" >"$TMP/run2.out" 2>&1
rc=$?
assert_eq "the next run exits 0" 0 "$rc"
assert_eq "its temporary copy is removed" no "$([[ -e $tmp ]] && echo yes || echo no)"
assert_eq "the dead run's progress file is removed" no "$([[ -e $run ]] && echo yes || echo no)"
assert_eq "the log names the dead run" 1 "$(grep -c "^== run $victim died" "$LOG" 2>/dev/null)"
assert_eq "the log keeps the step it died in" 1 "$(awk -v id="$victim" -F'\t' '/^== / { on = index($0, "== run " id " died") == 1; next } on && $2 ~ /^write / { n++ } END { print n + 0 }' "$LOG" 2>/dev/null)"
assert_eq "the run still trusts the folder" true "$(jq -r --arg p "$WORK" '.projects[$p].hasTrustDialogAccepted' "$HOME/.claude.json")"
left=0; for f in "$STATE"/run.*; do [[ -e $f ]] && left=$((left + 1)); done
assert_eq "no progress file is left after a fast clean run" 0 "$left"
left=0; for f in "$HOME"/.claude.json.??????; do [[ -e $f ]] && left=$((left + 1)); done
assert_eq "no temporary copy is left in the home folder" 0 "$left"

echo "a dead run whose pid now belongs to another process is still folded"
sleep 300 &
other=$!
ghost="$HOME/.claude.json.ghost1"
: >"$ghost"
mkdir -p "$STATE"
printf '0\twrite %s\t%s\n' "$HOME/.claude.json" "$ghost" >"$STATE/run.$other"
bash "$SCRIPT" "$WORK" >/dev/null 2>&1
kill -9 "$other" 2>/dev/null; wait "$other" 2>/dev/null
assert_eq "its temporary copy is removed" no "$([[ -e $ghost ]] && echo yes || echo no)"
assert_eq "its progress file is folded away" no "$([[ -e $STATE/run.$other ]] && echo yes || echo no)"
assert_eq "the log names the reused-pid run" 1 "$(grep -c "^== run $other died" "$LOG" 2>/dev/null)"

printf '%d passed, %d failed\n' "$pass" "$fail"
exit $(( fail > 0 ))
