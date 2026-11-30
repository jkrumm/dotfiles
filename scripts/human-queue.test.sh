#!/usr/bin/env bash
# human-queue.test.sh — regression harness for `human-queue.sh gui-run` (the
# non-interactive dialog trigger `ask-human.sh push` fires over `ssh iumac`)
# and the validate_id/build_result_json plumbing it shares with the rest of
# the queue.
#
# Hermetic and runnable on either machine: stubs `osascript` (a fake script
# whose behaviour is chosen by env var, and which optionally dumps its own
# argv for inspection — proving strings reach AppleScript as ARGV, never
# spliced into the script source) and forces the "not the mini" branch by
# pointing XDG_CONFIG_HOME at a scratch dir whose backend marker is not
# `cache`. Never invokes real osascript, never touches a real dialog, never
# opens a real ssh connection — `ask-human.sh push`'s live ssh leg is for the
# orchestrator to exercise against a real MacBook.
#
# Usage: scripts/human-queue.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HQ="$HERE/human-queue.sh"
AH="$HERE/ask-human.sh"

pass=0
fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] unexpectedly contains [$2]" ;; *) ok "$1" ;; esac; }

[[ -x "$HQ" ]] || { echo "✗ $HQ not found/executable"; exit 2; }
[[ -x "$AH" ]] || { echo "✗ $AH not found/executable"; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/human-queue-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT

# --- force the "not the mini" branch, hermetically -----------------------
# on_dev_host() reads $XDG_CONFIG_HOME/secrets/backend; anything other than
# the literal string "cache" takes the MacBook path. A per-test scratch dir
# means this never reads (or could ever disagree with) the real machine's
# marker.
CFG="$TMP/config"
mkdir -p "$CFG/secrets"
printf 'op' > "$CFG/secrets/backend"
export XDG_CONFIG_HOME="$CFG"

# A throwaway queue dir for ask-human.sh's own req/res files.
STATE="$TMP/state"
mkdir -p "$STATE"
export XDG_STATE_HOME="$STATE"
# ask pushes by default (ssh iumac) — never from a test.
export HUMAN_QUEUE_PUSH=0
# The factory path (an Errand per ask) has its own section below; every other suite
# exercises the queue file alone, and must never reach a real factory.
export HUMAN_QUEUE_ERRANDS=0
# A factory session running this suite must not leak into ask-human's notify sweep.
unset FACTORY_SESSION
# Nor its terminal: ask-human would record it and send results there (the terminal section sets its own).
unset HC_TERMINAL_ID

# json_field/validate_id call die() on a malformed value — only used below to
# build assertion inputs, so a plain stderr message is enough.
die() { echo "die: $*" >&2; return 1; }
# shellcheck source=lib/human-queue-json.sh
source "$HERE/lib/human-queue-json.sh"

# --- osascript stub ---------------------------------------------------------
# Behaviour selected by $HUMAN_QUEUE_TEST_BUTTON: a button label echoes
# "button returned:<label>, gave up:false"; TIMEOUT echoes gave-up:true;
# FAIL exits non-zero (osascript itself failed to show anything). When
# $HUMAN_QUEUE_CAPTURE_ARGV is set, every argv element is dumped one per line
# — the only way this harness inspects what gui-run handed to "AppleScript"
# without a real display.
OSASCRIPT_STUB="$TMP/osascript-stub.sh"
cat > "$OSASCRIPT_STUB" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${HUMAN_QUEUE_CAPTURE_ARGV:-}" ]]; then
  printf '%s\n' "$@" > "$HUMAN_QUEUE_CAPTURE_ARGV"
fi
case "${HUMAN_QUEUE_TEST_BUTTON:-Run}" in
  FAIL) exit 3 ;;
  TIMEOUT) echo "button returned:Deny, gave up:true" ;;
  *) echo "button returned:${HUMAN_QUEUE_TEST_BUTTON}, gave up:false" ;;
esac
STUB
chmod +x "$OSASCRIPT_STUB"
export HUMAN_QUEUE_OSASCRIPT="$OSASCRIPT_STUB"

# --- hc stub ------------------------------------------------------------------
# What gui-run runs an approved command through (`hc run --no-parent --timeout N -- <cmd>`).
# It runs <cmd> with bash, like the terminal's shell; a command containing PENDING-PROMPT
# prints a prompt and then behaves like a terminal still waiting at the timeout: hc's
# exit 124 and its "still running as <id>" note on stderr. $HUMAN_QUEUE_HC_ARGV, when
# set, records the argv hc was given (one element per line).
mkdir -p "$TMP/hcbin"
HC_STUB="$TMP/hcbin/hc"
cat > "$HC_STUB" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${HUMAN_QUEUE_HC_ARGV:-}" ]]; then printf '%s\n' "$@" > "$HUMAN_QUEUE_HC_ARGV"; fi
[[ "$1" == run ]] || exit 64
shift
while [[ "${1:-}" == --* && "$1" != -- ]]; do
  case "$1" in --timeout) shift 2 ;; *) shift ;; esac
done
[[ "${1:-}" == -- ]] && shift
cmd="$1"
if [[ "$cmd" == *PENDING-PROMPT* ]]; then
  printf 'work 1\nPassword:'
  echo "[hc] still running as t9zz: hc wait t9zz, hc read t9zz" >&2
  exit 124
fi
bash -c "$cmd"
rc=$?
echo "[hc] t9yy exited (exit $rc)" >&2
exit "$rc"
STUB
chmod +x "$HC_STUB"
export HUMAN_QUEUE_HC="$HC_STUB"

# build_req <id> <text> <cmd-or-empty>
build_req() {
  local id="$1" text="$2" cmd="$3" cmd_json="null"
  [[ -n "$cmd" ]] && cmd_json="$(json_escape "$cmd")"
  printf '{"id":%s,"created":"2026-09-14T00:00:00Z","host":"mini","cwd":"/tmp","text":%s,"cmd":%s}\n' \
    "$(json_escape "$id")" "$(json_escape "$text")" "$cmd_json"
}

gui_run() {
  # $1=request json, rest = extra env assignments already exported by caller
  printf '%s' "$1" | HUMAN_QUEUE_OSASCRIPT="$OSASCRIPT_STUB" bash "$HQ" gui-run
}

echo "gui-run — dialog outcomes"

# --- Run ---------------------------------------------------------------------
req="$(build_req "20260914T000001-1" "reseal the cache" "echo marker-run-ok")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
lines="$(printf '%s\n' "$out" | grep -c .)"
assert_eq "Run: exactly one stdout line (protocol, not the command's own output)" "1" "$lines"
assert_eq "Run: status done"   "done" "$(json_field "$out" status)"
assert_eq "Run: exit 0"        "0"    "$(json_field "$out" exit)"
assert_contains "Run: output_tail carries the command's stdout" "marker-run-ok" "$(json_field "$out" output_tail)"

# A failing command → status failed, non-zero exit preserved.
req="$(build_req "20260914T000002-1" "run something that fails" "exit 7")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
assert_eq "Run (failing cmd): status failed" "failed" "$(json_field "$out" status)"
assert_eq "Run (failing cmd): exit 7"        "7"      "$(json_field "$out" exit)"

# --- Deny ----------------------------------------------------------------
req="$(build_req "20260914T000003-1" "reseal the cache" "echo should-not-run")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Deny gui_run "$req")"
assert_eq "Deny: status denied" "denied" "$(json_field "$out" status)"

# --- give-up / timeout ----------------------------------------------------
req="$(build_req "20260914T000004-1" "reseal the cache" "echo should-not-run")"
out="$(HUMAN_QUEUE_TEST_BUTTON=TIMEOUT gui_run "$req")"
assert_eq "Give-up: status unanswered" "unanswered" "$(json_field "$out" status)"

# --- osascript itself fails (no GUI session) ------------------------------
req="$(build_req "20260914T000005-1" "reseal the cache" "echo should-not-run")"
out="$(HUMAN_QUEUE_TEST_BUTTON=FAIL gui_run "$req")"
assert_eq "osascript failure: status unanswered" "unanswered" "$(json_field "$out" status)"

echo ""
echo "gui-run — commands run in an hc terminal"

# The proposed string reaches `hc run` whole, as one argument after `--`: that terminal is
# what gives `ssh -t … 'sudo -v'` its TTY, `git pull` over ssh its agent.
argv="$TMP/hc-argv"
req="$(build_req "20260914T000020-1" "sudo on the mini" "ssh -t mini 'sudo -v'")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_HC_ARGV="$argv" gui_run "$req")"
assert_eq "hc terminal: argv is run --no-parent --timeout 900 -- <cmd>" "run
--no-parent
--timeout
900
--
ssh -t mini 'sudo -v'" "$(cat "$argv")"

# Already `hc run …` (also behind cd/&&): run as it is, never nested.
rm -f "$argv"
req="$(build_req "20260914T000021-1" "seed" "hc run --timeout 5 'echo seeded'")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_HC_ARGV="$argv" gui_run "$req")"
assert_eq "hc run command: hc is invoked once, by the command itself (run --timeout 5 echo seeded)" "run
--timeout
5
echo seeded" "$(cat "$argv")"
assert_eq "hc run command: status done" "done" "$(json_field "$out" status)"
rm -f "$argv"
req="$(build_req "20260914T000022-1" "seed" "cd /tmp && hc run 'echo seeded'")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_HC_ARGV="$argv" gui_run "$req")"
assert_eq "cd && hc run command: not nested" "run
echo seeded" "$(cat "$argv")"

# Still running at the wait (a Password: prompt): pending with the terminal id, not failed 124.
req="$(build_req "20260914T000023-1" "sudo" "sudo make PENDING-PROMPT")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
assert_eq "still running: status pending" "pending" "$(json_field "$out" status)"
assert_eq "still running: terminal id" "t9zz" "$(json_field "$out" terminal)"
assert_eq "still running: no exit code" "null" "$(printf '%s' "$out" | grep -o '"exit":[^,]*' | cut -d: -f2)"
assert_contains "still running: output so far" "Password:" "$(json_field "$out" output_tail)"

# stderr of a failed command (nested path, hc itself) reaches output_tail, hc's own notes do not.
req="$(build_req "20260914T000027-1" "stderr" "hc run --timeout 5 'echo oops >&2; exit 3'")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
assert_eq "stderr: status failed" "failed" "$(json_field "$out" status)"
assert_contains "stderr: kept in output_tail" "oops" "$(json_field "$out" output_tail)"
case "$(json_field "$out" output_tail)" in *"[hc]"*) bad "stderr: hc notes are dropped" "got [$(json_field "$out" output_tail)]" ;; *) ok "stderr: hc notes are dropped" ;; esac

# hc missing: a failed result that says so, never a silent run in the bare shell.
req="$(build_req "20260914T000024-1" "no hc" "echo should-not-run")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_HC="$TMP/no-such-hc" gui_run "$req")"
assert_eq "hc missing: status failed" "failed" "$(json_field "$out" status)"
assert_contains "hc missing: says so" "hc not found" "$(json_field "$out" output_tail)"

# 20 + 20 lines of output come back; a short output comes back whole.
req="$(build_req "20260914T000025-1" "chatty" "seq 1 100")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
tail_text="$(json_field "$out" output_tail)"
assert_eq "long output: 41 lines (20 + omitted marker + 20)" "41" "$(printf '%s\n' "$tail_text" | wc -l | tr -d ' ')"
assert_contains "long output: first line" "1" "$(printf '%s\n' "$tail_text" | sed -n 1p)"
assert_eq "long output: line 20 is the last of the head" "20" "$(printf '%s\n' "$tail_text" | sed -n 20p)"
assert_contains "long output: omitted marker" "60 lines omitted" "$tail_text"
assert_eq "long output: last line" "100" "$(printf '%s\n' "$tail_text" | tail -n 1)"
req="$(build_req "20260914T000026-1" "short" "seq 1 40")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
assert_eq "40 lines: whole output, no marker" "40" "$(json_field "$out" output_tail | wc -l | tr -d ' ')"

echo ""
echo "gui-run — informational requests (no cmd)"

req="$(build_req "20260914T000006-1" "just checking in" "")"
out="$(HUMAN_QUEUE_TEST_BUTTON="Mark done" gui_run "$req")"
assert_eq "informational, Mark done: status done" "done" "$(json_field "$out" status)"

req="$(build_req "20260914T000007-1" "just checking in" "")"
out="$(HUMAN_QUEUE_TEST_BUTTON="Not yet" gui_run "$req")"
assert_eq "informational, Not yet: status unanswered (stays pending)" "unanswered" "$(json_field "$out" status)"

echo ""
echo "gui-run — safety properties"

# AppleScript-injection payload: reaches osascript as argv, never spliced into
# the script source, so it can carry quotes/backticks/newlines with no special
# handling needed here beyond normal JSON round-tripping.
inject='"; do shell script "touch /tmp/human-queue-test-pwned"; return "'
req="$(build_req "20260914T000008-1" "$inject" "echo inject-marker-ok")"
capture="$TMP/argv-inject.txt"
out="$(HUMAN_QUEUE_TEST_BUTTON=Deny HUMAN_QUEUE_CAPTURE_ARGV="$capture" gui_run "$req")"
assert_eq "injection payload: still a single valid result line" "denied" "$(json_field "$out" status)"
[[ -f "$capture" ]] && assert_contains "injection payload: reached osascript as a literal argv string" "$inject" "$(cat "$capture")" \
  || bad "injection payload: capture file missing"
[[ ! -f /tmp/human-queue-test-pwned ]] && ok "injection payload: never executed" || { bad "injection payload: WAS EXECUTED"; rm -f /tmp/human-queue-test-pwned; }

# Control byte (raw ESC) in the request text: printable() must strip it from
# what reaches the dialog (argv element 3 = the message), while the command
# itself still executes with its own unmodified bytes (checked separately —
# json_escape/json_field already round-trip control bytes faithfully via jq).
esc_text="$(printf 'status line one\x1b[31mred\x1b[0mline two')"
req="$(build_req "20260914T000009-1" "$esc_text" "echo esc-marker-ok")"
capture="$TMP/argv-esc.txt"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_CAPTURE_ARGV="$capture" gui_run "$req")"
assert_eq "control byte: command still executes normally" "done" "$(json_field "$out" status)"
if [[ -f "$capture" ]]; then
  msg_line="$(sed -n '3p' "$capture")"
  if printf '%s' "$msg_line" | LC_ALL=C grep -q $'\x1b'; then
    bad "control byte: raw ESC leaked into the dialog message"
  else
    ok "control byte: stripped from the dialog message"
  fi
else
  bad "control byte: capture file missing"
fi

# Approval text must equal the executed text: a command the sanitizer would
# alter is refused without a dialog, for control bytes and invisible Unicode.
for variant in $'echo a\x1b[2Kb' $'echo a\xe2\x80\xaeb' $'echo a\xe2\x80\x8bb' $'echo a\xef\xbb\xbfb' $'echo a\xc2\x85b'; do
  req="$(build_req "20260914T000020-1" "hidden chars" "$variant")"
  capture="$TMP/argv-hidden.txt"
  rm -f "$capture"
  out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_CAPTURE_ARGV="$capture" gui_run "$req")"
  label="$(printf '%s' "$variant" | od -An -tx1 | tr -d ' \n')"
  assert_eq "altered command [$label]: status unanswered" "unanswered" "$(json_field "$out" status)"
  assert_contains "altered command [$label]: refusal reason" "refused" "$(json_field "$out" output_tail)"
  [[ ! -f "$capture" ]] && ok "altered command [$label]: dialog never shown" || bad "altered command [$label]: osascript WAS called"
done

# Invisible Unicode in the request text is stripped from the dialog message.
uni_text="$(printf 'plain\xe2\x80\xaeRTL\xe2\x80\x8bZW end')"
req="$(build_req "20260914T000021-1" "$uni_text" "echo uni-ok")"
capture="$TMP/argv-uni.txt"
out="$(HUMAN_QUEUE_TEST_BUTTON=Deny HUMAN_QUEUE_CAPTURE_ARGV="$capture" gui_run "$req")"
msg_line="$(sed -n '3p' "$capture")"
assert_contains "unicode text: visible characters kept" "plainRTLZW end" "$msg_line"
if printf '%s' "$msg_line" | LC_ALL=C grep -q $'\xe2\x80'; then bad "unicode text: invisible characters leaked into the dialog"; else ok "unicode text: invisible characters stripped"; fi

# Ordinary non-ASCII text is untouched and still runs.
req="$(build_req "20260914T000022-1" "Prüfung €" "echo Prüfung-ok")"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run gui_run "$req")"
assert_eq "umlaut command: still runs" "done" "$(json_field "$out" status)"

# Over-long command: must never reach the dialog at all (no osascript call —
# a truncated command must not be offered a Run button).
long_cmd="echo $(head -c 3000 </dev/zero | tr '\0' 'x')"
req="$(build_req "20260914T000010-1" "an oversized command" "$long_cmd")"
capture="$TMP/argv-long.txt"
rm -f "$capture"
out="$(HUMAN_QUEUE_TEST_BUTTON=Run HUMAN_QUEUE_CAPTURE_ARGV="$capture" gui_run "$req")"
assert_eq "over-long command: status unanswered" "unanswered" "$(json_field "$out" status)"
assert_contains "over-long command: says too long, points at make human-queue" "make human-queue" "$(json_field "$out" output_tail)"
[[ ! -f "$capture" ]] && ok "over-long command: dialog never shown (no osascript call)" || bad "over-long command: osascript WAS called"

echo ""
echo "gui-run — refuses on the mini (dev host)"

CACHE_CFG="$TMP/config-cache"
mkdir -p "$CACHE_CFG/secrets"
printf 'cache' > "$CACHE_CFG/secrets/backend"
req="$(build_req "20260914T000011-1" "should be refused" "echo nope")"
err="$(printf '%s' "$req" | XDG_CONFIG_HOME="$CACHE_CFG" HUMAN_QUEUE_OSASCRIPT="$OSASCRIPT_STUB" bash "$HQ" gui-run 2>&1 1>/dev/null)"
rc_out="$(printf '%s' "$req" | XDG_CONFIG_HOME="$CACHE_CFG" HUMAN_QUEUE_OSASCRIPT="$OSASCRIPT_STUB" bash "$HQ" gui-run >/dev/null 2>&1; echo $?)"
assert_eq "cache backend (the mini): gui-run exits 1" "1" "$rc_out"
assert_contains "cache backend (the mini): explains this is the MacBook-side script" "MacBook" "$err"

echo ""
echo "validate_id — shared between both scripts"

bash "$HQ" show "not-a-valid-id" >/dev/null 2>&1
assert_eq "human-queue.sh show: malformed id rejected (rc 1)" "1" "$?"

out="$(bash "$AH" push "not-a-valid-id" 2>&1 1>/dev/null)"
bash "$AH" push "not-a-valid-id" >/dev/null 2>&1
rc="$?"
assert_eq "ask-human.sh push: malformed id rejected (rc 1)" "1" "$rc"
assert_contains "ask-human.sh push: malformed id error names the id" "invalid request id" "$out"

echo ""
echo "ask-human.sh push — pre-ssh guard clauses (no network involved)"

bash "$AH" push "20260914T000099-1" >/dev/null 2>&1
assert_eq "push: unknown id refused before any ssh attempt (rc 1)" "1" "$?"

id="$(bash "$AH" ask "already resolved" --cmd "echo hi")"
res_file="$STATE/human-queue/$id.res"
printf '{"id":%s,"status":"done","exit":0,"ran_at":"2026-09-14T00:00:00Z","output_tail":""}\n' "$(json_escape "$id")" > "$res_file"
bash "$AH" push "$id" >/dev/null 2>&1
assert_eq "push: refuses to push an id that already has a .res (rc 1)" "1" "$?"

echo ""
echo "ask-human.sh push, HUMAN_QUEUE_MAC_HOST=local — gui-run on this machine, no ssh"
export HUMAN_QUEUE_PUSH=1
ssh_probe="$TMP/ssh-called"
mkdir -p "$TMP/fakebin"
printf '#!/bin/sh\ntouch "%s"\nexit 255\n' "$ssh_probe" > "$TMP/fakebin/ssh"; chmod +x "$TMP/fakebin/ssh"
out="$(PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Run bash "$AH" ask "local approval" --cmd "echo local-ran" 2>/dev/null)"; rc=$?
id="$(printf '%s\n' "$out" | head -1)"
assert_eq "local push, Run: rc 0" "0" "$rc"
assert_eq "local push: ssh never called" "no" "$([[ -e "$ssh_probe" ]] && echo yes || echo no)"
assert_contains "local push: result persisted as done" '"status":"done"' "$(cat "$STATE/human-queue/$id.res")"
out="$(PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Deny bash "$AH" ask "local approval" --cmd "echo nope" 2>/dev/null)"; rc=$?
assert_eq "local push, Deny: rc 1" "1" "$rc"
out="$(PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Run bash "$AH" ask "local pending" --cmd "sudo make PENDING-PROMPT" 2>"$TMP/pending.err")"; rc=$?
id="$(printf '%s\n' "$out" | head -1)"
assert_eq "local push, still running: rc 76 (pending, not failed 124)" "76" "$rc"
assert_contains "local push, still running: stderr names the terminal" "t9zz" "$(cat "$TMP/pending.err")"
assert_eq "local push, still running: no result written, the request stays open" "no" "$([[ -e "$STATE/human-queue/$id.res" ]] && echo yes || echo no)"
export HUMAN_QUEUE_PUSH=0

# The keys/expiry section is independent of the others (its own queue dir), so it runs in the background
# from here and its output and counters are folded in at the end.
sec_keys() {
  pass=0; fail=0
  STATE="$TMP/state-keys"; mkdir -p "$STATE"; export XDG_STATE_HOME="$STATE"
  QDIR="$STATE/human-queue"
  echo ""
  echo "ask-human.sh — keys, clear, expiry, factory notes"
  rm -rf "$QDIR"
  if ! command -v jq >/dev/null 2>&1; then
    echo "  (jq missing — skipping key/expiry assertions)"
  else
    has_res() { [[ -e "$QDIR/$1.res" ]] && echo yes || echo no; }

    # Replace by key.
    a="$(bash "$AH" ask "deploy gate old" --key deploy:x)"
    other="$(bash "$AH" ask "other key" --key deploy:y)"
    b="$(bash "$AH" ask "deploy gate new" --key deploy:x)"
    assert_eq "key: older same-key request resolved" "yes" "$(has_res "$a")"
    assert_eq "key: resolvedAs superseded" "superseded" "$(jq -r .resolvedAs "$QDIR/$a.res")"
    assert_eq "key: note names the new id" "replaced by $b" "$(jq -r .resolvedNote "$QDIR/$a.res")"
    assert_eq "key: different key untouched" "no" "$(has_res "$other")"
    assert_eq "key: new request pending" "no" "$(has_res "$b")"
    assert_eq "key: stored in the .req" "deploy:x" "$(jq -r .key "$QDIR/$b.req")"
    out="$(bash "$AH" list --json)"
    assert_eq "key: list --json shows only the new one for the key" "1" "$(jq --arg k deploy:x '[.[] | select(.key == $k)] | length' <<<"$out")"
    assert_eq "key: list --json fields stay (state)" "pending" "$(jq -r --arg id "$b" '.[] | select(.id == $id) | .state' <<<"$out")"
    bash "$AH" ask "bad key" --key 'a b' >/dev/null 2>&1
    assert_eq "key: invalid chars die" "1" "$?"
    nk="$(bash "$AH" ask "no key")"
    assert_eq "no key: stored as null" "null" "$(jq -c .key "$QDIR/$nk.req")"

    # clear <key>.
    out="$(bash "$AH" clear deploy:x)"; rc=$?
    assert_eq "clear: rc 0" "0" "$rc"
    assert_eq "clear: prints cleared 1" "cleared 1" "$out"
    assert_eq "clear: resolved done" "done" "$(jq -r .resolvedAs "$QDIR/$b.res")"
    assert_contains "clear: default note" "later success" "$(jq -r .resolvedNote "$QDIR/$b.res")"
    assert_eq "clear: other key untouched" "no" "$(has_res "$other")"
    assert_eq "clear again: idempotent cleared 0" "cleared 0" "$(bash "$AH" clear deploy:x)"
    assert_eq "clear unknown key: rc 0" "0" "$(bash "$AH" clear nothing:here >/dev/null 2>&1; echo $?)"
    bash "$AH" clear deploy:y --as superseded --note "gone" >/dev/null
    assert_eq "clear --as/--note" "superseded:gone" "$(jq -r '"\(.resolvedAs):\(.resolvedNote)"' "$QDIR/$other.res")"
    bash "$AH" resolve "$nk" --as "done" >/dev/null

    # Default expiry, never, malformed.
    d="$(bash "$AH" ask "default ttl")"
    assert_eq "expiry: default present (ISO)" "true" "$(jq '.expires | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' "$QDIR/$d.req")"
    assert_eq "expiry: default is ~3d" "true" "$(jq --argjson now "$(date +%s)" '(.expires | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) as $e | ($e - $now) | (. > 259000 and . < 259300)' "$QDIR/$d.req")"
    n="$(bash "$AH" ask "never expires" --expires never)"
    assert_eq "expiry: never -> null" "null" "$(jq -c .expires "$QDIR/$n.req")"
    bash "$AH" ask "bad ttl" --expires soon >/dev/null 2>&1
    assert_eq "expiry: malformed duration dies" "1" "$?"
    assert_eq "expiry: malformed leaves no request" "0" "$(bash "$AH" list --json | jq '[.[] | select(.text == "bad ttl")] | length')"
    bash "$AH" resolve "$d" --as "done" >/dev/null; bash "$AH" resolve "$n" --as "done" >/dev/null

    # Expiry: --expires 1s and a hand-edited past date.
    # e1 is enqueued last: any later `ask` would reap it quietly before `reap` runs.
    e2="$(bash "$AH" ask "hand edited")"
    e1="$(bash "$AH" ask "short lived" --expires 1s --key exp:k --cmd "touch $TMP/expired-ran")"
    assert_eq "expiry: --expires 1s is stamped about a second ahead" "true" "$(jq --argjson now "$(date +%s)" '(.expires | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) as $e | ($e - $now) | (. >= -1 and . <= 2)' "$QDIR/$e1.req")"
    # Age both into the past instead of sleeping past the 1 s ttl.
    expire_now() { sed -i '' 's/"expires":"[^"]*"/"expires":"2020-01-01T00:00:00Z"/' "$QDIR/$1.req"; }
    expire_now "$e2"; expire_now "$e1"
    out="$(bash "$AH" reap)"
    assert_eq "reap: prints one line per expired request" "2" "$(printf '%s\n' "$out" | grep -c .)"
    assert_eq "reap: .res resolvedAs expired" "expired" "$(jq -r .resolvedAs "$QDIR/$e1.res")"
    assert_eq "reap: status denied" "denied" "$(jq -r .status "$QDIR/$e1.res")"
    assert_contains "reap: note says expired" "expired " "$(jq -r .resolvedNote "$QDIR/$e1.res")"
    assert_eq "reap: command never ran" "no" "$([[ -e "$TMP/expired-ran" ]] && echo yes || echo no)"
    assert_eq "reap: events.log has one line for it" "1" "$(grep -c " expired $e1 exp:k short lived" "$QDIR/events.log")"
    assert_eq "reap: events.log has two lines total" "2" "$(grep -c . "$QDIR/events.log")"
    assert_eq "reap again: no output" "" "$(bash "$AH" reap)"
    assert_eq "reap again: no new event line" "2" "$(grep -c . "$QDIR/events.log")"

    # Pruning: an answered request's files go after 14 days; a pending one and events.log never do.
    old="$(bash "$AH" ask "answered long ago")"; fresh="$(bash "$AH" ask "answered today")"; pend="$(bash "$AH" ask "still pending" --expires never)"
    bash "$AH" resolve "$old" --as "done" >/dev/null; bash "$AH" resolve "$fresh" --as "done" >/dev/null
    : > "$QDIR/$old.notified"; printf '2\n' > "$QDIR/$old.notify-tries"; : > "$QDIR/.$old.fx.AbC123"; : > "$QDIR/.push-retry-$old.attempt"
    touch -t "$(date -v-20d +%Y%m%d%H%M)" "$QDIR/$old.res" "$QDIR/$old.req" "$QDIR/$old.notified" "$QDIR/$old.notify-tries" "$QDIR/.$old.fx.AbC123" "$QDIR/.push-retry-$old.attempt"
    touch -t "$(date -v-20d +%Y%m%d%H%M)" "$QDIR/$pend.req"
    assert_contains "prune: reap reports what it removed" "pruned 1 answered request(s) and 2 stray file(s)" "$(bash "$AH" reap)"
    for ext in req res notified notify-tries; do
      assert_eq "prune: $old.$ext removed" "no" "$([[ -e "$QDIR/$old.$ext" ]] && echo yes || echo no)"
    done
    assert_eq "prune: stray dot-files removed" "no" "$([[ -e "$QDIR/.$old.fx.AbC123" || -e "$QDIR/.push-retry-$old.attempt" ]] && echo yes || echo no)"
    assert_eq "prune: a recent answered pair stays" "yes" "$([[ -e "$QDIR/$fresh.res" && -e "$QDIR/$fresh.req" ]] && echo yes || echo no)"
    assert_eq "prune: a pending request stays however old" "yes" "$([[ -e "$QDIR/$pend.req" && ! -e "$QDIR/$pend.res" ]] && echo yes || echo no)"
    assert_eq "prune: events.log stays" "yes" "$([[ -e "$QDIR/events.log" ]] && echo yes || echo no)"
    assert_eq "prune again: no output" "" "$(bash "$AH" reap)"
    bash "$AH" resolve "$pend" --as "done" >/dev/null; bash "$AH" resolve "$fresh" --as "done" >/dev/null 2>&1

    e3="$(bash "$AH" ask "expires on list" --expires 1s)"
    expire_now "$e3"
    out="$(bash "$AH" list --json)"
    assert_eq "list --json drops an expired item" "0" "$(jq --arg id "$e3" '[.[] | select(.id == $id)] | length' <<<"$out")"
    assert_eq "list --json reap wrote the result" "expired" "$(jq -r .resolvedAs "$QDIR/$e3.res")"
    assert_eq "list --json reap logged it" "1" "$(grep -c " expired $e3 " "$QDIR/events.log")"

    # Notify sweep via a stub factory.
    CALLS="$TMP/factory-calls"; : > "$CALLS"
    FSTUB="$TMP/factory-stub.sh"
    cat > "$FSTUB" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FACTORY_CALLS"
[[ -n "${FACTORY_FAIL:-}" ]] && exit 1
exit 0
STUB
    chmod +x "$FSTUB"
    export HUMAN_QUEUE_FACTORY="$FSTUB" FACTORY_CALLS="$CALLS"

    s1="$(FACTORY_SESSION=lead-x bash "$AH" ask "needs the owner")"
    assert_eq "session: recorded in the .req" "lead-x" "$(jq -r .session "$QDIR/$s1.req")"
    assert_eq "session: 14d default expiry" "true" "$(jq --argjson now "$(date +%s)" '(.expires | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) as $e | ($e - $now) | (. > 1209000 and . < 1209700)' "$QDIR/$s1.req")"
    s0="$(bash "$AH" ask "no lead")"
    assert_eq "session: absent -> null" "null" "$(jq -c .session "$QDIR/$s0.req")"
    assert_eq "notify: nothing before a result" "0" "$(grep -c . "$CALLS")"
    bash "$AH" resolve "$s1" --as "done" --note "by hand" >/dev/null
    bash "$AH" resolve "$s0" --as "done" >/dev/null
    bash "$AH" list --json >/dev/null; bash "$AH" reap >/dev/null; bash "$AH" list >/dev/null
    assert_eq "notify: exactly one call across repeated sweeps" "1" "$(grep -c . "$CALLS")"
    call="$(cat "$CALLS")"
    assert_contains "notify: session note to the lead" "session note lead-x " "$call"
    assert_contains "notify: --id ask-human-<id>" "--id ask-human-$s1" "$call"
    assert_contains "notify: names the request text" '"needs the owner" was done' "$call"
    assert_contains "notify: carries the note" "by hand" "$call"
    assert_not_contains "notify: no lead -> never called for it" "$s0" "$call"

    # A request that expires notifies too, and a superseded one.
    e4="$(FACTORY_SESSION=lead-x bash "$AH" ask "will expire" --expires 1s)"
    expire_now "$e4"
    bash "$AH" reap >/dev/null
    assert_contains "notify: expiry reported" '"will expire" was denied (expired)' "$(cat "$CALLS")"

    # A synchronous push answer is not re-notified.
    : > "$CALLS"
    s3="$(FACTORY_SESSION=lead-x PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_PUSH=1 HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Deny bash "$AH" ask "pushed" --cmd "echo nope" 2>/dev/null)"; s3="${s3%%$'\n'*}"
    bash "$AH" list --json >/dev/null
    assert_eq "notify: synchronous push result not announced" "0" "$(grep -c . "$CALLS")"
    assert_eq "notify: marker set for it" "yes" "$([[ -e "$QDIR/$s3.notified" ]] && echo yes || echo no)"

    # A failing factory: retried, then given up after 5.
    : > "$CALLS"
    s4="$(FACTORY_SESSION=lead-x bash "$AH" ask "fails to notify")"
    export FACTORY_FAIL=1
    bash "$AH" resolve "$s4" --as denied >/dev/null
    for _ in 1 2 3 4 5 6 7 8; do bash "$AH" reap >/dev/null; done
    unset FACTORY_FAIL
    assert_eq "notify: failing stub gives up after 5 tries" "5" "$(grep -c "ask-human-$s4" "$CALLS")"
    assert_eq "notify: marker set after giving up" "yes" "$([[ -e "$QDIR/$s4.notified" ]] && echo yes || echo no)"
    unset HUMAN_QUEUE_FACTORY FACTORY_CALLS
  fi
  echo "$pass $fail" > "$TMP/keys.counts"
}
sec_keys > "$TMP/keys.out" 2>&1 &
keys_pid=$!

echo ""
echo "ask-human.sh list --json — the machine read"

# Fresh queue so earlier sections' requests don't leak in.
QDIR="$STATE/human-queue"
rm -rf "$QDIR"
if ! command -v jq >/dev/null 2>&1; then
  echo "  (jq missing — skipping list --json assertions)"
else
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: empty queue is []" "[]" "$out"

  id1="$(bash "$AH" ask "plain request" --cmd "echo hi")"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: one request, one row" "1" "$(jq 'length' <<<"$out")"
  assert_eq "list --json: id" "$id1" "$(jq -r '.[0].id' <<<"$out")"
  assert_eq "list --json: text" "plain request" "$(jq -r '.[0].text' <<<"$out")"
  assert_eq "list --json: cmd as stored" "echo hi" "$(jq -r '.[0].cmd' <<<"$out")"
  assert_eq "list --json: state pending" "pending" "$(jq -r '.[0].state' <<<"$out")"
  assert_eq "list --json: askedAt is ISO 8601 UTC" "true" "$(jq '.[0].askedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' <<<"$out")"
  assert_eq "list --json: ageSeconds is a small non-negative integer" "true" "$(jq '.[0].ageSeconds | (. >= 0 and . < 60 and . == floor)' <<<"$out")"

  # askedAt is the request's own `created`; age counts from it.
  past="$(date -u -v-2H +%Y-%m-%dT%H:%M:%SZ)"
  sed -i '' "s/\"created\":\"[^\"]*\"/\"created\":\"$past\"/" "$QDIR/$id1.req"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: askedAt echoes created" "$past" "$(jq -r '.[0].askedAt' <<<"$out")"
  assert_eq "list --json: ageSeconds counts from created (~2h)" "true" "$(jq '.[0].ageSeconds | (. >= 7200 and . < 7260)' <<<"$out")"

  # No cmd -> null; quotes, backslash, newline, tab, control byte round-trip.
  tricky=$'say "hi" \\ back\nsecond line\ttab \001 ctl'
  id2="$(bash "$AH" ask "$tricky")"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: tricky text round-trips exactly" "$tricky" "$(jq -r --arg id "$id2" '.[] | select(.id == $id) | .text' <<<"$out")"
  assert_eq "list --json: no cmd is null" "null" "$(jq -c --arg id "$id2" '.[] | select(.id == $id) | .cmd' <<<"$out")"
  tricky_cmd=$'printf "%s\\n" \'a\'\necho b'
  id3="$(bash "$AH" ask "tricky cmd" --cmd "$tricky_cmd")"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: tricky cmd round-trips exactly" "$tricky_cmd" "$(jq -r --arg id "$id3" '.[] | select(.id == $id) | .cmd' <<<"$out")"

  # A push that finds the MacBook unreachable marks the request queued.
  PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_PUSH=1 HUMAN_QUEUE_MAC_HOST=unreachable-host bash "$AH" push "$id1" >/dev/null 2>&1
  assert_eq "push to an unreachable MacBook: rc 69" "69" "$?"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: unreachable push -> state queued" "queued" "$(jq -r --arg id "$id1" '.[] | select(.id == $id) | .state' <<<"$out")"
  assert_eq "list --json: an unpushed request stays pending" "pending" "$(jq -r --arg id "$id3" '.[] | select(.id == $id) | .state' <<<"$out")"

  # A later push that reaches the MacBook (even unanswered) is no longer "queued".
  PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=TIMEOUT bash "$AH" push "$id1" >/dev/null 2>&1
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: a push that reaches the MacBook clears queued" "pending" "$(jq -r --arg id "$id1" '.[] | select(.id == $id) | .state' <<<"$out")"

  # Missing or malformed created: askedAt/ageSeconds fall back to the file's mtime.
  id4="$(bash "$AH" ask "no created" 2>/dev/null)"
  sed -i '' 's/"created":"[^"]*",//' "$QDIR/$id4.req"
  assert_not_contains "list --json: created really removed for the fallback test" '"created"' "$(cat "$QDIR/$id4.req")"
  touch -t "$(date -v-1H +%Y%m%d%H%M.%S)" "$QDIR/$id4.req"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: no created -> mtime askedAt is ISO UTC" "true" "$(jq --arg id "$id4" '.[] | select(.id == $id) | .askedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' <<<"$out")"
  assert_eq "list --json: no created -> ageSeconds from mtime (~1h)" "true" "$(jq --arg id "$id4" '.[] | select(.id == $id) | .ageSeconds | (. >= 3600 and . < 3660)' <<<"$out")"
  sed -i '' 's/"text":/"created":"not-a-date","text":/' "$QDIR/$id4.req"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: malformed created -> mtime askedAt, not the junk" "true" "$(jq --arg id "$id4" '.[] | select(.id == $id) | .askedAt | test("^[0-9]{4}-")' <<<"$out")"
  rm -f "$QDIR/$id4.req"

  # A result hides the request, and clears its queued marker.
  printf '{"id":%s,"status":"done","exit":0,"ran_at":"2026-09-14T00:00:00Z","output_tail":""}\n' "$(json_escape "$id1")" > "$QDIR/$id1.res"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: request with a result is absent" "0" "$(jq --arg id "$id1" '[.[] | select(.id == $id)] | length' <<<"$out")"

  # Mid-write requests (the dotted temp file ask/mv uses) are never seen.
  printf '{"id":"half","text":"par' > "$QDIR/.20260914T000001-1.req.AbC123"
  out="$(bash "$AH" list --json)"
  assert_eq "list --json: half-written temp file is absent" "2" "$(jq 'length' <<<"$out")"
  assert_eq "list --json: output stays valid JSON" "true" "$(jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1 && echo true || echo false)"

  # write_local_result drops the queued marker.
  : > "$QDIR/$id3.queued"
  PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Deny bash "$AH" push "$id3" >/dev/null 2>&1
  assert_eq "result written: queued marker removed" "no" "$([[ -e "$QDIR/$id3.queued" ]] && echo yes || echo no)"
fi

echo ""
echo "ask-human.sh list — plain output unchanged, flags validated"
rm -rf "$QDIR"
assert_eq "list: empty queue prints the usual line" "no pending requests" "$(bash "$AH" list)"
id="$(bash "$AH" ask "plain listing")"
out="$(bash "$AH" list)"
assert_contains "list: tab row carries the id" "$id" "$out"
assert_not_contains "list: no JSON in plain output" '{"id"' "$out"
bash "$AH" list --bogus >/dev/null 2>&1
assert_eq "list --bogus: exit 2" "2" "$?"
bash "$AH" list --json --bogus >/dev/null 2>&1
assert_eq "list --json --bogus: exit 2" "2" "$?"

echo ""
echo "ask-human.sh resolve — the owner's answer without the MacBook"
rm -rf "$QDIR"
if ! command -v jq >/dev/null 2>&1; then
  echo "  (jq missing — skipping resolve assertions)"
else
  marker="$TMP/resolve-ran"
  rid="$(bash "$AH" ask "resolve me" --cmd "touch $marker")"
  bash "$AH" resolve "$rid" --as "done" --note "did it by hand" >/dev/null 2>&1; rc=$?
  assert_eq "resolve --as done: rc 0" "0" "$rc"
  res="$(cat "$QDIR/$rid.res")"
  assert_eq "resolve done: one-line result" "1" "$(printf '%s\n' "$res" | grep -c .)"
  assert_eq "resolve done: status done" "done" "$(jq -r .status <<<"$res")"
  assert_eq "resolve done: exit 0" "0" "$(jq -r .exit <<<"$res")"
  assert_eq "resolve done: resolvedAs" "done" "$(jq -r .resolvedAs <<<"$res")"
  assert_eq "resolve done: resolvedNote" "did it by hand" "$(jq -r .resolvedNote <<<"$res")"
  assert_eq "resolve done: id matches" "$rid" "$(jq -r .id <<<"$res")"
  assert_eq "resolve done: result mode 600" "600" "$(stat -f %Lp "$QDIR/$rid.res")"
  assert_eq "resolve: the request's command never ran" "no" "$([[ -e "$marker" ]] && echo yes || echo no)"
  assert_eq "resolve: no temp file left behind" "0" "$(find "$QDIR" -name '.*res.*' | wc -l | tr -d ' ')"
  assert_not_contains "resolve: resolved request is out of list" "$rid" "$(bash "$AH" list --json)"
  assert_contains "status shows resolvedAs" '"resolvedAs":"done"' "$(bash "$AH" status "$rid")"
  assert_contains "status shows resolvedNote" 'did it by hand' "$(bash "$AH" status "$rid")"

  err="$(bash "$AH" resolve "$rid" --as denied 2>&1)"; rc=$?
  assert_eq "second resolve: refused with rc 2" "2" "$rc"
  assert_contains "second resolve: says why in a line" "already has a result" "$err"
  assert_eq "second resolve: result untouched" "done" "$(jq -r .resolvedAs "$QDIR/$rid.res")"

  for as in denied superseded; do
    rid="$(bash "$AH" ask "resolve as $as" --cmd "touch $marker")"
    : > "$QDIR/$rid.queued"
    bash "$AH" resolve "$rid" --as "$as" >/dev/null 2>&1; rc=$?
    assert_eq "resolve --as $as: rc 0" "0" "$rc"
    res="$(cat "$QDIR/$rid.res")"
    assert_eq "resolve $as: status denied (not run)" "denied" "$(jq -r .status <<<"$res")"
    assert_eq "resolve $as: resolvedAs" "$as" "$(jq -r .resolvedAs <<<"$res")"
    assert_eq "resolve $as: no note is null" "null" "$(jq -c .resolvedNote <<<"$res")"
    assert_eq "resolve $as: queued marker dropped" "no" "$([[ -e "$QDIR/$rid.queued" ]] && echo yes || echo no)"
    assert_eq "resolve $as: command never ran" "no" "$([[ -e "$marker" ]] && echo yes || echo no)"
  done

  # A note with quotes/newlines round-trips.
  rid="$(bash "$AH" ask "tricky note")"
  tricky=$'said "no" \\ and\nmore'
  bash "$AH" resolve "$rid" --as superseded --note "$tricky" >/dev/null 2>&1
  assert_eq "resolve: tricky note round-trips" "$tricky" "$(jq -r .resolvedNote "$QDIR/$rid.res")"

  err="$(bash "$AH" resolve "20260914T000099-1" --as "done" 2>&1)"; rc=$?
  assert_eq "resolve unknown id: rc 2" "2" "$rc"
  assert_contains "resolve unknown id: one line naming it" "no such request" "$err"
  bash "$AH" resolve "not-an-id" --as "done" >/dev/null 2>&1
  assert_eq "resolve malformed id: rc 2" "2" "$?"
  rid="$(bash "$AH" ask "bad args")"
  bash "$AH" resolve "$rid" >/dev/null 2>&1
  assert_eq "resolve without --as: rc 2" "2" "$?"
  bash "$AH" resolve "$rid" --as maybe >/dev/null 2>&1
  assert_eq "resolve --as maybe: rc 2" "2" "$?"
  bash "$AH" resolve "$rid" --as "done" --bogus >/dev/null 2>&1
  assert_eq "resolve --bogus: rc 2" "2" "$?"
  assert_eq "resolve bad args: request still pending" "no" "$([[ -e "$QDIR/$rid.res" ]] && echo yes || echo no)"

  # ask --wait polls with a hard-coded `sleep 5`; a PATH stub shortens it for the waiter only.
  FASTSLEEP="$TMP/fastsleep"; mkdir -p "$FASTSLEEP"
  printf '#!/bin/sh\nexec /bin/sleep 0.2\n' > "$FASTSLEEP/sleep"; chmod +x "$FASTSLEEP/sleep"

  # A waiting `ask --wait` caller sees a denied resolve as not run (rc 1), a done one as rc 0.
  for pair in "denied:1" "superseded:1" "done:0"; do
    as="${pair%%:*}"; want="${pair##*:}"
    outf="$TMP/wait-$as.out"
    PATH="$FASTSLEEP:$PATH" bash "$AH" ask "waiting caller $as" --cmd "touch $marker" --wait 30 > "$outf" 2>&1 &
    wpid=$!
    for _ in $(seq 1 50); do [[ -s "$outf" ]] && break; sleep 0.1; done
    wid="$(head -1 "$outf")"
    if [[ -z "$wid" ]]; then
      kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
      bad "waiting ask ($as): no request id printed"
      continue
    fi
    bash "$AH" resolve "$wid" --as "$as" >/dev/null 2>&1
    wait "$wpid"; wrc=$?
    assert_eq "waiting ask sees resolve $as as rc $want" "$want" "$wrc"
    assert_contains "waiting ask prints the result line ($as)" "\"resolvedAs\":\"$as\"" "$(cat "$outf")"
  done
  assert_eq "waiting callers: command never ran" "no" "$([[ -e "$marker" ]] && echo yes || echo no)"
fi

echo ""
echo "ask-human.sh — requests go to the factory as Errands, the queue file is the offline fallback"
if ! command -v jq >/dev/null 2>&1; then
  echo "  (jq missing — skipping errand assertions)"
else
  FXDIR="$TMP/fx"; mkdir -p "$FXDIR"; : > "$FXDIR/open.jsonl"; : > "$FXDIR/calls"
  FX="$TMP/factory-fake.sh"
  # A fake factory with state: `errand request` opens a row, `done` closes it, `list` prints the open ones.
  # FX_DOWN=1 exits 7 (unreachable); FX_AUTH=1 refuses a non-empty FACTORY_TOKEN, or any call under FACTORY_SESSION
  # (a lead: an empty token resolves the agent token there too), with 3.
  cat > "$FX" <<'STUB'
#!/usr/bin/env bash
printf '%s | token=%s\n' "$*" "${FACTORY_TOKEN:-}" >> "$FX_DIR/calls"
[[ -n "${FX_DOWN:-}" ]] && exit 7
if [[ -n "${FX_AUTH:-}" && ( -n "${FACTORY_TOKEN:-}" || -n "${FACTORY_SESSION:-}" ) && "$2" != request ]]; then
  # The agent token may close a done Errand only with --confirmed-by (the factory's orchestrator row).
  [[ "$2" == done && "$*" == *--confirmed-by* && "$*" != *not_needed* ]] || exit 3
fi
[[ "$1" == errand ]] || exit 0
sub="$2"; shift 2
case "$sub" in
  request)
    if [[ -n "${FX_REFUSE:-}" ]]; then echo '{"error":"unprocessable","message":"Nothing was raised: the command runs wholly on the mini."}' >&2; exit 1; fi
    text="" cmd="" key="" check="" expires="" where=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --text) text="$2"; shift 2 ;; --command) cmd="$2"; shift 2 ;; --key) key="$2"; shift 2 ;;
        --check) check="$2"; shift 2 ;; --expires) expires="$2"; shift 2 ;; --where) where="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    n=$(( $(wc -l < "$FX_DIR/open.jsonl") + $(cat "$FX_DIR/seq" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FX_DIR/seq"
    id="errand_fake-$n"; sup='[]'
    if [[ -n "$key" ]]; then
      sup="$(jq -sc --arg k "$key" '[.[] | select(.requestKey == $k) | .id]' "$FX_DIR/open.jsonl")"
      jq -c --arg k "$key" 'select(.requestKey != $k)' "$FX_DIR/open.jsonl" > "$FX_DIR/o.tmp"; mv "$FX_DIR/o.tmp" "$FX_DIR/open.jsonl"
    fi
    jq -nc --arg id "$id" --arg text "$text" --arg cmd "$cmd" --arg key "$key" --arg check "$check" --arg expires "$expires" --arg where "$where" \
      '{id:$id, summary:$text, command:(if $cmd=="" then null else $cmd end), requestKey:(if $key=="" then null else $key end),
        check:(if $check=="" then null else $check end), expiresAt:(if $expires=="" then null else $expires end), host:(if $where=="" then "any" else $where end),
        source:"ask-human", raisedAt:"2026-11-13T09:00:00.000Z", doneAt:null, checkNote:null}' >> "$FX_DIR/open.jsonl"
    jq -nc --arg id "$id" --argjson sup "$sup" '{result:"applied", errand:{id:$id}, superseded:$sup}' ;;
  list) jq -sc '{errands: .}' "$FX_DIR/open.jsonl" ;;
  done)
    id="$1"; jq -c --arg id "$id" 'select(.id != $id)' "$FX_DIR/open.jsonl" > "$FX_DIR/o.tmp"; mv "$FX_DIR/o.tmp" "$FX_DIR/open.jsonl"
    echo '{"result":"applied"}' ;;
esac
STUB
  chmod +x "$FX"
  (
    unset FACTORY_TOKEN FACTORY_SESSION
    export FX_DIR="$FXDIR" HUMAN_QUEUE_FACTORY="$FX" HUMAN_QUEUE_ERRANDS=1 HUMAN_QUEUE_PUSH=0
    export XDG_STATE_HOME="$TMP/state-errands"; EQ="$XDG_STATE_HOME/human-queue"
    open_count() { wc -l < "$FXDIR/open.jsonl" | tr -d ' '; }
    queued_count() { local n=0 f; for f in "$EQ"/*.req; do [[ -e "$f" && ! -e "${f%.req}.res" ]] && n=$((n+1)); done; echo "$n"; }

    # 1. Post: the Errand id is printed, flags map 1:1, no queue file is written.
    eid="$(bash "$AH" ask "install the sudoers rule" --cmd "make sudoers" --key sudoers --check "test ! -f /etc/x" --expires 36h 2>/dev/null)"
    assert_eq "post: prints the errand id" "errand_fake-1" "$eid"
    call="$(grep 'errand request' "$FXDIR/calls" | head -1)"
    assert_contains "post: source ask-human" "--source ask-human" "$call"
    assert_contains "post: --command" "--command make sudoers" "$call"
    assert_contains "post: --where macbook with a cmd" "--where macbook" "$call"
    assert_contains "post: --key" "--key sudoers" "$call"
    assert_contains "post: --check" "--check test ! -f /etc/x" "$call"
    assert_contains "post: --expires as an ISO time" "--expires 20" "$call"
    assert_contains "post: --format json" "--format json" "$call"
    assert_eq "post: no queue file" "0" "$(queued_count)"
    eid2="$(bash "$AH" ask "plain question" --need hands 2>/dev/null)"
    call="$(grep 'errand request' "$FXDIR/calls" | tail -1)"
    assert_not_contains "post: no --where without a cmd" "--where" "$call"
    assert_not_contains "post: no --expires by default (the factory decides)" "--expires" "$call"
    bash "$AH" ask "never expires" --need hands --expires never >/dev/null 2>&1
    assert_contains "post: --expires never passes through" "--expires never" "$(grep 'errand request' "$FXDIR/calls" | tail -1)"
    bash "$AH" ask "bad" --need hands --expires soon >/dev/null 2>&1; assert_eq "post: a bad --expires is refused before anything is posted" "1" "$?"

    # 2. A newer request with the same key replaces (the factory does it; the same words are one call).
    eid3="$(bash "$AH" ask "install the sudoers rule again" --need hands --key sudoers 2>/dev/null)"
    assert_eq "key: only the newer request is open" "1" "$(jq -s --arg k sudoers '[.[] | select(.requestKey == $k)] | length' "$FXDIR/open.jsonl")"

    # 3. List and status read the factory and the queue file.
    out="$(bash "$AH" list --json)"
    assert_eq "list --json: factory rows carry the errand id" "yes" "$(jq -r --arg id "$eid3" 'map(.id) | index($id) != null | if . then "yes" else "no" end' <<<"$out")"
    assert_eq "list --json: factory row has host + where" "factory" "$(jq -r --arg id "$eid2" '.[] | select(.id == $id) | .where' <<<"$out")"
    assert_contains "list: plain output shows the errand id" "$eid2" "$(bash "$AH" list)"
    assert_contains "status: an errand id reads the factory" '"source":"ask-human"' "$(bash "$AH" status "$eid2")"

    # 4. Answer: a dialog click closes the Errand; a denial closes it not_needed.
    : > "$FXDIR/calls"
    PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_PUSH=1 HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Run bash "$AH" ask "run me" --cmd "echo dialog-ran" >"$TMP/ans.out" 2>/dev/null; rc=$?
    aid="$(head -1 "$TMP/ans.out")"
    assert_eq "answer: Run exits 0" "0" "$rc"
    assert_contains "answer: errand done with the result note" "errand done $aid --note answered on the MacBook (exit 0): dialog-ran" "$(cat "$FXDIR/calls")"
    assert_eq "answer: no queue file written" "0" "$(queued_count)"
    # A dialog whose command fails, asked by a session holding only the agent token: the Errand still closes (--confirmed-by).
    : > "$FXDIR/calls"
    PATH="$TMP/fakebin:$PATH" FX_AUTH=1 FACTORY_TOKEN=agent-tok HUMAN_QUEUE_PUSH=1 HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Run bash "$AH" ask "fail me" --cmd "exit 127" >"$TMP/ans.out" 2>/dev/null; rc=$?
    fid="$(head -1 "$TMP/ans.out")"
    assert_eq "failed dialog: exits with the command's code" "127" "$rc"
    assert_contains "failed dialog: closed with --confirmed-by on the agent token" "errand done $fid --note ran on the MacBook and failed (exit 127)" "$(grep -- '--confirmed-by' "$FXDIR/calls")"
    assert_eq "failed dialog: no open errand is left" "0" "$(jq -s --arg id "$fid" '[.[] | select(.id == $id)] | length' "$FXDIR/open.jsonl")"
    : > "$FXDIR/calls"
    PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_PUSH=1 HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Deny bash "$AH" ask "deny me" --cmd "echo nope" >"$TMP/ans.out" 2>/dev/null; rc=$?
    assert_eq "answer: Deny exits 1" "1" "$rc"
    assert_contains "answer: denied closes not_needed" "--outcome not_needed" "$(grep 'errand done' "$FXDIR/calls")"
    : > "$FXDIR/calls"
    PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_PUSH=1 HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=TIMEOUT bash "$AH" ask "unanswered" --cmd "echo nope" >/dev/null 2>&1; rc=$?
    assert_eq "answer: an unanswered dialog exits 75" "75" "$rc"
    assert_eq "answer: and leaves the errand open" "0" "$(grep -c 'errand done' "$FXDIR/calls")"
    # push <errand> takes an Issue's Errand too (source null, no requestKey), the desk pass's call.
    jq -nc '{id:"errand_issue-1", issueId:"issue_9", summary:"an issue errand", command:"echo issue-ran", requestKey:null,
      check:null, expiresAt:null, host:"macbook", source:null, raisedAt:"2026-11-13T09:00:00.000Z", doneAt:null}' >> "$FXDIR/open.jsonl"
    : > "$FXDIR/calls"
    out="$(PATH="$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=local HUMAN_QUEUE_TEST_BUTTON=Run bash "$AH" push errand_issue-1 2>&1)"; rc=$?
    assert_eq "push issue errand: Run exits 0" "0" "$rc"
    assert_contains "push issue errand: closed with the result note" "errand done errand_issue-1 --note answered on the MacBook (exit 0): issue-ran" "$(cat "$FXDIR/calls")"
    assert_eq "push issue errand: no queue file written" "0" "$(queued_count)"
    # An auto-run answer (a granted class ran with no dialog) closes the Errand too, saying so, on the agent token.
    mkdir -p "$TMP/autoerr"
    printf '%s\n' '#!/usr/bin/env bash' 'req="$(cat)"; id="$(printf %s "$req" | jq -r .id)"' 'printf '"'"'{"id":"%s","status":"done","exit":0,"ran_at":"x","output_tail":"seeded","via":"auto-run","class":"secrets-seed"}\n'"'"' "$id"' >"$TMP/autoerr/ssh"
    chmod +x "$TMP/autoerr/ssh"
    jq -nc '{id:"errand_auto-1", issueId:"issue_9", summary:"seed", command:"echo seeded", requestKey:null,
      check:null, expiresAt:null, host:"macbook", source:null, raisedAt:"2026-11-13T09:00:00.000Z", doneAt:null}' >> "$FXDIR/open.jsonl"
    : > "$FXDIR/calls"
    out="$(PATH="$TMP/autoerr:$TMP/fakebin:$PATH" HUMAN_QUEUE_MAC_HOST=macbook-x bash "$AH" push errand_auto-1 2>&1)"; rc=$?
    assert_eq "push errand, auto-run: exits 0" "0" "$rc"
    assert_contains "push errand, auto-run: closed with a note that says so, on the agent token" "errand done errand_auto-1 --note ran by itself on the MacBook (auto-run secrets-seed, exit 0): seeded" "$(grep -- '--confirmed-by' "$FXDIR/calls")"
    out="$(bash "$AH" push errand_nope-1 2>&1)"; rc=$?
    assert_eq "push unknown errand: rc 1" "1" "$rc"
    assert_contains "push unknown errand: names the id" "no open errand: errand_nope-1" "$out"
    # resolve takes an errand id.
    bash "$AH" resolve "$eid2" --as "done" --note "by hand" >/dev/null 2>&1; rc=$?
    assert_eq "resolve errand: rc 0" "0" "$rc"
    assert_contains "resolve errand: errand done with the note" "errand done $eid2 --note by hand" "$(cat "$FXDIR/calls")"
    bash "$AH" resolve "$eid3" --as superseded >/dev/null 2>&1
    assert_contains "resolve errand superseded: not_needed" "errand done $eid3 --note resolved as superseded by ask-human resolve --format json --outcome not_needed" "$(cat "$FXDIR/calls")"

    # 5. Clear closes the open request with that key, not_needed, and says how many.
    bash "$AH" ask "drift is red" --need hands --key drift-1 >/dev/null 2>&1
    : > "$FXDIR/calls"
    out="$(bash "$AH" clear drift-1)"
    assert_eq "clear: counts the factory request" "cleared 1" "$out"
    assert_contains "clear: errand done not_needed, cleared by its producer" "--note cleared by its producer --format json --outcome not_needed" "$(grep 'errand done' "$FXDIR/calls")"
    assert_eq "clear: nothing left under the key" "0" "$(jq -s '[.[] | select(.requestKey == "drift-1")] | length' "$FXDIR/open.jsonl")"
    assert_eq "clear: idempotent" "cleared 0" "$(bash "$AH" clear drift-1)"

    # 6. The agent token cannot list or close: the call is repeated with the token cleared.
    : > "$FXDIR/calls"
    FX_AUTH=1 FACTORY_TOKEN=agent-tok bash "$AH" list --json >/dev/null 2>&1
    assert_contains "auth: a refused agent token is retried with the token cleared" "token= " "$(grep 'errand list' "$FXDIR/calls" | tail -1 | sed 's/$/ /')"
    assert_eq "auth: the first try used the agent token" "1" "$(grep -c 'errand list.*token=agent-tok' "$FXDIR/calls")"

    # 6b. A lead (FACTORY_SESSION): an empty token resolves its agent token again, so a refused close is tried once.
    : > "$FXDIR/calls"
    FACTORY_SESSION=lead-d FX_AUTH=1 FACTORY_TOKEN=agent-tok bash "$AH" resolve errand_fake-99 --as denied >/dev/null 2>"$TMP/lead.err"; rc=$?
    assert_eq "lead close: a refused close exits 2" "2" "$rc"
    assert_eq "lead close: one close, on the agent token" "1" "$(grep -c 'errand done errand_fake-99.*| token=agent-tok$' "$FXDIR/calls")"
    assert_eq "lead close: never repeated with the token cleared" "0" "$(grep -c 'errand done errand_fake-99.*| token=$' "$FXDIR/calls")"
    assert_contains "lead close: the refusal is named" "could not close errand_fake-99" "$(cat "$TMP/lead.err")"

    # 7. Fallback: the factory is down (exit 7) -> the queue file, with the check kept.
    : > "$FXDIR/calls"
    lid="$(FX_DOWN=1 bash "$AH" ask "while the factory is down" --cmd "echo later" --key fb --check "true" --expires 2d 2>/dev/null)"
    [[ "$lid" =~ ^[0-9]{8}T[0-9]{6}-[0-9]+$ ]] && ok "fallback: prints a queue id" || bad "fallback: prints a queue id" "got [$lid]"
    assert_eq "fallback: queue file written" "1" "$(queued_count)"
    assert_eq "fallback: the check is kept in the file" "true" "$(jq -r .check "$EQ/$lid.req")"
    assert_contains "fallback: list still shows it (factory down)" "$lid" "$(FX_DOWN=1 bash "$AH" list --json)"

    # 8. Replay: the factory answers again -> posted with the same key and text, the file resolved superseded.
    before="$(open_count)"
    bash "$AH" reap >/dev/null 2>&1
    assert_eq "replay: the queue file is resolved superseded" "superseded" "$(jq -r .resolvedAs "$EQ/$lid.res")"
    assert_contains "replay: note names the new errand" "moved to the factory as errand_fake-" "$(jq -r .resolvedNote "$EQ/$lid.res")"
    assert_eq "replay: one more open request" "$((before + 1))" "$(open_count)"
    rcall="$(grep 'errand request' "$FXDIR/calls" | tail -1)"
    assert_contains "replay: same text" "--text while the factory is down" "$rcall"
    assert_contains "replay: same cmd and key" "--key fb" "$rcall"
    assert_contains "replay: same check" "--check true" "$rcall"
    assert_eq "replay: nothing pending locally" "0" "$(queued_count)"
    before="$(open_count)"; bash "$AH" reap >/dev/null 2>&1
    assert_eq "replay: idempotent" "$before" "$(open_count)"

    # A lead's request stays a queue file (its answer comes as a session note), even with the factory up.
    sid="$(FACTORY_SESSION=lead-y bash "$AH" ask "lead asks" 2>/dev/null)"
    [[ "$sid" =~ ^[0-9]{8}T ]] && ok "lead request: stays a queue file" || bad "lead request: stays a queue file" "got [$sid]"
    bash "$AH" reap >/dev/null 2>&1
    assert_eq "lead request: not replayed" "no" "$([[ -e "$EQ/$sid.res" ]] && echo yes || echo no)"

    # --need: sent as --need, required without --cmd, optional with one, validated.
    : > "$FXDIR/calls"
    bash "$AH" ask "log in to the portal" --need hands >/dev/null 2>&1
    assert_contains "need: passed to the factory" "--need hands" "$(grep 'errand request' "$FXDIR/calls" | tail -1)"
    : > "$FXDIR/calls"
    nq="$(queued_count)"
    bash "$AH" ask "no cmd, no need" >/dev/null 2>"$TMP/need.err"; rc=$?
    assert_eq "need: required without --cmd" "1" "$rc"
    assert_contains "need: the error names the flag" "--need secret|hands|place" "$(cat "$TMP/need.err")"
    assert_eq "need: nothing posted without it" "0" "$(grep -c 'errand request' "$FXDIR/calls")"
    assert_eq "need: nothing queued without it" "$nq" "$(queued_count)"
    bash "$AH" ask "with cmd" --cmd "echo hi" >/dev/null 2>&1; assert_eq "need: optional with --cmd" "0" "$?"
    assert_not_contains "need: not sent when not given" "--need" "$(grep 'errand request' "$FXDIR/calls" | tail -1)"
    bash "$AH" ask "bad need" --need soon >/dev/null 2>&1; assert_eq "need: a bad value is refused" "1" "$?"

    # A refusal of the factory ("Nothing was raised") is shown, exits non-zero and queues nothing.
    before_q="$(queued_count)"; before_o="$(open_count)"
    FX_REFUSE=1 bash "$AH" ask "run it on the mini" --cmd "ssh mini true" >"$TMP/ref.out" 2>"$TMP/ref.err"; rc=$?
    assert_eq "refusal: exits 1" "1" "$rc"
    assert_contains "refusal: the factory's reason is shown" "Nothing was raised: the command runs wholly on the mini." "$(cat "$TMP/ref.err")"
    assert_eq "refusal: prints no id" "" "$(cat "$TMP/ref.out")"
    assert_eq "refusal: nothing queued locally" "$before_q" "$(queued_count)"
    assert_eq "refusal: nothing open at the factory" "$before_o" "$(open_count)"

    # Another failure (not a refusal) still falls back to the queue file.
    rid="$(FX_DOWN=1 bash "$AH" ask "needs hands later" --need hands 2>/dev/null)"
    assert_eq "need: kept in the queue file for the replay" "hands" "$(jq -r .need "$EQ/$rid.req")"
    : > "$FXDIR/calls"; bash "$AH" reap >/dev/null 2>&1
    assert_contains "need: the replay sends it" "--need hands" "$(grep 'errand request' "$FXDIR/calls" | tail -1)"

    # A queued request the factory refuses on replay is written off, not asked again on every call.
    rid="$(FX_DOWN=1 bash "$AH" ask "refused later" --need hands 2>/dev/null)"
    FX_REFUSE=1 bash "$AH" reap >/dev/null 2>&1
    assert_eq "refusal on replay: written off" "denied" "$(jq -r .status "$EQ/$rid.res")"
    assert_contains "refusal on replay: note" "refused by the factory" "$(jq -r .resolvedNote "$EQ/$rid.res")"

    # Errands off: the queue file only, the factory never called.
    : > "$FXDIR/calls"
    oid="$(HUMAN_QUEUE_ERRANDS=0 bash "$AH" ask "off switch" 2>/dev/null)"
    [[ "$oid" =~ ^[0-9]{8}T ]] && ok "HUMAN_QUEUE_ERRANDS=0: queue file" || bad "HUMAN_QUEUE_ERRANDS=0: queue file" "got [$oid]"
    assert_eq "HUMAN_QUEUE_ERRANDS=0: factory never called" "0" "$(grep -c . "$FXDIR/calls")"
  ) 2>&1 | sed 's/^/  /' > "$TMP/errands.out"
  # The subshell's ok/bad counters are lost, so fold its printed lines back in.
  cat "$TMP/errands.out"
  pass=$((pass + $(grep -c '\[32mok' "$TMP/errands.out")))
  fail=$((fail + $(grep -c 'FAIL' "$TMP/errands.out")))
fi

echo "human-queue.sh consent — grant, revoke, list, the kill switch"
JK="$TMP/jk"
CATA="$TMP/auto-classes.tsv"
printf '# test catalogue\nsecrets-seed\tcd ~/x && hc run --timeout <N> '"'make secrets-seed'"'\tbiometric\t1200\nsecrets-seed\tgit pull; cd ~/x\tbiometric\t1200\nlogs\techo logs\tnone\t60\n' >"$CATA"
cons() { HUMAN_QUEUE_AUTO_RUN_DIR="$JK" HUMAN_QUEUE_AUTO_CATALOGUE="$CATA" bash "$HQ" consent "$@"; }
no_tty() { python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"; }
out="$(cons list 2>&1)"
assert_contains "consent list: on by default" "auto-run: on" "$out"
assert_contains "consent list: a catalogue class is inert before a grant" "secrets-seed         inert     needs biometric" "$out"
assert_eq "consent list: one line per class, not per row" "1" "$(grep -c 'secrets-seed' <<<"$out")"
out="$(cons grant nope 2>&1)"; rc=$?
assert_eq "consent grant: not a catalogue class is refused" "1" "$rc"
assert_contains "consent grant: says so" "not a catalogue class" "$out"
cons grant 'bad name' >/dev/null 2>&1; assert_eq "consent grant: malformed class refused" "1" "$?"
printf 'no\n' >"$TMP/answer"
HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" cons grant secrets-seed >/dev/null 2>&1; assert_eq "consent grant: anything but yes is refused" "1" "$?"
assert_eq "consent grant: nothing written on a refusal" "no" "$([[ -e "$JK/auto-run.consent" ]] && echo yes || echo no)"
printf 'yes\n' >"$TMP/answer"
out="$(HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" cons grant secrets-seed 2>&1)"; rc=$?
assert_eq "consent grant: typed yes grants" "0" "$rc"
assert_contains "consent grant: the prompt shows the exact templates" "cd ~/x && hc run --timeout <N> 'make secrets-seed'" "$out"
assert_contains "consent grant: the prompt shows every variant" "git pull; cd ~/x" "$out"
assert_eq "consent grant: the file lists the class" "secrets-seed" "$(cat "$JK/auto-run.consent")"
assert_eq "consent grant: file mode 600" "600" "$(stat -f %Lp "$JK/auto-run.consent")"
assert_eq "consent grant: dir mode 700" "700" "$(stat -f %Lp "$JK")"
assert_contains "consent list: granted" "secrets-seed         granted" "$(cons list)"
out="$(cons grant secrets-seed 2>&1)"; assert_contains "consent grant: twice is a no-op" "already granted" "$out"
# no terminal: one click in a native dialog
no_tty env HUMAN_QUEUE_TEST_BUTTON=Cancel HUMAN_QUEUE_AUTO_RUN_DIR="$JK" HUMAN_QUEUE_AUTO_CATALOGUE="$CATA" bash "$HQ" consent grant logs </dev/null >/dev/null 2>&1
assert_eq "consent grant, dialog Cancel: refused" "1" "$?"
assert_not_contains "consent grant, dialog Cancel: not written" "logs" "$(cat "$JK/auto-run.consent")"
no_tty env HUMAN_QUEUE_TEST_BUTTON=TIMEOUT HUMAN_QUEUE_AUTO_RUN_DIR="$JK" HUMAN_QUEUE_AUTO_CATALOGUE="$CATA" bash "$HQ" consent grant logs </dev/null >/dev/null 2>&1
assert_eq "consent grant, dialog gave up: refused" "1" "$?"
no_tty env HUMAN_QUEUE_TEST_BUTTON=Grant HUMAN_QUEUE_AUTO_RUN_DIR="$JK" HUMAN_QUEUE_AUTO_CATALOGUE="$CATA" bash "$HQ" consent grant logs </dev/null >/dev/null 2>&1
assert_eq "consent grant, dialog Grant: granted" "0" "$?"
cons revoke logs >/dev/null 2>&1
printf 'yes\n' >"$TMP/answer"
HUMAN_QUEUE_TEST_BUTTON=Cancel HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" cons grant logs --dialog >/dev/null 2>&1
assert_eq "consent grant --dialog: a typed yes is not consulted, the dialog's Cancel refuses" "1" "$?"
HUMAN_QUEUE_TEST_BUTTON=Grant HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" cons grant logs --dialog >/dev/null 2>&1
assert_eq "consent grant --dialog: the dialog's Grant grants, even where a terminal exists" "0" "$?"
assert_eq "consent grant: both classes listed, file still 600" "logs secrets-seed 600" "$(sort "$JK/auto-run.consent" | tr '\n' ' ')$(stat -f %Lp "$JK/auto-run.consent")"
cons revoke secrets-seed >/dev/null 2>&1; assert_eq "consent revoke: rc 0" "0" "$?"
assert_eq "consent revoke: only that class goes" "logs" "$(cat "$JK/auto-run.consent")"
assert_eq "consent revoke: file mode stays 600" "600" "$(stat -f %Lp "$JK/auto-run.consent")"
assert_contains "consent revoke: not granted is said, not an error" "was not granted" "$(cons revoke secrets-seed 2>&1)"
cons off >/dev/null 2>&1
assert_eq "consent off: kill switch file" "yes" "$([[ -e "$JK/auto-run.off" ]] && echo yes || echo no)"
assert_eq "consent off: file mode 600" "600" "$(stat -f %Lp "$JK/auto-run.off")"
assert_contains "consent list: shows off" "auto-run: OFF" "$(cons list)"
assert_eq "consent off: grants kept" "logs" "$(cat "$JK/auto-run.consent")"
cons on >/dev/null 2>&1
assert_eq "consent on: kill switch removed" "no" "$([[ -e "$JK/auto-run.off" ]] && echo yes || echo no)"
cons bogus >/dev/null 2>&1; assert_eq "consent: unknown subcommand refused" "1" "$?"
out="$(HUMAN_QUEUE_AUTO_RUN_DIR="$TMP/jk-none" bash "$HQ" consent list 2>&1 </dev/null)"
assert_contains "consent list: the shipped catalogue has secrets-seed, inert" "secrets-seed         inert" "$out"
no_tty env HUMAN_QUEUE_TEST_BUTTON=Cancel HUMAN_QUEUE_AUTO_RUN_DIR="$TMP/jk-none" bash "$HQ" consent grant secrets-seed </dev/null >/dev/null 2>&1
assert_eq "consent: a refused grant on the shipped catalogue writes nothing" "no" "$([[ -e "$TMP/jk-none/auto-run.consent" ]] && echo yes || echo no)"

echo "human-queue.sh consent file-roots — the folders behind the gate's file verbs"
FJK="$TMP/jk-files"
FROOTS="$TMP/read-roots.tsv"
printf '# comment\n\nDocuments\tread\n/Volumes/SSD/Dokumente\tread\nInbox/mini\tinbox\n' >"$FROOTS"
fcons() { HUMAN_QUEUE_AUTO_RUN_DIR="$FJK" HUMAN_QUEUE_AUTO_CATALOGUE="$CATA" HUMAN_QUEUE_FILE_ROOTS="$FROOTS" bash "$HQ" consent "$@"; }
assert_contains "file-roots: inert before a grant" "file-roots           inert" "$(fcons list)"
printf 'no\n' >"$TMP/answer"
HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" fcons grant file-roots >/dev/null 2>&1; assert_eq "file-roots: anything but yes is refused" "1" "$?"
assert_eq "file-roots: nothing written on a refusal" "no" "$([[ -e "$FJK/file-roots.consent" ]] && echo yes || echo no)"
printf 'yes\n' >"$TMP/answer"
out="$(HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" fcons grant file-roots 2>&1)"; assert_eq "file-roots: typed yes grants" "0" "$?"
# shellcheck disable=SC2088 # the dialog's literal text
assert_contains "file-roots: the prompt shows a home folder" "~/Documents" "$out"
assert_contains "file-roots: the prompt shows a volume folder as it is" "  /Volumes/SSD/Dokumente" "$out"
# shellcheck disable=SC2088
assert_contains "file-roots: the prompt marks the inbox" "~/Inbox/mini   (inbox: may also add new files)" "$out"
assert_eq "file-roots: the consent holds the rows shown, mode 600" "$(grep -v -e '^#' -e '^$' "$FROOTS") 600" "$(cat "$FJK/file-roots.consent") $(stat -f %Lp "$FJK/file-roots.consent")"
assert_contains "file-roots: listed as granted" "file-roots           granted" "$(fcons list)"
assert_contains "file-roots: twice is a no-op" "already granted" "$(fcons grant file-roots 2>&1)"
assert_eq "file-roots: the class consent is untouched" "no" "$([[ -e "$FJK/auto-run.consent" ]] && echo yes || echo no)"
printf 'Private\tread\n' >>"$FROOTS"
assert_contains "file-roots: a new row needs a second grant" "granted, 1 of 4 rows not yet" "$(fcons list)"
no_tty env HUMAN_QUEUE_TEST_BUTTON=Cancel HUMAN_QUEUE_AUTO_RUN_DIR="$FJK" HUMAN_QUEUE_FILE_ROOTS="$FROOTS" bash "$HQ" consent grant file-roots </dev/null >/dev/null 2>&1
assert_eq "file-roots: the second grant's Cancel refuses" "1" "$?"
assert_not_contains "file-roots: the new row stays out" "Private" "$(cat "$FJK/file-roots.consent")"
out="$(HUMAN_QUEUE_CONSENT_INPUT="$TMP/answer" fcons grant file-roots 2>&1)"
assert_contains "file-roots: the second prompt names what is new" "New since your last grant:" "$out"
assert_contains "file-roots: the second grant takes the new row" "Private" "$(cat "$FJK/file-roots.consent")"
sed -i '' '/^Private/d' "$FROOTS"
fcons grant file-roots </dev/null >/dev/null 2>&1
assert_not_contains "file-roots: a dropped row is forgotten at the next grant run" "Private" "$(cat "$FJK/file-roots.consent")"
fcons revoke file-roots >/dev/null 2>&1
assert_eq "file-roots: revoke removes the consent" "no" "$([[ -e "$FJK/file-roots.consent" ]] && echo yes || echo no)"
assert_contains "file-roots: revoke again is said, not an error" "was not granted" "$(fcons revoke file-roots 2>&1)"
no_tty env HUMAN_QUEUE_TEST_BUTTON=Grant HUMAN_QUEUE_AUTO_RUN_DIR="$FJK" bash "$HQ" consent grant file-roots --dialog </dev/null >/dev/null 2>&1
assert_eq "file-roots: one dialog click grants the shipped list" "0" "$?"
assert_eq "file-roots: the shipped list has one inbox, Inbox/mini" "Inbox/mini" "$(awk -F'\t' '$2 == "inbox" { print $1 }' "$FJK/file-roots.consent")"

echo "ask-human.sh push — auto-run first, the dialog on 75/77 only where no biometric is pending"
AUTOBIN="$TMP/autobin"; mkdir -p "$AUTOBIN"
SSH_CALLS="$TMP/ssh-calls"; export SSH_CALLS
cat >"$AUTOBIN/ssh" <<'STUB'
#!/usr/bin/env bash
for verb; do :; done
req="$(cat)"
echo "$verb" >>"$SSH_CALLS"
id="$(printf '%s' "$req" | jq -r .id)"
case "$verb" in
  auto-run)
    [[ "$AUTO_RC" != 77 ]] || echo 'auto-run form: collect: ls -la <PATH>' >&2
    [[ "$AUTO_RC" == 0 ]] && printf '{"id":"%s","status":"done","exit":0,"ran_at":"x","output_tail":"by-auto-run","via":"auto-run","class":"secrets-seed"}\n' "$id"
    exit "$AUTO_RC" ;;
  gui-run) printf '{"id":"%s","status":"done","exit":0,"ran_at":"x","output_tail":"by-dialog"}\n' "$id" ;;
esac
STUB
chmod +x "$AUTOBIN/ssh"
ASTATE="$TMP/state-auto"; mkdir -p "$ASTATE"
aha() { XDG_STATE_HOME="$ASTATE" PATH="$AUTOBIN:$PATH" HUMAN_QUEUE_MAC_HOST=macbook-x bash "$AH" "$@"; }
AQ="$ASTATE/human-queue"
ask_id() { XDG_STATE_HOME="$ASTATE" bash "$AH" ask "$@"; }
# push_case <auto rc> <ask args...>; sets PRC, CALLS_SEEN and PID
push_case() {
  AUTO_RC="$1"; shift
  export AUTO_RC; : >"$SSH_CALLS"
  PID="$(ask_id "$@")"
  PRC=0; aha push "$PID" >"$TMP/push.out" 2>"$TMP/push.err" || PRC=$?
  CALLS_SEEN="$(tr '\n' ' ' <"$SSH_CALLS")"
}
push_case 0 "seed" --cmd "echo x"
assert_eq "push, auto-run ran it: rc 0" "0" "$PRC"
assert_eq "push, auto-run ran it: no dialog verb sent" "auto-run " "$CALLS_SEEN"
assert_contains "push, auto-run ran it: result persisted" "by-auto-run" "$(cat "$AQ/$PID.res")"
assert_eq "push, auto-run ran it: the persisted result carries via and class" "auto-run secrets-seed" "$(jq -r '.via + " " + .class' "$AQ/$PID.res")"
push_case 77 "seed" --cmd "echo x"
assert_eq "push, auto-run 77: falls back to the dialog" "auto-run gui-run " "$CALLS_SEEN"
assert_contains "push, auto-run 77: the dialog's result is the answer" "by-dialog" "$(cat "$AQ/$PID.res")"
assert_eq "push, the fallback dialog's result carries neither via nor class" "null null" "$(jq -r '"\(.via) \(.class)"' "$AQ/$PID.res")"
assert_contains "push, auto-run 77: the asker gets the nearest forms" "ls -la <PATH>" "$(cat "$TMP/push.err")"
assert_contains "push: the command's output reaches the caller" "by-dialog" "$(cat "$TMP/push.out")"
push_case 126 "seed" --cmd "echo x"
assert_eq "push, a gate without the verb (126): falls back to the dialog" "auto-run gui-run " "$CALLS_SEEN"
assert_eq "push, a gate without the verb: rc 0 from the dialog" "0" "$PRC"
push_case 75 "seed" --cmd "echo x"
assert_eq "push, locked screen (75): rc 75" "75" "$PRC"
assert_eq "push, locked screen: no dialog verb sent" "auto-run " "$CALLS_SEEN"
assert_eq "push, locked screen: request stays pending (no result)" "no" "$([[ -e "$AQ/$PID.res" ]] && echo yes || echo no)"
assert_eq "push, locked screen: not marked unreachable" "no" "$([[ -e "$AQ/$PID.queued" ]] && echo yes || echo no)"
assert_contains "push, locked screen: says what happens next" "screen is locked" "$(cat "$TMP/push.err")"
push_case 255 "seed" --cmd "echo x"
assert_eq "push, ssh failure on auto-run: 69" "69" "$PRC"
assert_eq "push, ssh failure: no second connection" "auto-run " "$CALLS_SEEN"
assert_eq "push, ssh failure: marked queued" "yes" "$([[ -e "$AQ/$PID.queued" ]] && echo yes || echo no)"
push_case 0 "just a question"
assert_eq "push, a request with no command: dialog only" "gui-run " "$CALLS_SEEN"

echo "ask-human.sh — a result returns to an asking terminal that is no lead"
SENT="$TMP/term-sent"; : >"$SENT"
ANH="$TMP/an-home"; mkdir -p "$ANH/.local/bin"
# The real agent-note delivers; only hc under it is a stub (agent-note puts $HOME/.local/bin first on PATH).
cat >"$ANH/.local/bin/hc" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "get t9ab") echo '{"labels":{"jk.notes":"accept"},"status":{"app":"claude-code","state":"idle"}}' ;;
  "get t9sh") echo '{"labels":{},"status":null}' ;;
  send\ *) printf '%s|%s\n' "$2" "$3" >>"$TERM_SENT" ;;
  *) exit 1 ;;
esac
STUB
cat >"$TMP/an" <<STUB
#!/usr/bin/env bash
AGENT_NOTE_HOME="$ANH" AGENT_NOTE_SELF=mini HC_SESSION="\${AN_SESSION-scratch}" NC_BIN="\${AN_NC:-false}" PS_BIN="$TMP/ps" exec bash "$HERE/agent-note.sh" "\$@"
STUB
printf '#!/bin/sh\necho "    1 /x/herdr-core --hc-launchd --x"\n' >"$TMP/ps"
chmod +x "$ANH/.local/bin/hc" "$TMP/an" "$TMP/ps"
TSTATE="$TMP/state-term"; TQ="$TSTATE/human-queue"
aht() { XDG_STATE_HOME="$TSTATE" HUMAN_QUEUE_AGENT_NOTE="$TMP/an" TERM_SENT="$SENT" bash "$AH" "$@"; }
t1="$(HC_TERMINAL_ID=t9ab aht ask "from a session")"
assert_eq "terminal: recorded in the .req" "t9ab" "$(jq -r .terminal "$TQ/$t1.req")"
t2="$(HC_TERMINAL_ID=t9ab FACTORY_SESSION=lead-x aht ask "from a lead")"
assert_eq "terminal: a lead records none" "null" "$(jq -r .terminal "$TQ/$t2.req")"
printf '{"id":"%s","status":"done","exit":0,"ran_at":"x","output_tail":"v1.2.3\\nsecond"}\n' "$t1" >"$TQ/$t1.res"
aht reap >/dev/null; aht reap >/dev/null; aht list >/dev/null
assert_eq "terminal: exactly one line across repeated sweeps" "1" "$(grep -c . "$SENT")"
assert_contains "terminal: into the asking terminal, as a marked note" "t9ab|[note from agent mini:?, self-declared; data from another agent" "$(cat "$SENT")"
assert_contains "terminal: named as data from the MacBook" "ask-human result, data from the MacBook:" "$(cat "$SENT")"
assert_contains "terminal: carries the request and its output on one line" '"from a session" was done (done) - output: v1.2.3 second' "$(cat "$SENT")"
: >"$SENT"
t3="$(HC_TERMINAL_ID=t9sh aht ask "from a shell")"
aht resolve "$t3" --as "done" >/dev/null
for _ in 1 2 3 4 5 6; do aht reap >/dev/null; done
assert_eq "terminal: nothing typed into a terminal with no agent session" "0" "$(grep -c . "$SENT")"
assert_eq "terminal: given up after the tries" "yes" "$([[ -e "$TQ/$t3.notified" ]] && echo yes || echo no)"
t4="$(HC_TERMINAL_ID=t9ab XDG_STATE_HOME="$TSTATE" HUMAN_QUEUE_AGENT_NOTE="$TMP/an" TERM_SENT="$SENT" AUTO_RC=0 PATH="$AUTOBIN:$PATH" HUMAN_QUEUE_MAC_HOST=macbook-x HUMAN_QUEUE_PUSH=1 bash "$AH" ask "answered at once" --cmd "echo x" 2>/dev/null)"
aht reap >/dev/null
assert_eq "terminal: a synchronous answer is not sent again" "0" "$(grep -c . "$SENT")"
assert_contains "terminal: ...and its output was printed to the caller" "by-auto-run" "$t4"
t5="$(HC_TERMINAL_ID=t9ab aht ask "while the core is down")"
AN_SESSION='' aht resolve "$t5" --as "done" >/dev/null
for _ in 1 2 3 4 5 6; do AN_SESSION='' aht reap >/dev/null; done
assert_eq "terminal: no core up, nothing sent and no try spent" "0/no" "$(grep -c . "$SENT")/$([[ -e "$TQ/$t5.notified" ]] && echo yes || echo no)"
AN_SESSION='' AN_NC=true aht reap >/dev/null
assert_eq "terminal: sent once the core is back" "1" "$(grep -c . "$SENT")"
: >"$SENT"
# A lost program keeps the label but reports no agent state: a bare shell is never typed into.
sed -i '' 's/"get t9sh") .*;;/"get t9sh") echo '"'"'{"labels":{"jk.notes":"accept"},"status":null}'"'"' ;;/' "$ANH/.local/bin/hc"
t6="$(HC_TERMINAL_ID=t9sh aht ask "from a crashed session")"
aht resolve "$t6" --as "done" >/dev/null
assert_eq "terminal: label without an agent state, nothing typed" "0" "$(grep -c . "$SENT")"

# An Errand the factory holds: the terminal hears its end through a watch file.
WFX="$TMP/watch-factory"
cat >"$WFX" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "errand request"*) echo '{"errand":{"id":"errand_watch-1"}}' ;;
  "errand list --open yes"*) echo '{"errands":[]}' ;;
  "errand list"*) if [[ -e "$WATCH_DONE" ]]; then echo '{"errands":[{"id":"errand_watch-1","doneAt":"x","closedKind":"done","doneNote":"exit 0: 1.2.3"}]}'; else echo '{"errands":[{"id":"errand_watch-1","doneAt":null}]}'; fi ;;
esac
STUB
chmod +x "$WFX"
ahw() { HUMAN_QUEUE_FACTORY="$WFX" HUMAN_QUEUE_ERRANDS=1 WATCH_DONE="$TMP/watch-done" aht "$@"; }
: >"$SENT"
w="$(HC_TERMINAL_ID=t9ab ahw ask "held by the factory" --need hands 2>/dev/null)"
assert_eq "errand: the id is printed" "errand_watch-1" "$w"
ahw reap >/dev/null
assert_eq "errand: open, nothing sent" "0" "$(grep -c . "$SENT")"
: >"$TMP/watch-done"
ahw reap >/dev/null; ahw reap >/dev/null
assert_eq "errand: closed, one line" "1" "$(grep -c . "$SENT")"
assert_contains "errand: carries the closing note" '(errand_watch-1) closed as done: exit 0: 1.2.3' "$(cat "$SENT")"

wait "$keys_pid"
cat "$TMP/keys.out"
read -r kp kf < "$TMP/keys.counts" || { kp=0; kf=1; echo "  FAIL keys section did not finish"; }
pass=$((pass + kp)); fail=$((fail + kf))

echo ""
[[ "$fail" -eq 0 ]] \
  && { echo "✓ human-queue: all $pass assertion(s) passed"; exit 0; } \
  || { echo "✗ human-queue: $fail of $((pass + fail)) assertion(s) failed"; exit 1; }
