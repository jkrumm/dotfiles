#!/usr/bin/env bash
# Regression tests for brain-sync.sh: edits left in the stash are reported on
# every tick. Hermetic: two clones of a bare origin in a scratch dir, a scratch
# HOME whose .local/bin (first on the script's PATH) stubs curl and git.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/brain-sync.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/brain-sync-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

VAULT="$TMP/vault"
OTHER="$TMP/other"
git init -q --bare -b master "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$VAULT" 2>/dev/null
echo base >"$VAULT/base.md"
echo note >"$VAULT/note.md"
git -C "$VAULT" add -A
git -C "$VAULT" commit -q -m base
git -C "$VAULT" push -q -u origin master
git clone -q "$TMP/origin.git" "$OTHER"

mkdir -p "$TMP/home/.local/bin"
cat >"$TMP/home/.local/bin/curl" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >>"$TMP/beats"
STUB
# With $TMP/park present, the next pull leaves one autostash entry behind.
cat >"$TMP/home/.local/bin/git" <<STUB
#!/bin/sh
real="$(command -v git)"
if [ "\$1" = pull ] && [ -f "$TMP/park" ]; then
  rm "$TMP/park"
  "\$real" "\$@" || exit \$?
  echo parked >>note.md
  "\$real" stash store -m autostash "\$("\$real" stash create)"
  exec "\$real" checkout -q -- note.md
fi
exec "\$real" "\$@"
STUB
chmod +x "$TMP/home/.local/bin/curl" "$TMP/home/.local/bin/git"

fail() { echo "FAIL: $*" >&2; printf '%s\n' "${OUT:-}" >&2; exit 1; }
expect_contains() { case "$1" in *"$2"*) ;; *) fail "output lacks: $2 (in: $1)" ;; esac; }
origin_head() { git -C "$TMP/origin.git" rev-parse master; }
dirty() { echo "$1" >"$VAULT/$1.md"; }
is_committed() { [ -z "$(git -C "$VAULT" status --porcelain)" ]; }
remote_change() {
  git -C "$OTHER" pull -q
  echo "$1" >"$OTHER/$1.md"
  git -C "$OTHER" add -A
  git -C "$OTHER" commit -q -m "$1"
  git -C "$OTHER" push -q
}

# One tick with a heartbeat address unless ADDRESS is empty. Sets OUT, RC and BEATS.
ADDRESS=http://kuma.invalid/api/push/x
tick() {
  RC=0
  : >"$TMP/beats"
  OUT="$(env HOME="$TMP/home" BRAIN_VAULT="$VAULT" BRAIN_SYNC_LOCK_DIR="$TMP/lock" \
    BRAIN_SYNC_STREAK_FILE="$TMP/streak" BRAIN_SYNC_PUSH_URL="$ADDRESS" \
    bash "$SCRIPT" "--role=$1" 2>&1)" || RC=$?
  BEATS="$(cat "$TMP/beats")"
  [ "$RC" -eq "${2:-0}" ] || fail "exit $RC, want ${2:-0}"
  local want=0
  [ -z "$ADDRESS" ] || want=1
  [ "$(wc -l <"$TMP/beats")" -eq "$want" ] || fail "want $want beats"
}

# 1. A clean pull beats up.
remote_change incoming
tick mirror
expect_contains "$BEATS" "status=up"
[ -f "$VAULT/incoming.md" ] || fail "the pull did not land"

# 2. An entry from before the run: down beat with date and file, push and commit still happen.
echo old >"$VAULT/base.md"
git -C "$VAULT" stash store -m autostash "$(git -C "$VAULT" stash create)"
git -C "$VAULT" checkout -q -- base.md
dirty local-edit
tick mirror
expect_contains "$BEATS" "status=down"
expect_contains "$BEATS" "$(date +%Y-%m-%d): base.md"
is_committed || fail "an old entry stopped the mirror from committing"
[ "$(origin_head)" = "$(git -C "$VAULT" rev-parse HEAD)" ] || fail "an old entry stopped the push"

# 3. The source role reports it too, and pushes what is ahead.
dirty session
git -C "$VAULT" add -A
git -C "$VAULT" commit -q -m session
tick source
expect_contains "$BEATS" "status=down"
[ "$(origin_head)" = "$(git -C "$VAULT" rev-parse HEAD)" ] || fail "the source did not push"

# 4. An entry that appears during the pull: no commit in that run, commit in the next.
dirty during
before="$(git -C "$VAULT" rev-parse HEAD)"
: >"$TMP/park"
tick mirror
[ ! -f "$TMP/park" ] || fail "setup: the git wrapper never ran"
expect_contains "$BEATS" "status=down"
expect_contains "$BEATS" "note.md"
[ "$(git -C "$VAULT" rev-parse HEAD)" = "$before" ] || fail "committed in the run that parked edits"
tick mirror
is_committed || fail "the run after still did not commit"
expect_contains "$BEATS" "status=down"
[ "$(git -C "$VAULT" stash list | wc -l)" -eq 2 ] || fail "the script popped or dropped the entry"

# 5. No heartbeat address (the MacBook): a parked entry fails the run after the push, so
# the jobs grade shows it. Without an entry the run stays good.
ADDRESS=""
dirty unheard
tick mirror 1
expect_contains "$OUT" "parked in the stash"
is_committed || fail "no address: the mirror did not commit"
[ "$(origin_head)" = "$(git -C "$VAULT" rev-parse HEAD)" ] || fail "no address: the run did not push"
git -C "$VAULT" stash clear
tick mirror

echo "brain-sync tests: ok"
