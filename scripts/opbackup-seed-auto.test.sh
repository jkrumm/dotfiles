#!/usr/bin/env bash
# Regression tests for the guarded automatic secrets-cache seed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/opbackup-seed-auto.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/opbackup-seed-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fake_ssh="$TMP/ssh"
cat >"$fake_ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Record the agent the caller handed us: under launchd this is the whole
# difference between a working reseed and a permanent "mini unreachable".
if [[ -n "${FAKE_SSH_AGENT_LOG:-}" ]]; then
  printf '%s\n' "${SSH_AUTH_SOCK:-<unset>}" >"$FAKE_SSH_AGENT_LOG"
fi
if [[ "${FAKE_SSH_FAIL:-0}" == 1 ]]; then
  exit 255
fi
if [[ " $* " == *" make secrets-freshness-check "* ]]; then
  : >"${FAKE_FRESHNESS_MARKER:?}"
  exit 0
fi
printf '%s\n' "${FAKE_CACHE_MTIME:?}"
EOF
chmod +x "$fake_ssh"

# A real unix socket, because the script's guard is `[ -S ]` — a plain file
# would pass a naive test and prove nothing.
fake_agent="$TMP/agent.sock"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$fake_agent"
test -S "$fake_agent"

fake_pgrep="$TMP/pgrep"
cat >"$fake_pgrep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$fake_pgrep"

fake_ioreg="$TMP/ioreg"
cat >"$fake_ioreg" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$fake_ioreg"

backend_file="$TMP/backend"
printf '%s\n' op >"$backend_file"

# `op` MUST be stubbed in every case below. The real one prompts for biometric on
# the MacBook and hangs outright on the headless mini, so a test that reaches it is
# a test that wedges CI and raises dialogs at whoever is running it.
#
# It also mimics the ONE behaviour of the real `op` that matters here: under
# desktop-app integration `op whoami` fails with "account is not signed in" even
# on a fully unlocked app (measured, op 2.38.1), while `op account get` succeeds.
# That is not colour — it is what makes the "six-day-old cache triggers the seed"
# case below a regression test: put `whoami` back as the unlock probe and the
# guard skips forever, the marker is never written, and this suite goes red.
fake_op="$TMP/op"
cat >"$fake_op" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_OP_LOG:-}" ]]; then printf '%s\n' "$*" >>"$FAKE_OP_LOG"; fi
[[ "${1:-}" == "whoami" ]] && exit 1
exit "${FAKE_OP_EXIT:-0}"
EOF
chmod +x "$fake_op"

fake_timeout="$TMP/timeout"
cat >"$fake_timeout" <<'EOF'
#!/usr/bin/env bash
shift          # drop the duration; the stubbed op returns instantly
exec "$@"
EOF
chmod +x "$fake_timeout"

fake_seed="$TMP/seed"
cat >"$fake_seed" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
# The marker records the seed's argv (empty = a full reseal). `<marker>.rc`, when present,
# is the exit status the seed reports (3 = delivered but an account was unreachable).
printf '%s' "$*" >"${SEED_MARKER:?}"
# The list the real seed would read, so a case can assert WHICH copy was sealed.
if [ -f "${SECRETS_PRIVATE_REPO:?}/headless.refs" ]; then
  cp "$SECRETS_PRIVATE_REPO/headless.refs" "${SEED_MARKER}.refs"
fi
if [ -f "${SEED_MARKER}.rc" ]; then exit "$(cat "${SEED_MARKER}.rc")"; fi
EOS
chmod +x "$fake_seed"

# Every case must pin PRIVATE_DIR. Left unset it defaults to the real
# ~/SourceRoot/dotfiles-private and the refs gate does a live `git fetch` —
# a network call inside a suite that is otherwise fully stubbed.
nogit_dir="$TMP/nogit"
mkdir -p "$nogit_dir"

run_seed() {
  local now="$1" mtime="$2" marker="$3"
  rm -f "$marker" "$marker.freshness"
  if [ -n "${FAKE_OP_LOG:-}" ]; then rm -f "$FAKE_OP_LOG"; fi
  FAKE_CACHE_MTIME="$mtime" \
  FAKE_FRESHNESS_MARKER="$marker.freshness" \
  SEED_MARKER="$marker" \
  OPBACKUP_SEED_NOW="$now" \
  OPBACKUP_SEED_MAX_AGE_DAYS=5 \
  OPBACKUP_SEED_REMOTE_HOST=mini \
  OPBACKUP_SEED_REMOTE_CACHE_FILE=/remote/cache/secrets.enc.json \
  OPBACKUP_SEED_REMOTE_DOTFILES_DIR=/remote/dotfiles \
  OPBACKUP_SEED_SSH="$fake_ssh" \
  OPBACKUP_SEED_PGREP="$fake_pgrep" \
  OPBACKUP_SEED_IOREG="$fake_ioreg" \
  OPBACKUP_SEED_BACKEND_FILE="$backend_file" \
  OPBACKUP_SEED_STATE_DIR="${SEED_STATE_DIR:-$TMP/state}" \
  OPBACKUP_SEED_PRIVATE_DIR="${SEED_PRIVATE_DIR:-$nogit_dir}" \
  OPBACKUP_SEED_SCRIPT="$fake_seed" \
  OPBACKUP_SEED_OP_AGENT="$fake_agent" \
  OPBACKUP_SEED_OP="$fake_op" \
  OPBACKUP_SEED_TIMEOUT="$fake_timeout" \
  FAKE_SSH_AGENT_LOG="${FAKE_SSH_AGENT_LOG:-}" \
  FAKE_OP_LOG="${FAKE_OP_LOG:-}" \
  "$SCRIPT"
}

# A six-day-old cache must trigger the seed.
FAKE_OP_LOG="$TMP/op.calls" run_seed 700000 181000 "$TMP/due.marker"
test -f "$TMP/due.marker"
test -f "$TMP/due.marker.freshness"

# ...and the unlock probe must have covered BOTH accounts. secrets-seed.sh reads
# refs from tkrumm AND careerpartner (headless.iu.refs is a careerpartner list),
# so a check that clears only tkrumm passes here and then storms on the IU half —
# the exact prompt storm this guard exists to prevent, just one account later.
grep -q 'account get --account tkrumm' "$TMP/op.calls"
grep -q 'account get --account careerpartner' "$TMP/op.calls"

# A two-day-old cache must be a no-op.
run_seed 700000 527200 "$TMP/fresh.marker"
test ! -e "$TMP/fresh.marker"

# An unreachable mini must not prompt or run the seed.
rm -f "$TMP/unreachable.marker"
FAKE_SSH_FAIL=1 \
SEED_MARKER="$TMP/unreachable.marker" \
OPBACKUP_SEED_NOW=700000 \
OPBACKUP_SEED_MAX_AGE_DAYS=5 \
OPBACKUP_SEED_REMOTE_HOST=mini \
OPBACKUP_SEED_REMOTE_CACHE_FILE=/remote/cache/secrets.enc.json \
OPBACKUP_SEED_SSH="$fake_ssh" \
OPBACKUP_SEED_PGREP="$fake_pgrep" \
OPBACKUP_SEED_IOREG="$fake_ioreg" \
OPBACKUP_SEED_BACKEND_FILE="$backend_file" \
  OPBACKUP_SEED_PRIVATE_DIR="${SEED_PRIVATE_DIR:-$nogit_dir}" \
OPBACKUP_SEED_STATE_DIR="$TMP/state" \
OPBACKUP_SEED_SCRIPT="$fake_seed" \
OPBACKUP_SEED_OP_AGENT="$fake_agent" \
OPBACKUP_SEED_OP="$fake_op" \
OPBACKUP_SEED_TIMEOUT="$fake_timeout" \
"$SCRIPT"
test ! -e "$TMP/unreachable.marker"

# ssh must be handed 1Password's agent, never whatever launchd inherited. Apple's
# ssh-agent is a valid socket holding zero identities, so an inherited one that
# survives to `ssh mini` yields Permission denied → a permanent silent skip.
rm -rf "$TMP/state"
FAKE_SSH_AGENT_LOG="$TMP/agent.seen" \
  run_seed 700000 181000 "$TMP/agentcheck.marker"
test -f "$TMP/agentcheck.marker"
grep -qxF "$fake_agent" "$TMP/agent.seen"

# No 1Password socket and no usable inherited one: skip cleanly, exit 0, and do
# NOT run the seed — a Touch ID prompt nobody can answer is worse than waiting.
rm -rf "$TMP/state" "$TMP/noagent.marker"
set +e
out=$(SEED_MARKER="$TMP/noagent.marker" \
  FAKE_CACHE_MTIME=181000 \
  OPBACKUP_SEED_NOW=700000 \
  OPBACKUP_SEED_MAX_AGE_DAYS=5 \
  OPBACKUP_SEED_REMOTE_HOST=mini \
  OPBACKUP_SEED_REMOTE_CACHE_FILE=/remote/cache/secrets.enc.json \
  OPBACKUP_SEED_SSH="$fake_ssh" \
  OPBACKUP_SEED_PGREP="$fake_pgrep" \
  OPBACKUP_SEED_IOREG="$fake_ioreg" \
  OPBACKUP_SEED_BACKEND_FILE="$backend_file" \
  OPBACKUP_SEED_PRIVATE_DIR="${SEED_PRIVATE_DIR:-$nogit_dir}" \
  OPBACKUP_SEED_STATE_DIR="$TMP/state" \
  OPBACKUP_SEED_SCRIPT="$fake_seed" \
  OPBACKUP_SEED_OP="$fake_op" \
  OPBACKUP_SEED_TIMEOUT="$fake_timeout" \
  OPBACKUP_SEED_OP_AGENT="$TMP/nonexistent.sock" \
  SSH_AUTH_SOCK="" \
  "$SCRIPT")
rc=$?
set -e
test "$rc" -eq 0
test ! -e "$TMP/noagent.marker"
case "$out" in *"no SSH agent socket"*) ;; *) echo "expected agent-socket skip, got: $out" >&2; exit 1 ;; esac

# The remote path must be expanded by the MINI's shell, not this machine's: the
# two accounts differ, and a locally-expanded path silently probes a directory
# that does not exist there. Assert the literal `$HOME` survives to ssh's argv.
rm -rf "$TMP/state"
argv_ssh="$TMP/ssh-argv"
cat >"$argv_ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_SSH_ARGV_LOG:?}"
printf '%s\n' "${FAKE_CACHE_MTIME:?}"
EOF
chmod +x "$argv_ssh"
: >"$TMP/argv.log"
FAKE_SSH_ARGV_LOG="$TMP/argv.log" \
FAKE_CACHE_MTIME=181000 \
OPBACKUP_SEED_NOW=700000 \
OPBACKUP_SEED_MAX_AGE_DAYS=99999 \
OPBACKUP_SEED_REMOTE_HOST=mini \
OPBACKUP_SEED_SSH="$argv_ssh" \
OPBACKUP_SEED_PGREP="$fake_pgrep" \
OPBACKUP_SEED_IOREG="$fake_ioreg" \
OPBACKUP_SEED_BACKEND_FILE="$backend_file" \
  OPBACKUP_SEED_PRIVATE_DIR="${SEED_PRIVATE_DIR:-$nogit_dir}" \
OPBACKUP_SEED_STATE_DIR="$TMP/state" \
OPBACKUP_SEED_SCRIPT="$fake_seed" \
OPBACKUP_SEED_OP_AGENT="$fake_agent" \
OPBACKUP_SEED_OP="$fake_op" \
OPBACKUP_SEED_TIMEOUT="$fake_timeout" \
"$SCRIPT" >/dev/null
# shellcheck disable=SC2016  # the literal, unexpanded $HOME is the whole point
grep -q '\$HOME/SourceRoot/dotfiles-private/cache/secrets.enc.json' "$TMP/argv.log"
# The assertion is that NO line carries this machine's home. `grep -qv` would pass
# on any non-matching line, and a leading `!` skips errexit — so neither asserts.
if grep -q "$HOME/SourceRoot/dotfiles-private" "$TMP/argv.log"; then
  echo "remote path was expanded locally: $(cat "$TMP/argv.log")" >&2
  exit 1
fi

# A remote cache that isn't there reports 0, which as an age is 20000+ days and
# would sail through every staleness gate. It must fail loudly, not seed.
rm -rf "$TMP/state" "$TMP/missing.marker"
set +e
out=$(SEED_MARKER="$TMP/missing.marker" \
  FAKE_CACHE_MTIME=0 \
  OPBACKUP_SEED_NOW=700000 \
  OPBACKUP_SEED_MAX_AGE_DAYS=5 \
  OPBACKUP_SEED_REMOTE_HOST=mini \
  OPBACKUP_SEED_SSH="$fake_ssh" \
  OPBACKUP_SEED_PGREP="$fake_pgrep" \
  OPBACKUP_SEED_IOREG="$fake_ioreg" \
  OPBACKUP_SEED_BACKEND_FILE="$backend_file" \
  OPBACKUP_SEED_PRIVATE_DIR="${SEED_PRIVATE_DIR:-$nogit_dir}" \
  OPBACKUP_SEED_STATE_DIR="$TMP/state" \
  OPBACKUP_SEED_SCRIPT="$fake_seed" \
  OPBACKUP_SEED_OP="$fake_op" \
  OPBACKUP_SEED_TIMEOUT="$fake_timeout" \
  OPBACKUP_SEED_OP_AGENT="$fake_agent" \
  "$SCRIPT" 2>&1)
rc=$?
set -e
test "$rc" -eq 1
test ! -e "$TMP/missing.marker"
case "$out" in *"no cache at"*) ;; *) echo "expected missing-cache failure, got: $out" >&2; exit 1 ;; esac

# 1Password running but LOCKED: skip at exit 0 without starting the seed. This is
# the storm case — secrets-seed.sh resolves ~26 refs with one `op read` each, and
# against a locked app every one of them raises its own dialog and then fails.
# Reproduced twice on 2026-08-17 before this guard existed.
rm -rf "$TMP/state" "$TMP/locked.marker"
set +e
out=$(SEED_MARKER="$TMP/locked.marker" \
  FAKE_CACHE_MTIME=181000 \
  FAKE_OP_EXIT=1 \
  OPBACKUP_SEED_NOW=700000 \
  OPBACKUP_SEED_MAX_AGE_DAYS=5 \
  OPBACKUP_SEED_REMOTE_HOST=mini \
  OPBACKUP_SEED_REMOTE_CACHE_FILE=/remote/cache/secrets.enc.json \
  OPBACKUP_SEED_SSH="$fake_ssh" \
  OPBACKUP_SEED_PGREP="$fake_pgrep" \
  OPBACKUP_SEED_IOREG="$fake_ioreg" \
  OPBACKUP_SEED_BACKEND_FILE="$backend_file" \
  OPBACKUP_SEED_STATE_DIR="$TMP/state" \
  OPBACKUP_SEED_PRIVATE_DIR="$nogit_dir" \
  OPBACKUP_SEED_SCRIPT="$fake_seed" \
  OPBACKUP_SEED_OP="$fake_op" \
  OPBACKUP_SEED_TIMEOUT="$fake_timeout" \
  OPBACKUP_SEED_OP_AGENT="$fake_agent" \
  OPBACKUP_SEED_OSASCRIPT=/usr/bin/true \
  "$SCRIPT" 2>&1)
rc=$?
set -e
test "$rc" -eq 0
test ! -e "$TMP/locked.marker"
case "$out" in *"locked"*) ;; *) echo "expected locked skip, got: $out" >&2; exit 1 ;; esac

# ...and the attempt stamp must NOT be written for a locked skip, or the 6h backoff
# would punish a state the user fixes in two seconds by unlocking the app.
test ! -e "$TMP/state/seed-last-attempt"


# --- the refs-change trigger -------------------------------------------------
#
# The bug these cover, observed 2026-09-07: an agent on the mini pushes a new
# ref to dotfiles-private, the mini's cache is still FRESH by mtime, so the age
# gate skipped for days while the mini enqueued a present-human request asking
# for a manual `make secrets-seed`. And when a reseal did run it sealed this
# machine's stale checkout, so the new ref was missing from a cache that
# reported success.
#
# Fully local: a bare repo as `origin`, no network.
priv_origin="$TMP/priv-origin.git"
priv="$TMP/priv"
git init -q --bare -b main "$priv_origin"
git init -q -b main "$priv"
git -C "$priv" config user.email t@example.com
git -C "$priv" config user.name test
git -C "$priv" config commit.gpgsign false
printf 'op://vault/old/ref\n' >"$priv/headless.refs"
printf '\n' >"$priv/headless.iu.refs"
git -C "$priv" add -A
git -C "$priv" commit -q -m 'refs: initial'
git -C "$priv" remote add origin "$priv_origin"
git -C "$priv" push -q -u origin main

# The identity the guard compares: the two refs blobs at a given rev.
refs_id_at() {
  git -C "$priv" rev-parse "$1:headless.refs" "$1:headless.iu.refs" | tr '\n' ' '
}

# A stamp matching upstream means nothing changed — a fresh cache stays a no-op.
mkdir -p "$TMP/state-refs-a"
refs_id_at origin/main >"$TMP/state-refs-a/seed-last-refs"
SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-refs-a" \
  run_seed 700000 690000 "$TMP/refs-old.marker"
test ! -e "$TMP/refs-old.marker"

# Record the pre-change identity, then push a NEW refs commit and rewind the
# local checkout so it is genuinely behind — the shape that failed in production.
old_refs_id="$(refs_id_at origin/main)"
printf 'op://vault/new/ref\n' >>"$priv/headless.refs"
git -C "$priv" add -A
git -C "$priv" commit -q -m 'refs: add the new one'
git -C "$priv" push -q origin main
git -C "$priv" reset -q --hard HEAD~1
if grep -q 'new/ref' "$priv/headless.refs"; then echo "setup wrong: local still has the new ref" >&2; exit 1; fi

# A FRESH cache must now seed anyway, because the refs list moved...
mkdir -p "$TMP/state-refs-b"
printf '%s\n' "$old_refs_id" >"$TMP/state-refs-b/seed-last-refs"
SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-refs-b" \
  run_seed 700000 690000 "$TMP/refs-new.marker"
test -f "$TMP/refs-new.marker"

# ...the checkout must have been fast-forwarded BEFORE sealing, or the seal
# delivers a cache missing the very ref that triggered it...
grep -q 'new/ref' "$priv/headless.refs"

# ...and the sealed identity must be recorded, or the next tick re-seeds forever.
grep -q "$(refs_id_at origin/main | awk '{print $1}')" "$TMP/state-refs-b/seed-last-refs"

# A checkout that CANNOT fast-forward must REFUSE to seal.
#
# The first version of this guard warned and sealed the stale list anyway,
# calling it "fail open". It wasn't: sealing rewrites the mini's cache mtime, so
# the next tick sees a 0d-old cache, and with the refs stamp untouched the run
# after that skips too — one warning, then permanent silence, with a cache
# missing exactly the ref that triggered it. That is the original bug moved one
# tick later. These three assertions are what pin the corrected behaviour.
git -C "$priv" reset -q --hard HEAD~1     # behind again...
printf 'dirty\n' >>"$priv/headless.refs"  # ...and now un-fast-forwardable
mkdir -p "$TMP/state-refs-c"
printf '%s\n' "$old_refs_id" >"$TMP/state-refs-c/seed-last-refs"
out=$(SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-refs-c" \
  run_seed 700000 690000 "$TMP/refs-dirty.marker" 2>&1)
test ! -e "$TMP/refs-dirty.marker"
case "$out" in *"REFUSING"*) ;; *) echo "expected a refusal, got: $out" >&2; exit 1 ;; esac

# The refs stamp must be UNCHANGED — it is the only thing keeping the run due,
# and updating it here is precisely how the silent-forever variant returns.
test "$(cat "$TMP/state-refs-c/seed-last-refs")" = "$old_refs_id"

# The attempt stamp MUST be written, or an un-fast-forwardable checkout means an
# hourly macOS notification about work that is never going to run.
test -f "$TMP/state-refs-c/seed-last-attempt"

# --- incremental vs full, and a PARTIAL seal --------------------------------------
# An aged cache gets the full pass that refreshes every value; a refs-only change on a
# young cache is an INCREMENTAL seal (one new ref = one op read).
test "$(cat "$TMP/due.marker")" = "" || { echo "an aged cache must run a FULL reseal, got args: $(cat "$TMP/due.marker")" >&2; exit 1; }
test "$(cat "$TMP/refs-new.marker")" = "--new-only" || { echo "a refs-only change must run --new-only, got: $(cat "$TMP/refs-new.marker")" >&2; exit 1; }

# Exit 3 from the seed = delivered, but an account was unreachable. It must NOT be recorded
# as "refs sealed": the stamp stays, so the refs stay due and the next tick retries.
git -C "$priv" checkout -q -- headless.refs     # clean again, still behind origin
mkdir -p "$TMP/state-refs-d"
printf '%s\n' "$old_refs_id" >"$TMP/state-refs-d/seed-last-refs"
rm -f "$TMP/refs-partial.marker"
printf '3' >"$TMP/refs-partial.marker.rc"
partial_rc=0
out=$(SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-refs-d" \
  run_seed 700000 690000 "$TMP/refs-partial.marker" 2>&1) || partial_rc=$?
test -f "$TMP/refs-partial.marker" || { echo "the seed did not run: $out" >&2; exit 1; }
test "$partial_rc" -ne 0 || { echo "a partial seal must not exit 0: $out" >&2; exit 1; }
case "$out" in *"PARTIAL"*) ;; *) echo "expected a PARTIAL log line, got: $out" >&2; exit 1 ;; esac
test "$(cat "$TMP/state-refs-d/seed-last-refs")" = "$old_refs_id" \
  || { echo "a partial seal must leave the refs stamp untouched" >&2; exit 1; }

# --- a checkout that cannot fast-forward over a file the seal never reads ---------------
# 2026-12: a tailnet ACL copied into the MacBook checkout refused every reseal for a week.
printf 'acl v1\n' >"$priv/acl"
git -C "$priv" reset -q --hard origin/main
git -C "$priv" add acl
git -C "$priv" commit -q -m 'acl: v1'
printf 'op://vault/later/ref\n' >>"$priv/headless.refs"
printf 'acl v2\n' >"$priv/acl"
git -C "$priv" commit -qam 'acl and refs move'
git -C "$priv" push -q origin main
git -C "$priv" reset -q --hard HEAD~1
printf 'local edit\n' >"$priv/acl"        # unrelated, and it blocks the fast-forward
behind_head="$(git -C "$priv" rev-parse HEAD)"

for case_name in refs-moved aged-only; do
  mkdir -p "$TMP/state-$case_name"
  # aged-only: the stamp already matches upstream, so only the age gate fires.
  if [ "$case_name" = aged-only ]; then
    refs_id_at origin/main >"$TMP/state-$case_name/seed-last-refs"
    mtime=181000
  else
    printf '%s\n' "$old_refs_id" >"$TMP/state-$case_name/seed-last-refs"
    mtime=690000
  fi
  SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-$case_name" \
    run_seed 700000 "$mtime" "$TMP/$case_name.marker" >/dev/null
  grep -q 'later/ref' "$TMP/$case_name.marker.refs" \
    || { echo "$case_name: the seed did not get upstream's refs" >&2; exit 1; }
  test "$(git -C "$priv" rev-parse HEAD)" = "$behind_head"
  test "$(cat "$priv/acl")" = "local edit"
done

# An untracked input is a local change `git diff` cannot see: refuse.
printf 'age1example\n' >"$priv/.sops.yaml"
mkdir -p "$TMP/state-untracked"
out=$(SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-untracked" \
  run_seed 700000 181000 "$TMP/untracked.marker" 2>&1)
test ! -e "$TMP/untracked.marker"
case "$out" in *"REFUSING"*) ;; *) echo "expected a refusal, got: $out" >&2; exit 1 ;; esac
rm "$priv/.sops.yaml"

# An unpushed refs commit on a diverged checkout: neither list is whole, refuse.
git -C "$priv" checkout -q -- acl
printf 'op://vault/unpushed/ref\n' >>"$priv/headless.refs"
git -C "$priv" commit -qam 'refs: not pushed'
mkdir -p "$TMP/state-diverged"
out=$(SEED_PRIVATE_DIR="$priv" SEED_STATE_DIR="$TMP/state-diverged" \
  run_seed 700000 181000 "$TMP/diverged.marker" 2>&1)
test ! -e "$TMP/diverged.marker"
case "$out" in *"REFUSING"*) ;; *) echo "expected a refusal, got: $out" >&2; exit 1 ;; esac

printf '%s\n' 'opbackup-seed-auto: all tests passed'
