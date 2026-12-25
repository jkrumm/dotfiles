#!/usr/bin/env bash
# statusline.test.sh — regression harness for scripts/statusline.sh: the account segments, session tokens, git and width
# (the final accounts segment: <id> <5h>/<wk> per enabled account, own bold, ∑ pool; docs/statusline.md).
#
# Hermetic: the render caches live in a scratch CLAUDE_SL_DIR, the environment is scrubbed (env -i), and the
# fixtures pre-create the account file and the throttle stamps, so a render spawns no claude-account. Asserts on the colour-stripped line, plus the raw line where grey vs coloured matters.
#
# Usage: scripts/statusline.test.sh   (exit 0 = all pass)

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SL="$HERE/statusline.sh"

pass=0
fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '         %s\n' "$2"; fail=$((fail + 1)); }
assert_contains() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$3] does not contain [$2]" ;; esac; }
assert_lacks()    { case "$3" in *"$2"*) bad "$1" "[$3] contains [$2]" ;; *) ok "$1" ;; esac; }

command -v jq >/dev/null || { echo "✗ jq not found"; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/statusline-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
SLD="$TMP/sl"; mkdir -p "$SLD" "$TMP/home" "$TMP/work"
NOW=$(date +%s)

# acct <plan|null> <5h|null> <wk|null> <sample age s> <auth_ok> <enabled> [wk reset epoch]
acct() {
  jq -nc --arg plan "$1" --argjson f "$2" --argjson w "$3" --argjson age "$4" --argjson auth "$5" --argjson en "$6" \
    --argjson wr "${7:-$((NOW + 302400))}" --argjson now "$NOW" '
    (if $age <= 600 then "fresh" elif $age <= 1800 then "aging" else "stale" end) as $fr
    | (if $fr == "stale" then null else $f end) as $fu
    | (if $fr == "stale" then null else $w end) as $wu
    | {plan: (if $plan == "null" then null else $plan end),
       five_hour: {utilization: $fu, resets_at_epoch: ($now + 3600), age_s: $age, value: $f, value_resets_at_epoch: ($now + 3600)},
       seven_day: {utilization: $wu, resets_at_epoch: $wr, age_s: $age, value: $w, value_resets_at_epoch: $wr},
       sampled_at: ($now - $age), freshness: $fr, source: "statusline", enabled: $en, auth_ok: $auth, exhausted_until: null}'
}
# accounts_file <iu json> <me json>
accounts_file() {
  jq -nc --argjson iu "$1" --argjson me "$2" --argjson now "$NOW" \
    '{default_account: "iu", accounts: {iu: $iu, me: $me}, fetched_at: $now}' > "$SLD/usage_accounts.json"
}
# render [env VAR=val …] — own account iu/IU (or $OWN), stdin figures $FIVE %/5h (default 43), $WK %/wk (default 17)
render() {
  local own=${OWN:-iu} badge=${BADGE-IU}
  printf '%s %s\n%s\n' "$own" "$badge" "$NOW" > "$SLD/account_v2_default"
  echo "$NOW" > "$SLD/usage_push_default.stamp"
  echo "$NOW" > "$SLD/prune.stamp"
  echo "${ACC_STAMP:-$NOW}" > "$SLD/usage_accounts.stamp"
  jq -nc --arg model "${MODEL:-Opus 5.5}" --argjson wk "${WK:-17}" --argjson f "${FIVE:-43}" --argjson wr "$((NOW + 302400))" --arg cwd "${CWD:-/tmp}" --arg tx "${TX:-}" --arg sid "${SID:-}" --argjson now "$NOW" '
    {model: {display_name: $model}, workspace: {current_dir: $cwd},
     rate_limits: {five_hour: {used_percentage: $f, resets_at: ($now + 5430)}, seven_day: {used_percentage: $wk, resets_at: $wr}}}
     + (if $tx == "" then {} else {session_id: $sid, transcript_path: $tx} end)' |
    env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" "$@" /bin/bash "$SL"
}
plain() { sed $'s/\033\\[[0-9;]*m//g'; }
line1() { render "$@" | head -1; }

FRESH_IU=$(acct max20x 2 17 30 true true)
FRESH_ME=$(acct max5x 21 19 30 true true)
BOLD=$'\033[1m'

echo "both accounts fresh: every account in registry order, own live and bold, then the pool"
accounts_file "$FRESH_IU" "$FRESH_ME"
raw=$(line1 CLAUDE_ACCOUNT_REASON=pace); out=$(plain <<<"$raw")
assert_contains "badge, model, effort unchanged at the front" "MAX IU · Opus 5.5 · auto" "$out"
assert_contains "one final segment after the duration" "0min | iu 43/17 ↺90m · me 21/19 · ∑17%" "$out"
assert_lacks "old own segment is gone" "%/5h" "$out"
assert_lacks "old own segment is gone (wk)" "%/wk" "$out"
assert_lacks "routing reason is not rendered" "·pace" "$out"
assert_lacks "pool label is the ∑ sign only" "pool" "$out"
assert_contains "own entry is bold" "${BOLD}iu " "$raw"
assert_lacks "other account is not bold" "${BOLD}me" "$raw"
assert_contains "own numbers keep their threshold colours (43 green, 17 green)" $'\033[32m43\033[39m/\033[32m17\033[39m' "$raw"
assert_contains "other account coloured by the same thresholds" $'me \033[32m21\033[39m/\033[32m19\033[39m' "$raw"

echo "own account second in registry order"
accounts_file "$(acct max20x 2 90 30 true true)" "$FRESH_ME"
raw=$(OWN=me BADGE=ME WK=19 FIVE=41 line1); out=$(plain <<<"$raw")
assert_contains "registry order kept, own entry in place" "| iu 2/90 · me 41/19 ↺90m · ∑76%" "$out"
assert_contains "iu weekly 90 is red" $'/\033[31m90\033[39m' "$raw"
assert_contains "own entry bold in the second position" "${BOLD}me " "$raw"
assert_contains "pool = (20*90 + 5*19) / 25" "∑76%" "$out"

echo "own figures over the thresholds"
accounts_file "$FRESH_IU" "$FRESH_ME"
raw=$(FIVE=60 WK=80 line1)
assert_contains "own 60 yellow / 80 red" $'\033[33m60\033[39m/\033[31m80\033[39m' "$raw"
raw=$(FIVE=75 WK=49 line1)
assert_contains "own 75 red / 49 green (boundaries)" $'\033[31m75\033[39m/\033[32m49\033[39m' "$raw"
out=$(OWN=me BADGE=ME WK=19 line1 | plain)
assert_contains "pool uses the live own weekly figure (me 19)" "∑" "$out"

echo "pool without plan multiples counts accounts equally"
accounts_file "$(acct null 2 17 30 true true)" "$FRESH_ME"
assert_contains "equal weights: (17 + 19) / 2" "∑18%" "$(line1 | plain)"

echo "other account stale / login failed / unusable"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 7200 true true)"
raw=$(line1); out=$(plain <<<"$raw")
assert_contains "stale sample still shown" "me 21/19" "$out"
assert_contains "stale sample is grey" $'\033[90mme 21/19' "$raw"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 30 false true)"
raw=$(line1); out=$(plain <<<"$raw")
assert_contains "login failed: grey with a marker" "me 21/19 ✗login" "$out"
assert_contains "login failed is grey" $'\033[90mme 21/19' "$raw"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 1900 true true)"
raw=$(line1)
assert_contains "1900 s old sample (over 30 min) is grey" $'\033[90mme 21/19' "$raw"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 1700 true true)"
raw=$(line1)
assert_contains "1700 s old sample (under 30 min) is coloured" $'me \033[32m21' "$raw"
assert_lacks "1700 s old sample is not grey" $'\033[90mme' "$raw"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 30 true true | jq -c '.five_hour.utilization = null')"
raw=$(line1)
assert_contains "a 5 h sample over 30 min old greys its own figure only" $'me \033[90m21\033[39m/\033[32m19' "$raw"
accounts_file "$FRESH_IU" "$(acct max5x null null 30 true true)"
out=$(line1 | plain)
assert_lacks "no figures at all: that account is omitted" "me " "$out"
assert_contains "no figures: own entry alone, pool falls back to the own account" "iu 43/17 ↺90m · ∑17%" "$out"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 30 true true | jq -c '.five_hour.value_resets_at_epoch = 1 | .seven_day.value_resets_at_epoch = 1')"
assert_contains "elapsed windows count as 0" "me 0/0" "$(line1 | plain)"

echo "mode marks: drain ↓, reserve ◆, paused ‖; normal, an ended override and an unknown kind show none"
mode() { jq -c --arg k "$1" --argjson e "${2:-false}" '. + {mode: {kind: $k, for: null, until_at: null, expired: $e}}'; }
accounts_file "$(mode reserve <<<"$FRESH_IU")" "$(mode drain <<<"$FRESH_ME")"
raw=$(line1); out=$(plain <<<"$raw")
assert_contains "reserve and drain: one mark each beside the id, numbers untouched" "| iu◆ 43/17 ↺90m · me↓ 21/19 · ∑17%" "$out"
assert_contains "own entry stays bold with its mark" "${BOLD}iu◆ " "$raw"
accounts_file "$(mode normal <<<"$FRESH_IU")" "$(mode paused <<<"$FRESH_ME")"
assert_contains "paused mark; normal none" "| iu 43/17 ↺90m · me‖ 21/19" "$(line1 | plain)"
accounts_file "$(mode drain true <<<"$FRESH_IU")" "$(mode 'x\033[31mZQ' <<<"$FRESH_ME")"
out=$(line1 | plain)
assert_contains "an expired override shows no mark" "| iu 43/17" "$out"
assert_contains "an unknown mode kind shows no mark, and none of its text" "me 21/19" "$out"
accounts_file "$(mode drain <<<"$(acct max5x 21 19 7200 true true)")" "$(mode reserve <<<"$(acct max5x 21 19 30 false true)")"
out=$(OWN=zz BADGE=ZZ line1 | plain)
assert_contains "mark survives a stale sample and a failed login" "iu↓ 21/19" "$out"
assert_contains "mark survives a failed login" "me◆ 21/19 ✗login" "$out"

echo "the render reads files only: with the fixtures in place it never runs claude-account (status included)"
SPY="$TMP/spy.log"; rm -f "$SPY"; mkdir -p "$TMP/home/.local/bin"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$SPY" > "$TMP/home/.local/bin/claude-account"; chmod +x "$TMP/home/.local/bin/claude-account"
accounts_file "$(mode reserve <<<"$FRESH_IU")" "$(mode drain <<<"$FRESH_ME")"
render >/dev/null; sleep 1
[[ ! -e "$SPY" ]] && ok "no claude-account spawned by a render that shows marks" || bad "a render spawned claude-account" "$(cat "$SPY")"
rm -f "$TMP/home/.local/bin/claude-account"

echo "single account / missing data"
accounts_file "$FRESH_IU" "$(acct max5x 21 19 30 true false)"
out=$(BADGE='' line1 | plain)
assert_contains "single account: <id> 5h/wk only" "0min | iu 43/17 ↺90m" "$out"
assert_lacks "single account: no other account" "me " "$out"
assert_lacks "single account: no pool" "∑" "$out"
rm -f "$SLD/usage_accounts.json"
out=$(render 2>&1 | plain)
assert_contains "missing accounts file: own entry only" "0min | iu 43/17 ↺90m" "$out"
assert_lacks "missing accounts file: no pool" "∑" "$out"
assert_lacks "missing accounts file: no error output" "rror" "$out"
echo '{not json' > "$SLD/usage_accounts.json"
out=$(render 2>&1 | plain)
assert_lacks "corrupt accounts file: no pool" "∑" "$out"
assert_contains "corrupt accounts file: own entry still renders" "iu 43/17" "$out"
accounts_file "$FRESH_IU" "$FRESH_ME"
out=$(OWN='?' line1 | plain)
assert_lacks "unresolved own account: never rendered as an id" "? " "$out"
assert_contains "unresolved own account: live numbers without an id" "43/17" "$out"

echo "ids from files are validated before they reach echo -e"
accounts_file "$FRESH_IU" "$FRESH_ME"
jq -c '.accounts["me\\033[31mZQ"] = .accounts.me | del(.accounts.me)' "$SLD/usage_accounts.json" > "$SLD/x.json" && mv "$SLD/x.json" "$SLD/usage_accounts.json"
out=$(render 2>&1)
assert_lacks "account id with escape bytes: entry dropped" "ZQ" "$(plain <<<"${out%%$'\n'*}")"
accounts_file "$FRESH_IU" "$FRESH_ME"
out=$(BADGE='X\033[31mY' line1 | plain)
assert_lacks "malformed badge: not rendered" "033" "$out"
out=$(OWN='bad id' line1 | plain)
assert_lacks "malformed own id: not rendered" "bad id" "$out"

echo "expired stamp: the background step runs claude-account and rewrites usage_accounts.json"
mkdir -p "$TMP/home/.local/bin"
jq -nc --argjson now "$NOW" '{default_account: "iu", accounts: [
  {id: "iu", plan: "max", enabled: true, five_hour: 43, seven_day: 17, five_hour_resets_at: ($now + 5430), seven_day_resets_at: ($now + 302400), age_s: 30, five_hour_age_s: 30, seven_day_age_s: 30, source: "statusline", auth_ok: true, exhausted_until: null},
  {id: "me", plan: "max", enabled: true, five_hour: 33, seven_day: 19, five_hour_resets_at: ($now + 3600), seven_day_resets_at: ($now + 302400), age_s: 30, five_hour_age_s: 30, seven_day_age_s: 30, source: "statusline", auth_ok: true, exhausted_until: null}]}' > "$TMP/home/.local/bin/usage.json"
jq -nc '{accounts: [{id: "me", mode: {kind: "drain", for: null, until_at: null, expired: false}, forecast: null}]}' > "$TMP/home/.local/bin/status.json"
cat > "$TMP/home/.local/bin/claude-account" <<'STUB'
#!/bin/sh
case "$1 $2" in
  "usage --json") cat "$(dirname "$0")/usage.json" ;;
  "status --json") cat "$(dirname "$0")/status.json" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$TMP/home/.local/bin/claude-account"
accounts_file "$FRESH_IU" "$FRESH_ME"
ACC_STAMP=0 render >/dev/null
for _ in $(seq 1 50); do jq -e '.accounts.me.five_hour.value == 33' "$SLD/usage_accounts.json" >/dev/null 2>&1 && break; sleep 0.1; done
jq -e '.accounts.me.five_hour.utilization == 33 and .accounts.me.freshness == "fresh" and .accounts.me.mode.kind == "drain" and .accounts.iu.five_hour.utilization == 43' "$SLD/usage_accounts.json" >/dev/null 2>&1 \
  && ok "expired stamp: usage_accounts.json rewritten (fresh rows, mode merged from status)" || bad "refresh did not rewrite usage_accounts.json" "$(cat "$SLD/usage_accounts.json" 2>/dev/null)"

render_bare() { # the pre-first-response stdin: no rate_limits
  printf '%s %s\n%s\n' "${OWN:-iu}" "${BADGE-IU}" "$NOW" > "$SLD/account_v2_default"
  echo "$NOW" > "$SLD/usage_push_default.stamp"
  echo "$NOW" > "$SLD/usage_accounts.stamp"
  jq -nc '{model: {display_name: "Opus 5.5"}, workspace: {current_dir: "/tmp"}}' |
    env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" /bin/bash "$SL"
}
echo "pre-first-response fallback: the own row is read, a rejected login is named"
accounts_file "$(acct max5x 21 19 30 true true)" "$FRESH_ME"
assert_contains "fallback shows the own row's figures" "iu 21/19" "$(render_bare | plain)"
accounts_file "$(acct max5x 21 19 30 false true)" "$FRESH_ME"
assert_contains "rejected own login: fallback warns" "⚠ claude.ai login" "$(render_bare | plain)"

echo "width: the 5h reset countdown is kept only while line 1 fits 130 columns"
accounts_file "$FRESH_IU" "$FRESH_ME"
out=$(line1 | plain)
cols=$(printf '%s' "$out" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' ')
assert_contains "typical line keeps the countdown" "↺90m" "$out"
(( cols <= 130 )) && ok "typical line is $cols columns (<= 130)" || bad "typical line too wide" "$cols columns"
out=$(MODEL="Opus 5.5 $(printf 'x%.0s' {1..75})" line1 | plain)
assert_lacks "too wide: countdown dropped" "↺" "$out"
assert_contains "too wide: accounts and pool kept" "iu 43/17 · me 21/19 · ∑17%" "$out"

echo "quota feed: fires on a weekly-only rate_limits (a plan without a 5h window), once per 60 s"
BIN="$TMP/home/.local/bin"; mkdir -p "$BIN"; REC="$TMP/record.log"
cat > "$BIN/claude-account" <<STUB
#!/bin/sh
case "\$1" in
  account) echo "\$*" >> "$REC.asked"; [ "\$2" = "--badge" ] && echo NEW || echo iu ;;
  record) jq -cn --args '\$ARGS.positional' -- "\$@" > "$REC.args"; echo "\$*" >> "$REC" ;;
esac
STUB
chmod +x "$BIN/claude-account"
feed() { # feed <rate_limits json> [metadata json]: render with the push stamp removed, wait for the backgrounded record
  local metadata=${2:-}
  [ -n "$metadata" ] || metadata='{}'
  rm -f "$REC" "$REC.args" "$SLD/usage_push_default.stamp"
  printf '%s %s\n%s\n' iu IU "$NOW" > "$SLD/account_v2_default"
  echo "$NOW" > "$SLD/usage_accounts.stamp"
  jq -nc --argjson rl "$1" --argjson metadata "$metadata" '$metadata + {rate_limits: $rl}' |
    env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" /bin/bash "$SL" >/dev/null
  for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$REC" ]] && break; sleep 0.2; done
  cat "$REC" 2>/dev/null
}
rec=$(feed "{\"seven_day\": {\"used_percentage\": 61, \"resets_at\": $((NOW + 302400))}}")
assert_contains "weekly-only: record fires with --w and --w-reset" "record --account iu --w 61 --w-reset $((NOW + 302400))" "$rec"
assert_lacks "weekly-only: no --s" "--s " "$rec"
rec=$(feed "{\"five_hour\": {\"used_percentage\": 43, \"resets_at\": $((NOW + 5430))}, \"seven_day\": {\"used_percentage\": 17, \"resets_at\": $((NOW + 302400))}}")
assert_contains "both windows: --s and --w as before" "--s 43 --s-reset $((NOW + 5430)) --w 17 --w-reset $((NOW + 302400))" "$rec"
rec=$(feed '{"seven_day": {"used_percentage": 61}}' '{"session_id":"test-session", "model":{"display_name":"Opus 5.5"}, "workspace":{"current_dir":"/tmp/test project"}}')
jq -e '. == ["record", "--account", "iu", "--w", "61", "--session", "test-session", "--model", "Opus 5.5", "--cwd", "/tmp/test project"]' "$REC.args" >/dev/null \
  && ok "feed metadata reaches record as separate arguments" || bad "feed metadata arguments" "$rec"
rec=$(feed '{"seven_day": {"used_percentage": 61}}' '{"session_id":"", "model":{"display_name":""}, "workspace":{"current_dir":""}}')
jq -e '. == ["record", "--account", "iu", "--w", "61"]' "$REC.args" >/dev/null \
  && ok "empty metadata flags omitted" || bad "empty metadata flags" "$rec"
rec=$(feed '{"seven_day": {"used_percentage": 61}}')
jq -e '. == ["record", "--account", "iu", "--w", "61"]' "$REC.args" >/dev/null \
  && ok "missing metadata flags omitted, not rendering placeholders" || bad "missing metadata flags" "$rec"
rec=$(feed '{}')
[[ -z "$rec" ]] && ok "no rate_limits: no record" || bad "no rate_limits: record fired" "$rec"
rm -f "$REC"; echo "$NOW" > "$SLD/usage_push_default.stamp"
jq -nc '{model: {display_name: "Opus 5.5"}, workspace: {current_dir: "/tmp"}, rate_limits: {seven_day: {used_percentage: 5, resets_at: 1}}}' |
  env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" /bin/bash "$SL" >/dev/null; sleep 0.5
[[ ! -s "$REC" ]] && ok "60 s throttle holds for a weekly-only feed" || bad "throttle ignored" "$(cat "$REC")"

echo "the feed asks claude-account again only without a cached id or once it is over an hour old"
asked() { # asked <account file content>: feed with that cache; prints how often claude-account was asked
  rm -f "$REC" "$REC.asked" "$SLD/usage_push_default.stamp"
  printf '%b' "$1" > "$SLD/account_v2_default"
  jq -nc '{rate_limits: {seven_day: {used_percentage: 5}}}' |
    env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" /bin/bash "$SL" >/dev/null
  for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$REC" ]] && break; sleep 0.2; done
  cat "$REC.asked" 2>/dev/null | wc -l | tr -d ' '
}
assert_contains "a fresh cached id is not asked for" "0" "$(asked "iu IU\n$NOW\n")"
assert_contains "and is recorded" "record --account iu --w 5" "$(cat "$REC")"
assert_contains "over an hour old: id and badge asked" "2" "$(asked "iu IU\n$((NOW - 3700))\n")"
assert_contains "a changed badge then shows" "MAX NEW" "$(line=$(jq -nc '{}' | env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" /bin/bash "$SL" | head -1 | plain); echo "$line")"
assert_contains "the empty placeholder: asked" "2" "$(asked "")"

echo "ledgers and leftovers older than a day are removed, the accounts file stays"
touch -t 202001010000 "$SLD/tokens_old.json" "$SLD/token_ledger.json.123" "$SLD/usage_accounts.json"
: > "$SLD/tokens_new.json"
: > "$SLD/notes.txt"; touch -t 202001010000 "$SLD/notes.txt"
rm -f "$SLD/prune.stamp"
jq -nc '{}' | env -i HOME="$TMP/home" PATH="$PATH" CLAUDE_SL_DIR="$SLD" /bin/bash "$SL" >/dev/null
for _ in $(seq 1 30); do [[ ! -e "$SLD/tokens_old.json" && ! -e "$SLD/token_ledger.json.123" ]] && break; sleep 0.1; done
[[ ! -e "$SLD/tokens_old.json" && ! -e "$SLD/token_ledger.json.123" ]] && ok "old ledger and temp file removed" || bad "old files kept" "$(ls "$SLD")"
[[ -e "$SLD/tokens_new.json" && -e "$SLD/usage_accounts.json" && -e "$SLD/notes.txt" ]] && ok "new ledger, accounts file and a foreign file kept" || bad "kept files removed" "$(ls "$SLD")"

echo "session tokens: a grown transcript adds its new whole lines, a partial line waits, a shrunk file is read whole"
TOKTX="$TMP/proj/tok-1.jsonl"; mkdir -p "$TMP/proj/tok-1/subagents"
tx_line() { jq -nc --argjson i "$1" --argjson o "$2" --argjson c "$3" '{type: "assistant", message: {usage: {input_tokens: $i, output_tokens: $o, cache_creation_input_tokens: $c, cache_read_input_tokens: 99999}}}'; }
sigma() { TX="$TOKTX" SID=tok-1 line1 | plain | grep -o 'Σ[0-9.kM]*'; }
: > "$TOKTX"; tx_line 10 20 5 >> "$TOKTX"; tx_line 10 20 5 >> "$TOKTX"; tx_line 10 20 5 >> "$TOKTX"
assert_contains "three assistant lines: 3 x 35 tokens" "Σ105" "$(sigma)"
tx_line 10 20 5 >> "$TOKTX"; tx_line 10 20 5 >> "$TOKTX"
assert_contains "grown by two lines: 175" "Σ175" "$(sigma)"
L=$(tx_line 10 20 5)
printf '%s' "${L:0:20}" >> "$TOKTX"
assert_contains "a partial last line is not counted yet" "Σ175" "$(sigma)"
printf '%s\n' "${L:20}" >> "$TOKTX"
assert_contains "the line completed is counted once: 210" "Σ210" "$(sigma)"
tx_line 1 2 3 > "$TMP/proj/tok-1/subagents/agent-a.jsonl"
assert_contains "subagent transcripts are summed too: +6" "Σ216" "$(sigma)"
tx_line 1 2 3 > "$TOKTX"; rm -f "$TMP/proj/tok-1/subagents/agent-a.jsonl"
assert_contains "a shrunken transcript is read from byte 0: 6" "Σ6" "$(sigma)"
echo "a model call counts once, whatever its lines and renders"
call_line() { jq -nc --arg id "$1" --argjson n "$2" '{type: "assistant", message: {id: $id, usage: {input_tokens: $n, output_tokens: 0}}}'; }
rm -f "$SLD/tokens_tok-1.json"; : > "$TOKTX"; call_line msg_a 40 >> "$TOKTX"; call_line msg_a 40 >> "$TOKTX"; call_line toolu_repl 0 >> "$TOKTX"; call_line msg_a 40 >> "$TOKTX"
assert_contains "three lines of one id around a zero-usage line: 40" "Σ40" "$(sigma)"
call_line msg_a 40 >> "$TOKTX"
assert_contains "a fourth line after a render: still 40" "Σ40" "$(sigma)"
call_line msg_b 2 >> "$TOKTX"
assert_contains "the next call counts: 42" "Σ42" "$(sigma)"
tx_line 1 0 0 >> "$TOKTX"; tx_line 1 0 0 >> "$TOKTX"
assert_contains "lines without an id always count: 44" "Σ44" "$(sigma)"
[[ -s "$SLD/tokens_tok-1.json" && ! -e "$SLD/token_ledger.json" ]] && ok "one ledger file per session" || bad "ledger file" "$(ls "$SLD")"
call_line msg_b 2 > "$TOKTX"
assert_contains "a shrunken transcript forgets the last id: 2" "Σ2" "$(sigma)"

echo "a corrupt ledger entry is ignored, never evaluated"
tx_line 1 2 3 > "$TOKTX"
LEDGER="$SLD/tokens_tok-1.json"
ledger_row() { printf '{"total":6,"fmt":"6","files":{"%s":%s}}\n' "$TOKTX" "$1" > "$LEDGER"; }
ledger_row "[\"1\",\"a[\$(touch '$TMP/pwned')]\",\"3\",\"\"]"
assert_contains "a non-numeric offset is dropped and the file read whole: 6" "Σ6" "$(sigma)"
ledger_row "[0,0,0,\"a[\$(touch '$TMP/pwned')]\"]"
assert_contains "an off-pattern last id is dropped: 6" "Σ6" "$(sigma)"
ledger_row '"x"'
assert_contains "a wrong-typed file row does not blank the render: 6" "Σ6" "$(sigma)"
ledger_row '"x"'
assert_contains "a wrong-typed file row keeps the account segment" "MAX IU" "$(TX="$TOKTX" SID=tok-1 line1 | plain)"
ledger_row '["1","010","3",""]'
assert_contains "a leading-zero offset is not octal: re-read whole, 6" "Σ6" "$(sigma)"
printf '[]\n' > "$LEDGER"
assert_contains "a ledger that is not an object: figure kept, 6" "Σ6" "$(sigma)"
jq -e 'type == "object"' "$LEDGER" >/dev/null 2>&1 && ok "and rewritten as an object" || bad "the ledger was not rewritten as an object"
[[ ! -e "$TMP/pwned" ]] && ok "the ledger value was not evaluated" || bad "the ledger value was evaluated" "$TMP/pwned"

echo "git: branch and dirty flag, a status reused for 5 s, unborn, detached, unmerged, not a repo"
GR="$TMP/work/repo"; mkdir -p "$GR"; git -C "$GR" init -q -b main
echo a > "$GR/f"; git -C "$GR" add f; git -C "$GR" -c user.name=t -c user.email=t@t commit -qm init
git_line() { rm -f "$SLD"/git_*; CWD="$1" render | sed -n 2p | plain; }
assert_contains "clean worktree: ✓ and the branch" "repo | ✓ main" "$(git_line "$GR")"
echo b >> "$GR/f"
assert_contains "modified tracked file: *" "repo | * main" "$(git_line "$GR")"
git -C "$GR" checkout -q -- f; git -C "$GR" checkout -q --detach
assert_contains "detached HEAD: HEAD" "repo | ✓ HEAD" "$(git_line "$GR")"
git -C "$GR" checkout -q main
printf '%s ✓ cached-branch\n' "$(date +%s)" > "$SLD/git_${GR//\//_}"
assert_contains "a status under 5 s old is reused" "repo | ✓ cached-branch" "$(CWD="$GR" render | sed -n 2p | plain)"
rm -f "$SLD"/git_*
git -C "$GR" checkout -q -b side; echo s > "$GR/f"; git -C "$GR" -c user.name=t -c user.email=t@t commit -qam side
git -C "$GR" checkout -q main; echo m > "$GR/f"; git -C "$GR" -c user.name=t -c user.email=t@t commit -qam main
git -C "$GR" merge -q side >/dev/null 2>&1 || true
assert_contains "unmerged paths: !!" "repo | !! main" "$(git_line "$GR")"
git -C "$GR" merge --abort 2>/dev/null; git -C "$GR" reset -q --hard
mkdir -p "$TMP/work/fresh"; git -C "$TMP/work/fresh" init -q -b trunk
assert_contains "unborn branch: HEAD with the dirty mark" "fresh | * HEAD" "$(git_line "$TMP/work/fresh")"
mkdir -p "$TMP/work/plain"
assert_lacks "not a repo: no git section" " | " "$(git_line "$TMP/work/plain")"

echo
echo "statusline: $pass passed, $fail failed"
(( fail == 0 ))
