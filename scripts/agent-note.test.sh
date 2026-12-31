#!/usr/bin/env bash
# agent-note.test.sh — regression harness for scripts/agent-note.sh.
#
# Hermetic: AGENT_NOTE_HOME is a temp tree, `hc` and `ssh` are stubs on PATH / AGENT_NOTE_SSH that read their
# answers from fixture files and record every call. No core, no network.
#
# Usage: scripts/agent-note.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOTE="$HERE/agent-note.sh"
pass=0
fail=0
ok() { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$3" in *"$2"*) bad "$1" "[$3] contains [$2]" ;; *) ok "$1" ;; esac; }

command -v jq >/dev/null || { echo "✗ jq missing"; exit 2; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/agent-note-test.XXXXXX")" || exit 2
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
H="$TMP/home"
BIN="$TMP/bin"
FIX="$TMP/fix"
REC="$TMP/rec"
mkdir -p "$H" "$BIN" "$FIX" "$REC"

cat >"$BIN/hc" <<'STUB'
#!/bin/bash
case "$1" in
  get)
    f="$FIX/${2//\//_}.json"
    if [ -f "$f" ]; then cat "$f"; else echo '{"error":{"kind":"not_found"}}'; exit 1; fi ;;
  send) printf 'send|%s|%s\n' "$2" "$3" >>"$REC/calls"; exit "${SEND_RC:-0}" ;;
  ls) cat "$FIX/ls.json"; exit "${LS_RC:-0}" ;;
  label) shift; printf 'label|%s\n' "$*" >>"$REC/calls" ;;
  wait) exit 0 ;;
esac
STUB
cat >"$BIN/ssh" <<'STUB'
#!/bin/bash
printf 'ssh|%s\n' "$*" >>"$REC/calls"
cat >"$REC/ssh.stdin"
cat "$FIX/ssh.out" 2>/dev/null
exit "${SSH_RC:-0}"
STUB
chmod +x "$BIN/hc" "$BIN/ssh"

# term <addr> <state> <accept|none> [name] [app]
term() {
  local f="$FIX/${1//\//_}.json" labels='{}'
  [ "$3" = accept ] && labels='{"jk.notes":"accept"}'
  printf '{"address":"%s","name":"%s","status":{"app":"%s","state":"%s"},"labels":%s}\n' "$1" "${4:-}" "${5:-claude-code}" "$2" "$labels" >"$f"
}
calls() { cat "$REC/calls" 2>/dev/null; }
reset() { rm -rf "${REC:?}"/* "$H/.local/state" "$H/Library"; }

RC=0
OUT=""
# run <self> <args...>; stdin from $STDIN
STDIN=""
run() {
  local self="$1"
  shift
  OUT="$(printf '%s' "$STDIN" | env FIX="$FIX" REC="$REC" PATH="$BIN:$PATH" AGENT_NOTE_HOME="$H" AGENT_NOTE_SELF="$self" \
    AGENT_NOTE_SSH="$BIN/ssh" HC_TERMINAL_ID="${TID-t31z}" HC_SESSION="${SESSION-scratch}" NC_BIN="${NC-true}" bash "$NOTE" "$@" 2>&1)"
  RC=$?
}

term t31z working accept lead-1741-1
term t7 "done" accept
term t8 "done" none
term t9 working accept
term t3 idle accept
term mini/t5 "done" accept
term mini/t6 "done" none
term mini/t7 "done" accept

echo "== no core up: nothing is asked of hc"
reset
STDIN=$'t7\nmini:t31z lead-1741-1\nhello there'
SESSION='' NC=false run macbook deliver
assert_eq "no core: rc 69" "69" "$RC"
assert_eq "no core: no hc call" "" "$(calls)"

echo "== deliver (the MacBook side of the gate verb)"
reset
STDIN=$'t7\nmini:t31z lead-1741-1\nhello there'
run macbook deliver
assert_eq "delivered rc" "0" "$RC"
assert_contains "delivered json" '"status":"delivered"' "$OUT"
assert_eq "one send" "1" "$(calls | grep -c '^send|t7|')"
MSG="$(calls | sed -n 's/^send|t7|//p')"
case "$MSG" in "[note from agent mini:t31z (lead-1741-1), self-declared;"*) ok "message starts with the marker" ;; *) bad "message starts with the marker" "$MSG" ;; esac
assert_contains "marker says data, not owner's instruction" "not the owner's instruction" "$MSG"
assert_contains "marker carries the reply command" 'Reply: agent-note mini:t31z "<text>"]' "$MSG"
assert_contains "body follows the marker" '] hello there' "$MSG"
LOGF="$H/Library/Logs/agent-notes.log"
assert_contains "log has sender, target, outcome" "mini:t31z -> t7 11B delivered" "$(cat "$LOGF")"
assert_not_contains "log never holds the body" "hello there" "$(cat "$LOGF")"

reset
STDIN=$'t7\nmini:t31z\n/exit now'
run macbook deliver
MSG="$(calls | sed -n 's/^send|t7|//p')"
case "$MSG" in "[note from"*) ok "a body starting with / sits behind the marker" ;; *) bad "slash body is wrapped" "$MSG" ;; esac

reset
STDIN="$(printf 't7\nmini:t31z\nab\033[2Jcd\001ef\tgh\nij\rkl\nmn')"
run macbook deliver
MSG="$(calls | sed -n 's/^send|t7|//p')"
assert_contains "ESC and control bytes stripped; tab, CR and newline become spaces" "] ab[2Jcdef gh ij kl mn" "$MSG"
assert_not_contains "no ESC byte reaches the terminal" $'\033' "$MSG"
assert_not_contains "no CR reaches the terminal" $'\r' "$MSG"
assert_eq "the note is one line" "1" "$(printf '%s\n' "$MSG" | wc -l | tr -d ' ')"

reset
STDIN=$'t7\nmini:t31z\nfirst note'
run macbook deliver
assert_eq "a first note prints one JSON line and nothing else (no stderr from a missing rate file)" '{"status":"delivered","target":"t7"}' "$OUT"

echo "== deliver refusals"
refuse_case() { # <label> <stdin> <reason fragment>
  reset
  STDIN="$2"
  run macbook deliver
  assert_eq "$1: rc 64" "64" "$RC"
  assert_contains "$1: reason" "$3" "$OUT"
  assert_eq "$1: nothing typed" "" "$(calls)"
}
refuse_case "unlabelled terminal" $'t8\nmini:t31z\nhi' "does not take notes"
refuse_case "unknown terminal" $'t99\nmini:t31z\nhi' "does not take notes"
refuse_case "target with metacharacters" $'t7;id\nmini:t31z\nhi' "bad target"
refuse_case "target by name" $'lead-1741-1\nmini:t31z\nhi' "bad target"
refuse_case "remote-looking target" $'mini/t5\nmini:t31z\nhi' "bad target"
refuse_case "bad sender" $'t7\nroot\nhi' "bad sender"
refuse_case "sender name with a quote" $'t7\nmini:t31z a"b\nhi' "bad sender"
refuse_case "empty body" $'t7\nmini:t31z\n' "empty note"
refuse_case "body over the cap" "$(printf 't7\nmini:t31z\n%s' "$(head -c 1501 /dev/zero | tr '\0' x)")" "too long"
reset
STDIN="$(printf 't7\nmini:t31z\n%s' "$(head -c 1500 /dev/zero | tr '\0' x)")"
run macbook deliver
assert_eq "body at the cap is delivered" "0" "$RC"

echo "== rate limit"
reset
STDIN=$'t7\nmini:t31z\nping'
for _ in 1 2 3 4 5 6; do run macbook deliver; done
assert_eq "6th note to one target passes" "0" "$RC"
run macbook deliver
assert_eq "7th note to the same target is refused" "64" "$RC"
assert_contains "rate reason" "rate limit" "$OUT"
assert_eq "6 sends only" "6" "$(calls | grep -c '^send|')"
reset
for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  term "t4$n" "done" accept
  STDIN=$'t4'"$n"$'\nmini:t31z\nping'
  run macbook deliver
done
assert_eq "20th note in total passes" "0" "$RC"
term t50 "done" accept
STDIN=$'t50\nmini:t31z\nping'
run macbook deliver
assert_eq "21st note in total is refused" "64" "$RC"

SPOOL="$H/.local/state/agent-notes/spool"
wait_for() { # <command...>  up to 12 s
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    "$@" && return 0
    sleep 1
  done
  return 1
}
sent_to() { calls | grep -q "^send|$1|"; }
gone() { [ ! -e "$1" ]; }

echo "== a working Claude Code gets the note at once; blocked and other programs queue"
reset
STDIN=$'t9\nmini:t31z\nnow'
run macbook deliver
assert_eq "working: rc 0" "0" "$RC"
assert_contains "working: typed at once" "] now" "$(calls | sed -n 's/^send|t9|//p')"
for case_ in "blocked claude-code" "working opencode" "unknown claude-code"; do
  reset
  read -r state app <<<"$case_"
  term t60 "$state" accept "" "$app"
  mkdir -p "$SPOOL/lock-t60" # a drainer is "running": none starts, so nothing outlives the case
  STDIN=$'t60\nmini:t31z\nlater'
  run macbook deliver
  assert_eq "$case_: rc 75" "75" "$RC"
  assert_contains "$case_: queued json" '"status":"queued"' "$OUT"
  assert_eq "$case_: nothing typed" "" "$(calls | grep '^send' || true)"
done

echo "== blocked, then working: the drainer sends, and the lock is gone"
reset
term t61 blocked accept
STDIN=$'t61\nmini:t31z\nlater'
run macbook deliver
assert_eq "blocked: rc 75" "75" "$RC"
assert_eq "one spooled note, named after its sender" "1" "$(ls "$SPOOL"/t61/*.mini_t31z.note | wc -l | tr -d ' ')"
sleep 3
assert_eq "blocked is never typed into" "" "$(calls | grep '^send' || true)"
term t61 working accept
wait_for sent_to t61
assert_contains "the drainer sent it once working" "] later" "$(calls | sed -n 's/^send|t61|//p')"
wait_for gone "$SPOOL/lock-t61"
assert_eq "lock gone after a drain" "no" "$([ -e "$SPOOL/lock-t61" ] && echo yes || echo no)"
assert_eq "spool emptied" "0" "$(ls "$SPOOL/t61" | wc -l | tr -d ' ')"

# spooled <addr> <name> <text>: a note on disk with a held lock, for `drain` in the foreground
spooled() {
  mkdir -p "$SPOOL/$1" "$SPOOL/lock-$1"
  printf '%s' "$3" >"$SPOOL/$1/$2.note"
}
expire() { touch -t 202001010000 "$SPOOL/$1/$2.note"; }

echo "== an expired note is dropped and its sender told"
reset
spooled t9 1-1-1.mini_t7 stale
expire t9 1-1-1.mini_t7
run macbook drain t9
assert_eq "drain returns with an empty spool" "0" "$RC"
assert_eq "stale note never typed" "" "$(calls | grep '^send|t9' || true)"
assert_contains "dropped is logged" "dropped-expired" "$(cat "$H/Library/Logs/agent-notes.log")"
NOTICE="$(calls | grep '^send|mini/t7|' || true)"
assert_contains "the sender is told" "not delivered: your note to macbook:t9" "$NOTICE"
assert_contains "…and why" "expired after 30 min" "$NOTICE"
assert_contains "…and its text, without the marker" "It said: stale" "$NOTICE"
assert_contains "the notice has no sender terminal" "[note from agent macbook:?" "$NOTICE"
assert_eq "one notice" "1" "$(calls | grep -c '^send|')"

echo "== an expired note comes back with its words, never with its marker"
reset
term t62 blocked accept
mkdir -p "$SPOOL/lock-t62" # a drainer is "running": none starts, so nothing outlives the case
STDIN=$'t62\nmini:t7\nthe words to keep'
run macbook deliver
assert_eq "queued behind a blocked terminal" "75" "$RC"
expire t62 "$(basename "$(ls "$SPOOL/t62/"*.mini_t7.note)" .note)"
run macbook drain t62
NOTICE="$(calls | grep '^send|mini/t7|' || true)"
assert_contains "the words come back" "It said: the words to keep" "$NOTICE"
assert_not_contains "the sender's marker does not" "Reply: agent-note mini:t7" "$NOTICE"

echo "== a note longer than one notice comes back whole, in two notices"
reset
term t62 blocked accept
mkdir -p "$SPOOL/lock-t62"
BODY="$(awk 'BEGIN { for (i = 0; i < 161; i++) printf "word%04d ", i }')x"
assert_eq "the test body is 1450 bytes" "1450" "$(printf '%s' "$BODY" | wc -c | tr -d ' ')"
STDIN="$(printf 't62\nmini:t7\n%s' "$BODY")"
run macbook deliver
assert_eq "long note queued" "75" "$RC"
expire t62 "$(basename "$(ls "$SPOOL/t62/"*.mini_t7.note)" .note)"
run macbook drain t62
assert_eq "two notices" "2" "$(calls | grep -c '^send|mini/t7|')"
N1="$(calls | grep '^send|mini/t7|' | sed -n 1p | sed 's#^send|mini/t7|##')"
N2="$(calls | grep '^send|mini/t7|' | sed -n 2p | sed 's#^send|mini/t7|##')"
B1="${N1#*instruction.\] }"
B2="${N2#*instruction.\] }"
assert_eq "each notice body at most 1500 bytes" "ok" "$([ "$(printf '%s' "$B1" | wc -c | tr -d ' ')" -le 1500 ] && [ "$(printf '%s' "$B2" | wc -c | tr -d ' ')" -le 1500 ] && echo ok || echo too-long)"
assert_eq "the note comes back whole, cut at a space" "$BODY" "${B1#*It said: } ${B2#*rest of the note to macbook:t62: }"
assert_not_contains "the sender's marker is in neither notice" "Reply: agent-note mini:t7" "$N1$N2"

echo "== an unreadable note is dropped, and its sender is still told"
reset
spooled t9 1-1-1.mini_t7 unreadable
expire t9 1-1-1.mini_t7
chmod 000 "$SPOOL/t9/1-1-1.mini_t7.note"
run macbook drain t9
assert_eq "unreadable: spool emptied" "0" "$(ls "$SPOOL/t9" | wc -l | tr -d ' ')"
assert_contains "unreadable: the sender is told" "could not be read" "$(calls | grep '^send|mini/t7|' || true)"

echo "== no notice about a notice, or without a known sender"
reset
spooled t9 1-1-1 "a notice, or a note from before this"
expire t9 1-1-1
run macbook drain t9
assert_eq "nothing sent" "" "$(calls)"

echo "== a refused notice leaves the next queued note to be sent"
reset
spooled t3 1-1-1.mini_t6 stale
expire t3 1-1-1.mini_t6
spooled t3 2-2-2.mini_t7 fresh
run macbook drain t3
assert_eq "the next note is sent" "fresh" "$(calls | sed -n 's/^send|t3|//p')"
assert_contains "the refusal is logged" "notice-failed-rc64" "$(cat "$H/Library/Logs/agent-notes.log")"
assert_eq "lock gone" "no" "$([ -e "$SPOOL/lock-t3" ] && echo yes || echo no)"

echo "== a withdrawn label drops a late note; a failed hc get keeps it"
reset
spooled t8 1-1-1.mini_t7 late
run macbook drain t8
assert_eq "withdrawn: never typed" "" "$(calls | grep '^send|t8' || true)"
assert_contains "withdrawn: the sender is told" "no longer takes notes" "$(calls | grep '^send|mini/t7|' || true)"
assert_contains "withdrawn: the notice carries its text" "It said: late" "$(calls | grep '^send|mini/t7|' || true)"
reset
spooled t98 1-1-1 kept
env FIX="$FIX" REC="$REC" PATH="$BIN:$PATH" AGENT_NOTE_HOME="$H" AGENT_NOTE_SELF=macbook HC_SESSION=scratch \
  bash "$NOTE" drain t98 >/dev/null 2>&1 &
drain_pid=$!
sleep 3
assert_eq "failed hc get: the note stays" "1" "$(ls "$SPOOL/t98" | wc -l | tr -d ' ')"
term t98 idle accept
wait "$drain_pid"
assert_eq "…and is sent once hc get answers" "kept" "$(calls | sed -n 's/^send|t98|//p')"
rm -f "$FIX/t98.json"

echo "== a drainer waits out a core that is down, then sends"
reset
mkdir -p "$H/.local/state/agent-notes/spool/t3" "$H/.local/state/agent-notes/spool/lock-t3"
printf 'after the restart' >"$H/.local/state/agent-notes/spool/t3/1-1-1.note"
printf '#!/bin/sh\n[ -e "%s" ] && exit 0\n: >"%s"\nexit 1\n' "$TMP/core-back" "$TMP/core-back" >"$BIN/nc-late"
printf '#!/bin/sh\necho "    1 /x/herdr-core --hc-launchd --x"\n' >"$BIN/ps-up"
chmod +x "$BIN/nc-late" "$BIN/ps-up"
export PS_BIN="$BIN/ps-up" AGENT_NOTE_CORE_WAIT=1
SESSION='' NC="$BIN/nc-late" run macbook drain t3
unset PS_BIN AGENT_NOTE_CORE_WAIT
assert_eq "the core was down at the first look" "yes" "$([ -e "$TMP/core-back" ] && echo yes || echo no)"
assert_eq "sent once the core answered" "after the restart" "$(calls | sed -n 's/^send|t3|//p')"

echo "== ls-local: no screen text"
cat >"$FIX/ls.json" <<'JSON'
{"hidden_finished":0,"terminals":[
 {"address":"t7","agent":"claude-code","cwd":"/x","name":"plan-x","state":"live","status":"done","turn":3,"where":"x / plan","screen":"SECRET SCREEN"},
 {"address":"mini/t5","agent":"claude-code","name":"lead-9","state":"live","status":"working","where":"y / Lead"}]}
JSON
run macbook ls-local
assert_eq "ls-local: only this machine's terminals" "1" "$(printf '%s' "$OUT" | jq 'length')"
assert_eq "ls-local: fields" '["id","machine","name","program","state","where"]' "$(printf '%s' "$OUT" | jq -c '.[0] | keys')"
assert_not_contains "ls-local: no screen text" "SECRET" "$OUT"

echo "== ls: a failed read is not an empty list"
for verb in "ls-local" "ls macbook" "ls mini"; do
  reset
  SESSION='' NC=false run macbook $verb
  assert_eq "$verb, no core: rc 69" "69" "$RC"
  assert_eq "$verb, no core: no hc call" "" "$(calls)"
  LS_RC=1 run macbook $verb
  assert_eq "$verb, hc ls fails: rc 69" "69" "$RC"
done
mv "$FIX/ls.json" "$FIX/ls.good"
echo '{"error":{"kind":"x"}}' >"$FIX/ls.json"
run macbook ls-local
assert_eq "ls-local, unreadable answer: rc 69" "69" "$RC"
mv "$FIX/ls.good" "$FIX/ls.json"
: >"$FIX/ssh.out"
run mini ls macbook
assert_eq "ls macbook from the mini, empty ssh answer: rc 69" "69" "$RC"
rm -f "$FIX/ssh.out"

echo "== agent-note <machine>:<terminal>"
reset
run macbook mini:t5 "from the macbook"
assert_eq "macbook to mini: delivered" "0" "$RC"
MSG="$(calls | sed -n 's/^send|mini\/t5|//p')"
assert_contains "macbook to mini: sender is macbook:t31z" "[note from agent macbook:t31z (lead-1741-1)" "$MSG"
assert_contains "macbook to mini: reply command" 'Reply: agent-note macbook:t31z' "$MSG"
reset
run macbook mini:t6 "x"
assert_eq "macbook to an unlabelled mini terminal: refused" "64" "$RC"
assert_eq "…and nothing typed" "" "$(calls | grep '^send' || true)"

reset
printf '{"status":"delivered","target":"t7"}\n' >"$FIX/ssh.out"
run mini macbook:t7 "from the mini"
assert_eq "mini to macbook: rc 0" "0" "$RC"
assert_contains "mini to macbook: one fixed verb over ssh" "ssh|-o BatchMode=yes -o ConnectTimeout=8 iumac term-note" "$(calls)"
assert_eq "mini to macbook: payload on stdin" $'t7\nmini:t31z lead-1741-1\nfrom the mini' "$(cat "$REC/ssh.stdin")"
assert_eq "mini to macbook: nothing is sent locally" "" "$(calls | grep '^send' || true)"
printf '{"status":"queued","target":"t7","state":"working"}\n' >"$FIX/ssh.out"
SSH_RC=75 run mini macbook:t7 "x"
assert_eq "mini to macbook: queued is 75" "75" "$RC"
printf '{"status":"refused","reason":"rate limit"}\n' >"$FIX/ssh.out"
SSH_RC=64 run mini macbook:t7 "x"
assert_eq "mini to macbook: refused is 64" "64" "$RC"
assert_contains "mini to macbook: reason shown" "refused: rate limit" "$OUT"
rm -f "$FIX/ssh.out"
SSH_RC=255 run mini macbook:t7 "x"
assert_eq "mini to macbook: unreachable is 69" "69" "$RC"

reset
printf '{"status":"delivered","target":"t7"}\n' >"$FIX/ssh.out"
STDIN="from stdin"
run mini macbook:t7 -
assert_eq "text from stdin" $'t7\nmini:t31z lead-1741-1\nfrom stdin' "$(cat "$REC/ssh.stdin")"
STDIN=""
reset
run mini macbook:t7 "$(head -c 1501 /dev/zero | tr '\0' x)"
assert_eq "over the cap is refused before ssh" "64" "$RC"
assert_eq "…without a call" "" "$(calls)"
reset
run mini macbook-t7 "x"
assert_eq "bad address: rc 64" "64" "$RC"
run mini macbook:lead-1 "x"
assert_eq "terminal name instead of id: rc 64" "64" "$RC"
assert_eq "…without a call" "" "$(calls)"

reset
run mini macbook:t7 hello world
assert_eq "a third word: rc 64" "64" "$RC"
assert_eq "…without a call" "" "$(calls)"
rm -f "$FIX/ssh.out"

echo "== accept"
reset
run macbook accept
assert_eq "accept labels the terminal" "label|t31z jk.notes=accept" "$(calls)"
reset
run macbook accept --off
assert_eq "accept --off removes the label" "label|t31z jk.notes=" "$(calls)"
TID="" run macbook accept
assert_eq "accept outside a terminal: rc 64" "64" "$RC"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
