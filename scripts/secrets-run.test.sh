#!/usr/bin/env bash
# File-scoped shellcheck exceptions (all deliberate in a parser test harness):
#   SC2162 — `read` below is the secrets-run VERB (an arg to run()), never the bash builtin.
#   SC2016 — single-quoted `$VAR` strings are intentional: literal template data fed to the
#            code-under-test, and child-shell snippets meant to expand in the child, not here.
# shellcheck disable=SC2162,SC2016
set -uo pipefail

# secrets-run.test.sh — regression harness for the `secrets-run` shim.
#
# Reconstructs (and commits) the previously-ad-hoc verification log from
# dotfiles-private/docs/security-review.md so every future shim change can be proven,
# not re-eyeballed. Per the headless-secrets guardrail: run this + shellcheck after ANY
# change to secrets-run, in the same commit as the docs update.
#
# Hermetic: builds a THROWAWAY SOPS+age cache in a temp repo and points the shim at it
# via SECRETS_PRIVATE_REPO. It uses the machine's real age key + backend marker (`cache`)
# — the config under test — but never touches the real cache or any real secret. Run on
# the mini (backend=cache, age key present).
#
# Usage: scripts/secrets-run.test.sh   (exit 0 = all pass)

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHIM="$HERE/secrets-run"
AGE_KEY_FILE="$HOME/.config/sops/age/keys.txt"
BACKEND_MARKER="$HOME/.config/secrets/backend"

pass=0
fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }

# assert_eq <label> <expected> <actual>
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
# assert_contains <label> <needle> <haystack>
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
# assert_not_contains <label> <needle> <haystack>
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] unexpectedly contains [$2]" ;; *) ok "$1" ;; esac; }

# --- preflight ---------------------------------------------------------------
[[ -x "$SHIM" ]]              || { echo "✗ shim not found/executable at $SHIM"; exit 2; }
[[ -f "$AGE_KEY_FILE" ]]      || { echo "✗ age key missing at $AGE_KEY_FILE — run on the mini"; exit 2; }
[[ "$(tr -d '[:space:]' <"$BACKEND_MARKER" 2>/dev/null)" == "cache" ]] \
                             || { echo "✗ backend marker is not 'cache' — run on the mini"; exit 2; }
command -v sops >/dev/null || { echo "✗ sops missing"; exit 2; }
command -v jq   >/dev/null || { echo "✗ jq missing"; exit 2; }
RECIPIENT="$(age-keygen -y "$AGE_KEY_FILE")" || { echo "✗ cannot derive recipient"; exit 2; }

# --- build a throwaway cache in a temp repo ----------------------------------
TESTREPO="$(mktemp -d "${TMPDIR:-/tmp}/secrets-run-test.XXXXXX")"
trap 'rm -rf "$TESTREPO"' EXIT
mkdir -p "$TESTREPO/cache"

# Synthetic ref→value map. Values are fictional. Includes: a long redactable secret, a
# short (sub-threshold) value, a value with a single quote, and an EXTRA ref no template
# declares (the injection-guard probe).
LONG='s3cr3t-token-abcdefghijklmnop'   # >= REDACT_MIN_LEN → redacted
SHORT='ab'                             # <  REDACT_MIN_LEN → NOT redacted
QUOTED="a'b'c"                         # exercises export single-quote escaping
INJECT='--require /tmp/evil.js'        # forged extra key; must never become an env var
# Multi-account (D14). The personal account keys BARE; careerpartner keys NAMESPACED
# as `careerpartner|<ref>`. COLLIDE_* is the crux: the SAME ref op://Private/collide/token
# exists in BOTH accounts with DIFFERENT values, because both accounts really do own a
# vault named `Private`. A flat keyspace would return one value for both.
IU='iu-feuer-token-abcdefghijkl'
COLLIDE_PERSONAL='personal-private-value-aaaa'
COLLIDE_IU='iu-private-value-bbbb'
# A vault name containing a SPACE. Not an edge case for IU: `op://Prometheus Internal/...`
# is the shared team vault and accounts for the large majority of headless.iu.refs, so
# every DB cred on the mini depends on the space surviving seal → lookup → emit. `op`
# allows spaces in vault names and refs are never shell-quoted inside the cache key, so
# any unquoted expansion or word-splitting bug in the parser would word-split this ref
# and silently miss. Cheap to assert; a regression here would strand the whole IU stack.
SPACED='pi-se-prod-pw-abcdefghij'
# A ref containing a literal '|'. 1Password does not forbid pipes in vault/item/field
# names, and a bare (default-account) cache key IS the raw ref — so this is the input
# that breaks any "the first '|' separates account from ref" parser. Sealed BARE.
PIPED='pipe-ref-value-0123456789'
# THE SUFFIX-COLLISION DECOY. A bare-sealed ref that ends with "|op://test/decoy/x".
# A parser that accepts any pipe-free prefix as an account reads this as account
# `op://z` holding `op://test/decoy/x` — a ref never sealed for anyone. Worse, that
# bogus account's cache_key() reconstructs this very key, so acting on the advice
# would hand back THIS value for an unrelated ref. Must never be attributed.
DECOY='decoy-value-must-never-surface'
# An ACCOUNT name containing a space — normalize_account permits it, so the emitted
# remediation must be shell-quoted before a human pastes it.
SPACED_ACCT='spaced-account-value-abcdef'
jq -n \
  --arg t "$LONG" --arg s "$SHORT" --arg q "$QUOTED" --arg e "$INJECT" \
  --arg iu "$IU" --arg cp "$COLLIDE_PERSONAL" --arg ci "$COLLIDE_IU" \
  --arg sp "$SPACED" --arg pp "$PIPED" --arg dc "$DECOY" --arg sa "$SPACED_ACCT" \
  '{"op://test/app/token":$t,"op://test/app/short":$s,"op://test/app/quoted":$q,
    "op://test/injected/evil":$e,
    "op://Private/collide/token":$cp,
    "op://v|t/item/field":$pp,
    "op://z|op://test/decoy/x":$dc,
    "sp ace|op://spaced/acct/ref":$sa,
    "careerpartner|op://Private/feuer/api-server-key":$iu,
    "careerpartner|op://Private/collide/token":$ci,
    "careerpartner|op://Prometheus Internal/se-prod/password":$sp,
    "_seeded_at":"2026-07-15T00:00:00Z"}' \
  | sops --encrypt --age "$RECIPIENT" --input-type json --output-type json /dev/stdin \
      > "$TESTREPO/cache/secrets.enc.json"   # --age (not .sops.yaml) → cwd-independent

run() { SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" "$SHIM" "$@"; }

# assert_refused <label> <tpl-line>: a template value secrets-run must reject (fail closed),
# because op would escape/interpolate/error on it and the shim does not replicate that.
assert_refused() {
  printf '%s\n' "$2" > "$TESTREPO/refused.env.tpl"
  if run run --env-file="$TESTREPO/refused.env.tpl" -- true >/dev/null 2>&1; then
    bad "$1" "was accepted (expected fail-closed) for: $2"
  else ok "$1"; fi
}

echo "secrets-run harness (temp repo: $TESTREPO)"

# === 1. read present ref =====================================================
assert_eq "read: present ref returns value" "$LONG" "$(run read op://test/app/token 2>/dev/null)"

# === 2. read missing ref fails closed ========================================
if run read op://test/nope/x >/dev/null 2>&1; then bad "read: missing ref fails closed"; else ok "read: missing ref fails closed"; fi

# === 3-4. run injects refs + passes literals through =========================
cat > "$TESTREPO/app.env.tpl" <<'EOF'
TOKEN=op://test/app/token
LITERAL=plain-value
BOOLISH=true        # inline comment must be stripped (the SLACK_ALLOW_ALL_USERS bug)
QUOTED_LIT="has # hash inside"
EOF
# The captured (piped) stream is redacted, so we can't read the raw TOKEN back — assert
# its LENGTH instead (a number is never redacted), which proves the exact value was
# injected. Literals (L/B/Q) aren't cache values, so they pass through unmasked.
out="$(run run --env-file="$TESTREPO/app.env.tpl" -- bash -c 'printf "T=%s|L=%s|B=%s|Q=%s" "${#TOKEN}" "$LITERAL" "$BOOLISH" "$QUOTED_LIT"' 2>/dev/null)"
assert_contains "run: injects op:// ref (by length)"    "T=${#LONG}"       "$out"
assert_contains "run: passes literal through"           "L=plain-value"    "$out"
assert_contains "run: strips inline comment (unquoted)" "B=true"           "$out"
assert_contains "run: keeps # inside quotes"            "Q=has # hash inside" "$out"

# === 4b. parse parity: op edge cases the shim must match (design.md D11) ======
# Single quotes are FULLY literal in op ($ and backslash pass through verbatim); double
# quotes and unquoted values that would need op's escaping/interpolation must fail closed.
cat > "$TESTREPO/parse.env.tpl" <<'EOF'
SQ='a # b'
QC="val"        # trailing comment after a closing quote
NS=color#nope
DQHASH="#FF0000"
SQDOLLAR='p@ss$word'
SQBACK='C:\path\to'
SQBRACE='a${HOME}b'
EMPTY=
WSONLY=
EOF
out="$(run run --env-file="$TESTREPO/parse.env.tpl" -- bash -c 'printf "SQ=[%s]|QC=[%s]|NS=[%s]|DQ=[%s]|D=[%s]|B=[%s]|BR=[%s]|E=[%s]" "$SQ" "$QC" "$NS" "$DQHASH" "$SQDOLLAR" "$SQBACK" "$SQBRACE" "$EMPTY"' 2>/dev/null)"
assert_contains "parse: single-quote content preserved"   "SQ=[a # b]"   "$out"
assert_contains "parse: trailing comment after close quote dropped" "QC=[val]" "$out"
assert_contains "parse: unquoted '#' with no space truncates" "NS=[color]" "$out"
assert_contains "parse: quoted '#hex' preserved"          "DQ=[#FF0000]" "$out"
assert_contains "parse: single-quote '\$' is literal (op parity)"  "D=[p@ss\$word]" "$out"
assert_contains "parse: single-quote backslash is literal"         "B=[C:\\path\\to]" "$out"
assert_contains "parse: single-quote '\${VAR}' not interpolated"   "BR=[a\${HOME}b]" "$out"
assert_contains "parse: empty value is empty"             "E=[]"         "$out"

# === 4c. fail-closed on values op escapes/interpolates or rejects (no silent divergence) ==
assert_refused "refuse: escaped quote in double-quoted value" 'X="a\"b"'
assert_refused "refuse: unterminated quote"               'X="never closed'
assert_refused "refuse: text after closing quote"         'X="val"extra'
assert_refused "refuse: \${VAR} interpolation (double-quoted)" 'X="a${HOME}b"'
assert_refused "refuse: \$ interpolation (unquoted)"      'X=pre$HOME'
assert_refused "refuse: backslash-escaped '#' (unquoted)" 'X=a\#b'
assert_refused "refuse: backslash in unquoted value"      'X=C:\path'

# === 5. redaction masks a long value on piped stdout =========================
out="$(run run --env-file="$TESTREPO/app.env.tpl" -- printenv TOKEN 2>/dev/null)"
assert_not_contains "redact: long secret masked on stdout" "$LONG" "$out"
assert_contains     "redact: replacement marker present"   "<redacted>" "$out"

# === 6. redaction masks on piped stderr ======================================
err="$(run run --env-file="$TESTREPO/app.env.tpl" -- bash -c 'printenv TOKEN 1>&2' 2>&1 1>/dev/null)"
assert_not_contains "redact: secret masked on stderr" "$LONG" "$err"

# === 7. redaction does NOT over-mask a short value ===========================
cat > "$TESTREPO/short.env.tpl" <<'EOF'
SHORTV=op://test/app/short
EOF
out="$(run run --env-file="$TESTREPO/short.env.tpl" -- printenv SHORTV 2>/dev/null)"
assert_eq "redact: sub-threshold value passes through" "$SHORT" "$out"

# === 7b. SECRETS_RUN_NO_MASK exempts the named keys only =====================
cat > "$TESTREPO/nomask.env.tpl" <<'EOF'
KEEPV=op://test/app/token
MASKV=op://test/app/quoted
EOF
out="$(SECRETS_RUN_NO_MASK="KEEPV" run run --env-file="$TESTREPO/nomask.env.tpl" -- bash -c 'echo "$KEEPV $MASKV"' 2>/dev/null)"
assert_contains     "no-mask: named key passes through unmasked" "$LONG" "$out"
assert_not_contains "no-mask: other long keys still masked"      "$QUOTED" "$out"
out="$(run run --env-file="$TESTREPO/nomask.env.tpl" -- bash -c 'echo "$KEEPV"' 2>/dev/null)"
assert_not_contains "no-mask: unset var masks as before"         "$LONG" "$out"

# === 8. clean $() capture: stdout redacted, stderr not folded in =============
# child writes secret to stderr and a marker to stdout; captured stdout must be marker only.
out="$(run run --env-file="$TESTREPO/app.env.tpl" -- bash -c 'echo MARKER; printenv TOKEN 1>&2' 2>/dev/null)"
assert_eq "capture: stdout is clean (no stderr fold)" "MARKER" "$out"

# === 9. fail-closed when a tpl ref is absent from the cache ==================
cat > "$TESTREPO/missing.env.tpl" <<'EOF'
X=op://test/not/seeded
EOF
if run run --env-file="$TESTREPO/missing.env.tpl" -- true >/dev/null 2>&1; then
  bad "fail-closed: missing tpl ref aborts before run"
else ok "fail-closed: missing tpl ref aborts before run"; fi

# === 10-11. structural injection guard =======================================
# The forged extra cache key op://test/injected/evil is not declared by the template,
# so it must never surface as an env var; and a template cannot smuggle NODE_OPTIONS it
# does not declare. Dump the child env and assert.
childenv="$(run run --env-file="$TESTREPO/app.env.tpl" -- env 2>/dev/null)"
assert_not_contains "inject: forged cache value absent from child env" "$INJECT" "$childenv"
assert_not_contains "inject: no rogue op://injected key leaked"        "injected/evil" "$childenv"

# === 12. export line format + single-quote escaping ==========================
cat > "$TESTREPO/q.env.tpl" <<'EOF'
QV=op://test/app/quoted
EOF
exp="$(run export --env-file="$TESTREPO/q.env.tpl" 2>/dev/null)"
# eval the emitted line in a clean sub-shell and confirm the value round-trips exactly.
got="$(env -i bash -c "$exp"'; printf %s "$QV"')"
assert_eq "export: single-quote-safe round-trip" "$QUOTED" "$got"

# === 13. exit-code propagation through redaction =============================
run run --env-file="$TESTREPO/app.env.tpl" -- bash -c 'exit 7' >/dev/null 2>&1
assert_eq "exit: child code preserved through redaction" "7" "$?"

# === 13b. signal forwarding + child lifetime on the redacting path ===========
# Regression for the 2026-09-14 orphans: launchd stopping a job SIGTERMs its process
# group; the wrapper bash and the perl filters died at once, the child logged its
# graceful shutdown into a dead pipe, and a Node server (EPIPE → uncaughtException →
# console.error → EPIPE …) spun at 100% CPU with PPID 1, swallowing every later
# SIGTERM. The stand-in child below behaves the same way: it survives SIGPIPE and
# retries a failed write (bounded to ~5 s so a regression cannot leave a permanent
# orphan). Fixed contract: the filters outlive the child, the wrapper forwards the
# signal and exits with the CHILD's code, the shutdown lines are drained, nothing
# is left in the group.
cat > "$TESTREPO/graceful.sh" <<'EOF'
trap '' PIPE
bye() {
  sleep 0.3
  for ((i = 0; i < 250; i++)); do echo "BYE-OUT $TOKEN" 2>/dev/null && break; sleep 0.02; done
  for ((i = 0; i < 250; i++)); do echo "BYE-ERR $TOKEN" >&2 2>/dev/null && break; sleep 0.02; done
  exit 0
}
trap bye TERM
echo "UP $TOKEN"
while :; do sleep 0.1; done
EOF
# sig_scenario <label> <kill-target: group|wrapper>
sig_scenario() {
  local label="$1" target="$2" wpid pgid rc left o e
  o="$TESTREPO/sig-$target.out"; e="$TESTREPO/sig-$target.err"
  # Own process group, like a launchd job; both streams redirected → both redacted.
  SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
    perl -e 'setpgrp(0, 0); exec @ARGV' -- "$SHIM" run --env-file="$TESTREPO/app.env.tpl" \
    -- bash "$TESTREPO/graceful.sh" >"$o" 2>"$e" </dev/null &
  wpid=$!; pgid=$wpid
  for ((n = 0; n < 100; n++)); do grep -q '^UP' "$o" 2>/dev/null && break; sleep 0.05; done
  if [[ "$target" == group ]]; then kill -TERM -- "-$pgid"; else kill -TERM "$wpid"; fi
  wait "$wpid"; rc=$?
  sleep 1   # anything still alive in the group now is an orphan
  left="$(ps -axo pgid=,pid=,command= | awk -v g="$pgid" '$1 == g')"
  kill -KILL -- "-$pgid" 2>/dev/null   # cleanup only if the assertion below fails
  assert_eq       "signal ($label): wrapper exits with the child's code" "0" "$rc"
  assert_eq       "signal ($label): no process outlives the wrapper" "" "$left"
  assert_contains "signal ($label): shutdown stdout line drained" "BYE-OUT <redacted>" "$(cat "$o")"
  assert_contains "signal ($label): shutdown stderr line drained" "BYE-ERR <redacted>" "$(cat "$e")"
  assert_not_contains "signal ($label): still redacted" "$LONG" "$(cat "$o" "$e")"
}
sig_scenario "SIGTERM to the process group" group
sig_scenario "SIGTERM to the wrapper only" wrapper

# === 13b1. the script file can be rewritten under a live wrapper ====================
# Regression for 2026-10-15: audio-gateway's `secrets-run run -- bun` parent held the old
# file open; an in-place edit (same inode) made bash resume at its stale byte offset when
# the child exited and run text it was never given (there: a fragment, exit 127; here:
# an appended `exit 99`, which a correct wrapper must never reach). Needs a CLEAN child
# exit: under `set -e` a non-zero one kills the wrapper before bash re-reads anything.
cp "$SHIM" "$TESTREPO/sr-live"
chmod +x "$TESTREPO/sr-live"
SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
  "$TESTREPO/sr-live" run --env-file="$TESTREPO/app.env.tpl" -- bash -c "touch '$TESTREPO/live-up'; sleep 1; exit 0" >/dev/null 2>&1 &
live_pid=$!
for _ in $(seq 100); do [[ -e "$TESTREPO/live-up" ]] && break; sleep 0.1; done
printf '\necho reread >&2; exit 99\n' >> "$TESTREPO/sr-live"   # in place, same inode, like an editor
wait "$live_pid"
assert_eq "live-edit: wrapper exits with the child's code after its own file is rewritten" "0" "$?"

# === 13b2. stdin reaches the child on both backgrounded paths ======================
# The relay path runs the child with `&`; piped input must still arrive, whether or
# not anything is redacted.
out="$(printf 'piped-in' | run run --env-file="$TESTREPO/app.env.tpl" -- cat 2>/dev/null)"
assert_eq "run: piped stdin reaches child (redacting path)" "piped-in" "$out"
printf 'LITERAL_ONLY=plain-value\n' > "$TESTREPO/stdin-noredact.env.tpl"
out="$(printf 'piped-in' | run run --env-file="$TESTREPO/stdin-noredact.env.tpl" -- cat 2>/dev/null)"
assert_eq "run: piped stdin reaches child (no-redaction path)" "piped-in" "$out"

# === 13c. signal forwarding + grandchild reaping on the NON-redacting (fast) path ====
# Regression for the 2026-09-12 modelpick-web orphans: `run_with_redaction` had a
# separate fast path for "nothing to redact" that ran the child in the FOREGROUND with
# no trap and no relay at all. A parent like `bun run start` commonly forwards a stop to
# only its one child's pid, never the whole group — that SIGTERM killed this wrapper
# outright (no trap → default action) before it could reap anything, orphaning the
# child it had started and, transitively, any grandchild that child had not detached.
# Deliberately targets the WRAPPER'S PID ONLY (never the process group) — the group
# already reaches everyone directly and would pass even without a fix; only an explicit
# relay proves this wrapper is not the last line that fails to pass a stop along.
GRANDCHILD_SH="$TESTREPO/grandchild.sh"
cat > "$GRANDCHILD_SH" <<'EOF'
#!/usr/bin/env bash
sleep 600
EOF
chmod +x "$GRANDCHILD_SH"
FAKE_CHILD_SH="$TESTREPO/fake-child.sh"
cat > "$FAKE_CHILD_SH" <<EOF
#!/usr/bin/env bash
"$GRANDCHILD_SH" &
echo READY
while :; do sleep 0.1; done
EOF
chmod +x "$FAKE_CHILD_SH"
cat > "$TESTREPO/noredact.env.tpl" <<'EOF'
SHORTV=op://test/app/short
EOF
SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
  "$SHIM" run --env-file="$TESTREPO/noredact.env.tpl" -- "$FAKE_CHILD_SH" \
  >"$TESTREPO/noredact.out" 2>"$TESTREPO/noredact.err" </dev/null &
noredact_wpid=$!
for ((n = 0; n < 100; n++)); do
  pgrep -f "$GRANDCHILD_SH" >/dev/null 2>&1 && break
  sleep 0.05
done
# Seen alive first: without this, a grandchild that never started passes both checks below.
if pgrep -f "$GRANDCHILD_SH" >/dev/null 2>&1; then ok "fast-path signal: grandchild was running before the stop"
else bad "fast-path signal: grandchild was running before the stop" "pgrep found none"; fi
kill -TERM "$noredact_wpid" 2>/dev/null   # the wrapper's pid alone, never the group
sleep 3
noredact_left_child="$(pgrep -f "$FAKE_CHILD_SH" 2>/dev/null)"
noredact_left_grandchild="$(pgrep -f "$GRANDCHILD_SH" 2>/dev/null)"
assert_eq "fast-path signal: child reaped, no orphan" "" "$noredact_left_child"
assert_eq "fast-path signal: grandchild reaped, no orphan" "" "$noredact_left_grandchild"
pkill -KILL -f "$GRANDCHILD_SH" 2>/dev/null   # cleanup only if the assertion above failed
pkill -KILL -f "$FAKE_CHILD_SH" 2>/dev/null
wait "$noredact_wpid" 2>/dev/null

# start_grouped <out> <err> <cmd…>: run the shim in its own process group (like a
# launchd job), both streams redirected; sets WPID. await_exit <pid> <secs>: bounded
# wait, so a regression fails the suite instead of hanging it; sets WRC (124 = hung).
start_grouped() {
  local o="$1" e="$2"; shift 2
  SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
    perl -e 'setpgrp(0, 0); exec @ARGV' -- "$SHIM" run --env-file="$TESTREPO/app.env.tpl" \
    -- "$@" >"$o" 2>"$e" </dev/null &
  WPID=$!
}
await_exit() {
  local n
  for ((n = 0; n < $2 * 10; n++)); do
    kill -0 "$1" 2>/dev/null || { wait "$1" 2>/dev/null; WRC=$?; return 0; }
    sleep 0.1
  done
  WRC=124
}

# Early stop: SIGTERM to the wrapper at once and at small offsets, so it lands before
# the traps, between the traps and the fork, and after. None may leave a process behind.
early_left=""
for delay in 0 0.05 0.1 0.2 0.3 0.5; do
  start_grouped "$TESTREPO/early.out" "$TESTREPO/early.err" bash "$TESTREPO/graceful.sh"
  sleep "$delay"; kill -TERM "$WPID" 2>/dev/null
  await_exit "$WPID" 10
  [[ $WRC -eq 124 ]] && early_left+=" [delay $delay: wrapper hung]"
  sleep 1
  left="$(ps -axo pgid=,pid=,command= | awk -v g="$WPID" '$1 == g')"
  [[ -z "$left" ]] || early_left+=" [delay $delay: $left]"
  kill -KILL -- "-$WPID" 2>/dev/null
done 2>/dev/null   # silence bash's "Terminated" job notices for the wrapper we stop
assert_eq "signal (SIGTERM right after start): wrapper exits, no orphan" "" "$early_left"

# Bounded drain: a grandchild inherits stdout and outlives the child. The wrapper must
# return within the bound with the CHILD's code, warn once, and leave the filter alive
# so what the grandchild writes later is still masked.
t0=$SECONDS
start_grouped "$TESTREPO/drain.out" "$TESTREPO/drain.err" \
  bash -c '( sleep 9; echo "LATE $TOKEN" ) & echo "EARLY $TOKEN"; exit 3'
drain_pgid=$WPID
await_exit "$WPID" 15
elapsed=$((SECONDS - t0))
assert_eq "drain: wrapper returns the child's code despite a held pipe" "3" "$WRC"
if ((elapsed <= 7)); then ok "drain: wrapper returned within the bound (${elapsed}s)"
else bad "drain: wrapper returned within the bound" "took ${elapsed}s"; fi
assert_contains "drain: one-line warning names the held output" "still held open" "$(cat "$TESTREPO/drain.err")"
for ((n = 0; n < 100; n++)); do grep -q '^LATE' "$TESTREPO/drain.out" && break; sleep 0.1; done
assert_contains "drain: filter kept masking the grandchild's late write" "LATE <redacted>" "$(cat "$TESTREPO/drain.out")"
assert_not_contains "drain: no secret leaked after the bound" "$LONG" "$(cat "$TESTREPO/drain.out")"
kill -KILL -- "-$drain_pgid" 2>/dev/null

# A signalled child's code still propagates (128+n), and a missing command is 127.
run run --env-file="$TESTREPO/app.env.tpl" -- bash -c 'kill -TERM $$' >/dev/null 2>&1
assert_eq "exit: child killed by SIGTERM reports 143 through redaction" "143" "$?"
run run --env-file="$TESTREPO/app.env.tpl" -- secrets-run-no-such-cmd >/dev/null 2>&1
assert_eq "exit: command not found reports 127 through redaction" "127" "$?"

# === 14. no plaintext secret on disk (cache is ciphertext only) =============
assert_not_contains "disk: no plaintext secret in cache file" "$LONG" "$(cat "$TESTREPO/cache/secrets.enc.json")"

# === 15. empty template is a clean no-op for export =========================
: > "$TESTREPO/empty.env.tpl"
if run export --env-file="$TESTREPO/empty.env.tpl" >/dev/null 2>&1; then ok "export: empty template is a no-op"; else bad "export: empty template is a no-op"; fi

# === 16. PATH self-sufficiency for headless callers (design.md D12) ==========
# cron/launchd invoke the shim with a minimal PATH (/usr/bin:/bin) lacking the Homebrew
# bin dirs where sops/jq live. The shim must prepend Homebrew to its own PATH and still
# resolve — no caller PATH ceremony. (An empty PATH is out of scope: the `env bash`
# shebang can't even load under it, and system tools like `tr` live in /usr/bin.)
minpath_out="$(env PATH="/usr/bin:/bin" SECRETS_PRIVATE_REPO="$TESTREPO" \
  SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" "$SHIM" read op://test/app/token 2>/dev/null)"
assert_eq "path: resolves under minimal PATH lacking Homebrew (D12)" "$LONG" "$minpath_out"

# === 17. multiple --env-file merge (op run parity: later file wins) ==========
# `op run` accepts repeated --env-file and applies them in order; a later file
# OVERRIDES an earlier one for any duplicate key. The shim must mirror that.
# File A declares TOKEN(long) + SHARED(short); file B declares QUOTED + SHARED(long).
# Merged: TOKEN from A, QUOTED from B, SHARED overridden to the long value by B.
cat > "$TESTREPO/mf-a.env.tpl" <<'EOF'
TOKEN=op://test/app/token
SHARED=op://test/app/short
EOF
cat > "$TESTREPO/mf-b.env.tpl" <<'EOF'
QUOTED=op://test/app/quoted
SHARED=op://test/app/token
EOF
# Assert by LENGTH (secret values are redacted on the piped stream; a number is not):
# SHARED length distinguishes last-wins (=len LONG) from first-wins (=len SHORT).
out="$(run run --env-file="$TESTREPO/mf-a.env.tpl" --env-file="$TESTREPO/mf-b.env.tpl" \
  -- bash -c 'printf "T=%s|Q=%s|S=%s" "${#TOKEN}" "${#QUOTED}" "${#SHARED}"' 2>/dev/null)"
assert_contains "multi: key from first --env-file injected"  "T=${#LONG}"   "$out"
assert_contains "multi: key from second --env-file injected" "Q=${#QUOTED}" "$out"
assert_contains "multi: later --env-file overrides dup key"  "S=${#LONG}"   "$out"

# space-form (`--env-file <path>`) is accepted repeatedly too
out="$(run run --env-file "$TESTREPO/mf-a.env.tpl" --env-file "$TESTREPO/mf-b.env.tpl" \
  -- bash -c 'printf "S=%s" "${#SHARED}"' 2>/dev/null)"
assert_contains "multi: repeated space-form --env-file merges" "S=${#LONG}" "$out"

# export over multiple files: a dup key is emitted ONCE (deduped), last value wins.
exp="$(run export --env-file="$TESTREPO/mf-a.env.tpl" --env-file="$TESTREPO/mf-b.env.tpl" 2>/dev/null)"
assert_eq "export multi: dup key emitted once" "1" "$(printf '%s\n' "$exp" | grep -c '^export SHARED=')"
got="$(env -i bash -c "$exp"'; printf %s "${#SHARED}"')"
assert_eq "export multi: last file wins on dup key" "${#LONG}" "$got"

# === 18. multi-account keyspace (D14) ========================================
# Personal (default) refs key BARE; careerpartner refs key `careerpartner|<ref>`.
run_iu() { OP_ACCOUNT=careerpartner run "$@"; }

# An IU ref resolves only under the IU account...
assert_eq "account: IU ref resolves under OP_ACCOUNT=careerpartner" \
  "$IU" "$(run_iu read op://Private/feuer/api-server-key 2>/dev/null)"
# ...and is INVISIBLE to the default account (no cross-account bleed).
if run read op://Private/feuer/api-server-key >/dev/null 2>&1; then
  bad "account: IU ref not visible to personal account"
else ok "account: IU ref not visible to personal account"; fi

# THE collision test: one ref, two accounts, two different values. Both must be
# reachable and each must return ITS OWN value. This is what a flat keyspace
# could not do, and the reason the namespace exists at all.
assert_eq "account: colliding op://Private ref → personal value" \
  "$COLLIDE_PERSONAL" "$(run read op://Private/collide/token 2>/dev/null)"
assert_eq "account: colliding op://Private ref → IU value" \
  "$COLLIDE_IU" "$(run_iu read op://Private/collide/token 2>/dev/null)"

# Account-spelling normalization: `op` accepts both `careerpartner` and
# `careerpartner.1password.com` for one account, and IU call sites use BOTH
# (feuer's Makefile vs analysis/op-env.sh). They must key the SAME entry — a
# regression here is a silent cache miss, not a loud error.
assert_eq "account: .1password.com spelling normalizes to the same key" \
  "$IU" "$(OP_ACCOUNT=careerpartner.1password.com run read op://Private/feuer/api-server-key 2>/dev/null)"

# An unseeded account must fail CLOSED, and say which ref-list to fix.
err="$(run_iu read op://Private/feuer/nope 2>&1 || true)"
assert_contains "account: unseeded IU ref fails closed" "not in cache" "$err"
assert_contains "account: missing IU ref names headless.iu.refs" "headless.iu.refs" "$err"
# ...while a personal miss still names the personal list.
err="$(run read op://test/nope/x 2>&1 || true)"
assert_contains "account: missing personal ref names headless.refs" "headless.refs" "$err"

# CROSS-ACCOUNT DIAGNOSIS. A ref that IS seeded, just under the other account, must
# not be reported as un-seeded: the "add to <list> and reseed" advice is wrong there
# and sends the reader to re-seal a cache that already holds the value. Regression
# for the 2026-07-20 misdiagnosis (a day lost re-seeding + reading secrets out of a
# stale build artifact) — the fix is one env var, so the error must say exactly that.
err="$(run read op://Private/feuer/api-server-key 2>&1 || true)"
assert_contains "cross-account: names the account that holds it" "careerpartner" "$err"
assert_contains "cross-account: gives the OP_ACCOUNT fix" "OP_ACCOUNT=careerpartner" "$err"
assert_contains "cross-account: says no reseed needed" "no reseed needed" "$err"
if [[ "$err" == *"add to headless.refs"* ]]; then
  bad "cross-account: must NOT advise a pointless reseed"
else ok "cross-account: must NOT advise a pointless reseed"; fi

# The same diagnosis must reach the `run`/template path, not just `read` — that is
# where it actually bit (a whole .env.tpl of IU refs under the default account).
cat > "$TESTREPO/xacct.env.tpl" <<'EOF'
FEUER_TOKEN=op://Private/feuer/api-server-key
EOF
err="$(run run --env-file="$TESTREPO/xacct.env.tpl" -- true 2>&1 || true)"
assert_contains "cross-account: template path gives the OP_ACCOUNT fix" "OP_ACCOUNT=careerpartner" "$err"

# A genuinely-absent ref must still get the reseed advice even when OTHER refs in the
# same template are cross-account — a half-match is a real gap, so the safe hint wins.
cat > "$TESTREPO/mixed.env.tpl" <<'EOF'
FEUER_TOKEN=op://Private/feuer/api-server-key
GENUINELY_ABSENT=op://test/nope/x
EOF
err="$(run run --env-file="$TESTREPO/mixed.env.tpl" -- true 2>&1 || true)"
# Assert the FULL reseed phrase, not just "reseed" — cross_account_advice() ends with
# "(no reseed needed)", so a bare substring check passes on the very regression it
# is meant to catch.
assert_contains "cross-account: mixed template falls back to reseed advice" \
  "add to headless.refs and reseed: make secrets-reseal-request" "$err"
if [[ "$err" == *"already seeded under account"* ]]; then
  bad "cross-account: mixed template must NOT take the cross-account branch"
else ok "cross-account: mixed template must NOT take the cross-account branch"; fi

# N>1 aggregation: the real incident was a 67-ref template ENTIRELY under the wrong
# account. A single-ref test cannot exercise common_other_account()'s agreement loop.
# Both refs must be careerpartner-ONLY: op://Private/collide/token would resolve here,
# since it also exists bare under the default account, and so would not be missing.
cat > "$TESTREPO/multi.env.tpl" <<'EOF'
FEUER_TOKEN=op://Private/feuer/api-server-key
SE_PROD_PW=op://Prometheus Internal/se-prod/password
EOF
err="$(run run --env-file="$TESTREPO/multi.env.tpl" -- true 2>&1 || true)"
assert_contains "cross-account: N>1 refs under one account still diagnosed" "OP_ACCOUNT=careerpartner" "$err"
assert_contains "cross-account: N>1 reports the full count" "2 ref(s)" "$err"

# PRESENCE, NOT VALUES. The whole security argument for the cross-account probe is
# that it reads cache KEYS only. Assert no fixture secret VALUE reaches the error text.
for v in "$IU" "$COLLIDE_IU" "$COLLIDE_PERSONAL"; do
  if [[ "$err" == *"$v"* ]]; then
    bad "cross-account: diagnostic must never echo a secret value"; break
  fi
done
[[ "$err" != *"$IU"* && "$err" != *"$COLLIDE_IU"* && "$err" != *"$COLLIDE_PERSONAL"* ]] \
  && ok "cross-account: diagnostic must never echo a secret value"

# A ref may itself contain '|' (1Password does not forbid it in vault/item/field
# names) and bare keys ARE the raw ref — so "split on the first '|'" would read the
# bare key `op://v|t/item/field` as account `op://v`, and report NO holder for a ref
# the default account plainly has. Regression for that mis-split (review 2026-07-21).
PIPE_REF='op://v|t/item/field'
assert_eq "pipe-ref: resolves under the default account" \
  "$PIPED" "$(run read "$PIPE_REF" 2>/dev/null)"
err="$(run_iu read "$PIPE_REF" 2>&1 || true)"
assert_contains "pipe-ref: cross-account probe still finds the bare holder" "tkrumm" "$err"
assert_contains "pipe-ref: and advises the account switch, not a reseed" "OP_ACCOUNT=tkrumm" "$err"

# Suffix collision: `op://test/decoy/x` was never sealed for ANY account — only a bare
# ref ENDING in "|op://test/decoy/x" was. It must be reported as a genuine gap, never
# attributed to the pseudo-account `op://z`, because acting on that advice would return
# the decoy's value for a ref nobody sealed.
err="$(run read op://test/decoy/x 2>&1 || true)"
assert_contains "collision: unsealed ref gets the reseed advice" "reseed: make secrets-reseal-request" "$err"
if [[ "$err" == *"op://z"* ]]; then
  bad "collision: must not name a ref fragment as an account"
else ok "collision: must not name a ref fragment as an account"; fi
if [[ "$err" == *"$DECOY"* ]]; then
  bad "collision: decoy value must never reach the error text"
else ok "collision: decoy value must never reach the error text"; fi
# ...and the same under a non-default account, which takes the namespaced lookup path.
err="$(run_iu read op://test/decoy/x 2>&1 || true)"
if [[ "$err" == *"op://z"* ]]; then
  bad "collision: no ref-fragment account under a namespaced lookup"
else ok "collision: no ref-fragment account under a namespaced lookup"; fi

# Holder-set INTERSECTION. op://Private/collide/token is held by BOTH accounts; the IU
# feuer ref by careerpartner only. Under a third account both are missing, and exactly
# one account (careerpartner) holds them all — an implementation that demands a single
# holder per ref would bail to the reseed advice here.
cat > "$TESTREPO/intersect.env.tpl" <<'EOF'
COLLIDE=op://Private/collide/token
FEUER_TOKEN=op://Private/feuer/api-server-key
EOF
err="$(OP_ACCOUNT=thirdparty run run --env-file="$TESTREPO/intersect.env.tpl" -- true 2>&1 || true)"
assert_contains "intersect: one account holding every missing ref is found" \
  "OP_ACCOUNT=careerpartner" "$err"

# An account name may contain a SPACE (normalize_account refuses only '|', '/' and ':').
# Two things must survive it: the holder-set intersection (comm -12 is line-oriented, so
# a space is harmless but worth pinning), and the emitted remediation, which a human is
# invited to paste — unquoted, `OP_ACCOUNT=sp ace secrets-run` would run `ace`.
err="$(OP_ACCOUNT=other run read 'op://spaced/acct/ref' 2>&1 || true)"
assert_contains "spaced-account: holder found across the space" "sp ace" "$err"
assert_contains "spaced-account: remediation is shell-quoted" 'OP_ACCOUNT=sp\ ace' "$err"

# normalize_account must refuse the characters the collision guard depends on.
for badc in 'a/b' 'a:b' 'a|b'; do
  if OP_ACCOUNT="$badc" run read op://test/app/token >/dev/null 2>&1; then
    bad "normalize: OP_ACCOUNT '$badc' must be refused"
  else ok "normalize: OP_ACCOUNT '$badc' must be refused"; fi
done

# === diagnostics module (split out of the shim) ==============================
# The module is SOURCED from the shim's real directory on the miss path only. Two
# properties the split introduced, neither exercised by the tests above.

# 1. It must load through a SYMLINK. This is not academic: the shim is invoked in real
#    life as ~/.local/bin/secrets-run, a symlink into dotfiles/scripts. Resolving the
#    symlink's own directory instead of the target's would look in ~/.local/bin and
#    silently lose the advice exactly where it is used.
LINKDIR="$TESTREPO/linkdir"; mkdir -p "$LINKDIR"
ln -sf "$SHIM" "$LINKDIR/secrets-run"
err="$(SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
  "$LINKDIR/secrets-run" read op://Private/feuer/api-server-key 2>&1 || true)"
assert_contains "diagnostics: module loads through a symlinked shim" "OP_ACCOUNT=careerpartner" "$err"

# 2. A missing module must DEGRADE, never break. Secret resolution is the sole secret
#    path and must not depend on the error-path module; a miss must still fail closed
#    and still name the ref — only the remediation advice is lost.
BAREDIR="$TESTREPO/baredir"; mkdir -p "$BAREDIR"
cp "$SHIM" "$BAREDIR/secrets-run"        # copied WITHOUT secrets-run-diagnostics.sh
bare() { SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" "$BAREDIR/secrets-run" "$@"; }
assert_eq "diagnostics: absent module leaves resolution working" \
  "$LONG" "$(bare read op://test/app/token 2>/dev/null)"
err="$(bare read op://test/nope/x 2>&1 || true)"
assert_contains "diagnostics: absent module still fails closed" "not in cache" "$err"
assert_contains "diagnostics: absent module still names the ref" "op://test/nope/x" "$err"
if bare read op://test/nope/x >/dev/null 2>&1; then
  bad "diagnostics: absent module must not turn a miss into a success"
else ok "diagnostics: absent module must not turn a miss into a success"; fi

# format_missing_list() elision: no "+N more" at exactly the cap, correct count above it.
mk_tpl() {  # $1=path $2=count — a template of N guaranteed-absent refs
  : > "$1"; for ((n = 1; n <= $2; n++)); do printf 'K%d=op://test/absent%d/x\n' "$n" "$n" >> "$1"; done
}
mk_tpl "$TESTREPO/eight.env.tpl" 8
err="$(run run --env-file="$TESTREPO/eight.env.tpl" -- true 2>&1 || true)"
if [[ "$err" == *"more)"* ]]; then bad "elide: exactly 8 refs are not elided"
else ok "elide: exactly 8 refs are not elided"; fi
mk_tpl "$TESTREPO/twelve.env.tpl" 12
err="$(run run --env-file="$TESTREPO/twelve.env.tpl" -- true 2>&1 || true)"
assert_contains "elide: 12 refs elide the trailing 4" "(+4 more)" "$err"
assert_contains "elide: 12 refs still report the true total" "12 ref(s)" "$err"

# `run` (not just `read`) must inject under an account too.
cat > "$TESTREPO/iu.env.tpl" <<'EOF'
FEUER_TOKEN=op://Private/feuer/api-server-key
EOF
out="$(run_iu run --env-file="$TESTREPO/iu.env.tpl" -- bash -c 'printf "F=%s" "${#FEUER_TOKEN}"' 2>/dev/null)"
assert_contains "account: run injects IU ref under OP_ACCOUNT" "F=${#IU}" "$out"
# The same template under the personal account must fail closed, not inject empty.
if run run --env-file="$TESTREPO/iu.env.tpl" -- true >/dev/null 2>&1; then
  bad "account: IU template under personal account fails closed"
else ok "account: IU template under personal account fails closed"; fi

# `export` is the third verb and shares cache_lookup — cover it under an account too.
exp="$(run_iu export --env-file="$TESTREPO/iu.env.tpl" 2>/dev/null)"
got="$(env -i bash -c "$exp"'; printf %s "$FEUER_TOKEN"')"
assert_eq "account: export resolves IU ref under OP_ACCOUNT" "$IU" "$got"

# Account names are CASE-INSENSITIVE to `op`, so they must be to the cache too —
# otherwise the op backend (op matches case-insensitively) and the cache backend
# (string compare) disagree on the same input. Both directions:
assert_eq "account: mixed-case IU account folds to the same key" \
  "$IU" "$(OP_ACCOUNT=CareerPartner run read op://Private/feuer/api-server-key 2>/dev/null)"
assert_eq "account: mixed-case + domain spelling folds to the same key" \
  "$IU" "$(OP_ACCOUNT=CareerPartner.1Password.com run read op://Private/feuer/api-server-key 2>/dev/null)"
# ...and the DEFAULT account still keys bare under any spelling of itself.
assert_eq "account: default keys bare under domain spelling" \
  "$LONG" "$(OP_ACCOUNT=tkrumm.1password.com run read op://test/app/token 2>/dev/null)"
assert_eq "account: default keys bare under mixed case" \
  "$LONG" "$(OP_ACCOUNT=TKRUMM run read op://test/app/token 2>/dev/null)"

# A vault name with a SPACE must survive every verb. `op://Prometheus Internal/...` is
# the bulk of headless.iu.refs (every IU DB cred), so a word-splitting regression in the
# ref parser would strand the mini's whole IU stack — silently, as a cache miss.
assert_eq "account: space in vault name resolves (read)" \
  "$SPACED" "$(run_iu read 'op://Prometheus Internal/se-prod/password' 2>/dev/null)"
cat > "$TESTREPO/spaced.env.tpl" <<'EOF'
DB_SE_PROD_PASS=op://Prometheus Internal/se-prod/password
EOF
# `run`: assert by LENGTH — the piped stream is redacted, so a number proves the exact
# value landed in the child's env (same trick as the injection test above).
out="$(run_iu run --env-file="$TESTREPO/spaced.env.tpl" -- bash -c 'printf "P=%s" "${#DB_SE_PROD_PASS}"' 2>/dev/null)"
assert_contains "account: space in vault name injects (run)" "P=${#SPACED}" "$out"
# `export` is the verb the IU render sites actually use (op run --no-masking has no
# secrets-run equivalent), so cover it directly: it must emit the value UNREDACTED.
exp="$(run_iu export --env-file="$TESTREPO/spaced.env.tpl" 2>/dev/null)"
got="$(env -i bash -c "$exp"'; printf %s "$DB_SE_PROD_PASS"')"
assert_eq "account: space in vault name exports unredacted" "$SPACED" "$got"

# '|' separates account from ref in a namespaced key, so an account containing one
# would make the key ambiguous — refuse it rather than seal an unlookup-able entry.
if OP_ACCOUNT='ev|il' run read op://test/app/token >/dev/null 2>&1; then
  bad "account: '|' in OP_ACCOUNT is refused"
else ok "account: '|' in OP_ACCOUNT is refused"; fi

# === 19. seal/lookup contract: the two cache_key impls must not drift =========
# cache_key()/normalize_account() are hand-duplicated in secrets-run and
# secrets-seed.sh. That duplication is deliberate (sourcing a shared file would add
# a runtime dependency to the mini's SOLE secret path), but it means the seal side
# and the lookup side agreeing is a convention — and a convention on a secrets cache
# is exactly what silently rots. If they ever diverge, the seed seals under one key
# and the shim looks up another: every ref misses. Assert the bodies are identical.
extract_fn() {  # $1=file $2=fn-name → prints the body, comments/blank lines stripped
  awk -v fn="$2" '
    $0 ~ "^" fn "\\(\\) \\{" { inside = 1 }
    inside { sub(/[[:space:]]*#.*$/, ""); if ($0 ~ /[^[:space:]]/) print }
    inside && /^\}/ { exit }
  ' "$1"
}
SEED="$(dirname "$SHIM")/secrets-seed.sh"
if [[ -f "$SEED" ]]; then
  for fn in normalize_account cache_key; do
    a="$(extract_fn "$SHIM" "$fn")"
    b="$(extract_fn "$SEED" "$fn")"
    [[ -n "$a" ]] || { bad "drift: $fn found in secrets-run"; continue; }
    [[ -n "$b" ]] || { bad "drift: $fn found in secrets-seed.sh"; continue; }
    if [[ "$fn" == cache_key ]]; then
      # The shim reads $OP_ACCOUNT implicitly; the seed takes the account as $1 and
      # the ref as $2. Normalize that ONE known signature difference away, then the
      # remaining logic must match byte-for-byte.
      a="${a//normalize_account \"\$OP_ACCOUNT\"/normalize_account \"\$ACCT\"}"
      a="${a//\"\$1\"/\"\$REF\"}"
      b="${b//normalize_account \"\$1\"/normalize_account \"\$ACCT\"}"
      b="${b//\"\$2\"/\"\$REF\"}"
    fi
    assert_eq "drift: $fn identical in secrets-run and secrets-seed.sh" "$a" "$b"
  done
else
  bad "drift: secrets-seed.sh not found next to the shim"
fi

# === help: every dispatched verb is documented, and help has no side effect ================
# The verbs main() dispatches: the `case "$verb"` arm labels of its first alternation.
dispatched=$(sed -n '/^main() {/,/^}/p' "$SHIM" | sed -n 's/^    \([a-z | ]*\))$/\1/p' | tr -d ' ' | tr '|' ' ')
assert_eq "help: the dispatch was found (not a vacuous parse)" "run read export put" "$dispatched"
help_all_out=$(HOME="$TESTREPO/nohome" "$SHIM" --help 2>/dev/null); help_rc=$?
assert_eq "help: --help exits 0" "0" "$help_rc"
for v in $dispatched; do
  assert_contains "help: dispatched verb '$v' is in --help" "secrets-run $v" "$help_all_out"
  vh=$(HOME="$TESTREPO/nohome" "$SHIM" "$v" --help 2>&1); vh_rc=$?
  assert_eq "help: '$v --help' exits 0" "0" "$vh_rc"
  assert_contains "help: '$v --help' describes the verb on stdout" "secrets-run $v" "$vh"
  assert_not_contains "help: '$v --help' reads no backend (no error line)" "✗" "$vh"
done
assert_eq "help: -h prints the same text" "$help_all_out" "$(HOME="$TESTREPO/nohome" "$SHIM" -h 2>/dev/null)"
assert_eq "help: a bare call prints it too" "$help_all_out" "$(HOME="$TESTREPO/nohome" "$SHIM" 2>/dev/null)"
# no side effect: a `run --help` never reaches the command, even with a template and a command after `--`
HELPMARK="$TESTREPO/help-ran"
SECRETS_PRIVATE_REPO="$TESTREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" "$SHIM" run --env-file="$TESTREPO/app.env.tpl" --help -- touch "$HELPMARK" >/dev/null 2>&1
if [[ -e "$HELPMARK" ]]; then bad "help: run --help executed the command"; else ok "help: run --help executes nothing"; fi
# a --help after `--` belongs to the command
out=$(run run --env-file="$TESTREPO/app.env.tpl" -- sh -c 'echo "arg=$1"' sh --help 2>/dev/null)
assert_contains "help: a --help after -- reaches the command" "arg=--help" "$out"
# an unknown verb is still an error
unk_err=$("$SHIM" bogus 2>&1 >/dev/null); unk_rc=$?
assert_eq "unknown verb: exits 2" "2" "$unk_rc"
assert_eq "unknown verb: one stderr line, no usage block" "secrets-run: unknown verb 'bogus' (run|read|export|put; secrets-run --help)" "$unk_err"

# === service-account read-through: a personal miss is read once and kept ====================
# A throwaway repo of its own (the cases above must keep their cache as it is): a cache with a
# value and two service-account tokens (the newest must be used), a headless.refs naming the
# served vaults, and an op stub on PATH that records every call with the env it saw.
SAREPO="$TESTREPO/sa"; SABIN="$TESTREPO/sa-bin"; SA_OP_LOG="$TESTREPO/sa-op.log"
mkdir -p "$SAREPO/cache" "$SABIN"
SA_TOKEN='ops_harness-token-newest'
jq -n --arg tok "$SA_TOKEN" \
  '{"op://mini/have/it":"cached-value-0123",
    "op://mini/mini-service-account-20261101000000/credential":"ops_harness-token-older",
    "op://mini/mini-service-account-20261129000000/credential":$tok,
    "_seeded_at":"2026-07-15T00:00:00Z"}' \
  | sops --encrypt --age "$RECIPIENT" --input-type json --output-type json /dev/stdin \
      > "$SAREPO/cache/secrets.enc.json"
printf '%s\n' '# refs' 'op://mini/have/it' '  op://Other Vault/x/y' \
  'op://mini/mini-service-account-20261129000000/credential' > "$SAREPO/headless.refs"
touch -t 202611010000 "$SAREPO/cache/secrets.enc.json"
cat > "$SABIN/op" <<'STUB'
#!/usr/bin/env bash
printf '%s|token=%s|account=%s|desktop=%s\n' "$*" "${OP_SERVICE_ACCOUNT_TOKEN:-}" "${OP_ACCOUNT:-}" \
  "${OP_LOAD_DESKTOP_APP_SETTINGS:-}" >> "$SA_OP_LOG"
[[ "${SA_OP_MODE:-}" == rate ]] && {
  echo 'Using configuration at non-standard location "/tmp/op"' >&2
  echo '[ERROR] 2026/11/29 09:00:00 Too many requests' >&2
  exit 1
}
[[ "${SA_OP_MODE:-}" == hang ]] && exec sleep 30
case "$2" in
  op://mini/new/ref) echo 'fetched-through-sa-0123' ;;
  op://mini/run/ref) echo 'fetched-for-run-4567' ;;
  'op://Other Vault/x/y') echo 'other-vault-value-89' ;;
  op://mini/par/*) echo "parallel-${2##*/}-value" ;;
  op://mini/multi/line) printf 'line-one\nline-two\n' ;;
  *) echo "[ERROR] 2026/11/29 09:00:00 \"$2\" isn't an item" >&2; exit 1 ;;
esac
STUB
chmod +x "$SABIN/op"
sarun() { PATH="$SABIN:$PATH" SA_OP_LOG="$SA_OP_LOG" SECRETS_PRIVATE_REPO="$SAREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
  SECRETS_RUN_STATE_DIR="$TESTREPO/sa-state" "$SHIM" "$@"; }
opcalls() { local n=0; [[ -f "$SA_OP_LOG" ]] && n=$(grep -c . "$SA_OP_LOG"); echo "$n"; }
sa_has() { jq -e --arg k "$1" 'has($k)' "$SAREPO/cache/secrets.enc.json" >/dev/null 2>&1; }
SA_MTIME=$(stat -f '%m' "$SAREPO/cache/secrets.enc.json")

out=$(sarun read op://mini/new/ref 2>"$TESTREPO/sa.err"); rc=$?
assert_eq "sa: a missed personal ref is returned" "fetched-through-sa-0123" "$out"
assert_eq "sa: … with exit 0" "0" "$rc"
assert_eq "sa: … after exactly one op call" "1" "$(opcalls)"
assert_contains "sa: op ran under the newest token" "token=$SA_TOKEN|" "$(cat "$SA_OP_LOG")"
assert_contains "sa: op saw no OP_ACCOUNT and no desktop app" "account=|desktop=false" "$(cat "$SA_OP_LOG")"
if sa_has op://mini/new/ref; then ok "sa: the ref is kept in the cache"; else bad "sa: the ref is kept in the cache"; fi
assert_eq "sa: the cache keeps its mtime (age gates measure the last complete reseal)" "$SA_MTIME" "$(stat -f '%m' "$SAREPO/cache/secrets.enc.json")"
assert_eq "sa: no lock or temp file is left beside the cache" "secrets.enc.json secrets.enc.json.lock" "$(cd "$SAREPO/cache" && echo *)"
assert_eq "sa: the cache stays 0600" "600" "$(stat -f '%Lp' "$SAREPO/cache/secrets.enc.json")"
out=$(sarun read op://mini/new/ref 2>/dev/null)
assert_eq "sa: a second read returns the kept value" "fetched-through-sa-0123" "$out"
assert_eq "sa: … and calls op zero times" "1" "$(opcalls)"
assert_eq "sa: the other values survive the write" "cached-value-0123" "$(sarun read op://mini/have/it 2>/dev/null)"
assert_eq "sa: _seeded_at is unchanged" "2026-07-15T00:00:00Z" \
  "$(SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" sops --decrypt --input-type json --output-type json "$SAREPO/cache/secrets.enc.json" | jq -r ._seeded_at)"
assert_eq "sa: a served vault with a space in its name" "other-vault-value-89" "$(sarun read 'op://Other Vault/x/y' 2>/dev/null)"

before=$(opcalls)
err=$(OP_ACCOUNT=careerpartner sarun read op://mini/new/ref 2>&1 >/dev/null); rc=$?
assert_eq "sa: a missed work ref exits 1" "1" "$rc"
assert_contains "sa: … and names the work account" "careerpartner is the work account" "$err"
err=$(sarun read op://elsewhere/a/b 2>&1 >/dev/null); rc=$?
assert_eq "sa: a vault not served exits 1" "1" "$rc"
assert_contains "sa: … and says so" "vault 'elsewhere' is not served" "$err"
err=$(sarun read op://Private/a/b 2>&1 >/dev/null)
assert_contains "sa: the Private vault is never served" "vault 'Private' is not served" "$err"
assert_eq "sa: the work account and unserved vaults call op zero times" "$before" "$(opcalls)"
err=$(SA_OP_MODE=rate sarun read op://mini/rate/x 2>&1 >/dev/null); rc=$?
assert_eq "sa: a rate-limited read exits 1" "1" "$rc"
assert_contains "sa: … and names the rate limit" "rate limit" "$err"
err=$(sarun read op://mini/dead/x 2>&1 >/dev/null); rc=$?
assert_eq "sa: a dead item exits 1" "1" "$rc"
assert_contains "sa: … and passes op's reason on" "isn't an item" "$err"
err=$(sarun read op://mini/multi/line 2>&1 >/dev/null); rc=$?
assert_eq "sa: a multi-line value is refused" "1" "$rc"
before=$(opcalls)
err=$(sarun read op://mini/dead/x 2>&1 >/dev/null); rc=$?
assert_eq "sa: a dead item read again fails offline" "$before" "$(opcalls)"
assert_contains "sa: … naming the remembered reason" "remembered for 900s" "$err"
assert_eq "sa: … with exit 1" "1" "$rc"
SECRETS_RUN_SA_MISS_TTL=0 sarun read op://mini/dead/x >/dev/null 2>&1
assert_eq "sa: SECRETS_RUN_SA_MISS_TTL=0 tries again" "$((before + 1))" "$(opcalls)"
t0=$SECONDS
err=$(SA_OP_MODE=hang SECRETS_RUN_SA_TIMEOUT=2 sarun read op://mini/hang/x 2>&1 >/dev/null); rc=$?
assert_eq "sa: a hanging op is bounded (exit 1)" "1" "$rc"
assert_contains "sa: … and named as a timeout" "timed out after 2s" "$err"
if (( SECONDS - t0 < 15 )); then ok "sa: … within the bound"; else bad "sa: … within the bound" "took $((SECONDS - t0))s"; fi
for k in op://mini/rate/x op://mini/dead/x op://mini/multi/line; do
  if sa_has "$k"; then bad "sa: a failed read keeps nothing ($k)"; else ok "sa: a failed read keeps nothing ($k)"; fi
done
assert_not_contains "sa: no message carries the token" "$SA_TOKEN" "$err"

printf 'NEWKEY=op://mini/run/ref\n' > "$TESTREPO/sa.env.tpl"
out=$(sarun run --env-file="$TESTREPO/sa.env.tpl" -- sh -c '[ "$NEWKEY" = fetched-for-run-4567 ] && echo match' 2>/dev/null)
assert_eq "sa: run injects a ref read through the service account" "match" "$out"
if sa_has op://mini/run/ref; then ok "sa: run keeps it too"; else bad "sa: run keeps it too"; fi
printf 'A=op://mini/new/ref\nB=op://mini/dead/y\n' > "$TESTREPO/sa-bad.env.tpl"
err=$(sarun run --env-file="$TESTREPO/sa-bad.env.tpl" -- true 2>&1); rc=$?
assert_eq "sa: run still fails closed on a ref neither source has" "1" "$rc"
assert_contains "sa: … naming the service account's reason" "Service account: op read through the service account failed" "$err"

# Writers in parallel: the lock serializes them, so every one of them is kept.
pids=()
for n in 1 2 3 4; do sarun read "op://mini/par/p$n" >/dev/null 2>&1 & pids+=("$!"); done
for p in "${pids[@]}"; do wait "$p"; done
kept=0
for n in 1 2 3 4; do sa_has "op://mini/par/p$n" && kept=$((kept + 1)); done
assert_eq "sa: four parallel writers are all kept (the lock serializes them)" "4" "$kept"
assert_eq "sa: … and the cache still decrypts" "parallel-p3-value" "$(sarun read op://mini/par/p3 2>/dev/null)"

# === put: create an item or field, never from argv, kept in the cache ===========================
# Same throwaway repo as above. The op stub keeps items as JSON files, logs its ARGV (never stdin)
# and fails on anything put has no business calling (a read, a delete, an archive).
PUTBIN="$TESTREPO/put-bin"; PUTDIR="$TESTREPO/put-state"; PUT_OP_LOG="$TESTREPO/put-op.log"
mkdir -p "$PUTBIN" "$PUTDIR"
cat > "$PUTBIN/op" <<'STUB'
#!/usr/bin/env bash
printf '%s|token=%s|desktop=%s\n' "$*" "${OP_SERVICE_ACCOUNT_TOKEN:-}" "${OP_LOAD_DESKTOP_APP_SETTINGS:-}" >> "$PUT_OP_LOG"
# the real op prints this notice first under a service account (its own OP_CONFIG_DIR), before any [ERROR] line
[[ -n "${OP_CONFIG_DIR:-}" ]] && echo "Using configuration at non-standard location \"$OP_CONFIG_DIR\"" >&2
[[ "${PUT_OP_MODE:-}" == fail ]] && { echo '[ERROR] 2026/11/29 09:00:00 vault is read-only' >&2; exit 1; }
[[ "$1" == --account ]] && shift 2
verb="$1 $2"; shift 2
item=""; vault=""
[[ "$verb" == "item get" || "$verb" == "item edit" ]] && { item="$1"; shift; }
while [[ $# -gt 0 ]]; do case "$1" in --vault) vault="$2"; shift 2 ;; *) shift ;; esac; done
f="$PUTDIR/$vault/$item.json"
case "$verb" in
  "item get")
    [[ -f "$f" ]] || { echo "[ERROR] 2026/11/29 09:00:00 \"$item\" isn't an item in the \"$vault\" vault." >&2; exit 1; }
    cat "$f" ;;
  "item create")
    json=$(cat); item=$(printf '%s' "$json" | jq -r .title); mkdir -p "$PUTDIR/$vault"
    printf '%s' "$json" > "$PUTDIR/$vault/$item.json" ;;
  "item edit")
    [[ -f "$f" ]] || { echo "[ERROR] \"$item\" isn't an item" >&2; exit 1; }
    cat > "$f" ;;
  *) echo "[ERROR] stub: put must not call: $verb" >&2; exit 1 ;;
esac
STUB
chmod +x "$PUTBIN/op"
putrun() { PATH="$PUTBIN:$PATH" PUT_OP_LOG="$PUT_OP_LOG" PUTDIR="$PUTDIR" SECRETS_PRIVATE_REPO="$SAREPO" \
  SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" SECRETS_RUN_STATE_DIR="$TESTREPO/sa-state" "$SHIM" "$@"; }
putcalls() { local n=0; [[ -f "$PUT_OP_LOG" ]] && n=$(grep -c . "$PUT_OP_LOG"); echo "$n"; }
putfield() { jq -r --arg f "$3" '.fields[] | select(.label == $f) | .value' "$PUTDIR/$1/$2.json" 2>/dev/null; }
PV='put-value-0123456789abc'

# a new item: created from stdin, readable at once, no op read, the value never on argv
out=$(printf '%s\n' "$PV" | putrun put op://mini/put-new/token 2>&1); rc=$?
assert_eq "put: a new item is created (exit 0)" "0" "$rc"
assert_contains "put: … and says it created the item" "created the item" "$out"
assert_not_contains "put: … without printing the value" "$PV" "$out"
assert_eq "put: the item holds the value" "$PV" "$(putfield mini put-new token)"
assert_eq "put: … as a concealed field of the ref's name" "CONCEALED" "$(jq -r '.fields[0].type' "$PUTDIR/mini/put-new.json")"
assert_eq "put: the cache holds it" "$PV" "$(sarun read op://mini/put-new/token 2>/dev/null)"
assert_eq "put: … so the read called op zero times (the probe and the create are the only calls)" "2" "$(putcalls)"
assert_not_contains "put: the value is on no op argv" "$PV" "$(cat "$PUT_OP_LOG")"
assert_contains "put: op ran under the newest service-account token" "token=$SA_TOKEN|" "$(cat "$PUT_OP_LOG")"
assert_contains "put: … with the desktop app off" "desktop=false" "$(cat "$PUT_OP_LOG")"
assert_eq "put: the cache keeps its mtime" "$SA_MTIME" "$(stat -f '%m' "$SAREPO/cache/secrets.enc.json")"

# a second put leaves the value alone
before=$(putcalls)
out=$(printf '%s\n' 'second-value-should-not-land' | putrun put op://mini/put-new/token 2>&1); rc=$?
assert_eq "put: a second put without --replace exits 3" "3" "$rc"
assert_contains "put: … says the value is left alone" "left alone" "$out"
assert_eq "put: … the item still holds the first value" "$PV" "$(putfield mini put-new token)"
assert_eq "put: … and so does the cache" "$PV" "$(sarun read op://mini/put-new/token 2>/dev/null)"
assert_eq "put: … after the probe only (no write)" "$((before + 1))" "$(putcalls)"

# --replace
out=$(printf '%s\n' 'replaced-value-9876543210' | putrun put op://mini/put-new/token --replace 2>&1); rc=$?
assert_eq "put: --replace exits 0" "0" "$rc"
assert_contains "put: … and says it replaced the value" "replaced the value" "$out"
assert_eq "put: … the item holds the new value" "replaced-value-9876543210" "$(putfield mini put-new token)"
assert_eq "put: … and so does the cache" "replaced-value-9876543210" "$(sarun read op://mini/put-new/token 2>/dev/null)"

# a field into an existing item, and an empty field filled
mkdir -p "$PUTDIR/mini"
printf '%s' '{"title":"put-old","fields":[{"id":"username","label":"username","type":"STRING","value":"svc"},{"id":"e1","label":"slot","type":"CONCEALED"}]}' > "$PUTDIR/mini/put-old.json"
out=$(printf '%s\n' 'added-field-value-123' | putrun put op://mini/put-old/apikey 2>&1); rc=$?
assert_eq "put: a field is added to an existing item" "0" "$rc"
assert_contains "put: … and says it added the field" "added the field" "$out"
assert_eq "put: … with the value" "added-field-value-123" "$(putfield mini put-old apikey)"
assert_eq "put: … and the other field kept" "svc" "$(putfield mini put-old username)"
out=$(printf '%s\n' 'filled-slot-value-456' | putrun put op://mini/put-old/slot 2>&1); rc=$?
assert_eq "put: an empty field is filled without --replace" "0" "$rc"
assert_contains "put: … and says so" "filled the empty field" "$out"
assert_eq "put: … with the value" "filled-slot-value-456" "$(putfield mini put-old slot)"
assert_eq "put: … and the field is still the one field (no duplicate)" "1" "$(jq '[.fields[] | select(.label == "slot")] | length' "$PUTDIR/mini/put-old.json")"
printf '%s\n' 'by-id-value-789012' | putrun put op://mini/put-old/e1 --replace >/dev/null 2>&1
assert_eq "put: a field is found by its id too" "by-id-value-789012" "$(putfield mini put-old slot)"

# --generate: random, printed nowhere, length as asked, different each time
out=$(putrun put op://mini/put-gen/token --generate 2>&1); rc=$?
assert_eq "put: --generate exits 0" "0" "$rc"
gen=$(sarun read op://mini/put-gen/token 2>/dev/null)
assert_eq "put: … a 32-character value" "32" "${#gen}"
assert_eq "put: … of letters and digits" "$gen" "$(printf '%s' "$gen" | tr -dc 'A-Za-z0-9')"
assert_eq "put: … stored in the item" "$gen" "$(putfield mini put-gen token)"
assert_not_contains "put: … no part of it in the output (first 8)" "${gen:0:8}" "$out"
assert_not_contains "put: … no part of it in the output (last 8)" "${gen:24:8}" "$out"
assert_not_contains "put: … nor on any op argv" "${gen:0:8}" "$(cat "$PUT_OP_LOG")"
putrun put op://mini/put-gen/second --generate --length 20 >/dev/null 2>&1
gen2=$(sarun read op://mini/put-gen/second 2>/dev/null)
assert_eq "put: --length sets it" "20" "${#gen2}"
putrun put op://mini/put-gen/third --generate >/dev/null 2>&1
if [[ "$(sarun read op://mini/put-gen/third 2>/dev/null)" != "$gen" ]]; then ok "put: two generated values differ"; else bad "put: two generated values differ"; fi
putrun put op://mini/put-gen/token --generate >/dev/null 2>&1; rc=$?
assert_eq "put: --generate on a field that holds a value exits 3" "3" "$rc"
assert_eq "put: … and leaves it" "$gen" "$(putfield mini put-gen token)"

# refused before op is called: the work account, a vault not served, Private, the token item
before=$(putcalls)
err=$(printf 'x-value-abcdef\n' | OP_ACCOUNT=careerpartner putrun put op://mini/put-work/token 2>&1); rc=$?
assert_eq "put: the work account is refused (exit 1)" "1" "$rc"
assert_contains "put: … naming the work account" "careerpartner is the work account" "$err"
assert_contains "put: … and the Errand" "Errand for the owner" "$err"
err=$(printf 'x-value-abcdef\n' | putrun put op://elsewhere/a/b 2>&1); rc=$?
assert_eq "put: a vault the service account does not serve is refused" "1" "$rc"
assert_contains "put: … naming the vault" "vault 'elsewhere' is not served" "$err"
assert_contains "put: … and the Errand" "Errand for the owner" "$err"
err=$(printf 'x-value-abcdef\n' | putrun put op://Private/a/b 2>&1)
assert_contains "put: the Private vault is never written" "vault 'Private' is a built-in vault" "$err"
err=$(printf 'x-value-abcdef\n' | putrun put op://mini/mini-service-account-20261129000000/credential --replace 2>&1); rc=$?
assert_eq "put: the service account's own item is refused" "1" "$rc"
assert_contains "put: … saying so" "service account token" "$err"

# malformed calls call nothing either
for bad_ref in op://mini/only-two op://mini/a/b/c 'op://mini/a/b?attribute=otp' op://mini//b not-a-ref; do
  printf 'x-value-abcdef\n' | putrun put "$bad_ref" >/dev/null 2>&1; rc=$?
  assert_eq "put: refuses the ref '$bad_ref'" "1" "$rc"
done
err=$(putrun put op://mini/put-empty/x </dev/null 2>&1); rc=$?
assert_eq "put: an empty stdin is refused" "1" "$rc"
assert_contains "put: … saying there is no value" "no value" "$err"
printf 'line-one\nline-two\n' | putrun put op://mini/put-multi/x >/dev/null 2>&1; rc=$?
assert_eq "put: a multi-line value is refused" "1" "$rc"
putrun put op://mini/put-len/x --length 20 </dev/null >/dev/null 2>&1; rc=$?
assert_eq "put: --length without --generate is refused" "1" "$rc"
putrun put op://mini/put-len/x --generate --length 4 >/dev/null 2>&1; rc=$?
assert_eq "put: a --length below 16 is refused" "1" "$rc"
putrun put >/dev/null 2>&1; rc=$?
assert_eq "put: no ref is refused" "1" "$rc"
assert_eq "put: the refused and malformed calls called op zero times" "$before" "$(putcalls)"
for k in op://mini/put-empty/x op://mini/put-multi/x op://mini/put-len/x op://mini/put-work/token; do
  if sa_has "$k"; then bad "put: a refused put keeps nothing ($k)"; else ok "put: a refused put keeps nothing ($k)"; fi
done

# op fails: nothing kept, op's reason passed on, no token or value in the message
err=$(printf '%s\n' 'doomed-value-abcdef' | PUT_OP_MODE=fail putrun put op://mini/put-fail/x 2>&1); rc=$?
assert_eq "put: a failing op exits 1" "1" "$rc"
assert_contains "put: … and passes op's reason on" "vault is read-only" "$err"
assert_not_contains "put: … without the value" "doomed-value-abcdef" "$err"
assert_not_contains "put: … or the token" "$SA_TOKEN" "$err"
if sa_has op://mini/put-fail/x; then bad "put: a failed write keeps nothing"; else ok "put: a failed write keeps nothing"; fi

# a remembered miss does not outlive a put
sarun read op://mini/put-miss/x >/dev/null 2>&1
printf '%s\n' 'after-miss-value-abc' | putrun put op://mini/put-miss/x >/dev/null 2>&1
assert_eq "put: a put clears a remembered miss for the ref" "after-miss-value-abc" "$(sarun read op://mini/put-miss/x 2>/dev/null)"

# a cache that cannot be written: a ref it holds would stay a hit on the old value, so that put fails; one it lacks is a note
: > "$PUT_OP_LOG"
printf '%s\n' 'stale-old-value-0123' | putrun put op://mini/put-stale/token >/dev/null 2>&1
chmod 555 "$SAREPO/cache"
out=$(printf '%s\n' 'stale-new-value-4567' | putrun put op://mini/put-stale/token --replace 2>&1); rc=$?
out2=$(printf '%s\n' 'first-put-value-8901' | putrun put op://mini/put-unkept/token 2>&1); rc2=$?
# the field is gone in 1Password but the cache still holds the ref: no --replace, the same stale hit
printf '%s' '{"title":"put-stale-gone","fields":[]}' > "$PUTDIR/mini/put-stale.json"
out3=$(printf '%s\n' 'stale-third-value-22' | putrun put op://mini/put-stale/token 2>&1); rc3=$?
chmod 755 "$SAREPO/cache"
assert_eq "put: --replace fails when the cache keeps the old value" "1" "$rc"
assert_contains "put: … says 1Password has the new one" "1Password has the new value, this machine serves the old one" "$out"
assert_contains "put: … and names the act" "until the owner runs make secrets-seed on the MacBook" "$out"
assert_not_contains "put: … not the incremental seed" "secrets-seed-new" "$out"
assert_not_contains "put: … nor the reseal request" "secrets-reseal-request" "$out"
assert_not_contains "put: … and prints no success line" "✓" "$out"
assert_eq "put: … the old value stays readable" "stale-old-value-0123" "$(sarun read op://mini/put-stale/token 2>/dev/null)"
assert_eq "put: a first put still succeeds when the cache cannot be written" "0" "$rc2"
assert_contains "put: … with the note" "the next read fetches it through the service account" "$out2"
assert_eq "put: … the item holds the value" "first-put-value-8901" "$(putfield mini put-unkept token)"
if sa_has op://mini/put-unkept/token; then bad "put: … and the cache does not"; else ok "put: … and the cache does not"; fi
assert_eq "put: a held ref fails without --replace too (the cache decides, not the flag)" "1" "$rc3"
for v in stale-old-value-0123 stale-new-value-4567 first-put-value-8901 stale-third-value-22; do
  assert_not_contains "put: an unwritable cache leaks no value to a message ($v)" "$v" "$out$out2$out3"
  assert_not_contains "put: … nor to an op argv ($v)" "$v" "$(cat "$PUT_OP_LOG")"
done

# the MacBook backend: op as the signed-in user, the account passed, no cache touched
MACHOME="$TESTREPO/machome"; mkdir -p "$MACHOME/.config/secrets"; printf 'op\n' > "$MACHOME/.config/secrets/backend"
machrun() { HOME="$MACHOME" PATH="$PUTBIN:$PATH" PUT_OP_LOG="$PUT_OP_LOG" PUTDIR="$PUTDIR" "$SHIM" "$@"; }
: > "$PUT_OP_LOG"
out=$(printf '%s\n' 'mac-value-0123456789' | machrun put op://laptop/put-mac/token 2>&1); rc=$?
assert_eq "put: the op backend writes any vault of the personal account" "0" "$rc"
assert_eq "put: … the value is in the item" "mac-value-0123456789" "$(putfield laptop put-mac token)"
assert_not_contains "put: … a first put has no word about an old value" "old value" "$out"
assert_contains "put: … op ran with the personal account" "--account tkrumm item" "$(cat "$PUT_OP_LOG")"
assert_not_contains "put: … and no token" "token=ops_" "$(cat "$PUT_OP_LOG")"
assert_not_contains "put: … nor the value on any argv" "mac-value-0123456789" "$(cat "$PUT_OP_LOG")"
printf '%s\n' 'other-value-0123456789' | machrun put op://laptop/put-mac/token >/dev/null 2>&1; rc=$?
assert_eq "put: the op backend leaves a held value alone too" "3" "$rc"
out=$(printf '%s\n' 'mac-replaced-0123456789' | machrun put op://laptop/put-mac/token --replace 2>&1); rc=$?
assert_eq "put: a replace on the op backend exits 0" "0" "$rc"
assert_eq "put: … says in one line that the mini serves the old value" "1" "$(printf '%s\n' "$out" | grep -c 'serves the old value until make secrets-seed')"
assert_not_contains "put: … without the value" "mac-replaced-0123456789" "$out"
assert_not_contains "put: … nor on any argv" "mac-replaced-0123456789" "$(cat "$PUT_OP_LOG")"
: > "$PUT_OP_LOG"
err=$(printf 'x-value-abcdef\n' | OP_ACCOUNT=careerpartner machrun put op://laptop/put-mac/work 2>&1); rc=$?
assert_eq "put: the op backend refuses the work account" "1" "$rc"
assert_contains "put: … naming the Errand" "Errand for the owner" "$err"
assert_eq "put: … without calling op" "0" "$(putcalls)"
err=$(printf 'x-value-abcdef\n' | machrun put op://Private/put-mac/x 2>&1); rc=$?
assert_eq "put: the op backend refuses a built-in vault" "1" "$rc"
assert_contains "put: … saying so and naming the Errand" "built-in vault" "$err"
assert_eq "put: … without calling op" "0" "$(putcalls)"

# === service-account.grants: words a refusal, decides nothing ===================================
GBIN="$TESTREPO/grant-bin"; mkdir -p "$GBIN"
cat > "$GBIN/op" <<'STUB'
#!/usr/bin/env bash
[[ "${GRANT_OP_MODE:-}" == allow ]] && { echo 'still-reads-value-1234'; exit 0; }
[[ "${GRANT_OP_MODE:-}" == readonly && "$1 $2" == "item get" ]] && { echo '{"title":"i","fields":[]}'; exit 0; }
[[ "${GRANT_OP_MODE:-}" == readonly ]] && { echo '[ERROR] 2026/12/25 (403) Forbidden: not permitted' >&2; exit 1; }
echo '[ERROR] 2026/12/25 "mini" isn'"'"'t a vault in this account.' >&2; exit 1
STUB
chmod +x "$GBIN/op"
grun() { PATH="$GBIN:$PATH" SECRETS_PRIVATE_REPO="$SAREPO" SOPS_AGE_KEY_FILE="$AGE_KEY_FILE" \
  SECRETS_RUN_SA_MISS_TTL=0 SECRETS_RUN_STATE_DIR="$TESTREPO/sa-state" "$SHIM" "$@"; }
printf 'mini none # server\n' > "$SAREPO/service-account.grants"
out=$(GRANT_OP_MODE=allow grun read op://mini/grant/old 2>/dev/null)
assert_eq "grants: with the old account a none vault still reads" "still-reads-value-1234" "$out"
err=$(grun read op://mini/grant/cut 2>&1 >/dev/null); rc=$?
assert_eq "grants: a refused none vault exits 1" "1" "$rc"
assert_contains "grants: … keeps the factory's quoted words" "not served by the mini's service account" "$err"
assert_contains "grants: … and says to list the ref" "add the ref to headless.refs and run make secrets-reseal-request" "$err"
err=$(printf 'x-value-abcdef\n' | grun put op://mini/grant/put 2>&1); rc=$?
assert_eq "grants: a put in a none vault exits 1" "1" "$rc"
assert_contains "grants: … as an Errand" "(service-account.grants: none) — writing there is an Errand" "$err"
printf 'mini read\n' > "$SAREPO/service-account.grants"
err=$(printf 'x-value-abcdef\n' | GRANT_OP_MODE='readonly' grun put op://mini/grant/put 2>&1); rc=$?
assert_contains "grants: a put op refuses on a read vault is an Errand" "(service-account.grants: read) — writing there is an Errand" "$err"
rm -f "$SAREPO/service-account.grants"
err=$(grun read op://mini/grant/cut 2>&1 >/dev/null)
assert_contains "grants: no file keeps today's message" "run make secrets-service-account on the MacBook" "$err"

# --- summary -----------------------------------------------------------------
echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
